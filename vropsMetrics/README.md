# VCF Operations Batched Metrics Extraction Script

## Overview

`get-vROPsmetrics.ps1` signs in to VCF Operations (Aria Operations, vROps), looks up the objects you
name, queries the metrics you list for them in batches, and writes one CSV per resource kind.

It is written for Windows PowerShell 5.1 (with .NET Framework 4.6 or later) and PowerShell 7. It was
tested on PowerShell 7.5 against VCF Operations 9.1 with `VirtualMachine` and `HostSystem` objects.
Windows PowerShell 5.1 has not been tested since the last rewrite.

## Input files

- **Objects CSV:** two columns, `ObjectName` and `ResourceKind`. A header row is optional.
- **Metrics CSV:** the first column is `ResourceKind`; the remaining columns are the `statKey` values
  to query (for example `cpu|usage_average`, `mem|workload`). The first row is a header. A row may
  list more statKeys than the header has columns, up to 200. Keep each row on one line.

`objects.csv` and `metrics.csv` here are examples. The two `*Dictionary.json` files list statKeys.

## Parameters

| Parameter | |
|---|---|
| `vROPSFQDN` | Name or IP address of the Operations instance. |
| `Credential` | A PSCredential to sign in with. Preferred. |
| `vROPSUser`, `vROPSpasswd` | Username and password, in place of `Credential`. Leave the password off to be prompted; a password on the command line is kept in the shell history. |
| `AuthSource` | The account's authentication source as named in Operations. Omit for a local account. |
| `StartTime`, `EndTime` | The query range. A value with no time zone is read as local time. |
| `RollupInterval` | `MINUTES`, `HOURS`, `SECONDS`, `DAYS`, `WEEKS`, `MONTHS` or `YEARS`. |
| `IntervalQuantifier` | Optional. How many of the interval type make one interval, for example `15` with `MINUTES`. |
| `RollupType` | `SUM`, `AVG`, `MIN`, `MAX`, `NONE`, `LATEST` or `COUNT`. |
| `ObjectCsv`, `MetricsCsv` | Paths to the two input files. |
| `OutputDirectory` | Optional. Where output is written; created if missing. Defaults to the current directory. |
| `BatchSize` | Optional. Objects per request, default 100. |
| `ignoreSSL` | Optional. `$true` skips TLS certificate validation. Default `$false`. |

## Output

`<resourcekind>_metrics.csv`, one row per object per timestamp:

| Column | |
|---|---|
| `ObjectName` | The name from the objects CSV. |
| `ResourceId` | The Operations resource ID. |
| `Timestamp` | Local time, `yyyy-MM-dd HH:mm:ss`. |
| `TimestampUtc` | The same instant in UTC, ISO 8601. |
| one per statKey | The value at that timestamp. Empty when that metric has no point there. |

Things to know:

- Names are matched within their resource kind, ignoring case. If several objects of a kind share a
  name, all of them are returned and `ResourceId` tells them apart.
- An object that is not found, or returns no data, gets a warning and no rows. The run still ends
  successfully, so read the warnings: a misspelled name does not stop it.
- Numbers and times are written the same way whatever the machine's regional settings (a period for
  the decimal point).
- `Timestamp` is local time, so the hour repeats when clocks go back; `TimestampUtc` does not. A
  start or end time inside that repeated hour needs an offset (`2025-11-02T01:30:00-05:00`) to say
  which one is meant.
- A kind with no data still gets a file, with only the header row.
- If any batch cannot be retrieved the script writes what it has and then ends with an error. It
  stops at once if Operations rejects the token mid-run (a run that outlasts the token's life).
- An existing output file for a kind is replaced.

## Usage example

```powershell
.\get-vROPsmetrics.ps1 -Credential (Get-Credential) -vROPSFQDN operations.example.com `
    -StartTime "2025-02-20T00:00:00" -EndTime "2025-02-20T23:59:59" `
    -RollupInterval MINUTES -IntervalQuantifier 5 -RollupType AVG `
    -ObjectCsv "C:\Inputs\objects.csv" -MetricsCsv "C:\Inputs\metrics.csv" `
    -OutputDirectory "C:\Outputs"
```

## Changes from the earlier version

- The output has two new columns, `ResourceId` and `TimestampUtc`, and `Timestamp` is now always
  `yyyy-MM-dd HH:mm:ss` instead of the machine's regional format.
- Values are matched to rows by timestamp. Before, a metric with a gap had its later values written
  against the wrong times.
- Times are correct during daylight saving. Before, the query range and the output were an hour off.
- Duplicate names, more than about 1,000 objects of a kind, and inventories over 10,000 objects no
  longer fail or lose objects.
- `-ignoreSSL` now does what it says. Before, certificate validation was always off on Windows
  PowerShell, and stayed off for the rest of that session. On Windows PowerShell the script now sets
  validation for its own run and puts the session's setting back when it ends.
