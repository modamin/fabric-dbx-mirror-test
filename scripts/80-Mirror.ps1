<#
.SYNOPSIS
  Phase 8: mirrored Azure Databricks catalog bound to the pre-created connections, then a deterministic
  metadata refresh. Stores mirrorId and the SQL analytics endpoint id/connection string.
#>
[CmdletBinding()]
param([string]$ConfigPath, [int]$RefreshTimeoutMinutes = 45)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../lib/FabricRest.psm1" -Force
Import-Module "$PSScriptRoot/../lib/Common.psm1" -Force
$cfg = Get-TestConfig -Path $ConfigPath
Assert-AzContext -Config $cfg

Invoke-Phase -Name '80-Mirror' -Body {
  $wsId = Get-StateValue 'workspaceId' -Required
  $dbxConnId = Get-StateValue 'dbxConnectionId' -Required
  $adlsConnId = Get-StateValue 'adlsConnectionId' -Required
  $path = "workspaces/$wsId/mirroredAzureDatabricksCatalogs"

  $mir = Get-FabricByName -Path $path -DisplayName $cfg.fabric.mirrorName
  $created = $false
  if (-not $mir) {
    Write-Log "Creating mirrored catalog $($cfg.fabric.mirrorName) for $($cfg.databricks.catalogName)"
    try {
      $mir = Invoke-FabricApi -Method POST -Path $path -HasResult -LroTimeoutMinutes 30 -Body @{
        displayName     = $cfg.fabric.mirrorName
        description     = 'VNet gateway mirroring test'
        creationPayload = @{
          catalogName                     = $cfg.databricks.catalogName
          databricksWorkspaceConnectionId = $dbxConnId
          mirroringMode                   = 'Full'
          storageConnectionId             = $adlsConnId
        }
      }
      $created = $true
    } catch {
      if ((Get-FabricStatusCode $_) -ge 500 -or (Get-FabricErrorCode $_) -eq 'ItemDisplayNameAlreadyInUse') {
        $mir = Get-FabricByName -Path $path -DisplayName $cfg.fabric.mirrorName
      }
      if (-not $mir) {
        if ((Get-FabricStatusCode $_) -eq 400) { Write-Log 'The API is Preview; a 400 may mean the payload schema changed. Not mutating the payload; see the error.' -Level Warn }
        throw
      }
    }
  }
  Set-StateResource -Name 'mirror' -Id $mir.id -Created $created
  Set-StateValue 'mirrorId' $mir.id

  Write-Log 'Refreshing catalog metadata (first call may cold-start the gateway)'
  $null = Invoke-FabricApi -Method POST -Path "$path/$($mir.id)/refreshCatalogMetadata" -LroTimeoutMinutes $RefreshTimeoutMinutes
  Write-Log 'refreshCatalogMetadata Succeeded' -Level Pass

  # The SQL analytics endpoint is provisioned asynchronously
  $detail = Invoke-WithRetry -Activity 'SQL analytics endpoint provisioning' -TimeoutMinutes 15 -InitialDelaySeconds 15 -MaxDelaySeconds 60 -Script {
    $d = Invoke-FabricApi -Path "$path/$($mir.id)"
    $sep = if ($d.PSObject.Properties['properties'] -and $d.properties.PSObject.Properties['sqlEndpointProperties']) { $d.properties.sqlEndpointProperties } else { $null }
    if (-not $sep -or -not $sep.PSObject.Properties['id'] -or -not $sep.id -or -not $sep.connectionString) { throw 'sqlEndpointProperties not populated yet' }
    $d
  }
  $sep = $detail.properties.sqlEndpointProperties
  Set-StateValue 'sqlEndpointId' $sep.id
  Set-StateValue 'sqlEndpointConnectionString' $sep.connectionString
  Write-Log "SQL analytics endpoint $($sep.id) at $($sep.connectionString)" -Level Pass

  $sync = if ($detail.properties.PSObject.Properties['syncDetails']) { $detail.properties.syncDetails } else { $null }
  if ($sync) {
    $status = if ($sync.PSObject.Properties['status']) { $sync.status } else { 'unknown' }
    if ($status -eq 'Failed') {
      $info = if ($sync.PSObject.Properties['errorInfo']) { $sync.errorInfo | ConvertTo-Json -Depth 10 -Compress } else { '' }
      throw "Mirror syncDetails.status = Failed: $info"
    }
    Write-Log "syncDetails.status = $status" -Level Pass
  } else { Write-Log 'syncDetails not returned' -Level Warn }
}
