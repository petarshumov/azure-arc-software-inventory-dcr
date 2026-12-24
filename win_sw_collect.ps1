param(
    [ValidateSet('1','2')][string]$Mode = '1',
    [switch]$SelfTest
)
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

$script:Endpoint   = 'https://<your-ingest-host>.logs.z1.ingest.monitor.azure.com'
$script:RuleId     = '<rule-immutable-id>'
$script:Stream      = 'Custom-SoftwareInventory'
$script:Rev         = 7
$script:StateFile   = Join-Path $PSScriptRoot 'last-success.txt'
$script:RunFile     = Join-Path $PSScriptRoot 'last-run.json'
$script:LockFile    = Join-Path $PSScriptRoot 'collector.lock'
$script:MaxBytes    = 900000
$script:RowMaxBytes = 100000
$script:T0          = Get-Date
$script:Deadline    = (Get-Date).AddMinutes(20)
$script:LastError   = ''
$script:LastHttp    = 0
$script:UseProxy    = $null
$proxySrc           = 'direct'
$cfgProxy           = $null
$ridSrc             = ''
$script:Dropped     = 0
$script:HivesLoaded = 0
$script:Channels    = @()
$script:RunId       = [Guid]::NewGuid().ToString()
$script:Azcmagent   = Join-Path $env:ProgramFiles 'AzureConnectedMachineAgent\azcmagent.exe'

$cfgFile = Join-Path $PSScriptRoot 'sw_config.ps1'
if (Test-Path -LiteralPath $cfgFile) { . $cfgFile }
$script:Endpoint = $script:Endpoint.TrimEnd('/')
if ($script:Endpoint -notmatch '^https://') {
    [Console]::Out.WriteLine('FATAL=endpoint_must_be_https')
    exit 1
}

$script:GateKey = $script:Rev.ToString()
try {
    $h1 = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash
    $h2 = ''
    if (Test-Path -LiteralPath $cfgFile) { $h2 = (Get-FileHash -LiteralPath $cfgFile -Algorithm SHA256).Hash }
    if (-not $h1) { throw 'empty script hash' }
    $script:GateKey = $h1.Substring(0, 16)
    if ($h2.Length -ge 8) { $script:GateKey += $h2.Substring(0, 8) }
} catch {
    [Console]::Out.WriteLine("FATAL=gate_key: $($_.Exception.Message)")
    exit 1
}

if (-not [Environment]::Is64BitProcess) {
    $sys = Join-Path $env:SystemRoot 'SysNative\WindowsPowerShell\v1.0\powershell.exe'
    $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-Mode', $Mode)
    if ($SelfTest) { $relaunchArgs += '-SelfTest' }
    & $sys @relaunchArgs
    exit $LASTEXITCODE
}
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
[Net.ServicePointManager]::Expect100Continue = $false

function Emit([string]$k, $v) { Write-Output ("$k=$v") }
function Write-RunSummary([string]$status, [hashtable]$extra) {
    try {
        $o = [ordered]@{ status = $status; rev = $script:Rev; gateKey = $script:GateKey; host = $env:COMPUTERNAME; time = (Get-Date).ToUniversalTime().ToString('o'); durS = [Math]::Round(((Get-Date) - $script:T0).TotalSeconds, 1) }
        if ($extra) { foreach ($k in $extra.Keys) { $o[$k] = $extra[$k] } }
        [IO.File]::WriteAllText($script:RunFile, ($o | ConvertTo-Json -Depth 6 -Compress))
    } catch {}
}
function Fail([string]$why) {
    [Console]::Out.WriteLine("FATAL=$why")
    $cf = 1
    if ($prev -and $prev.consecutiveFailures) { $cf = [int]$prev.consecutiveFailures + 1 }
    Write-RunSummary 'fatal' @{ error = $why; lastHttp = $script:LastHttp; lastError = $script:LastError; proxySrc = $proxySrc; cfgProxy = (Hide-ProxyCredentials $cfgProxy); ridSrc = $ridSrc; runId = $script:RunId; consecutiveFailures = $cf; prev = $prevSummary }
    Emit 'FATAL' $why
    exit 1
}
function Add-Channel([string]$name, [int]$rows, [string]$status, [long]$ms) {
    $script:Channels += @{ name = $name; rows = $rows; status = $status; ms = $ms }
}
function Hide-ProxyCredentials([string]$u) {
    if (-not $u) { return $u }
    return ($u -replace '^(https?://)[^@/]*@', '$1')
}

$lockStream = $null
try {
    $lockStream = [IO.File]::Open($script:LockFile, 'OpenOrCreate', 'ReadWrite', 'None')
} catch {
    $ex = $_.Exception
    $sharing = ($ex -is [System.IO.IOException]) -and (($ex.HResult -band 0xFFFF) -eq 32)
    if ($sharing) {
        Write-RunSummary 'skipped_lock' @{}
        Emit 'SKIPPED' 'already_running'
        exit 0
    }
    Write-RunSummary 'lock_error' @{ error = $ex.Message }
    Emit 'ERROR' 'lock_open_failed'
    exit 1
}

$prev = $null
try { $prev = Get-Content -LiteralPath $script:RunFile -Raw | ConvertFrom-Json } catch {}
$prevSummary = $null
if ($prev) { $prevSummary = @{ status = [string]$prev.status; lastHttp = $prev.lastHttp; time = [string]$prev.time; error = [string]$prev.error } }

if (-not $SelfTest -and (Test-Path -LiteralPath $script:StateFile)) {
    $prevKey = (Get-Content -LiteralPath $script:StateFile -Raw).Trim()
    $ageH = ([DateTime]::UtcNow - (Get-Item -LiteralPath $script:StateFile).LastWriteTimeUtc).TotalHours
    if (($prevKey -eq $script:GateKey) -and ($ageH -ge 0) -and ($ageH -lt 20)) {
        Write-RunSummary 'gated' @{ gateHours = [Math]::Round($ageH, 1); prev = $prevSummary }
        Emit 'GATE_SKIPPED_HOURS' ([Math]::Round($ageH, 1))
        $lockStream.Dispose()
        exit 0
    }
}

function Get-ArcToken {
    $ep = $env:IDENTITY_ENDPOINT
    if (-not $ep) { $ep = [Environment]::GetEnvironmentVariable('IDENTITY_ENDPOINT', 'Machine') }
    if (-not $ep) { Fail 'NO_IDENTITY_ENDPOINT' }
    $uri = "${ep}?resource=https://monitor.azure.com&api-version=2020-06-01"
    $r = $null
    $origProxy = [System.Net.WebRequest]::DefaultWebProxy
    [System.Net.WebRequest]::DefaultWebProxy = $null
    try {
        $r = Invoke-WebRequest -Uri $uri -Headers @{ Metadata = 'true' } -UseBasicParsing -TimeoutSec 30
    } catch {
        $www = $null
        try { $www = $_.Exception.Response.Headers['WWW-Authenticate'] } catch {}
        if ($www -match 'Basic realm=(.+)') {
            $kp = [IO.Path]::GetFullPath($Matches[1].Trim('"'))
            $tokensDir = [IO.Path]::GetFullPath((Join-Path $env:ProgramData 'AzureConnectedMachineAgent\Tokens'))
            $fname = [IO.Path]::GetFileName($kp)
            if (((Split-Path $kp -Parent) -ne $tokensDir) -or ($fname -notlike '*.key')) { Fail "BAD_KEY_PATH:$kp" }
            $secret = $null
            try { $secret = (Get-Content -LiteralPath $kp -Raw).Trim() } catch { Fail "KEY_READ_FAILED:$kp" }
            try {
                $r = Invoke-WebRequest -Uri $uri -Headers @{ Metadata = 'true'; Authorization = "Basic $secret" } -UseBasicParsing -TimeoutSec 30
            } catch {
                $detail = ''
                try { $detail = $_.ErrorDetails.Message } catch {}
                Fail "TOKEN_SECOND_GET_FAILED $detail"
            }
        } else {
            Fail "NO_CHALLENGE:$($_.Exception.Message)"
        }
    } finally {
        [System.Net.WebRequest]::DefaultWebProxy = $origProxy
    }
    $tok = $null
    try { $tok = ($r.Content | ConvertFrom-Json).access_token } catch {}
    if (-not $tok) { Fail 'NO_TOKEN' }
    return $tok
}

$script:Token = Get-ArcToken

function Get-ResourceIdFromJwt([string]$tok) {
    try {
        $p = $tok.Split('.')[1].Replace('-', '+').Replace('_', '/')
        while ($p.Length % 4) { $p += '=' }
        $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p)) | ConvertFrom-Json
        if ($json.xms_mirid) { return $json.xms_mirid }
    } catch {}
    return $null
}

$script:Rid = Get-ResourceIdFromJwt $script:Token
$ridSrc = 'jwt'
if (-not $script:Rid -and (Test-Path -LiteralPath $script:Azcmagent)) {
    try {
        $j = (& $script:Azcmagent show -j 2>$null | Out-String)
        $script:Rid = ($j | ConvertFrom-Json).resourceId
        if ($script:Rid) { $ridSrc = 'azcmagent' }
    } catch {}
}
if (-not $script:Rid) { Fail 'NO_RESOURCE_ID' }

$cfgProxy = $null
if (Test-Path -LiteralPath $script:Azcmagent) {
    try {
        $raw = (& $script:Azcmagent config get proxy.url 2>$null | Out-String)
        if ($raw -match '(https?://\S+)') { $cfgProxy = $Matches[1] }
    } catch {}
}
if (-not $cfgProxy -and $env:HTTPS_PROXY) { if ($env:HTTPS_PROXY -match '(https?://\S+)') { $cfgProxy = $Matches[1] } }
$proxySrc = 'direct'
if ($cfgProxy) {
    $reachable = $false
    try {
        $u = [Uri]$cfgProxy
        $tcp = New-Object Net.Sockets.TcpClient
        try { $reachable = $tcp.ConnectAsync($u.Host, $u.Port).Wait(5000) -and $tcp.Connected } catch {} finally { $tcp.Dispose() }
    } catch {}
    if ($reachable) { $script:UseProxy = $cfgProxy; $proxySrc = 'proxy' } else { $proxySrc = 'direct-proxy-unreachable' }
}
if (-not $script:UseProxy) { [System.Net.WebRequest]::DefaultWebProxy = $null }

function Send-Chunk([array]$rows) {
    $payload = ConvertTo-Json -InputObject @($rows) -Depth 6 -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($payload)
    $tries = 0
    while ($true) {
        $tries++
        try {
            $p = @{ Uri = "$($script:Endpoint)/dataCollectionRules/$($script:RuleId)/streams/$($script:Stream)?api-version=2023-01-01"; Method = 'POST'; Headers = @{ Authorization = "Bearer $($script:Token)"; 'Content-Type' = 'application/json; charset=utf-8' }; Body = $bytes; UseBasicParsing = $true; TimeoutSec = 60; MaximumRedirection = 0 }
            if ($script:UseProxy) { $p.Proxy = $script:UseProxy }
            $resp = Invoke-WebRequest @p
            $script:LastHttp = [int]$resp.StatusCode
            if ($script:LastHttp -ne 204) {
                if ($script:LastHttp -ge 300 -and $script:LastHttp -lt 400) { $script:LastError = "redirect:$($script:LastHttp)" } else { $script:LastError = 'non-204 response' }
                return $false
            }
            return $true
        } catch {
            $sc = 0
            $body = ''
            try {
                $sc = [int]$_.Exception.Response.StatusCode
                try { $body = $_.ErrorDetails.Message } catch {}
                if (-not $body) { try { $body = (New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())).ReadToEnd() } catch {} }
            } catch {}
            if ($sc -eq 0 -and -not $body) {
                $es = ''
                try { $es = [string]$_.Exception.Status } catch {}
                $body = "net:${es}:" + ($_.Exception.Message -replace "`r|`n", ' ')
            }
            if ($body -and $body.Length -gt 2048) { $body = $body.Substring(0, 2048) }
            $script:LastHttp = $sc
            $script:LastError = $body
            if ($sc -eq 403) {
                if ($body -match 'error"?\s*:\s*\{') { $script:LastError = "rbac:$body" } else { $script:LastError = "proxy-or-policy:$body" }
                return $false
            }
            if ($sc -eq 407) { $script:LastError = "proxy-407:$body"; return $false }
            if ($sc -ge 300 -and $sc -lt 400) { $script:LastError = "redirect:${sc}:$body"; return $false }
            if ($sc -eq 429 -and $tries -lt 4) {
                $ra = 10 * $tries
                try { $rh = "$($_.Exception.Response.Headers['Retry-After'])"; if ($rh -match '^\d+$') { $ra = [int]$rh } } catch {}
                Start-Sleep -Seconds ([Math]::Min(120, $ra))
                continue
            }
            if (($sc -ge 500 -or $sc -eq 0) -and $tries -lt 3) { Start-Sleep -Seconds (5 * $tries); continue }
            return $false
        }
    }
}

$probeRow = [pscustomobject]@{
    TimeCollected = (Get-Date).ToUniversalTime().ToString('o'); RunId = $script:RunId; ChunkId = 1; ChunkCount = 1
    ResourceId = $script:Rid; Host = $env:COMPUTERNAME; CollectorRev = $script:Rev; Mode = [int]$Mode
    Scope = 'machine'; Kind = 'sentinel'; Name = '_probe_start'; Version = '0'; Publisher = ''
    InstallDate = ''; InstallLocation = ''; SourcePath = 'sentinel-start'; UninstallString = ''
    Meta = @{ gateKey = $script:GateKey; phase = 'start'; proxySrc = $proxySrc; cfgProxy = (Hide-ProxyCredentials $cfgProxy); ridSrc = $ridSrc }
}
if (-not (Send-Chunk @($probeRow))) {
    $why = 'send-failed'
    if ($script:LastError -like 'rbac:*') { $why = 'rbac-403' }
    elseif ($script:LastError -like 'proxy-or-policy:*') { $why = 'proxy-403' }
    elseif ($script:LastError -like 'proxy-407:*') { $why = 'proxy-407' }
    elseif ($script:LastError -like 'redirect:*') { $why = 'redirect' }
    elseif ($script:LastError -like 'net:*') { $why = 'net-fail' }
    elseif ($script:LastHttp -ge 500) { $why = "http-$($script:LastHttp)" }
    elseif ($script:LastHttp -ge 400) { $why = "http-$($script:LastHttp)" }
    Fail "PROBE_START_FAILED http=$($script:LastHttp) class=$why"
}

function Clean($v) {
    if ($null -eq $v) { return '' }
    $s = [string]$v
    $s = $s -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', ''
    $s = $s.Trim()
    return $s
}

$rows = New-Object System.Collections.Generic.List[object]
$script:Ts = (Get-Date).ToUniversalTime().ToString('o')
$std = @("$env:SystemRoot", "$env:ProgramFiles", "${env:ProgramFiles(x86)}")
function Test-Std([string]$p) {
    if (-not $p) { return $false }
    if ($p -notmatch '[\\/]') { return $true }
    foreach ($s in $std) { if ($p -like ($s.TrimEnd('\') + '\*')) { return $true } }
    return $false
}
$odd = 'java|jdk|jre|php|apache|httpd|tomcat|nginx|mysql|mariadb|postgres|python|ruby|node'

function Add-Row([string]$kind, [string]$scope, [string]$name, $ver, $loc, [string]$srcPath, $pub, $instDate, $uninst) {
    if (-not $name) { return }
    $u = ''
    if ($uninst) { $u = Clean $uninst; if ($u.Length -gt 512) { $u = $u.Substring(0, 512) } }
    $o = [ordered]@{
        TimeCollected = $script:Ts; RunId = $script:RunId; ChunkId = 0; ChunkCount = 0
        ResourceId = $script:Rid; Host = $env:COMPUTERNAME; CollectorRev = $script:Rev; Mode = [int]$Mode
        Scope = $scope; Kind = $kind; Name = (Clean $name); Version = (Clean $ver)
        Publisher = (Clean $pub); InstallDate = (Clean $instDate); InstallLocation = (Clean $loc); SourcePath = (Clean $srcPath); UninstallString = $u; Meta = $null
    }
    $json = ConvertTo-Json -InputObject @([pscustomobject]$o) -Depth 6 -Compress
    if ([Text.Encoding]::UTF8.GetByteCount($json) -gt $script:RowMaxBytes) { $script:Dropped++; return }
    $rows.Add([pscustomobject]$o)
}

if (-not $SelfTest) {
    $chT = [Diagnostics.Stopwatch]::StartNew()
    $arp64Count = 0
    foreach ($k in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')) {
        Get-ChildItem -LiteralPath $k -ErrorAction SilentlyContinue | ForEach-Object {
            $p = Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue
            if ($p.DisplayName) {
                if ($k -notlike '*WOW6432Node*') { $arp64Count++ }
                $off = (-not $p.InstallLocation) -or (-not (Test-Std $p.InstallLocation)) -or ($p.DisplayName -match $odd)
                if ($Mode -eq '1' -or $off) {
                    Add-Row 'arp' 'machine' $p.DisplayName $p.DisplayVersion $p.InstallLocation $k $p.Publisher $p.InstallDate $p.UninstallString
                }
            }
        }
    }
    $chT.Stop()
    $arpStatus = 'ok'
    if ($arp64Count -eq 0) { $arpStatus = 'error' }
    Add-Channel 'arp' $rows.Count $arpStatus $chT.ElapsedMilliseconds

    $chT = [Diagnostics.Stopwatch]::StartNew()
    Get-ChildItem 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue | Where-Object { ($_.PSChildName -like 'S-1-5-21-*') -and ($_.PSChildName -notlike '*_Classes') } | ForEach-Object {
        $u = $_.PSChildName
        $script:HivesLoaded++
        Get-ChildItem -LiteralPath ($_.PSPath + '\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall') -ErrorAction SilentlyContinue | ForEach-Object {
            $p = Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue
            if ($p.DisplayName) {
                $off = (-not $p.InstallLocation) -or (-not (Test-Std $p.InstallLocation)) -or ($p.DisplayName -match $odd)
                if ($Mode -eq '1' -or $off) {
                    Add-Row 'arp' "user:$u" $p.DisplayName $p.DisplayVersion $p.InstallLocation 'HKCU' $p.Publisher $p.InstallDate $p.UninstallString
                }
            }
        }
    }
    $chT.Stop()
    Add-Channel 'arp-user' ($rows.Count - $script:Channels[-1].rows) 'ok' $chT.ElapsedMilliseconds

    $chT = [Diagnostics.Stopwatch]::StartNew()
    $before = $rows.Count
    $udPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData'
    if (Test-Path -LiteralPath $udPath) {
        Get-ChildItem -LiteralPath $udPath -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -ne 'S-1-5-18' } | ForEach-Object {
            $u = $_.PSChildName
            Get-ChildItem -LiteralPath ($_.PSPath + '\Products') -ErrorAction SilentlyContinue | ForEach-Object {
                $ip = Get-ItemProperty -LiteralPath ($_.PSPath + '\InstallProperties') -ErrorAction SilentlyContinue
                if ($ip.DisplayName) {
                    Add-Row 'cim-msi' "user:$u" $ip.DisplayName $ip.DisplayVersion $ip.InstallLocation 'InstallerUserData' $ip.Publisher $ip.InstallDate $null
                }
            }
        }
        Add-Channel 'msi-user' ($rows.Count - $before) 'ok' $chT.ElapsedMilliseconds
    } else {
        Add-Channel 'msi-user' 0 'absent' $chT.ElapsedMilliseconds
    }

    $chT = [Diagnostics.Stopwatch]::StartNew()
    $before = $rows.Count
    $wmiOk = $true
    try { $fw = Get-CimInstance Win32_InstalledProgramFramework -OperationTimeoutSec 60 -ErrorAction Stop } catch { $wmiOk = $false; $fw = @() }
    if ($wmiOk) {
        $fw | Where-Object { $_.FrameworkName -match 'Java|OpenSSL|Visual C' } | ForEach-Object {
            Add-Row 'cim-framework' 'machine' ($_.FrameworkName + ' ' + $_.FrameworkVersion) $_.FrameworkVersionActual $null 'CIM:Win32_InstalledProgramFramework' $null $null $null
        }
    }
    $chT.Stop()
    Add-Channel 'framework' ($rows.Count - $before) ($(if ($wmiOk) { 'ok' } else { 'error' })) $chT.ElapsedMilliseconds

    $chT = [Diagnostics.Stopwatch]::StartNew()
    $before = $rows.Count
    $chocoLib = Join-Path $env:ProgramData 'chocolatey\lib'
    if (Test-Path -LiteralPath $chocoLib) {
        Get-ChildItem -LiteralPath $chocoLib -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $nuspec = Get-ChildItem -LiteralPath $_.FullName -Filter '*.nuspec' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($nuspec) {
                try {
                    [xml]$n = Get-Content -LiteralPath $nuspec.FullName -Raw
                    Add-Row 'choco' 'machine' $n.package.metadata.id $n.package.metadata.version $null ($_.Name) $n.package.metadata.authors $null $null
                } catch {}
            }
        }
        Add-Channel 'choco' ($rows.Count - $before) 'ok' $chT.ElapsedMilliseconds
    } else {
        Add-Channel 'choco' 0 'absent' $chT.ElapsedMilliseconds
    }

    $chT = [Diagnostics.Stopwatch]::StartNew()
    $before = $rows.Count
    $appxDone = $false
    $appxJob = Start-Job { Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue }
    if (Wait-Job $appxJob -Timeout 300) {
        $jr = Receive-Job $appxJob -ErrorAction SilentlyContinue
        if ($appxJob.State -eq 'Failed') { $appxStatus = 'error' }
        else { $appxDone = $true; $appxStatus = 'ok'; foreach ($pkg in $jr) { Add-Row 'appx' 'machine' $pkg.Name $pkg.Version $pkg.InstallLocation $pkg.PackageFullName $pkg.Publisher $null $null } }
    }
    Remove-Job $appxJob -Force -ErrorAction SilentlyContinue
    if (-not $appxDone -and $appxStatus -ne 'error') {
        $appxStatus = 'fallback'
        try {
            Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | ForEach-Object {
                Add-Row 'appx-provisioned' 'machine' $_.DisplayName $_.Version $null $_.PackageName $null $null $null
            }
        } catch { $appxStatus = 'error' }
    }
    $chT.Stop()
    Add-Channel 'appx' ($rows.Count - $before) $appxStatus $chT.ElapsedMilliseconds

    $chT = [Diagnostics.Stopwatch]::StartNew()
    $before = $rows.Count
    $wmiOk = $true
    try { $svcs = Get-CimInstance Win32_Service -OperationTimeoutSec 60 -ErrorAction Stop } catch { $wmiOk = $false; $svcs = @() }
    if ($wmiOk) {
        foreach ($s in $svcs) {
            $bin = $null
            if ($s.PathName) {
                $m = [regex]::Match($s.PathName, '^\s*"([^"]+)"|^\s*(.+?\.exe)(?=\s|$)', 'IgnoreCase')
                if ($m.Success) {
                    $bin = $m.Groups[1].Value
                    if (-not $bin) { $bin = $m.Groups[2].Value }
                    $bin = [Environment]::ExpandEnvironmentVariables($bin)
                }
            }
            if ($bin -and ($bin -notmatch '^\\\\') -and (-not (Test-Std $bin))) {
                $v = $null
                try { if (Test-Path -LiteralPath $bin) { $v = (Get-Item -LiteralPath $bin).VersionInfo.ProductVersion } } catch {}
                Add-Row 'service' 'machine' ([IO.Path]::GetFileName($bin)) $v $bin 'Service:ImagePath' $null $null $null
            }
        }
    }
    $chT.Stop()
    Add-Channel 'service' ($rows.Count - $before) ($(if ($wmiOk) { 'ok' } else { 'error' })) $chT.ElapsedMilliseconds

    $chT = [Diagnostics.Stopwatch]::StartNew()
    $before = $rows.Count
    $wmiOk = $true
    try { $procs = Get-CimInstance Win32_Process -OperationTimeoutSec 60 -ErrorAction Stop } catch { $wmiOk = $false; $procs = @() }
    if ($wmiOk) {
        $procs | Where-Object { $_.ExecutablePath -and ($_.ExecutablePath -notmatch '^\\\\') -and (-not (Test-Std $_.ExecutablePath)) } | Sort-Object ExecutablePath -Unique | ForEach-Object {
            $v = $null
            try { if (Test-Path -LiteralPath $_.ExecutablePath) { $v = (Get-Item -LiteralPath $_.ExecutablePath).VersionInfo.ProductVersion } } catch {}
            Add-Row 'process' 'machine' ([IO.Path]::GetFileName($_.ExecutablePath)) $v $_.ExecutablePath 'Process:ExecutablePath' $null $null $null
        }
    }
    $chT.Stop()
    Add-Channel 'process' ($rows.Count - $before) ($(if ($wmiOk) { 'ok' } else { 'error' })) $chT.ElapsedMilliseconds

    $chT = [Diagnostics.Stopwatch]::StartNew()
    $before = $rows.Count
    Get-ScheduledTask -ErrorAction SilentlyContinue | ForEach-Object {
        $tk = $_
        foreach ($a in $tk.Actions) {
            if ($a.Execute) {
                $ex = [Environment]::ExpandEnvironmentVariables($a.Execute).Trim('"')
                if ($ex -and ($ex -match '[\\/]') -and ($ex -notmatch '^\\\\') -and (-not (Test-Std $ex))) {
                    $v = $null
                    try { if (Test-Path -LiteralPath $ex) { $v = (Get-Item -LiteralPath $ex).VersionInfo.ProductVersion } } catch {}
                    Add-Row 'task' 'machine' ([IO.Path]::GetFileName($ex)) $v $ex 'ScheduledTask:Action' $null $null $null
                }
            }
        }
    }
    $chT.Stop()
    Add-Channel 'task' ($rows.Count - $before) 'ok' $chT.ElapsedMilliseconds

    $chT = [Diagnostics.Stopwatch]::StartNew()
    $before = $rows.Count
    $iis = "$env:SystemRoot\System32\inetsrv\config\applicationHost.config"
    $iisStatus = 'absent'
    if (Test-Path -LiteralPath $iis) {
        $iisStatus = 'ok'
        try {
            [xml]$iisCfg = Get-Content -LiteralPath $iis -Raw
            $handlers = @()
            foreach ($h in $iisCfg.configuration.'system.webServer'.handlers.add) {
                if ($h.scriptProcessor) { $handlers += ($h.scriptProcessor -split '\|')[0].Trim() }
            }
            foreach ($f in $iisCfg.configuration.'system.webServer'.fastCgi.application) {
                if ($f.fullPath) { $handlers += $f.fullPath.Trim() }
            }
            foreach ($ex in ($handlers | Sort-Object -Unique)) {
                $exp = [Environment]::ExpandEnvironmentVariables($ex)
                if ($exp -and ($exp -notmatch '^\\\\') -and (-not (Test-Std $exp))) {
                    $v = $null
                    try { if (Test-Path -LiteralPath $exp) { $v = (Get-Item -LiteralPath $exp).VersionInfo.ProductVersion } } catch {}
                    Add-Row 'iis-handler' 'machine' ([IO.Path]::GetFileName($exp)) $v $exp 'IIS:ScriptProcessor' $null $null $null
                }
            }
        } catch { $iisStatus = 'error' }
    }
    $chT.Stop()
    Add-Channel 'iis' ($rows.Count - $before) $iisStatus $chT.ElapsedMilliseconds

    $arcAgentOk = $false
    foreach ($r in $rows) { if (($r.Kind -eq 'arp') -and ($r.Name -like '*Azure Connected Machine Agent*')) { $arcAgentOk = $true; break } }
    if (-not $arcAgentOk) { $arcAgentOk = ($arp64Count -gt 0) }
    if (-not $arcAgentOk) {
        Write-RunSummary 'partial' @{ rows = $rows.Count; channels = $script:Channels; error = 'ARP invariant failed: no Azure Connected Machine Agent in 64-bit view'; lastHttp = $script:LastHttp }
        Emit 'PARTIAL' 'arp-invariant-failed'
        $lockStream.Dispose()
        exit 2
    }
}

if ($SelfTest) {
    Emit 'SELFTEST' 'posting drift probes individually'
    $cases = @(
        @{ name = 'drift_extra_field'; obj = [pscustomobject]@{ TimeCollected = $script:Ts; RunId = $script:RunId; ChunkId = 1; ChunkCount = 4; ResourceId = $script:Rid; Host = $env:COMPUTERNAME; CollectorRev = $script:Rev; Mode = [int]$Mode; Scope = 'machine'; Kind = 'selftest'; Name = 'drift_extra_field'; Version = '1'; publisher = 'lowercase'; InstallDate = ''; InstallLocation = ''; SourcePath = 'selftest'; UninstallString = ''; Meta = $null } },
        @{ name = 'drift_bad_type'; obj = [pscustomobject]@{ TimeCollected = $script:Ts; RunId = $script:RunId; ChunkId = 2; ChunkCount = 4; ResourceId = $script:Rid; Host = $env:COMPUTERNAME; CollectorRev = 'abc'; Mode = [int]$Mode; Scope = 'machine'; Kind = 'selftest'; Name = 'drift_bad_type'; Version = '1'; Publisher = ''; InstallDate = ''; InstallLocation = ''; SourcePath = 'selftest'; UninstallString = ''; Meta = $null } },
        @{ name = 'drift_undeclared_field'; obj = [pscustomobject]@{ TimeCollected = $script:Ts; RunId = $script:RunId; ChunkId = 3; ChunkCount = 4; ResourceId = $script:Rid; Host = $env:COMPUTERNAME; CollectorRev = $script:Rev; Mode = [int]$Mode; Scope = 'machine'; Kind = 'selftest'; Name = 'drift_undeclared_field'; Version = '1'; Publisher = ''; InstallDate = ''; InstallLocation = ''; SourcePath = 'selftest'; UninstallString = ''; completely_new_field = 'x'; Meta = $null } },
        @{ name = 'drift_ok'; obj = [pscustomobject]@{ TimeCollected = $script:Ts; RunId = $script:RunId; ChunkId = 4; ChunkCount = 4; ResourceId = $script:Rid; Host = $env:COMPUTERNAME; CollectorRev = $script:Rev; Mode = [int]$Mode; Scope = 'machine'; Kind = 'selftest'; Name = 'drift_ok'; Version = '1'; Publisher = 'selftest'; InstallDate = ''; InstallLocation = ''; SourcePath = 'selftest'; UninstallString = ''; Meta = $null } }
    )
    $results = @{}
    foreach ($c in $cases) {
        $ok = Send-Chunk @($c.obj)
        $results[$c.name] = "http=$($script:LastHttp)"
    }
    Emit 'SELFTEST_RESULTS' ($results | ConvertTo-Json -Compress)
    Write-RunSummary 'selftest' @{ cases = $results; postHttp = $script:LastHttp }
    Emit 'HOST' $env:COMPUTERNAME
    Emit 'RID_SRC' $ridSrc
    Emit 'PROXY_SRC' $proxySrc
    $lockStream.Dispose()
    if ($script:LastHttp -eq 204) { exit 0 } else { exit 1 }
}

$chunks = New-Object System.Collections.Generic.List[object]
$cur = New-Object System.Collections.Generic.List[object]
$curBytes = 0
foreach ($r in $rows) {
    $probe = [Text.Encoding]::UTF8.GetByteCount((ConvertTo-Json -InputObject @($r) -Depth 6 -Compress))
    if (($curBytes + $probe) -gt $script:MaxBytes -and $cur.Count -gt 0) { $chunks.Add($cur.ToArray()); $cur.Clear(); $curBytes = 0 }
    $cur.Add($r); $curBytes += $probe
}
if ($cur.Count -gt 0) { $chunks.Add($cur.ToArray()) }
$cc = $chunks.Count
$failedChunks = 0
$hostWide403 = $false
$deadlineHit = $false
$i = 0
foreach ($ch in $chunks) {
    if ((Get-Date) -gt $script:Deadline) { $deadlineHit = $true; break }
    $i++
    foreach ($r in $ch) { $r.ChunkId = $i; $r.ChunkCount = $cc }
    $sent = Send-Chunk $ch
    if (-not $sent) {
        $failedChunks++
        if ($script:LastHttp -eq 403) { $hostWide403 = $true; break }
    }
}

$sentinelOk = $false
if ($failedChunks -eq 0 -and -not $deadlineHit -and -not $hostWide403 -and $rows.Count -gt 0) {
    $consecFail = 0
    if ($prev -and $prev.consecutiveFailures) { $consecFail = [int]$prev.consecutiveFailures }
    $probeRow = [pscustomobject]@{
        TimeCollected = $script:Ts; RunId = $script:RunId; ChunkId = $cc; ChunkCount = $cc
        ResourceId = $script:Rid; Host = $env:COMPUTERNAME; CollectorRev = $script:Rev; Mode = [int]$Mode
        Scope = 'machine'; Kind = 'sentinel'; Name = '_probe_run'; Version = "$($rows.Count)"; Publisher = ''
        InstallDate = ''; InstallLocation = ''; SourcePath = 'sentinel'; UninstallString = ''
        Meta = @{ rows = $rows.Count; chunks = $cc; dropped = $script:Dropped; hivesLoaded = $script:HivesLoaded; channels = $script:Channels; proxySrc = $proxySrc; ridSrc = $ridSrc; prev = $prevSummary; lastError = $script:LastError; lastHttp = $script:LastHttp; gateKey = $script:GateKey }
    }
    $sentinelOk = Send-Chunk @($probeRow)
}

$status = 'ok'
if ($failedChunks -gt 0 -or $deadlineHit -or $hostWide403 -or -not $sentinelOk) { $status = 'post_failed' }
if ($status -eq 'ok' -and $script:LastHttp -eq 204) { Set-Content -LiteralPath $script:StateFile -Value $script:GateKey }

$consec = 0
if ($status -ne 'ok') { if ($prev -and $prev.consecutiveFailures) { $consec = [int]$prev.consecutiveFailures }; $consec++ }

Write-RunSummary $status @{ rows = $rows.Count; chunks = $cc; dropped = $script:Dropped; failedChunks = $failedChunks; hostWide403 = $hostWide403; deadlineHit = $deadlineHit; lastHttp = $script:LastHttp; lastError = $script:LastError; channels = $script:Channels; proxySrc = $proxySrc; ridSrc = $ridSrc; runId = $script:RunId; consecutiveFailures = $consec; prev = $prevSummary }

Emit 'HOST' $env:COMPUTERNAME
Emit 'PS64' ([Environment]::Is64BitProcess)
Emit 'RID_SRC' $ridSrc
Emit 'PROXY_SRC' $proxySrc
Emit 'ROWS' $rows.Count
Emit 'DROPPED' $script:Dropped
Emit 'CHUNKS' $cc
Emit 'FAILED' $failedChunks
Emit 'POST_HTTP' $script:LastHttp
Emit 'TOKENLEN' $script:Token.Length
Emit 'REV' $script:Rev
Emit 'RUNID' $script:RunId
Emit 'DUR_S' ([Math]::Round(((Get-Date) - $script:T0).TotalSeconds, 1))
$lockStream.Dispose()
if ($status -eq 'ok') { exit 0 } else { exit 2 }
