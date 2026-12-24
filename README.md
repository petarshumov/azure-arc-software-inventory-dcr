# Azure Arc software inventory with a direct DCR

A Windows software inventory collector for Azure Monitor, built for a `kind: Direct` data collection rule. This is the companion code for [No AMA for ingestion](https://pshumov.dev/blog/direct-dcr-software-inventory/).

The collector runs as SYSTEM from a scheduled task, reads install and runtime evidence without `Win32_Product`, and posts the rows to a Logs Ingestion endpoint with the Arc server's system-assigned identity. It does not use the Azure Monitor Agent on this path.

## Files

- `win_sw_collect.ps1`: the rev 7 Windows collector, PowerShell 5.1. Rev 7 is the collector revision in the payload and the table, not the public release tag.
- `rule.json`: the `kind: Direct` rule body from management API `2023-03-11`.
- `table.json`: the `SoftwareInventory_CL` table properties from Tables API `2023-09-01`.
- `kql/run-completeness.kql`: finds runs whose chunks do not cover the declared count or that lack the `_probe_run` sentinel.
- `kql/latest-snapshot.kql`: returns the latest complete run per host.
- `sw_config.example.ps1`: the three overrides a deployment needs.

## Requirements

- Windows PowerShell 5.1, run as SYSTEM by a scheduled task.
- An Azure Arc-enabled Windows server with its system-assigned identity.
- An Azure CLI session for the deployment steps, with permission to create the table, rule and role assignment.
- The Logs Ingestion endpoint and rule immutable id from the rule GET.

## Deploy order

1. Create the table with `table.json` through the Tables API `2023-09-01`.
2. Create the rule with `rule.json` through the management API `2023-03-11`. Replace `<region>` and `<workspace-resource-id>`.
3. GET the rule and copy `properties.endpoints.logsIngestion` and `properties.immutableId`.
4. Grant `Monitoring Metrics Publisher` on the rule to the Entra security group that holds the Arc machine identities.
5. Deploy `win_sw_collect.ps1` and a scheduled task to the host. Copy `sw_config.example.ps1` to `sw_config.ps1` beside the collector and set:
   - `$script:Endpoint`: the `logsIngestion` URL, with `https://`
   - `$script:RuleId`: the rule's `immutableId`
   - `$script:Stream`: `Custom-SoftwareInventory`
6. Run one host and read the result with the KQL checks.

The two management calls, with placeholder substitution:

```bash
TABLE_URL="https://management.azure.com/subscriptions/<subscription-id>/resourceGroups/<resource-group>/providers/Microsoft.OperationalInsights/workspaces/<workspace-name>/tables/SoftwareInventory_CL?api-version=2023-09-01"
az rest --method put --url "$TABLE_URL" --body @table.json

DCR_URL="https://management.azure.com/subscriptions/<subscription-id>/resourceGroups/<resource-group>/providers/Microsoft.Insights/dataCollectionRules/<dcr-name>?api-version=2023-03-11"
az rest --method put --url "$DCR_URL" --body @rule.json
```

Replace the placeholders in `rule.json` before the PUT: `<region>`, `<workspace-resource-id>`. The table PUT is a full replacement; keep `table.json` as the source of truth.

The rule's stream declaration and the table schema must match the row shape. Undeclared fields still return 204 and are dropped; a scalar of the wrong type lands null. The table declares `TimeCollected` because the stream does; the transform projects it away, so stored rows show null for it.

## Scheduling

The task runs every four hours and exits early until the last successful run is at least twenty hours old. The gate keys on the script hash, so changing the script or `sw_config.ps1` reopens it. A failed, partial or zero-row run does not advance the gate.

```powershell
schtasks /Create /TN "SoftwareInventoryCollector" /SC HOURLY /MO 4 /RU SYSTEM `
  /TR "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\ArcInventory\win_sw_collect.ps1"
```

Exit codes: `0` for a successful, gated or already-running skip; `1` for a fatal or preflight failure; `2` for a run that did not post successfully. `-Mode 2` filters the machine and user ARP rows to installs outside standard locations or matching development/runtime patterns; other channels are unchanged. Mode 1 is the default and reads everything.

## The collector

The script reads:

- the native and `WOW6432Node` Add/Remove Programs keys as two explicit paths;
- per-user MSI products from the Installer UserData tree, skipping `S-1-5-18`;
- Appx and provisioned packages, Chocolatey nuspec files, and the CIM framework class;
- services, processes, scheduled tasks and global IIS script processor handlers.

It emits a `sentinel` row named `_probe_run` with run counts and the last error. An early `_probe_start` sentinel opens the run; the completeness query uses `_probe_run` as the completion marker. A zero-row run does not advance the daily gate.

The sample in the field note and this repository use synthetic placeholders. There is no tenant, subscription, workspace, rule id, hostname or endpoint in the code.

## Self test

The script has a `-SelfTest` switch for the deliberate drift probe described in the field note. Run it on a non-production host and read the rows back before using it on a fleet.

## KQL

- `kql/run-completeness.kql` returns runs where `dcount(ChunkId)` does not equal `max(ChunkCount)` or the `_probe_run` sentinel is absent.
- `kql/latest-snapshot.kql` joins the latest complete run per host to its rows.

A 204 per chunk is a receipt, not a complete run. The completeness check counts distinct `ChunkId` against `max(ChunkCount)` and requires the `_probe_run` sentinel. Both queries use a thirty-hour window. The `selftest` rows are excluded so a drift probe does not appear as an incomplete fleet run.

## Scope

This repository ships the collector, the rule body, the table schema and two KQL checks. It does not ship the dashboard, the alert rule, the discovery/pack side or Linux collectors.

## License

MIT
