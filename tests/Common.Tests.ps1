#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
  Import-Module "$PSScriptRoot/../lib/Common.psm1" -Force
  $script:SamplePath = "$PSScriptRoot/../config/env.sample.json"

  function New-ValidConfig {
    $c = Get-Content -Raw $script:SamplePath | ConvertFrom-Json
    $c.tenantId = '11111111-1111-1111-1111-111111111111'
    $c.subscriptionId = '22222222-2222-2222-2222-222222222222'
    $c.identity.spnClientId = '33333333-3333-3333-3333-333333333333'
    $c.identity.spnSecretKeyVaultUri = 'https://kv1.vault.azure.net/secrets/spn'
    $c.network.gatewaySubnetPrefix = '10.1.2.0/27'
    $c.databricks.workspaceResourceId = '/subscriptions/2/resourceGroups/rg/providers/Microsoft.Databricks/workspaces/w'
    $c.databricks.workspaceUrl = 'https://adb-123.4.azuredatabricks.net'
    $c.databricks.sqlWarehouseId = 'abc'
    $c.databricks.externalLocationUrl = 'abfss://uc@stacct.dfs.core.windows.net/mirror_test'
    $c.storage.accountName = 'stacct'
    $c.fabric.capacityDisplayName = 'fcap'
    $c
  }
}

Describe 'Test-TestConfig' {
  It 'accepts the sample with placeholders allowed' {
    Get-TestConfig -Path $script:SamplePath -AllowPlaceholders | Should -Not -BeNullOrEmpty
  }

  It 'rejects the sample placeholders by default' {
    { Get-TestConfig -Path $script:SamplePath } | Should -Throw '*placeholder*'
  }

  It 'accepts a filled-in config' {
    Test-TestConfig -Config (New-ValidConfig) | Should -BeNullOrEmpty
  }

  It 'reports every problem at once' {
    $c = New-ValidConfig
    $c.fabric.gatewaySleepMinutes = 45
    $c.fabric.gatewayMinMembers = 3; $c.fabric.gatewayMaxMembers = 2
    $c.network.gatewaySubnetName = 'GatewaySubnet'
    $c.databricks.catalogName = 'bad-name;'
    $c.storage.accessMode = 'Keys'
    $p = Test-TestConfig -Config $c
    $p.Count | Should -Be 5
  }

  It 'rejects an external location on another storage account' {
    $c = New-ValidConfig
    $c.databricks.externalLocationUrl = 'abfss://uc@other.dfs.core.windows.net/x'
    Test-TestConfig -Config $c | Should -Match 'storage.accountName'
  }

  It 'rejects an IPv6 gateway prefix' {
    $c = New-ValidConfig
    $c.network.gatewaySubnetPrefix = 'fd00::/64'
    Test-TestConfig -Config $c | Should -Match 'IPv4'
  }
}

Describe 'Get-ConfigValue' {
  It 'returns nested values and defaults for missing or null ones' {
    $c = New-ValidConfig
    Get-ConfigValue $c 'fabric.mirrorName' | Should -Be 'mirror_test_catalog'
    Get-ConfigValue $c 'fabric.dbxConnectionType' 'dflt' | Should -Be 'dflt'
    Get-ConfigValue $c 'nope.deeper' 'x' | Should -Be 'x'
  }
}

Describe 'State' {
  BeforeEach {
    Mock -ModuleName Common Get-StatePath { Join-Path $TestDrive 'state.json' }
    Remove-Item (Join-Path $TestDrive 'state.json') -ErrorAction SilentlyContinue
  }

  It 'round-trips values' {
    Set-StateValue 'workspaceId' 'w1'
    Get-StateValue 'workspaceId' | Should -Be 'w1'
    { Get-StateValue 'missing' -Required } | Should -Throw '*missing*'
  }

  It 'keeps created = true when a later run only finds the same resource' {
    Set-StateResource -Name 'gateway' -Id 'g1' -Created $true
    Set-StateResource -Name 'gateway' -Id 'g1' -Created $false
    (Get-StateResource 'gateway')['created'] | Should -BeTrue
  }

  It 'resets created when the id changes' {
    Set-StateResource -Name 'gateway' -Id 'g1' -Created $true
    Set-StateResource -Name 'gateway' -Id 'g2' -Created $false
    (Get-StateResource 'gateway')['created'] | Should -BeFalse
  }

  It 'stores extra fields and removes resources' {
    Set-StateResource -Name 'dnsLink' -Id 'l1' -Created $true -Extra @{ zoneName = 'z' }
    (Get-StateResource 'dnsLink')['zoneName'] | Should -Be 'z'
    Remove-StateResource 'dnsLink'
    Get-StateResource 'dnsLink' | Should -BeNullOrEmpty
  }
}

Describe 'Test-PrivateIPv4' {
  It 'classifies <a> as <expected>' -ForEach @(
    @{ a = '10.0.0.4'; expected = $true }, @{ a = '172.16.1.1'; expected = $true }, @{ a = '172.32.0.1'; expected = $false }
    @{ a = '192.168.5.5'; expected = $true }, @{ a = '20.42.1.1'; expected = $false }, @{ a = 'fd00::1'; expected = $false }
  ) {
    Test-PrivateIPv4 $a | Should -Be $expected
  }
}

Describe 'Test-RoleCoverage' {
  It 'matches the exact scope, a parent scope and management groups, but not siblings' {
    $st = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/a'
    $rg = [pscustomobject]@{ Scope = '/subscriptions/s/resourceGroups/rg'; RoleDefinitionName = 'Contributor' }
    $sib = [pscustomobject]@{ Scope = '/subscriptions/s/resourceGroups/rg2'; RoleDefinitionName = 'Owner' }
    $mg = [pscustomobject]@{ Scope = '/providers/Microsoft.Management/managementGroups/root'; RoleDefinitionName = 'Owner' }
    Test-RoleCoverage -Assignments @($rg) -Scope $st -RoleNames 'Contributor' | Should -BeTrue
    Test-RoleCoverage -Assignments @($rg) -Scope $st -RoleNames 'Owner' | Should -BeFalse
    Test-RoleCoverage -Assignments @($sib) -Scope $st -RoleNames 'Owner' | Should -BeFalse
    Test-RoleCoverage -Assignments @([pscustomobject]@{ Scope = '/subscriptions/s/resourceGroups/rg-other'; RoleDefinitionName = 'Owner' }) -Scope '/subscriptions/s/resourceGroups/rg' -RoleNames 'Owner' | Should -BeFalse
    Test-RoleCoverage -Assignments @($mg) -Scope $st -RoleNames 'Owner' | Should -BeTrue
  }
}

Describe 'ConvertFrom-KeyVaultSecretUri' {
  It 'parses with and without version' {
    $a = ConvertFrom-KeyVaultSecretUri 'https://kv1.vault.azure.net/secrets/spn'
    $a.VaultName | Should -Be 'kv1'; $a.Name | Should -Be 'spn'; $a.Version | Should -BeNullOrEmpty
    (ConvertFrom-KeyVaultSecretUri 'https://kv1.vault.azure.net/secrets/spn/abc123').Version | Should -Be 'abc123'
    { ConvertFrom-KeyVaultSecretUri 'https://example.com/x' } | Should -Throw
  }
}

Describe 'ConvertFrom-DatabricksStatementResult' {
  It 'maps data_array rows to objects' {
    $r = [pscustomobject]@{
      manifest = [pscustomobject]@{ schema = [pscustomobject]@{ columns = @([pscustomobject]@{ name = 'id' }, [pscustomobject]@{ name = 'n' }) } }
      result   = [pscustomobject]@{ data_array = @(, @('1', '10')) + , @('2', '20') }
    }
    $rows = @(ConvertFrom-DatabricksStatementResult $r)
    $rows.Count | Should -Be 2
    $rows[1].n | Should -Be '20'
  }

  It 'returns nothing when there is no manifest' {
    @(ConvertFrom-DatabricksStatementResult ([pscustomobject]@{ status = 'x' })).Count | Should -Be 0
  }

  It 'keeps a single multi-column row intact (INSERT result)' {
    $r = '{"manifest":{"schema":{"columns":[{"name":"num_affected_rows"},{"name":"num_inserted_rows"}]}},"result":{"data_array":[["2","2"]]}}' | ConvertFrom-Json
    $rows = @(ConvertFrom-DatabricksStatementResult $r)
    $rows.Count | Should -Be 1
    $rows[0].num_inserted_rows | Should -Be '2'
  }

  It 'returns nothing for a DDL manifest without columns' {
    @(ConvertFrom-DatabricksStatementResult ('{"manifest":{"format":"JSON_ARRAY"}}' | ConvertFrom-Json)).Count | Should -Be 0
  }
}

Describe 'Select-ConnectionCreationMethod' {
  BeforeAll {
    $script:Types = @(
      [pscustomobject]@{
        type = 'AzureDatabricksWorkspace'; supportedCredentialTypes = @('ServicePrincipal', 'OAuth2')
        creationMethods = @([pscustomobject]@{ name = 'Databricks.Workspace'; parameters = @([pscustomobject]@{ name = 'url'; required = $true }) })
      }
      [pscustomobject]@{
        type = 'AzureDataLakeStorage'; supportedCredentialTypes = @('WorkspaceIdentity', 'Key')
        creationMethods = @([pscustomobject]@{ name = 'AzureDataLakeStorage'; parameters = @([pscustomobject]@{ name = 'server'; required = $true }, [pscustomobject]@{ name = 'path'; required = $true }) })
      }
      [pscustomobject]@{ type = 'Databricks'; supportedCredentialTypes = @('Key'); creationMethods = @([pscustomobject]@{ name = 'Databricks.Catalogs'; parameters = @() }) }
    )
  }

  It 'picks the single match and returns its parameters' {
    $r = Select-ConnectionCreationMethod -SupportedTypes $script:Types -TypePattern 'DataLake' -RequiredCredentialType 'WorkspaceIdentity'
    $r.Type | Should -Be 'AzureDataLakeStorage'
    $r.Parameters | Should -Be @('server', 'path')
    $r.RequiredParameters | Should -Be @('server', 'path')
  }

  It 'throws on ambiguity and lists the candidates' {
    { Select-ConnectionCreationMethod -SupportedTypes $script:Types -TypePattern 'Databricks' -RequiredCredentialType 'ServicePrincipal' } | Should -Throw 'Ambiguous*'
  }

  It 'honours the override type' {
    (Select-ConnectionCreationMethod -SupportedTypes $script:Types -TypePattern 'Databricks' -RequiredCredentialType 'ServicePrincipal' -OverrideType 'AzureDatabricksWorkspace').CreationMethod |
      Should -Be 'Databricks.Workspace'
  }

  It 'throws when the credential type is unsupported' {
    { Select-ConnectionCreationMethod -SupportedTypes $script:Types -TypePattern 'DataLake' -RequiredCredentialType 'ServicePrincipal' } | Should -Throw '*Supported: WorkspaceIdentity*'
  }

  It 'throws with the discovered list when nothing matches' {
    { Select-ConnectionCreationMethod -SupportedTypes $script:Types -TypePattern 'Snowflake' -RequiredCredentialType 'Key' } | Should -Throw '*Discovered:*'
  }
}

Describe 'Select-ParameterName' {
  It 'matches one name, honours overrides and rejects ambiguity' {
    Select-ParameterName -Names 'server', 'path' -Pattern 'path' | Should -Be 'path'
    Select-ParameterName -Names 'server', 'path' -Pattern 'x' -Override 'server' | Should -Be 'server'
    { Select-ParameterName -Names 'serverPath', 'path' -Pattern 'path' } | Should -Throw
    { Select-ParameterName -Names 'server' -Pattern 'x' -Override 'nope' } | Should -Throw
  }
}

Describe 'Invoke-WithRetry' {
  BeforeEach { Mock -ModuleName Common Start-Sleep { }; Mock -ModuleName Common Write-Log { } }

  It 'retries until success' {
    $script:k = 0
    Invoke-WithRetry -Script { $script:k++; if ($script:k -lt 3) { throw 'transient' }; 'ok' } | Should -Be 'ok'
    $script:k | Should -Be 3
  }

  It 'rethrows immediately when RetryOn returns false' {
    $script:k = 0
    { Invoke-WithRetry -RetryOn { param($e) $false } -Script { $script:k++; throw 'fatal' } } | Should -Throw 'fatal'
    $script:k | Should -Be 1
  }
}
