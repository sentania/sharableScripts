<#
.SYNOPSIS
    Extracts performance metrics from VCF Operations (Aria Operations, vROps) for a list of objects.

.DESCRIPTION
    Signs in to the Operations suite-api, looks up the objects named in a CSV, queries the
    requested metrics for them in batches, and writes one CSV per resource kind.

    Inputs are two CSV files:
      - An objects CSV with two columns: ObjectName, ResourceKind. A header row is optional.
      - A metrics CSV whose first column is ResourceKind and whose remaining columns are the
        statKeys to query (for example "cpu|usage_average", "mem|workload"). The first row is
        a header. A row may have any number of statKeys, whatever the header says.

    Output is <resourcekind>_metrics.csv in the output directory, one row per object per
    timestamp. Values are matched to rows by timestamp, so a metric with gaps leaves an empty
    cell instead of shifting later values onto the wrong time.

    Written for Windows PowerShell 5.1 (with .NET Framework 4.6 or later) and PowerShell 7.
    Tested on PowerShell 7.

.PARAMETER vROPSUser
    The username for API authentication. Not needed when -Credential is given.

.PARAMETER vROPSpasswd
    The password for API authentication. Prefer -Credential, or omit both to be prompted:
    a password typed on the command line is kept in the shell history.

.PARAMETER Credential
    A PSCredential to sign in with, in place of -vROPSUser and -vROPSpasswd.

.PARAMETER AuthSource
    The authentication source for the account, as named in Operations (for example an Active
    Directory or VCF SSO source). Omit for a local account.

.PARAMETER vROPSFQDN
    The fully qualified domain name or IP address of the Operations instance.

.PARAMETER StartTime
    The start of the query range. A value with no time zone is read as local time; an offset
    (2025-02-20T00:00:00-06:00) or Z is honoured.

.PARAMETER EndTime
    The end of the query range. A value with no time zone is read as local time.

.PARAMETER RollupInterval
    The interval type: MINUTES, HOURS, SECONDS, DAYS, WEEKS, MONTHS or YEARS.

.PARAMETER IntervalQuantifier
    How many of the interval type make one interval (for example 15 with MINUTES). When
    omitted, Operations uses its default for the interval type.

.PARAMETER RollupType
    The rollup type: SUM, AVG, MIN, MAX, NONE, LATEST or COUNT.

.PARAMETER ObjectCsv
    Path to the objects CSV (ObjectName, ResourceKind).

.PARAMETER MetricsCsv
    Path to the metrics CSV (ResourceKind, then statKeys).

.PARAMETER OutputDirectory
    Where the output CSV files are written. Created if missing. Defaults to the current directory.

.PARAMETER BatchSize
    How many objects are queried in one request. Default 100.

.PARAMETER ignoreSSL
    $true skips TLS certificate validation. Default $false.

.EXAMPLE
    .\get-vROPsmetrics.ps1 -Credential (Get-Credential) -vROPSFQDN operations.example.com `
        -StartTime "2025-02-20T00:00:00" -EndTime "2025-02-20T23:59:59" `
        -RollupInterval MINUTES -IntervalQuantifier 5 -RollupType AVG `
        -ObjectCsv "C:\Inputs\objects.csv" -MetricsCsv "C:\Inputs\metrics.csv" `
        -OutputDirectory "C:\Outputs"

.NOTES
    Object names are matched within their resource kind, ignoring case. When more than one
    object of a kind has the same name, all of them are queried and the ResourceId column
    tells them apart.

    The script ends with an error if any batch could not be retrieved, after writing what it got.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$vROPSUser,

    [Parameter(Mandatory = $false)]
    [string]$vROPSpasswd,

    [Parameter(Mandatory = $false)]
    [System.Management.Automation.PSCredential]$Credential,

    [Parameter(Mandatory = $false)]
    [string]$AuthSource,

    [Parameter(Mandatory = $true)]
    [string]$vROPSFQDN,

    [Parameter(Mandatory = $true)]
    [DateTimeOffset]$StartTime,

    [Parameter(Mandatory = $true)]
    [DateTimeOffset]$EndTime,

    [Parameter(Mandatory = $true)]
    [ValidateSet("MINUTES", "HOURS", "SECONDS", "DAYS", "WEEKS", "MONTHS", "YEARS")]
    [string]$RollupInterval,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 100000)]
    [int]$IntervalQuantifier,

    [Parameter(Mandatory = $true)]
    [ValidateSet("SUM", "AVG", "MIN", "MAX", "NONE", "LATEST", "COUNT")]
    [string]$RollupType,

    [Parameter(Mandatory = $true)]
    [string]$ObjectCsv,

    [Parameter(Mandatory = $true)]
    [string]$MetricsCsv,

    [Parameter(Mandatory = $false)]
    [bool]$ignoreSSL = $false,

    [Parameter(Mandatory = $false)]
    [string]$OutputDirectory = ".",

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 1000)]
    [int]$BatchSize = 100
)

$ErrorActionPreference = 'Stop'
$script:invariant = [System.Globalization.CultureInfo]::InvariantCulture

# How many resources to ask for per inventory page. Operations caps the page size
# (10000 on 9.x) and silently returns fewer than asked, so page instead of asking big.
$inventoryPageSize = 1000
# How many columns a metrics CSV row may have (ResourceKind plus statKeys).
$maxMetricColumns = 201

#region Helpers
function Format-Invariant {
    # Numbers and dates are written the same way whatever the machine's regional settings.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [double] -or $Value -is [single]) { return $Value.ToString('R', $script:invariant) }
    if ($Value -is [System.IFormattable]) { return $Value.ToString($null, $script:invariant) }
    return $Value
}

function Get-HttpStatus {
    param($ErrorRecord)
    $response = $null
    if ($ErrorRecord.Exception.PSObject.Properties['Response']) { $response = $ErrorRecord.Exception.Response }
    if ($null -ne $response -and $response.PSObject.Properties['StatusCode']) { return [int]$response.StatusCode }
    return 0
}

function Invoke-OpsApi {
    # One API call, retried on throttling, server errors and connection failures.
    param(
        [string]$Method,
        [string]$Uri,
        [hashtable]$Headers,
        $Body
    )
    $call = @{ Method = $Method; Uri = $Uri; Headers = $Headers; ContentType = 'application/json' }
    if ($null -ne $Body) {
        $json = $Body | ConvertTo-Json -Depth 6 -Compress
        # Send UTF-8 bytes: Windows PowerShell would otherwise encode the body as Latin-1.
        $call.Body = [System.Text.Encoding]::UTF8.GetBytes($json)
    }
    if ($script:skipCertificateCheck) { $call.SkipCertificateCheck = $true }

    $attempt = 0
    while ($true) {
        $attempt++
        try {
            return Invoke-RestMethod @call
        }
        catch {
            $status = Get-HttpStatus $_
            $retryable = ($status -eq 0 -or $status -eq 429 -or $status -ge 500)
            # A certificate that fails validation will not pass on a second try.
            if ("$($_.Exception.Message) $($_.Exception.InnerException.Message)" -match 'SSL|TLS|certificate') { $retryable = $false }
            if (-not $retryable -or $attempt -ge 4) { throw }
            Write-Warning "Request failed (HTTP $status), retry $attempt of 3: $($_.Exception.Message)"
            Start-Sleep -Seconds (5 * $attempt)
        }
    }
}

function Read-ObjectCsv {
    param([string]$Path)
    $rows = @(Import-Csv -Path $Path -Header "ObjectName", "ResourceKind")
    $out = New-Object System.Collections.Generic.List[object]
    $first = $true
    foreach ($row in $rows) {
        $name = "$($row.ObjectName)".Trim()
        $kind = "$($row.ResourceKind)".Trim()
        if ($first) {
            $first = $false
            if ($name -ieq 'ObjectName' -and $kind -ieq 'ResourceKind') { continue }   # header row
        }
        if (-not $name -and -not $kind) { continue }
        if (-not $name -or -not $kind) {
            Write-Warning "Skipping objects CSV row with a missing value: '$name','$kind'"
            continue
        }
        $out.Add([PSCustomObject]@{ ObjectName = $name; ResourceKind = $kind })
    }
    return , $out
}

function Read-MetricsCsv {
    # Returns an ordered map of ResourceKind -> list of statKeys, in file order.
    param([string]$Path, [int]$MaxColumns)
    # One column more than allowed, so a row that is too long is seen instead of cut short.
    $columns = 0..$MaxColumns | ForEach-Object { "c$_" }
    $map = New-Object System.Collections.Specialized.OrderedDictionary ([System.StringComparer]::OrdinalIgnoreCase)
    $lines = @(Get-Content -Path $Path | Where-Object { $_ -and $_.Trim() })
    $lineNumber = 0
    foreach ($line in $lines) {
        $lineNumber++
        $row = $line | ConvertFrom-Csv -Header $columns
        $kind = "$($row.c0)".Trim()
        if ($lineNumber -eq 1 -and $kind -ieq 'ResourceKind') { continue }   # header row
        if (-not $kind) { continue }
        if ("$($row."c$MaxColumns")".Trim()) {
            throw "Metrics CSV line $lineNumber ('$kind') lists more than $($MaxColumns - 1) statKeys. Split it across two runs."
        }
        if (-not $map.Contains($kind)) { $map[$kind] = New-Object System.Collections.Generic.List[string] }
        foreach ($column in $columns[1..($MaxColumns - 1)]) {
            $key = "$($row.$column)".Trim()
            if ($key -and -not $map[$kind].Contains($key)) { $map[$kind].Add($key) }
        }
    }
    return $map
}
#endregion

#region Validate input
# Compared as instants, so mixed time zones and the repeated hour at fall-back order correctly.
$startMs = $StartTime.ToUnixTimeMilliseconds()
$endMs = $EndTime.ToUnixTimeMilliseconds()
if ($endMs -le $startMs) { throw "EndTime ($($EndTime.ToString('o'))) must be after StartTime ($($StartTime.ToString('o')))." }
if (-not (Test-Path -LiteralPath $ObjectCsv)) { throw "Objects CSV not found: $ObjectCsv" }
if (-not (Test-Path -LiteralPath $MetricsCsv)) { throw "Metrics CSV not found: $MetricsCsv" }

if ($Credential) {
    $userName = $Credential.UserName
    $password = $Credential.GetNetworkCredential().Password
}
else {
    if (-not $vROPSUser) { throw "Give -Credential, or -vROPSUser (with -vROPSpasswd, or be prompted for the password)." }
    $userName = $vROPSUser
    if ($vROPSpasswd) {
        $password = $vROPSpasswd
    }
    else {
        $secure = Read-Host -Prompt "Password for $vROPSUser" -AsSecureString
        $password = (New-Object System.Management.Automation.PSCredential ($vROPSUser, $secure)).GetNetworkCredential().Password
    }
}

$objectList = Read-ObjectCsv -Path $ObjectCsv
$metricsByKind = Read-MetricsCsv -Path $MetricsCsv -MaxColumns $maxMetricColumns
if ($objectList.Count -eq 0) { throw "No objects found in $ObjectCsv." }
if ($metricsByKind.Count -eq 0) { throw "No resource kinds found in $MetricsCsv." }

foreach ($kindInObjects in ($objectList | ForEach-Object { $_.ResourceKind } | Sort-Object -Unique)) {
    if (-not $metricsByKind.Contains($kindInObjects)) {
        Write-Warning "Objects of kind '$kindInObjects' are skipped: the metrics CSV has no row for that kind."
    }
}

if (-not (Test-Path -LiteralPath $OutputDirectory)) {
    New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
}
#endregion

#region TLS
$script:skipCertificateCheck = $false
$restoreCallback = $false
$previousCallback = $null
if ($PSVersionTable.PSVersion.Major -ge 6) {
    $script:skipCertificateCheck = $ignoreSSL
}
else {
    # Windows PowerShell: make sure TLS 1.2 is offered. Certificate validation is a setting of
    # the whole session there, so set it for this run either way and put it back at the end:
    # otherwise an earlier run that turned validation off would leave it off for this one.
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    $previousCallback = [System.Net.ServicePointManager]::ServerCertificateValidationCallback
    $restoreCallback = $true
    if ($ignoreSSL) {
        if (-not ('OpsMetricsTrustAll' -as [type])) {
            Add-Type -TypeDefinition @"
using System.Net;
using System.Net.Security;
using System.Security.Cryptography.X509Certificates;
public static class OpsMetricsTrustAll {
    public static bool Validate(object sender, X509Certificate certificate, X509Chain chain, SslPolicyErrors errors) { return true; }
    public static void Enable() { ServicePointManager.ServerCertificateValidationCallback = Validate; }
}
"@
        }
        [OpsMetricsTrustAll]::Enable()
    }
    else {
        [System.Net.ServicePointManager]::ServerCertificateValidationCallback = $null
    }
}
if ($ignoreSSL) { Write-Warning "TLS certificate validation is OFF for this run." }
#endregion

try {
$apiBase = "https://$vROPSFQDN/suite-api/api"

#region Sign in
$authBody = @{ username = $userName; password = $password }
if ($AuthSource) { $authBody.authSource = $AuthSource }
try {
    $authResponse = Invoke-OpsApi -Method Post -Uri "$apiBase/auth/token/acquire" -Headers @{ Accept = 'application/json' } -Body $authBody
}
catch {
    throw "Sign-in to $vROPSFQDN failed (HTTP $(Get-HttpStatus $_)): $($_.Exception.Message)"
}
finally {
    $password = $null
    $authBody = $null
}
if (-not $authResponse.token) { throw "Sign-in to $vROPSFQDN returned no token." }
$headers = @{ Accept = 'application/json'; Authorization = "vRealizeOpsToken $($authResponse.token)" }
#endregion

$failedBatches = 0
$notFound = 0
try {
    foreach ($resourceKind in @($metricsByKind.Keys)) {
        $statKeys = @($metricsByKind[$resourceKind])
        $objects = @($objectList | Where-Object { $_.ResourceKind -ieq $resourceKind })
        Write-Output "Processing resource kind: $resourceKind"
        if ($objects.Count -eq 0) {
            Write-Output "  No objects listed for '$resourceKind'. Skipping."
            continue
        }
        if ($statKeys.Count -eq 0) {
            Write-Warning "No statKeys listed for '$resourceKind'. Skipping."
            continue
        }

        #region Inventory for this kind, every page
        $byName = New-Object 'System.Collections.Generic.Dictionary[string,System.Collections.Generic.List[string]]' ([System.StringComparer]::OrdinalIgnoreCase)
        $page = 0
        $seen = 0
        while ($true) {
            $uri = "$apiBase/resources?resourceKind=$([uri]::EscapeDataString($resourceKind))&page=$page&pageSize=$inventoryPageSize&_no_links=true"
            try {
                $inventory = Invoke-OpsApi -Method Get -Uri $uri -Headers $headers
            }
            catch {
                throw "Failed to read the '$resourceKind' inventory (page $page, HTTP $(Get-HttpStatus $_)): $($_.Exception.Message)"
            }
            $pageItems = @($inventory.resourceList)
            foreach ($resource in $pageItems) {
                $name = $resource.resourceKey.name
                if (-not $name) { continue }
                if (-not $byName.ContainsKey($name)) { $byName[$name] = New-Object System.Collections.Generic.List[string] }
                $byName[$name].Add([string]$resource.identifier)
            }
            $seen += $pageItems.Count
            $total = 0
            if ($inventory.pageInfo) { $total = [int]$inventory.pageInfo.totalCount }
            if ($pageItems.Count -eq 0 -or $seen -ge $total) { break }
            $page++
        }
        Write-Output "  Found $seen '$resourceKind' resources in inventory."
        #endregion

        #region Match the requested names
        $requested = New-Object System.Collections.Generic.List[object]
        $requestedIds = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($object in $objects) {
            if (-not $byName.ContainsKey($object.ObjectName)) {
                Write-Warning "Resource '$($object.ObjectName)' ($resourceKind) not found in inventory."
                $notFound++
                continue
            }
            $ids = $byName[$object.ObjectName]
            if ($ids.Count -gt 1) {
                Write-Warning "$($ids.Count) '$resourceKind' resources are named '$($object.ObjectName)'. All are included; use the ResourceId column to tell them apart."
            }
            foreach ($id in $ids) {
                if ($requestedIds.Add($id)) {
                    $requested.Add([PSCustomObject]@{ FriendlyName = $object.ObjectName; ResourceId = $id })
                }
            }
        }
        #endregion

        $outputFile = Join-Path $OutputDirectory ("{0}_metrics.csv" -f $resourceKind.ToLower())
        if (Test-Path -LiteralPath $outputFile) { Remove-Item -LiteralPath $outputFile -Force }
        $rowsWritten = 0

        #region Query in batches and write as we go
        for ($offset = 0; $offset -lt $requested.Count; $offset += $BatchSize) {
            $last = [Math]::Min($offset + $BatchSize, $requested.Count) - 1
            $batch = @($requested[$offset..$last])
            Write-Output "  Querying objects $($offset + 1) to $($last + 1) of $($requested.Count)."

            $query = @{
                resourceId   = @($batch | ForEach-Object { $_.ResourceId })
                statKey      = $statKeys
                begin        = $startMs
                end          = $endMs
                intervalType = $RollupInterval.ToUpper()
                rollUpType   = $RollupType.ToUpper()
            }
            if ($PSBoundParameters.ContainsKey('IntervalQuantifier')) { $query.intervalQuantifier = $IntervalQuantifier }

            try {
                $response = Invoke-OpsApi -Method Post -Uri "$apiBase/resources/stats/query?_no_links=true" -Headers $headers -Body $query
            }
            catch {
                if ((Get-HttpStatus $_) -eq 401) {
                    throw "Operations rejected the API token part way through (HTTP 401, most likely expired). $outputFile is incomplete. Run the remaining objects again, in smaller sets."
                }
                $failedBatches++
                Write-Warning "Batch failed (objects $($offset + 1) to $($last + 1) of '$resourceKind', HTTP $(Get-HttpStatus $_)): $($_.Exception.Message)"
                continue
            }

            $returned = @{}
            foreach ($entry in @($response.values)) {
                if ($entry -and $entry.resourceId) { $returned[[string]$entry.resourceId] = $entry }
            }

            $rows = New-Object System.Collections.Generic.List[object]
            foreach ($item in $batch) {
                $stats = $null
                if ($returned.ContainsKey($item.ResourceId)) { $stats = @($returned[$item.ResourceId].'stat-list'.stat) }
                if (-not $stats -or $stats.Count -eq 0) {
                    Write-Warning "No data returned for '$($item.FriendlyName)' (ID $($item.ResourceId))."
                    continue
                }

                # timestamp -> (statKey -> value). Each metric is placed by its own timestamps.
                $byTime = @{}
                foreach ($stat in $stats) {
                    $key = [string]$stat.statKey.key
                    $times = @($stat.timestamps)
                    $data = @($stat.data)
                    $count = [Math]::Min($times.Count, $data.Count)
                    for ($i = 0; $i -lt $count; $i++) {
                        $ts = [long]$times[$i]
                        if (-not $byTime.ContainsKey($ts)) { $byTime[$ts] = @{} }
                        $byTime[$ts][$key] = $data[$i]
                    }
                }

                foreach ($ts in ($byTime.Keys | Sort-Object)) {
                    $moment = [DateTimeOffset]::FromUnixTimeMilliseconds($ts)
                    $row = [ordered]@{
                        ObjectName   = $item.FriendlyName
                        ResourceId   = $item.ResourceId
                        Timestamp    = $moment.LocalDateTime.ToString('yyyy-MM-dd HH:mm:ss', $script:invariant)
                        TimestampUtc = $moment.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ', $script:invariant)
                    }
                    foreach ($key in $statKeys) {
                        if ($byTime[$ts].ContainsKey($key)) { $row[$key] = Format-Invariant $byTime[$ts][$key] } else { $row[$key] = $null }
                    }
                    $rows.Add([PSCustomObject]$row)
                }
            }

            if ($rows.Count -gt 0) {
                $rows | Export-Csv -Path $outputFile -NoTypeInformation -Append -Encoding UTF8
                $rowsWritten += $rows.Count
            }
        }
        #endregion

        if ($rowsWritten -eq 0) {
            # Still leave a file, so a run with no data is visible as such.
            $header = (@('ObjectName', 'ResourceId', 'Timestamp', 'TimestampUtc') + $statKeys | ForEach-Object { '"' + ($_ -replace '"', '""') + '"' }) -join ','
            Set-Content -Path $outputFile -Value $header -Encoding UTF8
        }
        Write-Output "  Wrote $rowsWritten rows to $outputFile"
    }
}
finally {
    try {
        Invoke-OpsApi -Method Post -Uri "$apiBase/auth/token/release" -Headers $headers | Out-Null
    }
    catch {
        Write-Verbose "Could not release the API token: $($_.Exception.Message)"
    }
}

if ($notFound -gt 0) { Write-Warning "$notFound requested object(s) were not found in inventory." }
if ($failedBatches -gt 0) { throw "$failedBatches batch(es) could not be retrieved. The output files are incomplete." }
}
finally {
    if ($restoreCallback) { [System.Net.ServicePointManager]::ServerCertificateValidationCallback = $previousCallback }
}
