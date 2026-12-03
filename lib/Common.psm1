Set-StrictMode -Version 3.0

$script:ProjectRoot = Split-Path -Parent $PSScriptRoot
$script:DatabricksResource = '2ff814a6-3304-4ab8-85cb-cd0e6f879c1d'
$script:AllowedSleepMinutes = 30, 60, 90, 120, 150, 240, 360, 480, 720, 1440
$script:LogFile = $null

# Autoload picks the first copy on PSModulePath, which can be an old Az module (e.g. Az.Network 4.x breaks on .NET 8).
# Load the highest installed version of each module the phases use, Az.Accounts first.
foreach ($m in 'Az.Accounts', 'Az.Resources', 'Az.Network', 'Az.PrivateDns', 'Az.Storage', 'Az.KeyVault') {
  if (Get-Module $m) { continue }
  $best = Get-Module $m -ListAvailable | Sort-Object Version -Descending | Select-Object -First 1
  if ($best) { Import-Module $best.Path -Global -WarningAction SilentlyContinue -Verbose:$false }
}

#region Paths, config, logging

function Get-ProjectPath {
  param([Parameter(Mandatory)][string]$Child)
  Join-Path $script:ProjectRoot $Child
}

function Get-TestConfig {
  <# Loads config/env.json (or -Path) and validates it. Throws listing every problem at once. #>
  [CmdletBinding()]
  param([string]$Path, [switch]$AllowPlaceholders)
  if (-not $Path) { $Path = Get-ProjectPath 'config/env.json' }
  if (-not (Test-Path $Path)) { throw "Config not found: $Path (copy config/env.sample.json to config/env.json)" }
  $cfg = Get-Content -Raw $Path | ConvertFrom-Json
  $problems = Test-TestConfig -Config $cfg -AllowPlaceholders:$AllowPlaceholders
  if ($problems) { throw "Invalid config ${Path}:`n - $($problems -join "`n - ")" }
  $cfg
}

function Get-ConfigValue {
  <# Reads an optional dotted property ('fabric.dbxConnectionType'); returns $Default when absent/null. #>
  param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Name, $Default = $null)
  $node = $Config
  foreach ($part in $Name.Split('.')) {
    if ($null -eq $node -or -not $node.PSObject.Properties[$part]) { return $Default }
    $node = $node.$part
  }
  if ($null -eq $node) { $Default } else { $node }
}

function Test-TestConfig {
  [CmdletBinding()]
  param([Parameter(Mandatory)]$Config, [switch]$AllowPlaceholders)
  $problems = [System.Collections.Generic.List[string]]::new()
  $required = @(
    'tenantId', 'subscriptionId', 'location',
    'network.resourceGroup', 'network.spokeVnetName', 'network.gatewaySubnetName', 'network.gatewaySubnetPrefix',
    'network.privateDnsZoneResourceGroup', 'network.privateDnsZoneName', 'network.frontEndPrivateEndpointName',
    'databricks.workspaceResourceId', 'databricks.workspaceUrl', 'databricks.sqlWarehouseId',
    'databricks.catalogName', 'databricks.schemaName', 'databricks.externalLocationUrl',
    'storage.resourceGroup', 'storage.accountName', 'storage.container', 'storage.folderPath',
    'fabric.capacityDisplayName', 'fabric.workspaceName', 'fabric.gatewayName', 'fabric.gatewayMinMembers',
    'fabric.gatewayMaxMembers', 'fabric.gatewaySleepMinutes', 'fabric.dbxConnectionName',
    'fabric.adlsConnectionName', 'fabric.mirrorName',
    'identity.spnClientId', 'identity.spnSecretKeyVaultUri'
  )
  foreach ($r in $required) {
    $v = Get-ConfigValue -Config $Config -Name $r
    if ($null -eq $v -or "$v" -eq '') { $problems.Add("missing '$r'"); continue }
    if (-not $AllowPlaceholders -and "$v" -match '<[^>]+>|10\.[xy]\.') { $problems.Add("'$r' still has a placeholder value '$v'") }
  }
  if ($problems.Count) { return $problems.ToArray() }

  $guid = '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$'
  foreach ($g in 'tenantId', 'subscriptionId', 'identity.spnClientId') {
    if ((Get-ConfigValue $Config $g) -notmatch $guid -and -not $AllowPlaceholders) { $problems.Add("'$g' must be a GUID") }
  }
  $f = $Config.fabric
  if ([int]$f.gatewaySleepMinutes -notin $script:AllowedSleepMinutes) {
    $problems.Add("fabric.gatewaySleepMinutes must be one of $($script:AllowedSleepMinutes -join ', ')")
  }
  $min = [int]$f.gatewayMinMembers; $max = [int]$f.gatewayMaxMembers
  if ($min -lt 1 -or $max -gt 11 -or $min -gt $max) { $problems.Add('fabric.gatewayMinMembers/MaxMembers must satisfy 1 <= min <= max <= 11') }
  if ($Config.network.gatewaySubnetName -in 'GatewaySubnet', 'AzureBastionSubnet', 'AzureFirewallSubnet') {
    $problems.Add("network.gatewaySubnetName can't be '$($Config.network.gatewaySubnetName)'")
  }
  if ($Config.network.gatewaySubnetPrefix -match ':') { $problems.Add('network.gatewaySubnetPrefix must be IPv4 (no IPv6 on the gateway subnet)') }
  elseif (-not $AllowPlaceholders -and $Config.network.gatewaySubnetPrefix -notmatch '^\d{1,3}(\.\d{1,3}){3}/(\d|[12]\d|3[0-2])$') {
    $problems.Add('network.gatewaySubnetPrefix must be an IPv4 CIDR')
  }
  foreach ($id in 'databricks.catalogName', 'databricks.schemaName') {
    if ((Get-ConfigValue $Config $id) -notmatch '^[A-Za-z0-9_]+$') { $problems.Add("'$id' must match ^[A-Za-z0-9_]+$ (it is used in SQL)") }
  }
  if ($Config.databricks.workspaceUrl -notmatch '^https://[^/]+\.azuredatabricks\.net/?$' -and -not $AllowPlaceholders) {
    $problems.Add('databricks.workspaceUrl must look like https://adb-<id>.<n>.azuredatabricks.net')
  }
  if ($Config.databricks.externalLocationUrl -notmatch "^abfss://[^'``]+$") { $problems.Add('databricks.externalLocationUrl must be an abfss:// URL without quotes') }
  elseif (-not $AllowPlaceholders -and $Config.databricks.externalLocationUrl -notmatch "@$([regex]::Escape($Config.storage.accountName))\.dfs\.core\.windows\.net") {
    $problems.Add('databricks.externalLocationUrl must point at storage.accountName (one storage account per catalog)')
  }
  if ($Config.identity.spnSecretKeyVaultUri -notmatch '^https://[^.]+\.vault\.azure\.net/secrets/[^/]+') {
    $problems.Add('identity.spnSecretKeyVaultUri must be https://<vault>.vault.azure.net/secrets/<name>[/<version>]')
  }
  $mode = Get-ConfigValue $Config 'storage.accessMode' 'Rbac'
  if ($mode -notin 'Rbac', 'Acl') { $problems.Add("storage.accessMode must be 'Rbac' or 'Acl'") }
  $problems.ToArray()
}

function Write-Log {
  [CmdletBinding()]
  param([Parameter(Mandatory, Position = 0)][string]$Message, [ValidateSet('Info', 'Warn', 'Error', 'Pass', 'Fail')][string]$Level = 'Info')
  if (-not $script:LogFile) {
    $dir = Get-ProjectPath 'logs'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $script:LogFile = Join-Path $dir ("run-{0:yyyyMMdd}.log" -f (Get-Date))
  }
  $line = '{0:u} [{1}] {2}' -f (Get-Date), $Level.ToUpper(), $Message
  Add-Content -Path $script:LogFile -Value $line
  $color = @{ Info = 'Gray'; Warn = 'Yellow'; Error = 'Red'; Pass = 'Green'; Fail = 'Red' }[$Level]
  Write-Host $line -ForegroundColor $color
}

function Invoke-Phase {
  <# Runs a phase body; logs and exits non-zero on failure (scripts are run as child processes). #>
  param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Body)
  Write-Log "=== ${Name}: start"
  try {
    & $Body
    Write-Log "=== ${Name}: done" -Level Pass
  } catch {
    Write-Log "=== ${Name}: FAILED: $($_.Exception.Message)" -Level Error
    if ($_.ScriptStackTrace) { Write-Log $_.ScriptStackTrace -Level Error }
    exit 1
  }
}

#endregion

#region State (state/state.json, cross-process lock)

function Get-StatePath { Get-ProjectPath 'state/state.json' }

function Use-StateLock {
  param([Parameter(Mandatory)][scriptblock]$Script)
  $mutex = [System.Threading.Mutex]::new($false, 'fabric-dbx-mirror-test-state')
  $acquired = $false
  try {
    try { $acquired = $mutex.WaitOne([TimeSpan]::FromMinutes(1)) } catch [System.Threading.AbandonedMutexException] { $acquired = $true }
    if (-not $acquired) { throw 'Timed out waiting for the state file lock' }
    & $Script
  } finally {
    if ($acquired) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
  }
}

function Read-StateFile {
  $p = Get-StatePath
  if (Test-Path $p) {
    $raw = Get-Content -Raw $p
    if ($raw.Trim()) { return ($raw | ConvertFrom-Json -AsHashtable) }
  }
  @{ values = @{}; resources = @{} }
}

function Write-StateFile {
  param([Parameter(Mandatory)][hashtable]$State)
  $p = Get-StatePath
  New-Item -ItemType Directory -Force -Path (Split-Path $p) | Out-Null
  $tmp = "$p.tmp"
  $State | ConvertTo-Json -Depth 20 | Set-Content -Path $tmp -Encoding utf8
  Move-Item -Force $tmp $p
}

function Get-State { Use-StateLock { Read-StateFile } }

function Get-StateValue {
  param([Parameter(Mandatory)][string]$Key, [switch]$Required)
  $s = Get-State
  $v = if ($s.values.ContainsKey($Key)) { $s.values[$Key] } else { $null }
  if ($Required -and ($null -eq $v -or "$v" -eq '')) { throw "State value '$Key' missing; run the phase that produces it first." }
  $v
}

function Set-StateValue {
  param([Parameter(Mandatory)][string]$Key, $Value)
  Use-StateLock {
    $s = Read-StateFile
    $s.values[$Key] = $Value
    Write-StateFile $s
  }
}

function Get-StateResource {
  param([Parameter(Mandatory)][string]$Name)
  $s = Get-State
  if ($s.resources.ContainsKey($Name)) { $s.resources[$Name] } else { $null }
}

function Set-StateResource {
  <#
    Records a resource. 'created' is sticky: once a run created it, a later run that merely finds it
    keeps created = $true, so teardown still removes it.
  #>
  param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Id, [bool]$Created = $false, [hashtable]$Extra = @{})
  Use-StateLock {
    $s = Read-StateFile
    $prev = if ($s.resources.ContainsKey($Name)) { $s.resources[$Name] } else { $null }
    $wasCreated = $prev -and $prev['created'] -and $prev['id'] -eq $Id
    $entry = @{ id = $Id; created = [bool]($Created -or $wasCreated); updated = (Get-Date).ToString('o') }
    foreach ($k in $Extra.Keys) { $entry[$k] = $Extra[$k] }
    $s.resources[$Name] = $entry
    Write-StateFile $s
  }
}

function Remove-StateResource {
  param([Parameter(Mandatory)][string]$Name)
  Use-StateLock {
    $s = Read-StateFile
    [void]$s.resources.Remove($Name)
    Write-StateFile $s
  }
}

#endregion

#region Azure helpers

function Test-AzCliAuth { $env:FABRIC_DBX_AUTH -eq 'AzCli' }

function Get-AzCliToken {
  param([Parameter(Mandatory)][string]$ResourceUrl, [string]$TenantId)
  $a = @('account', 'get-access-token', '--resource', $ResourceUrl, '--query', 'accessToken', '-o', 'tsv', '--only-show-errors')
  if ($TenantId) { $a += '--tenant', $TenantId }
  $t = & az @a 2>$null
  if ($LASTEXITCODE -or -not $t) { throw "az account get-access-token --resource $ResourceUrl failed. Run 'az login'." }
  "$t".Trim()
}

function Connect-AzFromCli {
  <# Connects Az PowerShell with Azure CLI tokens (ARM, MS Graph, Key Vault). Tokens last ~1 h, so every phase process reconnects. #>
  param([Parameter(Mandatory)]$Config)
  $upn = (& az account show --query user.name -o tsv --only-show-errors 2>$null)
  if ($LASTEXITCODE -or -not $upn) { throw "Azure CLI is not signed in. Run 'az login --tenant $($Config.tenantId)'." }
  # Process scope only: an autosaved user context with the same account id would otherwise win over the token login
  $null = Disable-AzContextAutosave -Scope Process
  Clear-AzContext -Scope Process -Force
  $null = Connect-AzAccount -AccessToken (Get-AzCliToken 'https://management.azure.com/' $Config.tenantId) `
    -MicrosoftGraphAccessToken (Get-AzCliToken 'https://graph.microsoft.com/' $Config.tenantId) `
    -KeyVaultAccessToken (Get-AzCliToken 'https://vault.azure.net' $Config.tenantId) `
    -AccountId "$upn".Trim() -Tenant $Config.tenantId -Subscription $Config.subscriptionId -Scope Process
}

function Get-PlainAccessToken {
  param([Parameter(Mandatory)][string]$ResourceUrl)
  if (Test-AzCliAuth) { return Get-AzCliToken $ResourceUrl }
  $t = Get-AzAccessToken -ResourceUrl $ResourceUrl
  if ($t.Token -is [securestring]) { return ($t.Token | ConvertFrom-SecureString -AsPlainText) }
  $t.Token
}

function Assert-AzContext {
  param([Parameter(Mandatory)]$Config)
  if (Test-AzCliAuth) { Connect-AzFromCli -Config $Config }
  $ctx = Get-AzContext
  if (-not $ctx) { throw 'No Az context. Run scripts/00-Prereqs.ps1 first (or Connect-AzAccount).' }
  if ($ctx.Tenant.Id -ne $Config.tenantId) { throw "Az context tenant $($ctx.Tenant.Id) != config tenant $($Config.tenantId)" }
  if ($ctx.Subscription.Id -ne $Config.subscriptionId) { $null = Set-AzContext -Subscription $Config.subscriptionId -Tenant $Config.tenantId }
}

function ConvertFrom-KeyVaultSecretUri {
  param([Parameter(Mandatory)][string]$Uri)
  if ($Uri -notmatch '^https://(?<vault>[^.]+)\.vault\.azure\.net/secrets/(?<name>[^/]+)(/(?<version>[^/]+))?/?$') {
    throw "Not a Key Vault secret URI: $Uri"
  }
  [pscustomobject]@{ VaultName = $Matches.vault; Name = $Matches.name; Version = $Matches['version'] }
}

function Get-KeyVaultSecretPlain {
  <# Returns the secret value. Never log the return value. #>
  param([Parameter(Mandatory)][string]$Uri)
  $s = ConvertFrom-KeyVaultSecretUri $Uri
  $p = @{ VaultName = $s.VaultName; Name = $s.Name }
  if ($s.Version) { $p.Version = $s.Version }
  $secret = Get-AzKeyVaultSecret @p
  if (-not $secret) { throw "Secret $($s.Name) not found in vault $($s.VaultName)" }
  $secret.SecretValue | ConvertFrom-SecureString -AsPlainText
}

function Get-NormalizedLocation { param([string]$Location) ($Location -replace '\s', '').ToLowerInvariant() }

function Get-WorkspaceHost {
  param([Parameter(Mandatory)][string]$WorkspaceUrl)
  ([uri]$WorkspaceUrl).Host.ToLowerInvariant()
}

function Get-FrontEndPrivateEndpointInfo {
  <# Derives the front-end PE private IP and subnet prefix(es) from the PE and its NIC (never from config). #>
  param([Parameter(Mandatory)]$Config)
  $rg = Get-ConfigValue $Config 'network.frontEndPrivateEndpointResourceGroup' $Config.network.resourceGroup
  $pe = Get-AzPrivateEndpoint -Name $Config.network.frontEndPrivateEndpointName -ResourceGroupName $rg
  if (-not $pe) { throw "Private endpoint $($Config.network.frontEndPrivateEndpointName) not found in $rg" }
  $wsHost = Get-WorkspaceHost $Config.databricks.workspaceUrl

  $ip = $null
  foreach ($d in @($pe.CustomDnsConfigs)) {
    if ($d -and $d.Fqdn -and $d.Fqdn.ToLowerInvariant() -eq $wsHost) { $ip = @($d.IpAddresses)[0] }
  }
  $nic = Get-AzNetworkInterface -ResourceId @($pe.NetworkInterfaces)[0].Id
  if (-not $ip) {
    foreach ($c in @($nic.IpConfigurations)) {
      $fq = $null
      if ($c.PSObject.Properties['PrivateLinkConnectionProperties'] -and $c.PrivateLinkConnectionProperties) {
        $fq = @($c.PrivateLinkConnectionProperties.Fqdns)
      }
      if ($fq -and ($fq | Where-Object { $_ -and $_.ToLowerInvariant() -eq $wsHost })) { $ip = $c.PrivateIpAddress }
    }
  }
  if (-not $ip) { $ip = @($nic.IpConfigurations)[0].PrivateIpAddress }

  $subnet = Get-AzVirtualNetworkSubnetConfig -ResourceId $pe.Subnet.Id
  [pscustomobject]@{
    PrivateEndpointId = $pe.Id
    PrivateIp         = $ip
    SubnetId          = $pe.Subnet.Id
    SubnetPrefixes    = @($subnet.AddressPrefix)
    WorkspaceHost     = $wsHost
  }
}

function Test-PrivateIPv4 {
  param([Parameter(Mandatory)][string]$Address)
  $ip = $null
  if (-not [System.Net.IPAddress]::TryParse($Address, [ref]$ip) -or $ip.AddressFamily -ne 'InterNetwork') { return $false }
  $b = $ip.GetAddressBytes()
  ($b[0] -eq 10) -or ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31) -or ($b[0] -eq 192 -and $b[1] -eq 168)
}

function Assert-InsideNetwork {
  <# Scripts with -InsideNetwork call the Databricks workspace URL; refuse to run unless it resolves privately. #>
  param([Parameter(Mandatory)]$Config)
  $wsHost = Get-WorkspaceHost $Config.databricks.workspaceUrl
  try { $addrs = [System.Net.Dns]::GetHostAddresses($wsHost) | ForEach-Object IPAddressToString }
  catch { throw "Can't resolve $wsHost from this machine: $($_.Exception.Message)" }
  $public = @($addrs | Where-Object { -not (Test-PrivateIPv4 $_) })
  if (-not $addrs -or $public.Count) {
    $msg = "$wsHost resolves to $($addrs -join ', ') (not private)"
    # Set by Invoke-All -AllowPublicAccess: the workspace allows public access, so a non-VNet runner can do the UC steps.
    if ($env:FABRIC_DBX_ALLOW_PUBLIC -eq '1') { Write-Log "$msg; continuing because public access is allowed" -Level Warn; return }
    throw "$msg. Run this step on a VNet-connected runner."
  }
  Write-Log "$wsHost resolves privately to $($addrs -join ', ')"
}

function Invoke-WithRetry {
  <#
    Runs $Script until it succeeds or $TimeoutMinutes elapse. $RetryOn receives the ErrorRecord and
    returns $true to retry; anything else is rethrown immediately.
  #>
  param(
    [Parameter(Mandatory)][scriptblock]$Script,
    [scriptblock]$RetryOn = { $true },
    [int]$TimeoutMinutes = 10,
    [int]$InitialDelaySeconds = 15,
    [int]$MaxDelaySeconds = 120,
    [string]$Activity = 'operation'
  )
  $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
  $delay = $InitialDelaySeconds
  while ($true) {
    try { return (& $Script) }
    catch {
      $err = $_
      if (-not (& $RetryOn $err)) { throw }
      if ((Get-Date).AddSeconds($delay) -gt $deadline) { throw }
      Write-Log "$Activity failed ($($err.Exception.Message)); retrying in ${delay}s" -Level Warn
      Start-Sleep -Seconds $delay
      $delay = [math]::Min($MaxDelaySeconds, $delay * 2)
    }
  }
}

function Test-RoleCoverage {
  <#
    True when any assignment in $Assignments grants one of $RoleNames at $Scope or a parent scope.
    Assignments come from Get-AzRoleAssignment -ObjectId -ExpandPrincipalGroups.
  #>
  param([object[]]$Assignments, [Parameter(Mandatory)][string]$Scope, [Parameter(Mandatory)][string[]]$RoleNames)
  $target = $Scope.TrimEnd('/').ToLowerInvariant()
  foreach ($a in @($Assignments)) {
    if (-not $a) { continue }
    $s = "$($a.Scope)".TrimEnd('/').ToLowerInvariant()
    $covers = $s -eq '' -or $s -eq '/' -or $s -like '/providers/microsoft.management/managementgroups/*' -or
              $target -eq $s -or $target.StartsWith("$s/")
    if ($covers -and $a.RoleDefinitionName -in $RoleNames) { return $true }
  }
  $false
}

function Get-FabricWorkspaceResourceId {
  param([Parameter(Mandatory)][string]$WorkspaceId)
  "/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/Fabric/providers/Microsoft.Fabric/workspaces/$WorkspaceId"
}

#endregion

#region Databricks REST / SQL

function Invoke-DatabricksApi {
  param(
    [Parameter(Mandatory)]$Config,
    [ValidateSet('GET', 'POST', 'PATCH', 'PUT', 'DELETE')][string]$Method = 'GET',
    [Parameter(Mandatory)][string]$Path,
    $Body
  )
  $base = $Config.databricks.workspaceUrl.TrimEnd('/')
  $uri = "$base/$($Path.TrimStart('/'))"
  $json = if ($null -ne $Body) { $Body | ConvertTo-Json -Depth 20 } else { $null }
  for ($attempt = 1; $attempt -le 6; $attempt++) {
    $headers = @{ Authorization = "Bearer $(Get-PlainAccessToken -ResourceUrl $script:DatabricksResource)" }
    $resp = Invoke-WebRequest -Method $Method -Uri $uri -Headers $headers -Body $json -ContentType 'application/json' -SkipHttpErrorCheck
    $code = [int]$resp.StatusCode
    if ($code -ge 200 -and $code -lt 300) { return ($resp.Content ? ($resp.Content | ConvertFrom-Json) : $null) }
    if (($code -eq 429 -or $code -ge 500) -and $attempt -lt 6) { Start-Sleep -Seconds ([math]::Min(60, [math]::Pow(2, $attempt))); continue }
    $ex = [System.Exception]::new("Databricks API $Method $uri failed: $code $($resp.Content)")
    $ex.Data['StatusCode'] = $code
    throw $ex
  }
}

function ConvertFrom-DatabricksStatementResult {
  <# Turns a SQL Statement Execution API response (manifest + result.data_array) into objects. #>
  param([Parameter(Mandatory)]$Response)
  if (-not $Response.PSObject.Properties['manifest'] -or -not $Response.manifest) { return @() }
  # DDL statements return a manifest without schema.columns.
  $schema = $Response.manifest.PSObject.Properties['schema']?.Value
  if (-not $schema -or -not $schema.PSObject.Properties['columns']) { return @() }
  $cols = @($schema.columns | ForEach-Object name)
  $rows = @()
  if ($Response.PSObject.Properties['result'] -and $Response.result -and $Response.result.PSObject.Properties['data_array']) {
    $rows = $Response.result.data_array   # assigned directly: piping a single-row array would unroll it into cells
  }
  foreach ($r in @($rows)) {
    $o = [ordered]@{}
    for ($i = 0; $i -lt $cols.Count; $i++) { $o[$cols[$i]] = @($r)[$i] }
    [pscustomobject]$o
  }
}

function Invoke-DatabricksSql {
  param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Statement, [int]$TimeoutMinutes = 10)
  Write-Log "SQL: $Statement"
  $r = Invoke-DatabricksApi -Config $Config -Method POST -Path 'api/2.0/sql/statements' -Body @{
    warehouse_id    = $Config.databricks.sqlWarehouseId
    statement       = $Statement
    wait_timeout    = '30s'
    on_wait_timeout = 'CONTINUE'
    disposition     = 'INLINE'
    format          = 'JSON_ARRAY'
  }
  $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
  while ($r.status.state -in 'PENDING', 'RUNNING') {
    if ((Get-Date) -gt $deadline) { throw "SQL statement timed out: $Statement" }
    Start-Sleep -Seconds 5
    $r = Invoke-DatabricksApi -Config $Config -Path "api/2.0/sql/statements/$($r.statement_id)"
  }
  if ($r.status.state -ne 'SUCCEEDED') {
    $msg = if ($r.status.PSObject.Properties['error']) { $r.status.error.message } else { $r.status.state }
    throw "SQL statement $($r.status.state): $msg"
  }
  ConvertFrom-DatabricksStatementResult -Response $r
}

#endregion

#region Fabric connection type discovery

function Select-ConnectionCreationMethod {
  <#
    Picks a connection type + creation method from supportedConnectionTypes output.
    $TypePattern matches the type name; $Override (type/creationMethod) wins when set.
    Returns: Type, CreationMethod, Parameters (name list), RequiredParameters, CredentialTypes.
    Throws (with the discovered list) when nothing or more than one type matches.
  #>
  param(
    [Parameter(Mandatory)][object[]]$SupportedTypes,
    [Parameter(Mandatory)][string]$TypePattern,
    [Parameter(Mandatory)][string]$RequiredCredentialType,
    [string]$OverrideType,
    [string]$OverrideCreationMethod
  )
  $candidates = @(if ($OverrideType) { $SupportedTypes | Where-Object { $_.type -eq $OverrideType } }
                  else { $SupportedTypes | Where-Object { $_.type -match $TypePattern } })
  $all = ($SupportedTypes | ForEach-Object type | Sort-Object -Unique) -join ', '
  if ($candidates.Count -eq 0) { throw "No connection type matches '$(if ($OverrideType) { $OverrideType } else { $TypePattern })'. Discovered: $all" }
  if ($candidates.Count -gt 1) {
    throw "Ambiguous connection types for '$TypePattern': $(($candidates | ForEach-Object type) -join ', '). Set the override in config/env.json."
  }
  $t = $candidates[0]
  $methods = @($t.creationMethods)
  $m = if ($OverrideCreationMethod) { $methods | Where-Object { $_.name -eq $OverrideCreationMethod } | Select-Object -First 1 }
       else { $methods | Select-Object -First 1 }
  if (-not $m) { throw "Creation method '$OverrideCreationMethod' not found for $($t.type). Available: $(($methods | ForEach-Object name) -join ', ')" }
  $creds = @($t.supportedCredentialTypes)
  if ($RequiredCredentialType -notin $creds) {
    throw "$($t.type) doesn't support credential type $RequiredCredentialType here. Supported: $($creds -join ', ')"
  }
  $params = @($m.parameters)
  [pscustomobject]@{
    Type               = $t.type
    CreationMethod     = $m.name
    Parameters         = @($params | ForEach-Object name)
    RequiredParameters = @($params | Where-Object { $_.PSObject.Properties['required'] -and $_.required } | ForEach-Object name)
    CredentialTypes    = $creds
  }
}

function Select-ParameterName {
  <# Finds the single parameter whose name matches $Pattern; $Override wins. #>
  param([Parameter(Mandatory)][string[]]$Names, [Parameter(Mandatory)][string]$Pattern, [string]$Override, [string]$What = 'parameter')
  if ($Override) {
    if ($Override -notin $Names) { throw "$What override '$Override' not in: $($Names -join ', ')" }
    return $Override
  }
  $hit = @($Names | Where-Object { $_ -match $Pattern })
  if ($hit.Count -ne 1) { throw "Can't pick the $What (pattern '$Pattern') from: $($Names -join ', '). Set the override in config/env.json." }
  $hit[0]
}

#endregion

#region OneLake / SQL analytics endpoint

function Get-OneLakePath {
  <#
    Lists paths under {itemId}/{Directory} with the ADLS-compatible OneLake DFS API
    (GET https://onelake.dfs.fabric.microsoft.com/{workspaceId}?resource=filesystem&directory=...).
    Returns the path objects (name, isDirectory, ...), following x-ms-continuation.
  #>
  param([Parameter(Mandatory)][string]$WorkspaceId, [Parameter(Mandatory)][string]$Directory, [switch]$Recursive)
  $base = "https://onelake.dfs.fabric.microsoft.com/$WorkspaceId"
  $query = "resource=filesystem&directory=$([uri]::EscapeDataString($Directory))&recursive=$($Recursive.IsPresent.ToString().ToLowerInvariant())"
  $paths = [System.Collections.Generic.List[object]]::new()
  $continuation = $null
  do {
    $uri = "${base}?$query"
    if ($continuation) { $uri += "&continuation=$([uri]::EscapeDataString($continuation))" }
    $headers = @{ Authorization = "Bearer $(Get-PlainAccessToken -ResourceUrl 'https://storage.azure.com')"; 'x-ms-version' = '2023-11-03' }
    $resp = Invoke-WebRequest -Method GET -Uri $uri -Headers $headers -SkipHttpErrorCheck
    if ([int]$resp.StatusCode -ne 200) {
      $ex = [System.Exception]::new("OneLake list $Directory failed: $($resp.StatusCode) $($resp.Content)")
      $ex.Data['StatusCode'] = [int]$resp.StatusCode
      throw $ex
    }
    $body = $resp.Content | ConvertFrom-Json
    if ($body.PSObject.Properties['paths'] -and $body.paths) { $paths.AddRange([object[]]@($body.paths)) }
    $continuation = $resp.Headers['x-ms-continuation'] | Select-Object -First 1
  } while ($continuation)
  $paths.ToArray()
}

function Read-OneLakeFile {
  <# Reads the first $MaxBytes of a OneLake file (path relative to the workspace). Forces a real data read through shortcuts. #>
  param([Parameter(Mandatory)][string]$WorkspaceId, [Parameter(Mandatory)][string]$Path, [int]$MaxBytes = 64)
  $uri = "https://onelake.dfs.fabric.microsoft.com/$WorkspaceId/$(($Path -split '/' | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/')"
  $headers = @{ Authorization = "Bearer $(Get-PlainAccessToken -ResourceUrl 'https://storage.azure.com')"; 'x-ms-version' = '2023-11-03'; Range = "bytes=0-$($MaxBytes - 1)" }
  $resp = Invoke-WebRequest -Method GET -Uri $uri -Headers $headers -SkipHttpErrorCheck
  if ([int]$resp.StatusCode -notin 200, 206) {
    $ex = [System.Exception]::new("OneLake read $Path failed: $($resp.StatusCode) $($resp.Content)")
    $ex.Data['StatusCode'] = [int]$resp.StatusCode
    throw $ex
  }
  [int]$resp.RawContentLength
}

function Invoke-FabricSqlQuery {
  <# Runs T-SQL against the SQL analytics endpoint with an Entra token. Uses Invoke-Sqlcmd when SqlServer is installed,
     otherwise System.Data.SqlClient (ships with PowerShell 7). Returns one object per row. #>
  param([Parameter(Mandatory)][string]$Server, [Parameter(Mandatory)][string]$Database, [Parameter(Mandatory)][string]$Query)
  $token = Get-PlainAccessToken -ResourceUrl 'https://database.windows.net/'
  if (Get-Module -ListAvailable SqlServer) {
    Import-Module SqlServer -ErrorAction Stop
    return Invoke-Sqlcmd -ServerInstance $Server -Database $Database -AccessToken $token -Query $Query -QueryTimeout 120 -ErrorAction Stop
  }
  Add-Type -AssemblyName System.Data.SqlClient
  $cn = [System.Data.SqlClient.SqlConnection]::new("Server=$Server,1433;Database=$Database;Encrypt=True;Connect Timeout=60")
  $cn.AccessToken = $token
  try {
    $cn.Open()
    $cmd = $cn.CreateCommand(); $cmd.CommandText = $Query; $cmd.CommandTimeout = 120
    $rd = $cmd.ExecuteReader()
    while ($rd.Read()) {
      $o = [ordered]@{}
      for ($i = 0; $i -lt $rd.FieldCount; $i++) { $o[$rd.GetName($i)] = $rd.GetValue($i) }
      [pscustomobject]$o
    }
  } finally { $cn.Dispose() }
}

#endregion

Export-ModuleMember -Function *
