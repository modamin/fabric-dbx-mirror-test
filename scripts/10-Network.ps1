<#
.SYNOPSIS
  Phase 1: gateway subnet (delegated to Microsoft.PowerPlatform/vnetaccesslinks) and its NSG.
  Only the new subnet and NSG are created/changed; nothing else in the spoke VNet is touched.
#>
[CmdletBinding()]
param([string]$ConfigPath)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../lib/FabricRest.psm1" -Force
Import-Module "$PSScriptRoot/../lib/Common.psm1" -Force
$cfg = Get-TestConfig -Path $ConfigPath
Assert-AzContext -Config $cfg

Invoke-Phase -Name '10-Network' -Body {
  $net = $cfg.network
  $delegationService = 'Microsoft.PowerPlatform/vnetaccesslinks'
  $nsgName = Get-ConfigValue $cfg 'network.gatewayNsgName' 'nsg-vnetgw'
  $gwPrefix = $net.gatewaySubnetPrefix

  $vnet = Get-AzVirtualNetwork -Name $net.spokeVnetName -ResourceGroupName $net.resourceGroup
  if (-not $vnet) { throw "VNet $($net.spokeVnetName) not found in $($net.resourceGroup)" }
  $dbx = Get-AzResource -ResourceId $cfg.databricks.workspaceResourceId
  if ((Get-NormalizedLocation $vnet.Location) -ne (Get-NormalizedLocation $dbx.Location)) {
    throw "VNet region $($vnet.Location) != Databricks workspace region $($dbx.Location)"
  }

  $pe = Get-FrontEndPrivateEndpointInfo -Config $cfg
  Set-StateValue 'frontEndPeIp' $pe.PrivateIp
  Set-StateValue 'peSubnetPrefixes' @($pe.SubnetPrefixes)
  Write-Log "Front-end PE $($pe.PrivateIp) in $($pe.SubnetPrefixes -join ', ')"

  # NSG
  $nsg = Get-AzNetworkSecurityGroup -Name $nsgName -ResourceGroupName $net.resourceGroup -ErrorAction SilentlyContinue
  $nsgCreated = $false
  if (-not $nsg) {
    Write-Log "Creating NSG $nsgName"
    $rules = @(
      New-AzNetworkSecurityRuleConfig -Name 'allow-gw-intra-in' -Direction Inbound -Priority 100 -Access Allow -Protocol '*' `
        -SourceAddressPrefix $gwPrefix -SourcePortRange '*' -DestinationAddressPrefix $gwPrefix -DestinationPortRange '*'
      New-AzNetworkSecurityRuleConfig -Name 'allow-gw-intra-out' -Direction Outbound -Priority 100 -Access Allow -Protocol '*' `
        -SourceAddressPrefix $gwPrefix -SourcePortRange '*' -DestinationAddressPrefix $gwPrefix -DestinationPortRange '*'
      New-AzNetworkSecurityRuleConfig -Name 'allow-gw-to-dbx-pe-443' -Direction Outbound -Priority 110 -Access Allow -Protocol Tcp `
        -SourceAddressPrefix $gwPrefix -SourcePortRange '*' -DestinationAddressPrefix @($pe.SubnetPrefixes) -DestinationPortRange '443'
    )
    $nsg = New-AzNetworkSecurityGroup -Name $nsgName -ResourceGroupName $net.resourceGroup -Location $vnet.Location -SecurityRules $rules
    $nsgCreated = $true
  } else {
    $rule = $nsg.SecurityRules | Where-Object Name -eq 'allow-gw-to-dbx-pe-443'
    if (-not $rule) {
      Write-Log "NSG $nsgName exists without allow-gw-to-dbx-pe-443; adding it"
      $nsg = $nsg | Add-AzNetworkSecurityRuleConfig -Name 'allow-gw-to-dbx-pe-443' -Direction Outbound -Priority 110 -Access Allow -Protocol Tcp `
        -SourceAddressPrefix $gwPrefix -SourcePortRange '*' -DestinationAddressPrefix @($pe.SubnetPrefixes) -DestinationPortRange '443' |
        Set-AzNetworkSecurityGroup
    }
  }
  Set-StateResource -Name 'nsg' -Id $nsg.Id -Created $nsgCreated

  # Subnet
  $subnet = $vnet.Subnets | Where-Object Name -eq $net.gatewaySubnetName
  $subnetCreated = $false
  if (-not $subnet) {
    Write-Log "Creating subnet $($net.gatewaySubnetName) $gwPrefix"
    $deleg = New-AzDelegation -Name 'powerplatform-vnetaccesslinks' -ServiceName $delegationService
    $null = Add-AzVirtualNetworkSubnetConfig -VirtualNetwork $vnet -Name $net.gatewaySubnetName -AddressPrefix $gwPrefix `
      -Delegation $deleg -NetworkSecurityGroup $nsg
    $vnet = $vnet | Set-AzVirtualNetwork
    $subnetCreated = $true
  } else {
    if (@($subnet.AddressPrefix) -notcontains $gwPrefix) {
      throw "Subnet $($net.gatewaySubnetName) exists with prefix $($subnet.AddressPrefix -join ', ') (config: $gwPrefix). Fix the config; prefixes can't change after delegation."
    }
    $changed = $false
    if (-not ($subnet.Delegations | Where-Object ServiceName -eq $delegationService)) {
      if (@($subnet.Delegations).Count) { throw "Subnet $($net.gatewaySubnetName) is delegated to $($subnet.Delegations.ServiceName -join ', ')" }
      Write-Log "Adding delegation $delegationService"
      $subnet.Delegations.Add((New-AzDelegation -Name 'powerplatform-vnetaccesslinks' -ServiceName $delegationService))
      $changed = $true
    }
    if (-not $subnet.NetworkSecurityGroup -or $subnet.NetworkSecurityGroup.Id -ne $nsg.Id) {
      if ($subnet.NetworkSecurityGroup) { throw "Subnet $($net.gatewaySubnetName) already has NSG $($subnet.NetworkSecurityGroup.Id)" }
      Write-Log "Attaching NSG $nsgName"
      $subnet.NetworkSecurityGroup = $nsg
      $changed = $true
    }
    if ($changed) { $vnet = $vnet | Set-AzVirtualNetwork }
  }

  $subnet = Get-AzVirtualNetworkSubnetConfig -VirtualNetwork $vnet -Name $net.gatewaySubnetName
  if (-not ($subnet.Delegations | Where-Object ServiceName -eq $delegationService)) { throw 'Delegation missing after update' }
  if ($subnet.NetworkSecurityGroup.Id -ne $nsg.Id) { throw 'NSG not attached after update' }
  Set-StateResource -Name 'gatewaySubnet' -Id $subnet.Id -Created $subnetCreated
  Write-Log "Subnet $($subnet.Id) delegated to $delegationService with $nsgName" -Level Pass
}
