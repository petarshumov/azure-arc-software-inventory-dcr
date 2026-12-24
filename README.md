# Azure Arc software inventory with a direct DCR

A Windows software inventory collector for Azure Monitor, built for a `kind: Direct` data collection rule. This is the companion code for [No AMA for ingestion](https://pshumov.dev/blog/direct-dcr-software-inventory/).

The collector runs as SYSTEM from a scheduled task, reads install and runtime evidence without `Win32_Product`, and posts the rows to a Logs Ingestion endpoint with the Arc server's system-assigned identity. It does not use the Azure Monitor Agent on this path.

## Files

- `win_sw_collect.ps1`: the rev 7 Windows collector, PowerShell 5.1.
- `rule.json`: the `kind: Direct` rule body from management API `2023-03-11`.
- `table.json`: the `SoftwareInventory_CL` table properties from Tables API `2023-09-01`.
- `kql/run-completeness.kql`: finds runs whose chunks do not cover the declared count or that lack the `_probe_run` sentinel.
- `kql/latest-snapshot.kql`: returns the latest complete run per host.

## Deploy order

1. Create the table with `table.json` through the Tables API `2023-09-01`.
2. Create the rule with `rule.json` through the management API `2023-03-11`. Replace `<region>` and `<workspace-resource-id>`.
3. GET the rule and copy `properties.endpoints.logsIngestion` and `properties.immutableId`.
4. Grant `Monitoring Metrics Publisher` on the rule to the Entra security group that holds the Arc machine identities.
5. Deploy `win_sw_collect.ps1` and a scheduled task to the host. Set the three placeholders at the top of the script, or put overrides in a `sw_config.ps1` beside it:
   - `$script:Endpoint`: the `logsIngestion` URL, with `https://`
   - `$script:RuleId`: the rule's `immutableId`
   - `$script:Stream`: `Custom-SoftwareInventory`
6. Run one host and read the result with the KQL checks.

The rule's stream declaration and the table schema must match the row shape. Undeclared fields still return 204 and are dropped; a scalar of the wrong type lands null.

## The collector

The script reads:

- the native and `WOW6432Node` Add/Remove Programs keys as two explicit paths;
- per-user MSI products from the Installer UserData tree, skipping `S-1-5-18`;
- Appx and provisioned packages, Chocolatey nuspec files, and the CIM framework class;
- services, processes, scheduled tasks and global IIS script processor handlers.

It emits a `sentinel` row named `_probe_run` with run counts and the last error. A zero-row run does not advance the daily gate.

The sample in the field note and this repository use synthetic placeholders. There is no tenant, subscription, workspace, rule id, hostname or endpoint in the code.

## Self test

The script has a `-SelfTest` switch for the deliberate drift probe described in the field note. Run it on a non-production host and read the rows back before using it on a fleet.

## KQL

```kusto
// runs that are incomplete
// see kql/run-completeness.kql

// latest complete run per host
// see kql/latest-snapshot.kql
```

A 204 per chunk is a receipt, not a complete run. The completeness check counts distinct `ChunkId` against `max(ChunkCount)` and requires the `_probe_run` sentinel.
