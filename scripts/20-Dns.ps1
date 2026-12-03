<#
.SYNOPSIS
  Phase 2: private DNS for the Databricks front-end PE, checked from the control plane (runs anywhere).
  The VNet gateway resolves names with the spoke VNet's DNS settings.
.PARAMETER AllowPublicAccess
  Report (don't fail) when the Databricks workspace publicNetworkAccess isn't Disabled.
#>
[CmdletBinding()]
param([string]$ConfigPath, [switch]$AllowPublicAccess)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../lib/FabricRest.psm1" -Force
Import-Module "$PSScriptRoot/../lib/Common.psm1" -Force
$cfg = Get-TestConfig -Path $ConfigPath
Assert-AzContext -Config $cfg

Invoke-Phase -Name '20-Dns' -Body {
  $net = $cfg.network
  $zoneRg = $net.privateDnsZoneResourceGroup
  $zoneName = $net.privateDnsZoneName
  $vnet = Get-AzVirtualNetwork -Name $net.spokeVnetName -ResourceGroupName $net.resourceGroup
  $zone = Get-AzPrivateDnsZone -ResourceGroupName $zoneRg -Name $zoneName
  if (-not $zone) { throw "Private DNS zone $zoneName not found in $zoneRg" }
  $links = @(Get-AzPrivateDnsVirtualNetworkLink -ResourceGroupName $zoneRg -ZoneName $zoneName)

  # 1. Zone reachability from the gateway VNet's resolver
  $dnsServers = @()
  if ($vnet.DhcpOptions -and $vnet.DhcpOptions.DnsServers) { $dnsServers = @($vnet.DhcpOptions.DnsServers) }
  if ($dnsServers.Count -eq 0) {
    Write-Log 'Spoke VNet uses Azure-provided DNS; the zone must be linked to the spoke'
    $link = $links | Where-Object { $_.VirtualNetworkId -eq $vnet.Id } | Select-Object -First 1
    $created = $false
    if (-not $link) {
      $linkName = "link-$($vnet.Name)"
      Write-Log "Creating VNet link $linkName"
      $link = New-AzPrivateDnsVirtualNetworkLink -ResourceGroupName $zoneRg -ZoneName $zoneName -Name $linkName -VirtualNetworkId $vnet.Id
      $created = $true
    }
    Set-StateResource -Name 'dnsLink' -Id $link.ResourceId -Created $created -Extra @{ linkName = $link.Name; zoneRg = $zoneRg; zoneName = $zoneName; vnetId = $vnet.Id }
    Write-Log "Zone linked to the spoke ($($link.Name), created=$created)" -Level Pass
  } else {
    Write-Log "Spoke VNet uses custom DNS servers: $($dnsServers -join ', '). Not linking the spoke; the resolver must see the zone." -Level Warn
    $resolverVnetId = Get-ConfigValue $cfg 'network.dnsResolverVnetId'
    if ($resolverVnetId) {
      $link = $links | Where-Object { $_.VirtualNetworkId -eq $resolverVnetId } | Select-Object -First 1
      if (-not $link) { throw "Zone $zoneName isn't linked to the resolver VNet $resolverVnetId" }
      Write-Log "Zone linked to the resolver VNet ($($link.Name)); forwarding path: spoke -> $($dnsServers -join ', ') -> Azure DNS (168.63.129.16)" -Level Pass
    } else {
      Write-Log "Set network.dnsResolverVnetId to verify the zone link where the resolver lives. Existing links: $(($links | ForEach-Object { $_.VirtualNetworkId }) -join ', ')" -Level Warn
    }
  }

  # 2. A record must equal the front-end PE IP
  $pe = Get-FrontEndPrivateEndpointInfo -Config $cfg
  $suffix = ".$($zoneName.Replace('privatelink.', ''))"
  $label = $pe.WorkspaceHost
  if ($label.EndsWith($suffix)) { $label = $label.Substring(0, $label.Length - $suffix.Length) }
  $rs = Get-AzPrivateDnsRecordSet -ResourceGroupName $zoneRg -ZoneName $zoneName -Name $label -RecordType A -ErrorAction SilentlyContinue
  if (-not $rs) { throw "No A record '$label' in $zoneName (expected $($pe.PrivateIp))" }
  $ips = @($rs.Records | ForEach-Object Ipv4Address)
  if ($ips -notcontains $pe.PrivateIp) { throw "A record $label.$zoneName = $($ips -join ', '), expected front-end PE IP $($pe.PrivateIp)" }
  Set-StateValue 'frontEndPeIp' $pe.PrivateIp
  Write-Log "A record $label.$zoneName = $($pe.PrivateIp)" -Level Pass

  # 3. Report Databricks public network access
  $dbx = Get-AzResource -ResourceId $cfg.databricks.workspaceResourceId -ExpandProperties
  $pna = if ($dbx.Properties.PSObject.Properties['publicNetworkAccess']) { $dbx.Properties.publicNetworkAccess } else { 'Enabled' }
  if ($pna -ne 'Disabled') {
    $msg = "Databricks publicNetworkAccess is '$pna' (expected Disabled); the test wouldn't prove the private path"
    if ($AllowPublicAccess) { Write-Log $msg -Level Warn } else { throw "$msg. Use -AllowPublicAccess to continue anyway." }
  } else { Write-Log 'Databricks publicNetworkAccess = Disabled' -Level Pass }
}
