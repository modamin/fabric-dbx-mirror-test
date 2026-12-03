<#
.SYNOPSIS
  Phase 4: Fabric workspace on the F capacity, workspace identity, identity as workspace Contributor.
#>
[CmdletBinding()]
param([string]$ConfigPath)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../lib/FabricRest.psm1" -Force
Import-Module "$PSScriptRoot/../lib/Common.psm1" -Force
$cfg = Get-TestConfig -Path $ConfigPath
Assert-AzContext -Config $cfg

Invoke-Phase -Name '40-FabricWorkspace' -Body {
  $capacityId = Get-StateValue 'capacityId' -Required
  $ws = Get-FabricByName -Path 'workspaces' -DisplayName $cfg.fabric.workspaceName
  $created = $false
  if (-not $ws) {
    Write-Log "Creating workspace $($cfg.fabric.workspaceName)"
    try {
      $ws = Invoke-FabricApi -Method POST -Path 'workspaces' -Body @{
        displayName = $cfg.fabric.workspaceName
        capacityId  = $capacityId
        description = 'Mirroring over VNet data gateway test'
      }
      $created = $true
    } catch {
      # A 5xx POST isn't retried by Invoke-FabricApi; it may still have been applied
      if ((Get-FabricStatusCode $_) -ge 500 -or (Get-FabricErrorCode $_) -eq 'WorkspaceNameAlreadyExists') {
        $ws = Get-FabricByName -Path 'workspaces' -DisplayName $cfg.fabric.workspaceName
      }
      if (-not $ws) { throw }
    }
  }
  Set-StateResource -Name 'workspace' -Id $ws.id -Created $created
  Set-StateValue 'workspaceId' $ws.id

  $detail = Invoke-FabricApi -Path "workspaces/$($ws.id)"
  $currentCapacity = if ($detail.PSObject.Properties['capacityId']) { $detail.capacityId } else { $null }
  if ($currentCapacity -ne $capacityId) {
    Write-Log "Workspace is on capacity '$currentCapacity'; assigning to $capacityId"
    $null = Invoke-FabricApi -Method POST -Path "workspaces/$($ws.id)/assignToCapacity" -Body @{ capacityId = $capacityId }
  }

  if (-not ($detail.PSObject.Properties['workspaceIdentity'] -and $detail.workspaceIdentity)) {
    Write-Log 'Provisioning workspace identity'
    $null = Invoke-FabricApi -Method POST -Path "workspaces/$($ws.id)/provisionIdentity" -LroTimeoutMinutes 15
    $detail = Invoke-FabricApi -Path "workspaces/$($ws.id)"
    if (-not ($detail.PSObject.Properties['workspaceIdentity'] -and $detail.workspaceIdentity)) { throw 'Workspace identity missing after provisionIdentity' }
  }
  $wiAppId = $detail.workspaceIdentity.applicationId
  $wiSpId = $detail.workspaceIdentity.servicePrincipalId
  Set-StateValue 'wiAppId' $wiAppId
  Set-StateValue 'wiSpId' $wiSpId
  Write-Log "Workspace identity app $wiAppId / SP $wiSpId" -Level Pass

  # Trusted workspace access requires the identity to be at least Contributor
  $roles = @(Get-FabricAll -Path "workspaces/$($ws.id)/roleAssignments")
  $mine = $roles | Where-Object { $_.principal.id -eq $wiSpId } | Select-Object -First 1
  if (-not $mine) {
    Write-Log 'Adding workspace identity as Contributor'
    $null = Invoke-FabricApi -Method POST -Path "workspaces/$($ws.id)/roleAssignments" -Body @{
      principal = @{ id = $wiSpId; type = 'ServicePrincipal' }; role = 'Contributor'
    }
  } elseif ($mine.role -eq 'Viewer') {
    Write-Log 'Workspace identity is Viewer; raising to Contributor'
    $null = Invoke-FabricApi -Method PATCH -Path "workspaces/$($ws.id)/roleAssignments/$($mine.id)" -Body @{ role = 'Contributor' }
  }
  Write-Log "Workspace $($ws.id) ready (created=$created)" -Level Pass
}
