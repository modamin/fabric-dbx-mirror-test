<#
.SYNOPSIS
  Phase 9: end-to-end validation. Writes logs/validation-<timestamp>.md and fails if a required check fails.
.PARAMETER InsideNetwork
  Also run the new-table pickup check (creates sales.orders2 in Databricks).
.PARAMETER IncludeAutoSync
  Also run the slow auto-sync check (creates sales.orders3, waits up to 20 min without a manual refresh). Needs -InsideNetwork.
#>
[CmdletBinding()]
param([string]$ConfigPath, [switch]$InsideNetwork, [switch]$IncludeAutoSync)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../lib/FabricRest.psm1" -Force
Import-Module "$PSScriptRoot/../lib/Common.psm1" -Force
$cfg = Get-TestConfig -Path $ConfigPath
Assert-AzContext -Config $cfg

$script:Results = [System.Collections.Generic.List[object]]::new()
function Invoke-Check {
  param([string]$Name, [scriptblock]$Script, [switch]$Optional, [string]$SkipReason)
  if ($SkipReason) {
    $script:Results.Add([pscustomobject]@{ Check = $Name; Result = 'SKIP'; Detail = $SkipReason; Optional = [bool]$Optional })
    Write-Log "SKIP ${Name}: $SkipReason" -Level Warn
    return
  }
  try {
    $detail = & $Script
    $script:Results.Add([pscustomobject]@{ Check = $Name; Result = 'PASS'; Detail = "$detail"; Optional = [bool]$Optional })
    Write-Log "PASS ${Name}: $detail" -Level Pass
  } catch {
    $script:Results.Add([pscustomobject]@{ Check = $Name; Result = 'FAIL'; Detail = $_.Exception.Message; Optional = [bool]$Optional })
    Write-Log "FAIL ${Name}: $($_.Exception.Message)" -Level Fail
  }
}

function Get-MirrorTableNames {
  <# Returns 'schema/table' for each shortcut under {mirrorId}/Tables (two non-recursive listings). #>
  param([string]$WorkspaceId, [string]$MirrorId)
  $schemas = @(Get-OneLakePath -WorkspaceId $WorkspaceId -Directory "$MirrorId/Tables" | ForEach-Object { ($_.name -split '/')[-1] })
  foreach ($s in $schemas) {
    Get-OneLakePath -WorkspaceId $WorkspaceId -Directory "$MirrorId/Tables/$s" | ForEach-Object { "$s/$(($_.name -split '/')[-1])" }
  }
}

function Invoke-SqlEndpointRefresh {
  param([string]$WorkspaceId, [string]$SqlEndpointId)
  @(Invoke-FabricApi -Method POST -Path "workspaces/$WorkspaceId/sqlEndpoints/$SqlEndpointId/refreshMetadata" -Body @{} -HasResult -LroTimeoutMinutes 15)
}

Invoke-Phase -Name '90-Validate' -Body {
  $wsId = Get-StateValue 'workspaceId' -Required
  $gatewayId = Get-StateValue 'gatewayId' -Required
  $dbxConnId = Get-StateValue 'dbxConnectionId' -Required
  $mirrorId = Get-StateValue 'mirrorId' -Required
  $sqlId = Get-StateValue 'sqlEndpointId' -Required
  $sqlServer = Get-StateValue 'sqlEndpointConnectionString' -Required
  $cat = $cfg.databricks.catalogName; $sch = $cfg.databricks.schemaName
  $mirrorPath = "workspaces/$wsId/mirroredAzureDatabricksCatalogs/$mirrorId"
  $expected = [int](Get-ConfigValue $cfg 'validation.expectedOrderCount' 2)

  Invoke-Check 'Gateway healthy' {
    $gw = Invoke-FabricApi -Path "gateways/$gatewayId"
    $v = $gw.virtualNetworkAzureResource
    if ($v.virtualNetworkName -ne $cfg.network.spokeVnetName -or $v.subnetName -ne $cfg.network.gatewaySubnetName) { throw "Gateway on $($v.virtualNetworkName)/$($v.subnetName)" }
    "$($gw.displayName) on $($v.virtualNetworkName)/$($v.subnetName)"
  }

  Invoke-Check 'Databricks connection on gateway' {
    $c = Invoke-FabricApi -Path "connections/$dbxConnId"
    if ($c.connectivityType -ne 'VirtualNetworkGateway' -or $c.gatewayId -ne $gatewayId) { throw "connectivityType=$($c.connectivityType) gatewayId=$($c.gatewayId)" }
    "connectivityType=VirtualNetworkGateway gatewayId=$gatewayId"
  }

  Invoke-Check 'Metadata path (refreshCatalogMetadata)' {
    $null = Invoke-FabricApi -Method POST -Path "$mirrorPath/refreshCatalogMetadata" -LroTimeoutMinutes 45
    'LRO Succeeded'
  }

  Invoke-Check 'Shortcuts created (OneLake)' {
    $tables = Get-MirrorTableNames -WorkspaceId $wsId -MirrorId $mirrorId
    if ("$sch/orders" -notin $tables) { throw "No $sch/orders under Tables (found: $($tables -join ', '))" }
    "tables: $($tables -join ', ')"
  }

  Invoke-Check 'SQL endpoint metadata in sync' {
    $r = Invoke-SqlEndpointRefresh -WorkspaceId $wsId -SqlEndpointId $sqlId
    $row = $r | Where-Object { $_ -and $_.PSObject.Properties['tableName'] -and $_.tableName -match "(^|\.|\[)orders\]?$" } | Select-Object -First 1
    if ($row -and $row.PSObject.Properties['status'] -and $row.status -eq 'Failure') { throw "orders sync status Failure: $($row | ConvertTo-Json -Compress)" }
    "refreshMetadata Succeeded ($(@($r).Count) tables)"
  }

  Invoke-Check 'Data readable (SQL endpoint)' {
    $n = (Invoke-FabricSqlQuery -Server $sqlServer -Database $cfg.fabric.mirrorName -Query "SELECT COUNT(*) AS n FROM [$sch].[orders]").n
    if ([int]$n -ne $expected) { throw "COUNT(*) = $n, expected $expected" }
    "COUNT(*) = $n"
  }

  $laId = Get-ConfigValue $cfg 'validation.logAnalyticsWorkspaceId'
  $flowSkip = if (-not $laId) { 'validation.logAnalyticsWorkspaceId not set' }
              elseif (-not (Get-Command Invoke-AzOperationalInsightsQuery -ErrorAction SilentlyContinue)) { 'Az.OperationalInsights not installed' }
              else { $null }
  Invoke-Check 'Private path only (VNet flow logs)' -Optional -SkipReason $flowSkip {
    $peIp = Get-StateValue 'frontEndPeIp'
    if (-not $peIp) { $peIp = (Get-FrontEndPrivateEndpointInfo -Config $cfg).PrivateIp }
    $prefix = $cfg.network.gatewaySubnetPrefix
    $kql = @"
NTANetAnalytics
| where TimeGenerated > ago(3h)
| where ipv4_is_in_range(SrcIp, '$prefix') and not(ipv4_is_in_range(DestIp, '$prefix'))
| where DestPort == 443
| summarize flows = count() by DestIp
"@
    $rows = @((Invoke-AzOperationalInsightsQuery -WorkspaceId $laId -Query $kql).Results)
    if (-not $rows) { throw 'No 443 flows from the gateway subnet yet (ingestion lag ~10 min; re-run later)' }
    if (-not ($rows | Where-Object DestIp -eq $peIp)) { throw "No 443 flows to the front-end PE $peIp (seen: $(($rows | ForEach-Object DestIp) -join ', '))" }
    # Metadata must go to the PE; other private destinations mean an unexpected path. Public ones are the gateway's own control plane.
    $otherPrivate = @($rows | Where-Object { $_.DestIp -ne $peIp -and (Test-PrivateIPv4 $_.DestIp) } | ForEach-Object DestIp)
    if ($otherPrivate) { throw "443 flows to unexpected private destinations: $($otherPrivate -join ', ')" }
    $public = @($rows | Where-Object { -not (Test-PrivateIPv4 $_.DestIp) } | ForEach-Object DestIp)
    "443 to PE $peIp observed$(if ($public) { "; public (gateway control plane): $($public -join ', ')" })"
  }

  $insideSkip = if (-not $InsideNetwork) { 'needs -InsideNetwork' } else { $null }
  Invoke-Check 'New-table pickup' -SkipReason $insideSkip {
    Assert-InsideNetwork -Config $cfg
    Invoke-DatabricksSql -Config $cfg -Statement "CREATE TABLE IF NOT EXISTS $cat.$sch.orders2 (id INT, amount DECIMAL(10,2), ts TIMESTAMP)" | Out-Null
    $c = [int](Invoke-DatabricksSql -Config $cfg -Statement "SELECT COUNT(*) AS n FROM $cat.$sch.orders2").n
    if ($c -eq 0) { Invoke-DatabricksSql -Config $cfg -Statement "INSERT INTO $cat.$sch.orders2 VALUES (1, 1.00, current_timestamp())" | Out-Null }
    $null = Invoke-FabricApi -Method POST -Path "$mirrorPath/refreshCatalogMetadata" -LroTimeoutMinutes 45
    $tables = Get-MirrorTableNames -WorkspaceId $wsId -MirrorId $mirrorId
    if ("$sch/orders2" -notin $tables) { throw "orders2 shortcut missing after refresh (found: $($tables -join ', '))" }
    $null = Invoke-SqlEndpointRefresh -WorkspaceId $wsId -SqlEndpointId $sqlId
    if (-not $sqlSkip) {
      $null = Invoke-FabricSqlQuery -Server $sqlServer -Database $cfg.fabric.mirrorName -Query "SELECT TOP 1 * FROM [$sch].[orders2]"
    }
    'orders2 shortcut and SQL table present'
  }

  $autoSkip = if (-not $IncludeAutoSync) { 'needs -IncludeAutoSync' } elseif (-not $InsideNetwork) { 'needs -InsideNetwork' } else { $null }
  Invoke-Check 'Auto-sync (no manual refresh)' -Optional -SkipReason $autoSkip {
    Invoke-DatabricksSql -Config $cfg -Statement "CREATE TABLE IF NOT EXISTS $cat.$sch.orders3 (id INT)" | Out-Null
    $start = Get-Date
    $deadline = $start.AddMinutes(20)
    while ((Get-Date) -lt $deadline) {
      if ("$sch/orders3" -in (Get-MirrorTableNames -WorkspaceId $wsId -MirrorId $mirrorId)) {
        return "orders3 appeared after $([int]((Get-Date) - $start).TotalMinutes) min"
      }
      Start-Sleep -Seconds 120
    }
    throw 'orders3 did not appear within 20 min'
  }

  # Report
  $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
  $file = Get-ProjectPath "logs/validation-$ts.md"
  $lines = @("# Validation $ts", '', "Workspace $wsId, mirror $mirrorId, gateway $gatewayId", '', '| Check | Result | Detail |', '|---|---|---|')
  $lines += $script:Results | ForEach-Object { "| $($_.Check)$(if ($_.Optional) { ' (optional)' }) | $($_.Result) | $("$($_.Detail)" -replace '\|', '\|' -replace '\r?\n', ' ') |" }
  New-Item -ItemType Directory -Force -Path (Split-Path $file) | Out-Null
  $lines | Set-Content -Path $file -Encoding utf8
  Write-Log "Report: $file"

  $failed = @($script:Results | Where-Object { $_.Result -eq 'FAIL' -and -not $_.Optional })
  if ($failed) { throw "$($failed.Count) required check(s) failed: $(($failed | ForEach-Object Check) -join '; ')" }
}
