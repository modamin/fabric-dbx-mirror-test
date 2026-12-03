<#
.SYNOPSIS
  Phase 7: discover connection types, then create (or reuse) the Databricks workspace connection on the VNet
  gateway (service principal) and the ADLS Gen2 cloud connection (workspace identity). Both are created with the
  connection test ON, so creation itself proves the metadata path and the storage path.
#>
[CmdletBinding()]
param([string]$ConfigPath, [int]$RetryMinutes = 10)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../lib/FabricRest.psm1" -Force
Import-Module "$PSScriptRoot/../lib/Common.psm1" -Force
$cfg = Get-TestConfig -Path $ConfigPath
Assert-AzContext -Config $cfg

function Save-RedactedPayload {
  param([string]$Name, [hashtable]$Body)
  $copy = $Body | ConvertTo-Json -Depth 20 | ConvertFrom-Json -AsHashtable
  $c = $copy.credentialDetails.credentials
  if ($c.ContainsKey('servicePrincipalSecret')) { $c.servicePrincipalSecret = '***' }
  $dir = Get-ProjectPath 'payloads'
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $copy | ConvertTo-Json -Depth 20 | Set-Content -Path (Join-Path $dir "$Name.json") -Encoding utf8
}

function Get-EncryptionSetting {
  param($Type)
  $enc = if ($Type.PSObject.Properties['supportedConnectionEncryptionTypes']) { @($Type.supportedConnectionEncryptionTypes) } else { @() }
  foreach ($e in 'Encrypted', 'Any', 'NotEncrypted') { if ($e -in $enc) { return $e } }
  'NotEncrypted'
}

function Resolve-ConnectionType {
  <# Prefers a type that also matches $PreferPattern when $TypePattern alone is ambiguous. #>
  param($Types, [string]$TypePattern, [string]$PreferPattern, [string]$Credential, [string]$OverrideType, [string]$OverrideMethod)
  try {
    Select-ConnectionCreationMethod -SupportedTypes $Types -TypePattern $TypePattern -RequiredCredentialType $Credential `
      -OverrideType $OverrideType -OverrideCreationMethod $OverrideMethod
  } catch {
    if ($OverrideType -or -not $PreferPattern -or "$($_.Exception.Message)" -notmatch '^Ambiguous') { throw }
    $narrow = @($Types | Where-Object { $_.type -match $TypePattern -and $_.type -match $PreferPattern })
    Select-ConnectionCreationMethod -SupportedTypes $narrow -TypePattern $TypePattern -RequiredCredentialType $Credential `
      -OverrideCreationMethod $OverrideMethod
  }
}

function New-FabricConnectionWithRetry {
  param([hashtable]$Body, [scriptblock]$RetryOn, [string]$Activity)
  try {
    Invoke-WithRetry -Activity $Activity -TimeoutMinutes $RetryMinutes -InitialDelaySeconds 20 -MaxDelaySeconds 120 -RetryOn $RetryOn `
      -Script { Invoke-FabricApi -Method POST -Path 'connections' -Body $Body -MaxAttempts 3 }
  } catch {
    # An earlier attempt may have succeeded server-side
    if ((Get-FabricErrorCode $_) -eq 'DuplicateConnectionName' -or (Get-FabricStatusCode $_) -ge 500) {
      $c = Get-FabricByName -Path 'connections' -DisplayName $Body.displayName
      if ($c) { return $c }
    }
    throw
  }
}

Invoke-Phase -Name '70-FabricConnections' -Body {
  $f = $cfg.fabric
  $gatewayId = Get-StateValue 'gatewayId' -Required
  $null = Get-StateValue 'wiSpId' -Required   # Phase 6 must have run so the ADLS test can pass

  # 1. Discover
  $gwTypes = @(Get-FabricAll -Path "connections/supportedConnectionTypes?gatewayId=$gatewayId&showAllCreationMethods=true")
  $cloudTypes = @(Get-FabricAll -Path 'connections/supportedConnectionTypes?showAllCreationMethods=true')
  @{ gateway = $gwTypes; cloud = $cloudTypes } | ConvertTo-Json -Depth 20 | Set-Content -Path (Get-ProjectPath 'state/connection-types.json') -Encoding utf8
  Write-Log "Discovered $($gwTypes.Count) gateway and $($cloudTypes.Count) cloud connection types (state/connection-types.json)"

  # Mirrored Azure Databricks catalog needs AzureDatabricksWorkspace (also discovered: Databricks, DatabricksMultiCloud, AWSDatabricksWorkspace).
  $dbxType = Resolve-ConnectionType -Types $gwTypes -TypePattern '^AzureDatabricks' -PreferPattern 'Workspace$' -Credential 'ServicePrincipal' `
    -OverrideType (Get-ConfigValue $cfg 'fabric.dbxConnectionType') -OverrideMethod (Get-ConfigValue $cfg 'fabric.dbxCreationMethod')
  $dbxUrlParam = Select-ParameterName -Names $dbxType.Parameters -Pattern '(?i)url|host' -Override (Get-ConfigValue $cfg 'fabric.dbxUrlParameter') -What 'Databricks URL parameter'
  $adlsType = Resolve-ConnectionType -Types $cloudTypes -TypePattern '^AzureDataLakeStorage$' -PreferPattern 'Storage$' -Credential 'WorkspaceIdentity' `
    -OverrideType (Get-ConfigValue $cfg 'fabric.adlsConnectionType') -OverrideMethod (Get-ConfigValue $cfg 'fabric.adlsCreationMethod')
  $adlsServerParam = Select-ParameterName -Names $adlsType.Parameters -Pattern '(?i)^(server|url|account)' -Override (Get-ConfigValue $cfg 'fabric.adlsServerParameter') -What 'ADLS server parameter'
  $adlsPathParam = Select-ParameterName -Names $adlsType.Parameters -Pattern '(?i)path' -Override (Get-ConfigValue $cfg 'fabric.adlsPathParameter') -What 'ADLS path parameter'
  foreach ($pair in @(@($dbxType, @($dbxUrlParam)), @($adlsType, @($adlsServerParam, $adlsPathParam)))) {
    $missing = @($pair[0].RequiredParameters | Where-Object { $_ -notin $pair[1] })
    if ($missing) { throw "$($pair[0].Type)/$($pair[0].CreationMethod) requires parameters this script doesn't set: $($missing -join ', ')" }
  }
  Write-Log "Databricks: $($dbxType.Type)/$($dbxType.CreationMethod) param '$dbxUrlParam'; ADLS: $($adlsType.Type)/$($adlsType.CreationMethod) params '$adlsServerParam','$adlsPathParam'"
  $rawDbx = $gwTypes | Where-Object type -eq $dbxType.Type | Select-Object -First 1
  $rawAdls = $cloudTypes | Where-Object type -eq $adlsType.Type | Select-Object -First 1

  # 2. Databricks workspace connection over the VNet gateway
  $dbx = Get-FabricByName -Path 'connections' -DisplayName $f.dbxConnectionName
  $dbxCreated = $false
  if ($dbx) {
    $gwOk = $dbx.PSObject.Properties['gatewayId'] -and $dbx.gatewayId -eq $gatewayId
    if ($dbx.connectivityType -ne 'VirtualNetworkGateway' -or -not $gwOk) {
      throw "Connection '$($f.dbxConnectionName)' exists but isn't bound to gateway $gatewayId ($($dbx.connectivityType)). Rename fabric.dbxConnectionName or delete it."
    }
    Write-Log "Reusing Databricks connection $($dbx.id)"
  } else {
    $credentials = @{ credentialType = 'ServicePrincipal'; tenantId = $cfg.tenantId; servicePrincipalClientId = $cfg.identity.spnClientId }
    $kvConnId = Get-ConfigValue $cfg 'fabric.keyVaultConnectionId'
    if ($kvConnId) {
      $kvSecret = ConvertFrom-KeyVaultSecretUri $cfg.identity.spnSecretKeyVaultUri
      $credentials.servicePrincipalSecretReference = @{ connectionId = $kvConnId; secretName = $kvSecret.Name }
    } else {
      $credentials.servicePrincipalSecret = Get-KeyVaultSecretPlain -Uri $cfg.identity.spnSecretKeyVaultUri
    }
    $body = @{
      connectivityType  = 'VirtualNetworkGateway'
      gatewayId         = $gatewayId
      displayName       = $f.dbxConnectionName
      privacyLevel      = 'Organizational'
      connectionDetails = @{
        type = $dbxType.Type; creationMethod = $dbxType.CreationMethod
        parameters = @(@{ dataType = 'Text'; name = $dbxUrlParam; value = $cfg.databricks.workspaceUrl.TrimEnd('/') })
      }
      credentialDetails = @{
        singleSignOnType = 'None'; connectionEncryption = (Get-EncryptionSetting $rawDbx); skipTestConnection = $false
        credentials = $credentials
      }
    }
    Save-RedactedPayload -Name 'dbx-connection' -Body $body
    # Cold start: the first call after the gateway sleeps can take minutes
    $retryDbx = { param($e) (Get-FabricErrorCode $e) -in 'CreateGatewayConnectionFailed', 'GatewayNotReachable', 'GatewayUnreachable' }
    try {
      $dbx = New-FabricConnectionWithRetry -Body $body -RetryOn $retryDbx -Activity 'Databricks connection (gateway cold start)'
    } catch {
      $code = Get-FabricErrorCode $_
      if ($kvConnId -and (Get-FabricStatusCode $_) -eq 400 -and $code -notin 'IncorrectCredentials', 'CreateGatewayConnectionFailed') {
        Write-Log "Key Vault secret reference rejected ($code). Falling back to an in-memory inline secret." -Level Warn
        $credentials.Remove('servicePrincipalSecretReference')
        $credentials.servicePrincipalSecret = Get-KeyVaultSecretPlain -Uri $cfg.identity.spnSecretKeyVaultUri
        $dbx = New-FabricConnectionWithRetry -Body $body -RetryOn $retryDbx -Activity 'Databricks connection (gateway cold start)'
      } elseif ($code -eq 'IncorrectCredentials') {
        throw "Databricks rejected the SPN (IncorrectCredentials): check the secret, that $($cfg.identity.spnClientId) is a workspace user, and the UC grants from 30-UnityCatalog. $($_.Exception.Message)"
      } elseif ($code -eq 'CreateGatewayConnectionFailed') {
        throw "Gateway couldn't reach $($cfg.databricks.workspaceUrl) (CreateGatewayConnectionFailed): check DNS (20-Dns), the NSG 443 rule to the PE subnet (10-Network) and the PE. $($_.Exception.Message)"
      } else { throw }
    } finally {
      if ($credentials.ContainsKey('servicePrincipalSecret')) { $credentials.servicePrincipalSecret = $null }
    }
    $dbxCreated = $true
  }
  Set-StateResource -Name 'dbxConnection' -Id $dbx.id -Created $dbxCreated
  Set-StateValue 'dbxConnectionId' $dbx.id
  Write-Log "Databricks connection $($dbx.id) (created=$dbxCreated, test on)" -Level Pass

  # 3. ADLS Gen2 connection with workspace identity (folder scope)
  $adls = Get-FabricByName -Path 'connections' -DisplayName $f.adlsConnectionName
  $adlsCreated = $false
  if ($adls) {
    Write-Log "Reusing ADLS connection $($adls.id)"
  } else {
    $body = @{
      connectivityType  = 'ShareableCloud'
      displayName       = $f.adlsConnectionName
      privacyLevel      = 'Organizational'
      connectionDetails = @{
        type = $adlsType.Type; creationMethod = $adlsType.CreationMethod
        parameters = @(
          @{ dataType = 'Text'; name = $adlsServerParam; value = "https://$($cfg.storage.accountName).dfs.core.windows.net" }
          @{ dataType = 'Text'; name = $adlsPathParam; value = "/$($cfg.storage.container)/$($cfg.storage.folderPath.Trim('/'))" }
        )
      }
      credentialDetails = @{
        singleSignOnType = 'None'; connectionEncryption = (Get-EncryptionSetting $rawAdls); skipTestConnection = $false
        credentials = @{ credentialType = 'WorkspaceIdentity' }
      }
    }
    Save-RedactedPayload -Name 'adls-connection' -Body $body
    # RBAC / resource instance rule propagation
    $retryAdls = { param($e) (Get-FabricErrorCode $e) -in 'IncorrectCredentials', 'CredentialsNotValid' -or "$($e.Exception.Message)" -match '403|Forbidden|AuthorizationPermissionMismatch|AuthorizationFailure' }
    try {
      $adls = New-FabricConnectionWithRetry -Body $body -RetryOn $retryAdls -Activity 'ADLS connection (RBAC/firewall propagation)'
    } catch {
      throw "ADLS connection test failed after $RetryMinutes min: the workspace identity can't read $($cfg.storage.accountName) through the firewall. Check 60-StorageTrustedAccess (resource instance rule, role/ACL) and that the capacity isn't a trial. $($_.Exception.Message)"
    }
    $adlsCreated = $true
  }
  Set-StateResource -Name 'adlsConnection' -Id $adls.id -Created $adlsCreated
  Set-StateValue 'adlsConnectionId' $adls.id
  Write-Log "ADLS connection $($adls.id) (created=$adlsCreated, test on)" -Level Pass
}
