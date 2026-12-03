<#
.SYNOPSIS
  Phase 5: VNet data gateway in the delegated subnet. Reuses an existing gateway after validating its subnet.
#>
[CmdletBinding()]
param([string]$ConfigPath)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../lib/FabricRest.psm1" -Force
Import-Module "$PSScriptRoot/../lib/Common.psm1" -Force
$cfg = Get-TestConfig -Path $ConfigPath
Assert-AzContext -Config $cfg

function Assert-GatewayTarget {
  param($Gateway)
  if ($Gateway.type -ne 'VirtualNetwork') { throw "Gateway $($Gateway.displayName) is type $($Gateway.type), not VirtualNetwork" }
  $v = $Gateway.virtualNetworkAzureResource
  $expected = @{
    subscriptionId     = $cfg.subscriptionId
    resourceGroupName  = $cfg.network.resourceGroup
    virtualNetworkName = $cfg.network.spokeVnetName
    subnetName         = $cfg.network.gatewaySubnetName
  }
  foreach ($k in $expected.Keys) {
    if ("$($v.$k)" -ne "$($expected[$k])") { throw "Gateway $($Gateway.displayName) $k is '$($v.$k)', expected '$($expected[$k])'. Rename fabric.gatewayName or delete the old gateway." }
  }
}

Invoke-Phase -Name '50-FabricGateway' -Body {
  $capacityId = Get-StateValue 'capacityId' -Required
  $f = $cfg.fabric
  $gw = Get-FabricByName -Path 'gateways' -DisplayName $f.gatewayName
  $created = $false
  if (-not $gw) {
    Write-Log "Creating VNet data gateway $($f.gatewayName)"
    try {
      $gw = Invoke-FabricApi -Method POST -Path 'gateways' -LroTimeoutMinutes 30 -Body @{
        type                         = 'VirtualNetwork'
        displayName                  = $f.gatewayName
        capacityId                   = $capacityId
        virtualNetworkAzureResource  = @{
          subscriptionId     = $cfg.subscriptionId
          resourceGroupName  = $cfg.network.resourceGroup
          virtualNetworkName = $cfg.network.spokeVnetName
          subnetName         = $cfg.network.gatewaySubnetName
        }
        inactivityMinutesBeforeSleep = [int]$f.gatewaySleepMinutes
        minMemberGatewayCount        = [int]$f.gatewayMinMembers
        maxMemberGatewayCount        = [int]$f.gatewayMaxMembers
      }
      $created = $true
    } catch {
      $code = Get-FabricErrorCode $_
      switch -Regex ($code) {
        'DuplicateGatewayName' { $gw = Get-FabricByName -Path 'gateways' -DisplayName $f.gatewayName; break }
        'NotConfiguredForDelegation|SubnetNotDelegated' { throw "Subnet not delegated to Microsoft.PowerPlatform/vnetaccesslinks ($code). Re-run scripts/10-Network.ps1." }
        'InvalidCapacitySKU|InvalidCapacityState' { throw "Capacity problem ($code): need an Active F SKU capacity. $($_.Exception.Message)" }
        'ProviderNotRegistered|PowerPlatform' { throw "Microsoft.PowerPlatform isn't registered or usable ($code). Re-run scripts/00-Prereqs.ps1." }
      }
      if (-not $gw -and (Get-FabricStatusCode $_) -ge 500) { $gw = Get-FabricByName -Path 'gateways' -DisplayName $f.gatewayName }
      if (-not $gw) { throw }
    }
    if (-not $gw -or -not $gw.PSObject.Properties['id']) { $gw = Get-FabricByName -Path 'gateways' -DisplayName $f.gatewayName }
  }
  $gw = Invoke-FabricApi -Path "gateways/$($gw.id)"
  Assert-GatewayTarget $gw
  Set-StateResource -Name 'gateway' -Id $gw.id -Created $created
  Set-StateValue 'gatewayId' $gw.id
  Write-Log "Gateway $($gw.id) on $($cfg.network.spokeVnetName)/$($cfg.network.gatewaySubnetName) (created=$created)" -Level Pass
}
