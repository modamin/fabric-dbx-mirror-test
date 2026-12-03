<#
.SYNOPSIS
  Phase 6: trusted workspace access on the firewalled ADLS Gen2 account.
  Adds a resource instance rule for the Fabric workspace and grants the workspace identity read access
  (Storage Blob Data Reader on the container, or folder ACLs with storage.accessMode = 'Acl').
  The firewall stays on; existing VNet/IP rules and private endpoints are never touched.
#>
[CmdletBinding()]
param([string]$ConfigPath)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../lib/FabricRest.psm1" -Force
Import-Module "$PSScriptRoot/../lib/Common.psm1" -Force
$cfg = Get-TestConfig -Path $ConfigPath
Assert-AzContext -Config $cfg

Invoke-Phase -Name '60-StorageTrustedAccess' -Body {
  $st = $cfg.storage
  $workspaceId = Get-StateValue 'workspaceId' -Required
  $wiSpId = Get-StateValue 'wiSpId' -Required
  $account = Get-AzStorageAccount -ResourceGroupName $st.resourceGroup -Name $st.accountName
  if (-not $account.EnableHierarchicalNamespace) { throw "$($st.accountName) isn't ADLS Gen2 (hierarchical namespace off)" }

  # 1-2. Firewall must stay on; resource instance rule for the Fabric workspace
  $rules = Get-AzStorageAccountNetworkRuleSet -ResourceGroupName $st.resourceGroup -Name $st.accountName
  if ("$($rules.DefaultAction)" -ne 'Deny') {
    throw "Storage firewall DefaultAction is '$($rules.DefaultAction)'. This test needs a firewalled account; not changing it."
  }
  if ("$($rules.Bypass)" -match 'AzureServices') {
    Write-Log "Storage bypass is '$($rules.Bypass)': Fabric can read through the trusted-services exception even without the resource instance rule, so this run won't prove trusted workspace access (N3 is skipped). Set bypass to None to test it." -Level Warn
  }
  $fabricWsResourceId = Get-FabricWorkspaceResourceId -WorkspaceId $workspaceId
  $existing = @($rules.ResourceAccessRules) | Where-Object { $_ -and $_.ResourceId -eq $fabricWsResourceId -and $_.TenantId -eq $cfg.tenantId }
  $ruleCreated = $false
  if (-not $existing) {
    Write-Log "Adding resource instance rule for $fabricWsResourceId"
    $null = Add-AzStorageAccountNetworkRule -ResourceGroupName $st.resourceGroup -Name $st.accountName -TenantId $cfg.tenantId -ResourceId $fabricWsResourceId
    $ruleCreated = $true
  }
  Set-StateResource -Name 'storageInstanceRule' -Id $fabricWsResourceId -Created $ruleCreated -Extra @{ accountName = $st.accountName; resourceGroup = $st.resourceGroup }
  Write-Log "Resource instance rule present (created=$ruleCreated)" -Level Pass

  # 3. Data access for the workspace identity
  $mode = Get-ConfigValue $cfg 'storage.accessMode' 'Rbac'
  if ($mode -eq 'Rbac') {
    $scope = "$($account.Id)/blobServices/default/containers/$($st.container)"
    $role = 'Storage Blob Data Reader'
    $ra = Get-AzRoleAssignment -ObjectId $wiSpId -Scope $scope -RoleDefinitionName $role -ErrorAction SilentlyContinue |
      Where-Object { $_.Scope -eq $scope } | Select-Object -First 1
    $raCreated = $false
    if (-not $ra) {
      Write-Log "Assigning $role on container $($st.container) to the workspace identity"
      $p = @{ ObjectId = $wiSpId; RoleDefinitionName = $role; Scope = $scope }
      if ((Get-Command New-AzRoleAssignment).Parameters.ContainsKey('ObjectType')) { $p.ObjectType = 'ServicePrincipal' }
      $ra = Invoke-WithRetry -Activity 'role assignment' -TimeoutMinutes 5 -InitialDelaySeconds 10 `
        -RetryOn { param($e) "$($e.Exception.Message)" -match 'PrincipalNotFound|does not exist in the directory' } `
        -Script { New-AzRoleAssignment @p }
      $raCreated = $true
    }
    Set-StateResource -Name 'storageRoleAssignment' -Id $ra.RoleAssignmentId -Created $raCreated -Extra @{ scope = $scope; objectId = $wiSpId; role = $role }
    Write-Log "$role on $scope (created=$raCreated)" -Level Pass
  } else {
    # ACLs: r-x (access + default) on the folder tree, --x on each parent up to the container root.
    # Needs data-plane reachability to the account (runner IP/VNet allowed by the firewall).
    $ctx = New-AzStorageContext -StorageAccountName $st.accountName -UseConnectedAccount
    $folder = $st.folderPath.Trim('/')
    $parents = @('')
    $parts = $folder.Split('/')
    for ($i = 0; $i -lt $parts.Count - 1; $i++) { $parents += ($parts[0..$i] -join '/') }
    foreach ($p in $parents) {
      $args0 = @{ Context = $ctx; FileSystem = $st.container }
      if ($p) { $args0.Path = $p }
      $item = Get-AzDataLakeGen2Item @args0
      if (-not (@($item.ACL) | Where-Object { $_.EntityId -eq $wiSpId -and -not $_.DefaultScope })) {
        $acl = Set-AzDataLakeGen2ItemAclObject -AccessControlType user -EntityId $wiSpId -Permission '--x' -InputObject $item.ACL
        $null = Update-AzDataLakeGen2Item @args0 -Acl $acl
        Write-Log "ACL --x on /$($st.container)/$p"
      }
    }
    $acl = Set-AzDataLakeGen2ItemAclObject -AccessControlType user -EntityId $wiSpId -Permission 'r-x'
    $acl = Set-AzDataLakeGen2ItemAclObject -AccessControlType user -EntityId $wiSpId -Permission 'r-x' -DefaultScope -InputObject $acl
    $res = Update-AzDataLakeGen2AclRecursive -Context $ctx -FileSystem $st.container -Path $folder -Acl $acl
    if ($res.FailedEntries -and @($res.FailedEntries).Count) { throw "ACL update failed on $(@($res.FailedEntries).Count) entries: $($res.FailedEntries | ConvertTo-Json -Depth 3)" }
    Set-StateResource -Name 'storageAcl' -Id "$($st.accountName)/$($st.container)/$folder" -Created $true -Extra @{
      accountName = $st.accountName; container = $st.container; folder = $folder; parents = $parents; objectId = $wiSpId
    }
    Write-Log "ACL r-x (recursive, default) on /$($st.container)/$folder" -Level Pass
  }
  Write-Log 'Propagation takes minutes; 70-FabricConnections retries the ADLS connection test instead of sleeping'
}
