<#
.SYNOPSIS
  Phase 0: sign in, register Microsoft.PowerPlatform, smoke-test Fabric REST, resolve the F SKU capacity
  and preflight the permission matrix.
.PARAMETER AuthMode
  ServicePrincipal: sign in as identity.spnClientId. The secret comes from $env:FABRIC_DBX_SPN_SECRET or,
                    if unset, from identity.spnSecretKeyVaultUri read with the current (bootstrap) Az context.
  Interactive:      Connect-AzAccount interactively (first run / troubleshooting).
  Existing:         reuse the current Az context.
  AzCli:            reuse the Azure CLI login (sets $env:FABRIC_DBX_AUTH=AzCli; every phase reconnects with
                    fresh CLI tokens, so set that env var yourself when running later phases on their own).
#>
[CmdletBinding()]
param(
  [string]$ConfigPath,
  [ValidateSet('ServicePrincipal', 'Interactive', 'Existing', 'AzCli')][string]$AuthMode = 'Existing',
  [switch]$InsideNetwork,
  [switch]$SkipPermissionCheck
)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../lib/FabricRest.psm1" -Force
Import-Module "$PSScriptRoot/../lib/Common.psm1" -Force
$cfg = Get-TestConfig -Path $ConfigPath

Invoke-Phase -Name '00-Prereqs' -Body {
  # 1. Sign in
  switch ($AuthMode) {
    'ServicePrincipal' {
      $secret = $env:FABRIC_DBX_SPN_SECRET
      if (-not $secret) {
        if (-not (Get-AzContext)) { throw 'ServicePrincipal mode needs $env:FABRIC_DBX_SPN_SECRET or a bootstrap Az context that can read the Key Vault secret.' }
        Write-Log 'Reading the SPN secret from Key Vault with the bootstrap context'
        $secret = Get-KeyVaultSecretPlain -Uri $cfg.identity.spnSecretKeyVaultUri
      }
      $cred = [pscredential]::new($cfg.identity.spnClientId, (ConvertTo-SecureString $secret -AsPlainText -Force))
      $secret = $null
      $null = Connect-AzAccount -ServicePrincipal -Tenant $cfg.tenantId -Credential $cred -Subscription $cfg.subscriptionId
    }
    'Interactive' { $null = Connect-AzAccount -Tenant $cfg.tenantId -Subscription $cfg.subscriptionId }
    'Existing' { }
    'AzCli' { $env:FABRIC_DBX_AUTH = 'AzCli' }
  }
  Assert-AzContext -Config $cfg
  $ctx = Get-AzContext
  Write-Log "Signed in as $($ctx.Account.Id) ($($ctx.Account.Type)) on subscription $($ctx.Subscription.Id)"

  # 2. Resource provider
  $rp = Get-AzResourceProvider -ProviderNamespace 'Microsoft.PowerPlatform'
  if (@($rp | Where-Object RegistrationState -ne 'Registered').Count) {
    Write-Log 'Registering Microsoft.PowerPlatform'
    $null = Register-AzResourceProvider -ProviderNamespace 'Microsoft.PowerPlatform'
    $deadline = (Get-Date).AddMinutes(15)
    do {
      Start-Sleep -Seconds 15
      $state = (Get-AzResourceProvider -ProviderNamespace 'Microsoft.PowerPlatform' | Select-Object -First 1).RegistrationState
      Write-Log "Microsoft.PowerPlatform: $state"
    } while ($state -ne 'Registered' -and (Get-Date) -lt $deadline)
    if ($state -ne 'Registered') { throw 'Microsoft.PowerPlatform did not register within 15 minutes' }
  }
  Write-Log 'Microsoft.PowerPlatform registered' -Level Pass

  # 3. Fabric REST smoke test
  try { $null = Invoke-FabricApi -Path 'workspaces' }
  catch {
    if ((Get-FabricStatusCode $_) -in 401, 403) {
      throw "Fabric API refused this identity ($($_.Exception.Message)). Ask a Fabric admin to enable 'Service principals can use Fabric APIs' (Admin portal > Tenant settings > Developer settings) for a group containing this SPN."
    }
    throw
  }
  Write-Log 'Fabric REST reachable' -Level Pass

  # 4. Capacity
  $cap = Get-FabricAll -Path 'capacities' | Where-Object displayName -eq $cfg.fabric.capacityDisplayName | Select-Object -First 1
  if (-not $cap) { throw "Capacity '$($cfg.fabric.capacityDisplayName)' not visible. The identity must be capacity admin (or contributor)." }
  if ($cap.sku -notlike 'F*' -or $cap.state -ne 'Active') {
    throw "Need an Active F SKU capacity; '$($cap.displayName)' is $($cap.sku) / $($cap.state). Trial and P SKUs don't support trusted workspace access."
  }
  Set-StateValue 'capacityId' $cap.id
  Set-StateValue 'capacityRegion' $cap.region
  Write-Log "Capacity $($cap.displayName) $($cap.sku) $($cap.region) ($($cap.id))" -Level Pass
  if ((Get-NormalizedLocation $cap.region) -ne (Get-NormalizedLocation $cfg.location)) {
    Write-Log "Capacity region '$($cap.region)' differs from config location '$($cfg.location)'. The VNet gateway is created in the VNet region; cross-region works but adds latency." -Level Warn
  }

  # 5. Permission preflight: collect every gap, fail once
  $gaps = [System.Collections.Generic.List[string]]::new()
  if (-not $SkipPermissionCheck) {
    $objectId = if ($ctx.Account.Type -eq 'ServicePrincipal') { (Get-AzADServicePrincipal -ApplicationId $ctx.Account.Id).Id }
                else { (Get-AzADUser -SignedIn).Id }
    $assignments = @(Get-AzRoleAssignment -ObjectId $objectId -ExpandPrincipalGroups -ErrorAction SilentlyContinue) +
                   @(Get-AzRoleAssignment -ObjectId $objectId -ErrorAction SilentlyContinue)
    $sub = "/subscriptions/$($cfg.subscriptionId)"
    $vnetScope = "$sub/resourceGroups/$($cfg.network.resourceGroup)/providers/Microsoft.Network/virtualNetworks/$($cfg.network.spokeVnetName)"
    $zoneScope = "$sub/resourceGroups/$($cfg.network.privateDnsZoneResourceGroup)/providers/Microsoft.Network/privateDnsZones/$($cfg.network.privateDnsZoneName)"
    $stScope   = "$sub/resourceGroups/$($cfg.storage.resourceGroup)/providers/Microsoft.Storage/storageAccounts/$($cfg.storage.accountName)"
    $checks = @(
      @{ What = 'Spoke VNet (subnet, NSG, gateway subnet join)'; Scope = $vnetScope; Roles = 'Owner', 'Contributor', 'Network Contributor' }
      @{ What = 'Private DNS zone (VNet link)'; Scope = $zoneScope; Roles = 'Owner', 'Contributor', 'Network Contributor', 'Private DNS Zone Contributor' }
      @{ What = 'Storage account (network rules)'; Scope = $stScope; Roles = 'Owner', 'Contributor', 'Storage Account Contributor' }
    )
    if ((Get-ConfigValue $cfg 'storage.accessMode' 'Rbac') -eq 'Rbac') {
      $checks += @{ What = 'Storage account (role assignment)'; Scope = $stScope; Roles = 'Owner', 'User Access Administrator', 'Role Based Access Control Administrator' }
    } else {
      $checks += @{ What = 'Storage account (ACLs)'; Scope = $stScope; Roles = 'Owner', 'Storage Blob Data Owner' }
    }
    foreach ($c in $checks) {
      if (Test-RoleCoverage -Assignments $assignments -Scope $c.Scope -RoleNames $c.Roles) { Write-Log "Permission OK: $($c.What)" -Level Pass }
      else { $gaps.Add("$($c.What): needs one of [$($c.Roles -join ', ')] at $($c.Scope) or above") }
    }

    try { $null = Get-KeyVaultSecretPlain -Uri $cfg.identity.spnSecretKeyVaultUri; Write-Log 'Permission OK: Key Vault secret readable' -Level Pass }
    catch { $gaps.Add("Key Vault: can't read $($cfg.identity.spnSecretKeyVaultUri) (needs Key Vault Secrets User): $($_.Exception.Message)") }

    if ($InsideNetwork) {
      try {
        Assert-InsideNetwork -Config $cfg
        $assign = Invoke-DatabricksApi -Config $cfg -Path 'api/2.1/unity-catalog/current-metastore-assignment'
        $ms = Invoke-DatabricksApi -Config $cfg -Path "api/2.1/unity-catalog/metastores/$($assign.metastore_id)"
        Set-StateValue 'metastoreId' $assign.metastore_id
        if ($ms.owner -ne $cfg.identity.spnClientId) {
          Write-Log "Metastore owner is '$($ms.owner)'. The SPN must be a member if that's a group; otherwise Phase 3 stops at external_access_enabled." -Level Warn
        } else { Write-Log 'Permission OK: SPN owns the metastore' -Level Pass }
      } catch { $gaps.Add("Unity Catalog: $($_.Exception.Message)") }
    } else {
      Write-Log 'Skipping the Unity Catalog owner check (needs -InsideNetwork)' -Level Warn
    }
  }

  if (-not (Get-Module -ListAvailable SqlServer)) {
    Write-Log "SqlServer module not installed; 90-Validate falls back to System.Data.SqlClient" -Level Info
  }

  if ($gaps.Count) {
    $gaps | ForEach-Object { Write-Log "Permission gap: $_" -Level Fail }
    throw "$($gaps.Count) permission gap(s); fix them and re-run (or use -SkipPermissionCheck)."
  }
}
