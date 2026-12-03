<#
.SYNOPSIS
  Creates the prerequisite infrastructure the test assumes already exists, then fills in config/env.json.
.DESCRIPTION
  Idempotent: resources that already exist are reused. Everything Azure-side lives in one resource group:
    - VNet (host / container / private-endpoint subnets) with a NAT gateway for Databricks egress
    - VNet-injected Premium Databricks workspace (public access on, so this machine can run the UC phases)
    - Front-end (databricks_ui_api) private endpoint + privatelink.azuredatabricks.net zone.
      The zone is NOT linked to the VNet here: phase 20 creates that link, so it owns it and N1 can run.
    - Firewalled ADLS Gen2 account (default Deny) + UC access connector with a resource instance rule
    - Key Vault (RBAC) holding the secret of a new test service principal
  Databricks-side: the SPN is added to the workspace, plus a UC storage credential, an external location
  and a small Pro SQL warehouse.
  The gateway subnet is NOT created here; phase 10 creates it from network.gatewaySubnetPrefix.
  Requires: Azure CLI and Az PowerShell signed in as a user who can create app registrations and is a
  Databricks metastore admin (for the storage credential / external location).
#>
[CmdletBinding()]
param(
  [string]$ConfigPath = (Join-Path $PSScriptRoot '../config/env.json'),
  [string]$Location = 'westus3',
  [string]$ResourceGroup = 'rg-fabric-dbx-mirror',
  [string]$Prefix = 'fdmt',
  [string]$VnetPrefix = '10.82.0.0/16',
  [string]$HostSubnetPrefix = '10.82.10.0/24',
  [string]$ContainerSubnetPrefix = '10.82.20.0/24',
  [string]$PeSubnetPrefix = '10.82.30.0/24',
  [string]$GatewaySubnetPrefix = '10.82.40.0/27',
  [string]$CapacityName = 'aminfabric0',
  [string]$ClientIp   # public IP allowed through the Key Vault firewall; auto-detected when omitted
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0

function Invoke-Az {
  $err = [IO.Path]::GetTempFileName()
  try {
    $out = & az @args --only-show-errors -o json 2>$err
    if ($LASTEXITCODE) { throw "az $($args -join ' ') failed: $(Get-Content -Raw $err)" }
    if ($out) { ($out -join "`n") | ConvertFrom-Json }
  } finally { Remove-Item $err -ErrorAction SilentlyContinue }
}
function Test-Az { & az @args --only-show-errors -o none 2>$null; $LASTEXITCODE -eq 0 }
function Step([string]$Name) { Write-Host "==> $Name" -ForegroundColor Cyan }
function Invoke-ArmPut([string]$Id, [string]$ApiVersion, $Body) {
  $f = [IO.Path]::GetTempFileName()
  try {
    $Body | ConvertTo-Json -Depth 20 | Set-Content -Path $f -Encoding utf8NoBOM
    Invoke-Az rest --method put --url "https://management.azure.com${Id}?api-version=$ApiVersion" --body "@$f"
  } finally { Remove-Item $f -ErrorAction SilentlyContinue }
}

$cfg = Get-Content -Raw $ConfigPath | ConvertFrom-Json
$sub = $cfg.subscriptionId; $tenant = $cfg.tenantId
$null = Invoke-Az account set --subscription $sub
$sha = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("$sub/$ResourceGroup"))
$sfx = ([BitConverter]::ToString($sha) -replace '-').Substring(0, 6).ToLower()

$n = @{
  nsg = "nsg-dbx-$Prefix"; pip = "pip-nat-$Prefix"; nat = "nat-$Prefix"; vnet = "vnet-dbx-$Prefix"
  hostSubnet = 'snet-dbx-host'; containerSubnet = 'snet-dbx-container'; peSubnet = 'snet-pe'
  dbx = "dbx-$Prefix"; managedRg = "$ResourceGroup-dbx-managed"; storage = "st$Prefix$sfx"; container = 'uc-data'
  connector = "ac-dbx-$Prefix"; kv = "kv-$Prefix-$sfx"; zone = 'privatelink.azuredatabricks.net'
  pe = 'pe-dbx-ui-api-frontend'; app = 'sp-fabric-dbx-mirror'; secret = 'spn-fabric-dbx'
  credential = "sc_$Prefix"; extLocation = "el_${Prefix}_uc"; warehouse = "wh-$Prefix"
}
$rgId = "/subscriptions/$sub/resourceGroups/$ResourceGroup"

Step "Resource group $ResourceGroup ($Location)"
$null = Invoke-Az group create -n $ResourceGroup -l $Location --tags purpose=fabric-dbx-mirror-test

Step 'NSG + NAT gateway (Databricks egress; new subnets have no default outbound access)'
if (-not (Test-Az network nsg show -g $ResourceGroup -n $n.nsg)) { $null = Invoke-Az network nsg create -g $ResourceGroup -n $n.nsg -l $Location }
if (-not (Test-Az network public-ip show -g $ResourceGroup -n $n.pip)) {
  $null = Invoke-Az network public-ip create -g $ResourceGroup -n $n.pip -l $Location --sku Standard --allocation-method Static
}
if (-not (Test-Az network nat gateway show -g $ResourceGroup -n $n.nat)) {
  $null = Invoke-Az network nat gateway create -g $ResourceGroup -n $n.nat -l $Location --public-ip-addresses $n.pip --idle-timeout 10
}

Step "VNet $($n.vnet) $VnetPrefix"
if (-not (Test-Az network vnet show -g $ResourceGroup -n $n.vnet)) {
  $null = Invoke-Az network vnet create -g $ResourceGroup -n $n.vnet -l $Location --address-prefixes $VnetPrefix
}
foreach ($s in @(@($n.hostSubnet, $HostSubnetPrefix), @($n.containerSubnet, $ContainerSubnetPrefix))) {
  if (-not (Test-Az network vnet subnet show -g $ResourceGroup --vnet-name $n.vnet -n $s[0])) {
    $null = Invoke-Az network vnet subnet create -g $ResourceGroup --vnet-name $n.vnet -n $s[0] --address-prefixes $s[1] `
      --delegations Microsoft.Databricks/workspaces --network-security-group $n.nsg --nat-gateway $n.nat --service-endpoints Microsoft.Storage
  }
}
if (-not (Test-Az network vnet subnet show -g $ResourceGroup --vnet-name $n.vnet -n $n.peSubnet)) {
  $null = Invoke-Az network vnet subnet create -g $ResourceGroup --vnet-name $n.vnet -n $n.peSubnet --address-prefixes $PeSubnetPrefix `
    --private-endpoint-network-policies Disabled
}
$vnetId = "$rgId/providers/Microsoft.Network/virtualNetworks/$($n.vnet)"

Step "ADLS Gen2 $($n.storage) (firewall default Deny)"
if (-not (Test-Az storage account show -g $ResourceGroup -n $n.storage)) {
  $null = Invoke-Az storage account create -g $ResourceGroup -n $n.storage -l $Location --sku Standard_LRS --kind StorageV2 `
    --hns true --min-tls-version TLS1_2 --allow-blob-public-access false --allow-shared-key-access false `
    --default-action Deny --bypass None
}
$st = Invoke-Az storage account show -g $ResourceGroup -n $n.storage
# The tenant's MCAPS governance policy (Modify) forces publicNetworkAccess=Disabled, which turns off resource instance
# rules and trusted workspace access. Its documented opt-out is the SecurityControl=Ignore tag; the firewall stays default Deny.
if ($st.publicNetworkAccess -ne 'Enabled') {
  $null = Invoke-Az storage account update -g $ResourceGroup -n $n.storage --tags SecurityControl=Ignore purpose=fabric-dbx-mirror-test `
    --public-network-access Enabled --default-action Deny --bypass None
  $st = Invoke-Az storage account show -g $ResourceGroup -n $n.storage
  if ($st.publicNetworkAccess -ne 'Enabled') { throw "Storage publicNetworkAccess is still '$($st.publicNetworkAccess)' (blocked by policy?)" }
}
# Bypass must be None: with AzureServices, Fabric reads the data even without the resource instance rule (verified), so
# trusted workspace access would be untested. Databricks reaches storage via the access connector rule and the VNet rules.
if ("$($st.networkRuleSet.bypass)" -ne 'None') {
  $null = Invoke-Az storage account update -g $ResourceGroup -n $n.storage --bypass None
  $st = Invoke-Az storage account show -g $ResourceGroup -n $n.storage
}
$existingSubnets = @($st.networkRuleSet.virtualNetworkRules | Where-Object { $_ } | ForEach-Object { $_.virtualNetworkResourceId.ToLower() })
foreach ($s in $n.hostSubnet, $n.containerSubnet) {
  $sid = "$vnetId/subnets/$s"
  if ($sid.ToLower() -notin $existingSubnets) { $null = Invoke-Az storage account network-rule add -g $ResourceGroup --account-name $n.storage --subnet $sid }
}
if (-not (Invoke-Az storage container-rm exists --storage-account $n.storage -g $ResourceGroup -n $n.container).exists) {
  $null = Invoke-Az storage container-rm create --storage-account $n.storage -g $ResourceGroup -n $n.container
}

Step "UC access connector $($n.connector)"
$acId = "$rgId/providers/Microsoft.Databricks/accessConnectors/$($n.connector)"
$ac = Invoke-ArmPut $acId '2023-05-01' @{ location = $Location; identity = @{ type = 'SystemAssigned' }; properties = @{} }
$acPrincipal = $ac.identity.principalId
if (-not @(Invoke-Az role assignment list --scope $st.id --role 'Storage Blob Data Contributor' | Where-Object { $_.principalId -eq $acPrincipal }).Count) {
  for ($i = 1; $i -le 12; $i++) {   # a new managed identity can take a few minutes to be visible to RBAC
    try {
      $null = Invoke-Az role assignment create --assignee-object-id $acPrincipal --assignee-principal-type ServicePrincipal `
        --role 'Storage Blob Data Contributor' --scope $st.id
      break
    } catch { if ($i -eq 12 -or "$_" -notmatch 'PrincipalNotFound|does not exist') { throw }; Start-Sleep 15 }
  }
}
if (-not @($st.networkRuleSet.resourceAccessRules | Where-Object { $_ -and $_.resourceId -eq $acId }).Count) {
  $null = Invoke-Az storage account network-rule add -g $ResourceGroup --account-name $n.storage --resource-id $acId --tenant-id $tenant
}

Step "Databricks workspace $($n.dbx) (Premium, VNet-injected; can take 10+ min)"
$dbxId = "$rgId/providers/Microsoft.Databricks/workspaces/$($n.dbx)"
$wsUrl = "https://management.azure.com${dbxId}?api-version=2024-05-01"
if (-not (Test-Az rest --method get --url $wsUrl)) {
  $null = Invoke-ArmPut $dbxId '2024-05-01' @{
    location = $Location; sku = @{ name = 'premium' }
    properties = @{
      managedResourceGroupId = "/subscriptions/$sub/resourceGroups/$($n.managedRg)"
      publicNetworkAccess = 'Enabled'; requiredNsgRules = 'AllRules'
      parameters = @{
        customVirtualNetworkId = @{ value = $vnetId }
        customPublicSubnetName = @{ value = $n.hostSubnet }
        customPrivateSubnetName = @{ value = $n.containerSubnet }
        enableNoPublicIp = @{ value = $true }
      }
    }
  }
}
$deadline = (Get-Date).AddMinutes(40)
do {
  $ws = Invoke-Az rest --method get --url $wsUrl
  $ps = $ws.properties.provisioningState
  if ($ps -eq 'Failed') { throw 'Databricks workspace provisioning failed' }
  if ($ps -ne 'Succeeded') { Write-Host "   provisioningState=$ps"; Start-Sleep 30 }
} while ($ps -ne 'Succeeded' -and (Get-Date) -lt $deadline)
if ($ps -ne 'Succeeded') { throw 'Timed out waiting for the Databricks workspace' }
$dbxUrl = "https://$($ws.properties.workspaceUrl)"

Step "Private DNS zone + front-end private endpoint $($n.pe)"
if (-not (Test-Az network private-dns zone show -g $ResourceGroup -n $n.zone)) { $null = Invoke-Az network private-dns zone create -g $ResourceGroup -n $n.zone }
if (-not (Test-Az network private-endpoint show -g $ResourceGroup -n $n.pe)) {
  $null = Invoke-Az network private-endpoint create -g $ResourceGroup -n $n.pe -l $Location --vnet-name $n.vnet --subnet $n.peSubnet `
    --private-connection-resource-id $dbxId --group-id databricks_ui_api --connection-name "$($n.pe)-conn"
}
# 'dns-zone-group show' returns {} with exit 0 when the group is missing, so check the list instead.
if (-not @(Invoke-Az network private-endpoint dns-zone-group list -g $ResourceGroup --endpoint-name $n.pe | Where-Object name -eq 'default').Count) {
  $null = Invoke-Az network private-endpoint dns-zone-group create -g $ResourceGroup --endpoint-name $n.pe -n default `
    --private-dns-zone "$rgId/providers/Microsoft.Network/privateDnsZones/$($n.zone)" --zone-name databricks
}

Step "Key Vault $($n.kv) + test service principal $($n.app)"
if (-not (Test-Az keyvault show -g $ResourceGroup -n $n.kv)) {
  $null = Invoke-Az keyvault create -g $ResourceGroup -n $n.kv -l $Location --enable-rbac-authorization true
}
$kv = Invoke-Az keyvault show -g $ResourceGroup -n $n.kv
# Same governance policy as storage: opt out by tag, then allow only this machine's IP.
if (-not $ClientIp) { $ClientIp = "$(Invoke-RestMethod https://api.ipify.org -TimeoutSec 15)".Trim() }
if ($kv.properties.publicNetworkAccess -ne 'Enabled') {
  $null = Invoke-Az resource tag --ids $kv.id --tags SecurityControl=Ignore purpose=fabric-dbx-mirror-test
  $null = Invoke-Az keyvault update -g $ResourceGroup -n $n.kv --public-network-access Enabled --default-action Deny --bypass AzureServices
}
$kv = Invoke-Az keyvault show -g $ResourceGroup -n $n.kv
$acls = $kv.properties.PSObject.Properties['networkAcls']?.Value
$ipRules = if ($acls -and $acls.PSObject.Properties['ipRules']) { @($acls.ipRules) } else { @() }
if (-not @($ipRules | Where-Object { $_ -and $_.value -in $ClientIp, "$ClientIp/32" }).Count) {
  $null = Invoke-Az keyvault network-rule add -g $ResourceGroup -n $n.kv --ip-address "$ClientIp/32"
}
$kv = Invoke-Az keyvault show -g $ResourceGroup -n $n.kv
$me = Invoke-Az ad signed-in-user show
if (-not @(Invoke-Az role assignment list --scope $kv.id --role 'Key Vault Secrets Officer' | Where-Object { $_.principalId -eq $me.id }).Count) {
  $null = Invoke-Az role assignment create --assignee-object-id $me.id --assignee-principal-type User --role 'Key Vault Secrets Officer' --scope $kv.id
}
$app = @(Invoke-Az ad app list --display-name $n.app) | Select-Object -First 1
if (-not $app) { $app = Invoke-Az ad app create --display-name $n.app --sign-in-audience AzureADMyOrg }
if (-not (Test-Az ad sp show --id $app.appId)) { $null = Invoke-Az ad sp create --id $app.appId }
$secretUri = "$($kv.properties.vaultUri.TrimEnd('/'))/secrets/$($n.secret)"
$haveSecret = $false
for ($i = 1; $i -le 20; $i++) {   # RBAC propagation on a new vault can take a few minutes
  & az keyvault secret show --vault-name $n.kv -n $n.secret --only-show-errors -o none 2>$null
  if ($LASTEXITCODE -eq 0) { $haveSecret = $true; break }
  $e = & az keyvault secret show --vault-name $n.kv -n $n.secret --only-show-errors -o none 2>&1
  if ("$e" -match 'SecretNotFound|not found') { break }
  if ($i -eq 20) { throw "Can't read Key Vault $($n.kv): $e" }
  Start-Sleep 15
}
if (-not $haveSecret) {
  $tmp = [IO.Path]::GetTempFileName()
  try {
    [IO.File]::WriteAllText($tmp, (Invoke-Az ad app credential reset --id $app.appId --append --display-name fabric-dbx-mirror-test --years 1).password)
    for ($i = 1; $i -le 20; $i++) {
      try { $null = Invoke-Az keyvault secret set --vault-name $n.kv -n $n.secret --file $tmp --encoding utf-8; break }
      catch { if ($i -eq 20 -or "$_" -notmatch 'Forbidden|not authorized') { throw }; Start-Sleep 15 }
    }
  } finally { Remove-Item $tmp -ErrorAction SilentlyContinue }
}

Step "Databricks: SPN, storage credential, external location, SQL warehouse ($dbxUrl)"
function Invoke-Dbx([string]$Method, [string]$Path, $Body) {
  $tok = (Invoke-Az account get-access-token --resource 2ff814a6-3304-4ab8-85cb-cd0e6f879c1d).accessToken
  $p = @{ Method = $Method; Uri = "$dbxUrl/$Path"; Headers = @{ Authorization = "Bearer $tok" }; ContentType = 'application/json'; SkipHttpErrorCheck = $true; StatusCodeVariable = 'sc' }
  if ($null -ne $Body) { $p.Body = $Body | ConvertTo-Json -Depth 20 }
  $r = Invoke-RestMethod @p
  [pscustomobject]@{ Status = [int]$sc; Body = $r }
}
for ($i = 1; $i -le 20; $i++) {   # a new workspace can return 401/403 for a few minutes
  $assign = Invoke-Dbx GET 'api/2.1/unity-catalog/current-metastore-assignment'
  if ($assign.Status -notin 401, 403, 503) { break }; Start-Sleep 30
}
if ($assign.Status -ne 200) {
  throw "No Unity Catalog metastore is assigned to $($n.dbx) ($($assign.Status)). Assign the $Location metastore in the Databricks account console, then re-run."
}
Write-Host "   metastore $($assign.Body.metastore_id)"

$spList = Invoke-Dbx GET "api/2.0/preview/scim/v2/ServicePrincipals?filter=applicationId%20eq%20%22$($app.appId)%22"
if (-not $spList.Body.PSObject.Properties['Resources'] -or -not $spList.Body.Resources) {
  $r = Invoke-Dbx POST 'api/2.0/preview/scim/v2/ServicePrincipals' @{
    schemas = @('urn:ietf:params:scim:schemas:core:2.0:ServicePrincipal'); applicationId = $app.appId; displayName = $n.app
    entitlements = @(@{ value = 'workspace-access' }, @{ value = 'databricks-sql-access' })
  }
  if ($r.Status -notin 200, 201, 409) { throw "Adding SPN to the workspace failed ($($r.Status)): $($r.Body | ConvertTo-Json -Compress)" }
}

if ((Invoke-Dbx GET "api/2.1/unity-catalog/storage-credentials/$($n.credential)").Status -eq 404) {
  $r = Invoke-Dbx POST 'api/2.1/unity-catalog/storage-credentials' @{ name = $n.credential; azure_managed_identity = @{ access_connector_id = $acId }; comment = 'fabric-dbx-mirror-test' }
  if ($r.Status -ne 200) { throw "Storage credential failed ($($r.Status)): $($r.Body | ConvertTo-Json -Compress)" }
}
$extUrl = "abfss://$($n.container)@$($n.storage).dfs.core.windows.net/"
if ((Invoke-Dbx GET "api/2.1/unity-catalog/external-locations/$($n.extLocation)").Status -eq 404) {
  for ($i = 1; $i -le 12; $i++) {   # role assignment / firewall rule propagation
    $r = Invoke-Dbx POST 'api/2.1/unity-catalog/external-locations' @{ name = $n.extLocation; url = $extUrl; credential_name = $n.credential; comment = 'fabric-dbx-mirror-test' }
    if ($r.Status -eq 200) { break }
    if ($i -eq 12) { throw "External location failed ($($r.Status)): $($r.Body | ConvertTo-Json -Compress)" }
    Write-Host "   external location not ready ($($r.Status)); retrying"; Start-Sleep 30
  }
}

$wh = @((Invoke-Dbx GET 'api/2.0/sql/warehouses').Body.warehouses) | Where-Object { $_ -and $_.name -eq $n.warehouse } | Select-Object -First 1
if (-not $wh) {
  $r = Invoke-Dbx POST 'api/2.0/sql/warehouses' @{
    name = $n.warehouse; cluster_size = '2X-Small'; min_num_clusters = 1; max_num_clusters = 1; auto_stop_mins = 10
    warehouse_type = 'PRO'; enable_serverless_compute = $false; enable_photon = $true
  }
  if ($r.Status -ne 200) { throw "SQL warehouse failed ($($r.Status)): $($r.Body | ConvertTo-Json -Compress)" }
  $whId = $r.Body.id
} else { $whId = $wh.id }

Step "Writing $ConfigPath"
$cfg.location = $Location
$cfg.network.resourceGroup = $ResourceGroup
$cfg.network.spokeVnetName = $n.vnet
$cfg.network.gatewaySubnetPrefix = $GatewaySubnetPrefix
$cfg.network.privateDnsZoneResourceGroup = $ResourceGroup
$cfg.network.privateDnsZoneName = $n.zone
$cfg.network.frontEndPrivateEndpointName = $n.pe
$cfg.network.frontEndPrivateEndpointResourceGroup = $ResourceGroup
$cfg.databricks.workspaceResourceId = $dbxId
$cfg.databricks.workspaceUrl = $dbxUrl
$cfg.databricks.sqlWarehouseId = $whId
$cfg.databricks.externalLocationUrl = "$extUrl$($cfg.storage.folderPath)"
$cfg.storage.resourceGroup = $ResourceGroup
$cfg.storage.accountName = $n.storage
$cfg.storage.container = $n.container
$cfg.fabric.capacityDisplayName = $CapacityName
$cfg.identity.spnClientId = $app.appId
$cfg.identity.spnSecretKeyVaultUri = $secretUri
$cfg | ConvertTo-Json -Depth 10 | Set-Content -Path $ConfigPath -Encoding utf8NoBOM

Write-Host "Done. Workspace: $dbxUrl  Storage: $($n.storage)  SPN: $($app.appId)" -ForegroundColor Green
