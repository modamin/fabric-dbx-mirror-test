<#
.SYNOPSIS
  Phase 10: negative tests. Each test breaks one hop, expects a failure, restores in 'finally',
  then expects recovery (15 min, with backoff: the gateway may be cold or holding stale state).
  Writes logs/negative-<timestamp>.md.
.PARAMETER Tests
  Subset to run (default: all). N1 only runs if 20-Dns created the spoke DNS link; N4 needs -InsideNetwork.
#>
[CmdletBinding()]
param(
  [string]$ConfigPath,
  [ValidateSet('N1', 'N2', 'N3', 'N4')][string[]]$Tests = @('N1', 'N2', 'N3', 'N4'),
  [switch]$InsideNetwork,
  [int]$BreakTimeoutMinutes = 10,
  [int]$RecoveryTimeoutMinutes = 15
)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../lib/FabricRest.psm1" -Force
Import-Module "$PSScriptRoot/../lib/Common.psm1" -Force
$cfg = Get-TestConfig -Path $ConfigPath
Assert-AzContext -Config $cfg

$script:Results = [System.Collections.Generic.List[object]]::new()

function Invoke-NegativeTest {
  param([string]$Name, [scriptblock]$Break, [scriptblock]$Probe, [scriptblock]$Restore, [string]$SkipReason)
  if ($SkipReason) {
    $script:Results.Add([pscustomobject]@{ Test = $Name; Result = 'SKIP'; Failure = ''; Detail = $SkipReason })
    Write-Log "SKIP ${Name}: $SkipReason" -Level Warn
    return
  }
  Write-Log "--- ${Name}: baseline"
  try { $null = & $Probe } catch {
    $script:Results.Add([pscustomobject]@{ Test = $Name; Result = 'FAIL'; Failure = ''; Detail = "baseline probe failed before breaking anything: $($_.Exception.Message)" })
    Write-Log "FAIL ${Name}: baseline failed" -Level Fail
    return
  }
  $failure = $null; $restoreError = $null
  try {
    Write-Log "--- ${Name}: break"
    & $Break
    $deadline = (Get-Date).AddMinutes($BreakTimeoutMinutes)
    while (-not $failure -and (Get-Date) -lt $deadline) {
      try { $null = & $Probe; Write-Log "${Name}: probe still succeeds; waiting for the break to propagate" -Level Warn; Start-Sleep -Seconds 30 }
      catch { $failure = $_.Exception.Message }
    }
  } finally {
    Write-Log "--- ${Name}: restore"
    try { & $Restore } catch { $restoreError = $_.Exception.Message; Write-Log "${Name}: RESTORE FAILED: $restoreError" -Level Error }
  }
  $recovered = $false; $recoveryError = $null
  if (-not $restoreError) {
    try {
      Invoke-WithRetry -Activity "$Name recovery" -TimeoutMinutes $RecoveryTimeoutMinutes -InitialDelaySeconds 30 -MaxDelaySeconds 120 -Script { $null = & $Probe }
      $recovered = $true
    } catch { $recoveryError = $_.Exception.Message }
  }
  $result = if ($failure -and $recovered) { 'PASS' } else { 'FAIL' }
  $detail = if ($restoreError) { "restore failed: $restoreError (fix manually!)" }
            elseif (-not $failure) { "break had no effect within $BreakTimeoutMinutes min" }
            elseif (-not $recovered) { "no recovery within $RecoveryTimeoutMinutes min: $recoveryError" }
            else { 'failed as expected and recovered' }
  $script:Results.Add([pscustomobject]@{ Test = $Name; Result = $result; Failure = "$failure"; Detail = $detail })
  Write-Log "$result ${Name}: $detail" -Level $(if ($result -eq 'PASS') { 'Pass' } else { 'Fail' })
}

Invoke-Phase -Name '91-NegativeTests' -Body {
  $wsId = Get-StateValue 'workspaceId' -Required
  $mirrorId = Get-StateValue 'mirrorId' -Required
  $mirrorPath = "workspaces/$wsId/mirroredAzureDatabricksCatalogs/$mirrorId"
  $sch = $cfg.databricks.schemaName
  $metadataProbe = { $null = Invoke-FabricApi -Method POST -Path "$mirrorPath/refreshCatalogMetadata" -LroTimeoutMinutes 15 }

  # N1 DNS (guarded)
  if ('N1' -in $Tests) {
    $link = Get-StateResource 'dnsLink'
    $dbxRes = Get-AzResource -ResourceId $cfg.databricks.workspaceResourceId -ExpandProperties
    $dbxPna = if ($dbxRes.Properties.PSObject.Properties['publicNetworkAccess']) { $dbxRes.Properties.publicNetworkAccess } else { 'Enabled' }
    $skip = if (-not $link) { 'no DNS link in state (custom DNS or 20-Dns not run)' }
            elseif (-not $link['created']) { 'spoke DNS link pre-existed; removing a shared link would break Databricks compute (guardrail 6). N2 covers the network path.' }
            elseif ($dbxPna -ne 'Disabled') { "Databricks publicNetworkAccess is '$dbxPna': without the link the gateway falls back to the public endpoint, so the break can't fail. N2 covers the private path." }
            else { $null }
    Invoke-NegativeTest -Name 'N1 DNS link removed' -SkipReason $skip -Probe $metadataProbe -Break {
      Remove-AzPrivateDnsVirtualNetworkLink -ResourceGroupName $link['zoneRg'] -ZoneName $link['zoneName'] -Name $link['linkName']
    } -Restore {
      $l = New-AzPrivateDnsVirtualNetworkLink -ResourceGroupName $link['zoneRg'] -ZoneName $link['zoneName'] -Name $link['linkName'] -VirtualNetworkId $link['vnetId']
      Set-StateResource -Name 'dnsLink' -Id $l.ResourceId -Created $true -Extra @{ linkName = $l.Name; zoneRg = $link['zoneRg']; zoneName = $link['zoneName']; vnetId = $link['vnetId'] }
    }
  }

  # N2 NSG deny 443 to the PE subnet (only on the test NSG)
  if ('N2' -in $Tests) {
    $nsgName = Get-ConfigValue $cfg 'network.gatewayNsgName' 'nsg-vnetgw'
    $ruleName = 'negtest-deny-gw-to-dbx-pe-443'
    Invoke-NegativeTest -Name 'N2 NSG deny 443 to PE' -Probe $metadataProbe -Break {
      $pe = Get-FrontEndPrivateEndpointInfo -Config $cfg
      $nsg = Get-AzNetworkSecurityGroup -Name $nsgName -ResourceGroupName $cfg.network.resourceGroup
      $null = $nsg | Add-AzNetworkSecurityRuleConfig -Name $ruleName -Direction Outbound -Priority 105 -Access Deny -Protocol Tcp `
        -SourceAddressPrefix $cfg.network.gatewaySubnetPrefix -SourcePortRange '*' -DestinationAddressPrefix @($pe.SubnetPrefixes) -DestinationPortRange '443' |
        Set-AzNetworkSecurityGroup
    } -Restore {
      $nsg = Get-AzNetworkSecurityGroup -Name $nsgName -ResourceGroupName $cfg.network.resourceGroup
      if ($nsg.SecurityRules | Where-Object Name -eq $ruleName) {
        $null = $nsg | Remove-AzNetworkSecurityRuleConfig -Name $ruleName | Set-AzNetworkSecurityGroup
      }
    }
  }

  # N3 storage firewall: remove the resource instance rule; reading a data file through the shortcut must fail.
  # (Listing alone isn't enough, and with bypass=AzureServices Fabric reads without the rule, so skip in that case.)
  if ('N3' -in $Tests) {
    $st = $cfg.storage
    $fabricWsResourceId = Get-FabricWorkspaceResourceId -WorkspaceId $wsId
    $bypass = "$((Get-AzStorageAccountNetworkRuleSet -ResourceGroupName $st.resourceGroup -Name $st.accountName).Bypass)"
    $skip = if ($bypass -match 'AzureServices') { "storage bypass is '$bypass'; Fabric reads through the trusted-services exception without the rule" } else { $null }
    $script:n3File = $null
    Invoke-NegativeTest -Name 'N3 storage resource instance rule removed' -SkipReason $skip -Break {
      $null = Remove-AzStorageAccountNetworkRule -ResourceGroupName $st.resourceGroup -Name $st.accountName -TenantId $cfg.tenantId -ResourceId $fabricWsResourceId
    } -Probe {
      if (-not $script:n3File) {
        $script:n3File = Get-OneLakePath -WorkspaceId $wsId -Directory "$mirrorId/Tables/$sch/orders" -Recursive |
          Where-Object { $_.name -like '*.parquet' } | Select-Object -First 1 -ExpandProperty name
        if (-not $script:n3File) { throw "No parquet file under $mirrorId/Tables/$sch/orders" }
      }
      Read-OneLakeFile -WorkspaceId $wsId -Path $script:n3File -MaxBytes 64
    } -Restore {
      $rules = Get-AzStorageAccountNetworkRuleSet -ResourceGroupName $st.resourceGroup -Name $st.accountName
      if (-not (@($rules.ResourceAccessRules) | Where-Object { $_ -and $_.ResourceId -eq $fabricWsResourceId })) {
        $null = Add-AzStorageAccountNetworkRule -ResourceGroupName $st.resourceGroup -Name $st.accountName -TenantId $cfg.tenantId -ResourceId $fabricWsResourceId
      }
    }
  }

  # N4 UC grant
  if ('N4' -in $Tests) {
    $cat = $cfg.databricks.catalogName; $spn = $cfg.identity.spnClientId
    $skip = if (-not $InsideNetwork) { 'needs -InsideNetwork' } else { $null }
    if (-not $skip) { Assert-InsideNetwork -Config $cfg }
    Invoke-NegativeTest -Name 'N4 EXTERNAL USE SCHEMA revoked' -SkipReason $skip -Break {
      Invoke-DatabricksSql -Config $cfg -Statement "REVOKE EXTERNAL USE SCHEMA ON SCHEMA $cat.$sch FROM ``$spn``" | Out-Null
    } -Probe {
      & $metadataProbe
      $tables = @(Get-OneLakePath -WorkspaceId $wsId -Directory "$mirrorId/Tables/$sch" | ForEach-Object { ($_.name -split '/')[-1] })
      if ('orders' -notin $tables) { throw "orders missing from the mirror (found: $($tables -join ', '))" }
      $null = Get-OneLakePath -WorkspaceId $wsId -Directory "$mirrorId/Tables/$sch/orders"
    } -Restore {
      Invoke-DatabricksSql -Config $cfg -Statement "GRANT EXTERNAL USE SCHEMA ON SCHEMA $cat.$sch TO ``$spn``" | Out-Null
    }
  }

  $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
  $file = Get-ProjectPath "logs/negative-$ts.md"
  $lines = @("# Negative tests $ts", '', '| Test | Result | Observed failure | Detail |', '|---|---|---|---|')
  $lines += $script:Results | ForEach-Object {
    $f = ("$($_.Failure)" -replace '\|', '\|' -replace '\r?\n', ' ')
    if ($f.Length -gt 300) { $f = $f.Substring(0, 300) + '...' }
    "| $($_.Test) | $($_.Result) | $f | $($_.Detail -replace '\|', '\|') |"
  }
  New-Item -ItemType Directory -Force -Path (Split-Path $file) | Out-Null
  $lines | Set-Content -Path $file -Encoding utf8
  Write-Log "Report: $file"
  $failed = @($script:Results | Where-Object Result -eq 'FAIL')
  if ($failed) { throw "$($failed.Count) negative test(s) failed: $(($failed | ForEach-Object Test) -join '; ')" }
}
