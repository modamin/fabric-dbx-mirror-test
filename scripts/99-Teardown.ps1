<#
.SYNOPSIS
  Phase 11: state-driven teardown. Deletes only resources whose state entry has created = true, in reverse order.
  Anything found rather than created (shared resources) is left alone.
.EXAMPLE
  ./scripts/99-Teardown.ps1 -Confirm:$false       # no prompts
  ./scripts/99-Teardown.ps1 -Confirm              # prompt per resource
  ./scripts/99-Teardown.ps1 -WhatIf               # show what would be deleted
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
  [string]$ConfigPath,
  [switch]$DropCatalog,
  [switch]$InsideNetwork,
  [int]$SubnetRetryMinutes = 30
)
$ErrorActionPreference = 'Stop'
if (-not $PSBoundParameters.ContainsKey('Confirm') -and -not $WhatIfPreference) {
  throw 'Teardown requires an explicit -Confirm (prompt per resource) or -Confirm:$false (no prompts), or -WhatIf.'
}
Import-Module "$PSScriptRoot/../lib/FabricRest.psm1" -Force
Import-Module "$PSScriptRoot/../lib/Common.psm1" -Force
$cfg = Get-TestConfig -Path $ConfigPath
Assert-AzContext -Config $cfg

$script:Pending = [System.Collections.Generic.List[string]]::new()

function Get-CreatedResource {
  param([string]$Name)
  $r = Get-StateResource $Name
  if (-not $r) { Write-Log "${Name}: not in state; skipping"; return $null }
  if (-not $r['created']) { Write-Log "${Name}: found, not created by this test; leaving it ($($r['id']))"; return $null }
  $r
}

function Remove-FabricStateResource {
  param([string]$Name, [string]$Path)
  $r = Get-CreatedResource $Name
  if (-not $r) { return }
  $target = $Path -f $r['id']
  if (-not $PSCmdlet.ShouldProcess($target, 'DELETE (Fabric)')) { return }
  try { $null = Invoke-FabricApi -Method DELETE -Path $target; Write-Log "Deleted $Name ($target)" -Level Pass }
  catch {
    if ((Get-FabricStatusCode $_) -ne 404) { throw }
    Write-Log "$Name already gone"
  }
  Remove-StateResource $Name
}

Invoke-Phase -Name '99-Teardown' -Body {
  $wsId = Get-StateValue 'workspaceId'

  # Fabric, reverse order
  if ($wsId) { Remove-FabricStateResource -Name 'mirror' -Path "workspaces/$wsId/mirroredAzureDatabricksCatalogs/{0}" }
  Remove-FabricStateResource -Name 'dbxConnection' -Path 'connections/{0}'
  Remove-FabricStateResource -Name 'adlsConnection' -Path 'connections/{0}'
  Remove-FabricStateResource -Name 'gateway' -Path 'gateways/{0}'
  Remove-FabricStateResource -Name 'workspace' -Path 'workspaces/{0}'

  # Storage
  $st = $cfg.storage
  if (($r = Get-CreatedResource 'storageInstanceRule') -and $PSCmdlet.ShouldProcess($r['id'], 'Remove storage resource instance rule')) {
    $rules = Get-AzStorageAccountNetworkRuleSet -ResourceGroupName $st.resourceGroup -Name $st.accountName
    if (@($rules.ResourceAccessRules) | Where-Object { $_ -and $_.ResourceId -eq $r['id'] }) {
      $null = Remove-AzStorageAccountNetworkRule -ResourceGroupName $st.resourceGroup -Name $st.accountName -TenantId $cfg.tenantId -ResourceId $r['id']
    }
    Remove-StateResource 'storageInstanceRule'
    Write-Log 'Removed resource instance rule' -Level Pass
  }
  if (($r = Get-CreatedResource 'storageRoleAssignment') -and $PSCmdlet.ShouldProcess($r['scope'], "Remove $($r['role'])")) {
    $ra = Get-AzRoleAssignment -ObjectId $r['objectId'] -Scope $r['scope'] -RoleDefinitionName $r['role'] -ErrorAction SilentlyContinue | Where-Object Scope -eq $r['scope']
    if ($ra) { $null = Remove-AzRoleAssignment -ObjectId $r['objectId'] -Scope $r['scope'] -RoleDefinitionName $r['role'] }
    Remove-StateResource 'storageRoleAssignment'
    Write-Log 'Removed storage role assignment' -Level Pass
  }
  if (($r = Get-CreatedResource 'storageAcl') -and $PSCmdlet.ShouldProcess($r['id'], 'Remove workspace identity ACL entries')) {
    $ctx = New-AzStorageContext -StorageAccountName $r['accountName'] -UseConnectedAccount
    $acl = Set-AzDataLakeGen2ItemAclObject -AccessControlType user -EntityId $r['objectId'] -Permission '---'
    $acl = Set-AzDataLakeGen2ItemAclObject -AccessControlType user -EntityId $r['objectId'] -Permission '---' -DefaultScope -InputObject $acl
    $null = Remove-AzDataLakeGen2AclRecursive -Context $ctx -FileSystem $r['container'] -Path $r['folder'] -Acl $acl
    foreach ($p in @($r['parents'])) {
      $a = @{ Context = $ctx; FileSystem = $r['container'] }
      if ($p) { $a.Path = $p }
      $item = Get-AzDataLakeGen2Item @a
      $kept = @($item.ACL | Where-Object { $_.EntityId -ne $r['objectId'] })
      if ($kept.Count -ne @($item.ACL).Count) { $null = Update-AzDataLakeGen2Item @a -Acl $kept }
    }
    Remove-StateResource 'storageAcl'
    Write-Log 'Removed ACL entries' -Level Pass
  }

  # Network: subnet (retry while the service association link lingers), then NSG, then DNS link
  $net = $cfg.network
  if (($r = Get-CreatedResource 'gatewaySubnet') -and $PSCmdlet.ShouldProcess($r['id'], 'Delete gateway subnet')) {
    try {
      Invoke-WithRetry -Activity 'gateway subnet delete' -TimeoutMinutes $SubnetRetryMinutes -InitialDelaySeconds 60 -MaxDelaySeconds 300 `
        -RetryOn { param($e) "$($e.Exception.Message)" -match 'InUse|ServiceAssociationLink|SubnetHasServiceAssociationLink|in use|AnotherOperationInProgress' } `
        -Script {
          $vnet = Get-AzVirtualNetwork -Name $net.spokeVnetName -ResourceGroupName $net.resourceGroup
          if ($vnet.Subnets | Where-Object Name -eq $net.gatewaySubnetName) {
            $null = Remove-AzVirtualNetworkSubnetConfig -VirtualNetwork $vnet -Name $net.gatewaySubnetName | Set-AzVirtualNetwork
          }
        }
      Remove-StateResource 'gatewaySubnet'
      Write-Log 'Deleted gateway subnet' -Level Pass
    } catch {
      $script:Pending.Add("gateway subnet $($r['id']): $($_.Exception.Message)")
      Write-Log "Gateway subnet still in use after $SubnetRetryMinutes min; re-run teardown later" -Level Warn
    }
  }
  if (($r = Get-CreatedResource 'nsg') -and $PSCmdlet.ShouldProcess($r['id'], 'Delete NSG')) {
    if (Get-StateResource 'gatewaySubnet') { $script:Pending.Add("NSG $($r['id']) (subnet still attached)") }
    else {
      $nsgName = ($r['id'] -split '/')[-1]
      $null = Remove-AzNetworkSecurityGroup -Name $nsgName -ResourceGroupName $net.resourceGroup -Force
      Remove-StateResource 'nsg'
      Write-Log "Deleted NSG $nsgName" -Level Pass
    }
  }
  if (($r = Get-CreatedResource 'dnsLink') -and $PSCmdlet.ShouldProcess($r['id'], 'Delete private DNS VNet link')) {
    $l = Get-AzPrivateDnsVirtualNetworkLink -ResourceGroupName $r['zoneRg'] -ZoneName $r['zoneName'] -Name $r['linkName'] -ErrorAction SilentlyContinue
    if ($l) { Remove-AzPrivateDnsVirtualNetworkLink -ResourceGroupName $r['zoneRg'] -ZoneName $r['zoneName'] -Name $r['linkName'] }
    Remove-StateResource 'dnsLink'
    Write-Log 'Deleted DNS VNet link' -Level Pass
  }

  # Optional: test catalog
  if ($DropCatalog) {
    if (-not $InsideNetwork) { throw '-DropCatalog needs -InsideNetwork (calls the Databricks workspace URL)' }
    if (($r = Get-CreatedResource 'ucCatalog') -and $PSCmdlet.ShouldProcess($r['id'], 'DROP CATALOG CASCADE')) {
      Assert-InsideNetwork -Config $cfg
      Invoke-DatabricksSql -Config $cfg -Statement "DROP CATALOG IF EXISTS $($r['id']) CASCADE" | Out-Null
      Remove-StateResource 'ucCatalog'
      Write-Log "Dropped catalog $($r['id'])" -Level Pass
    }
  }

  if ($script:Pending.Count) {
    $script:Pending | ForEach-Object { Write-Log "Pending: $_" -Level Warn }
    Write-Log 'Teardown finished with pending items; re-run later.' -Level Warn
  }
}
