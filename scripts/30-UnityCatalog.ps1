<#
.SYNOPSIS
  Phase 3 (-InsideNetwork): Unity Catalog external access, test catalog/schema/table and grants for the SPN.
  Must run where the Databricks workspace URL resolves to the front-end PE.
#>
[CmdletBinding()]
param([string]$ConfigPath, [switch]$InsideNetwork)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../lib/FabricRest.psm1" -Force
Import-Module "$PSScriptRoot/../lib/Common.psm1" -Force
$cfg = Get-TestConfig -Path $ConfigPath
Assert-AzContext -Config $cfg

Invoke-Phase -Name '30-UnityCatalog' -Body {
  if (-not $InsideNetwork) { throw 'This phase calls the Databricks workspace URL. Run it on a VNet-connected runner with -InsideNetwork.' }
  Assert-InsideNetwork -Config $cfg
  $d = $cfg.databricks
  $cat = $d.catalogName; $sch = $d.schemaName; $spn = $cfg.identity.spnClientId

  # 1. Metastore external access
  $assign = Invoke-DatabricksApi -Config $cfg -Path 'api/2.1/unity-catalog/current-metastore-assignment'
  $msId = $assign.metastore_id
  Set-StateValue 'metastoreId' $msId
  $ms = Invoke-DatabricksApi -Config $cfg -Path "api/2.1/unity-catalog/metastores/$msId"
  if ($ms.PSObject.Properties['external_access_enabled'] -and $ms.external_access_enabled) {
    Write-Log 'Metastore external data access already enabled' -Level Pass
  } else {
    try {
      $null = Invoke-DatabricksApi -Config $cfg -Method PATCH -Path "api/2.1/unity-catalog/metastores/$msId" -Body @{ external_access_enabled = $true }
      Write-Log 'Enabled metastore external data access' -Level Pass
    } catch {
      if ($_.Exception.Data['StatusCode'] -eq 403) {
        throw "Not a metastore admin. Manual step: Databricks Catalog Explorer > metastore $msId > Details > enable 'External data access' (or make $spn a metastore admin)."
      }
      throw
    }
  }

  # 2. Catalog, schema, table, data, grants
  $catalogs = @(Invoke-DatabricksSql -Config $cfg -Statement 'SHOW CATALOGS' | ForEach-Object { $_.PSObject.Properties.Value | Select-Object -First 1 })
  $catalogExisted = $catalogs -contains $cat
  Invoke-DatabricksSql -Config $cfg -Statement "CREATE CATALOG IF NOT EXISTS $cat MANAGED LOCATION '$($d.externalLocationUrl)'" | Out-Null
  Set-StateResource -Name 'ucCatalog' -Id $cat -Created (-not $catalogExisted)
  Invoke-DatabricksSql -Config $cfg -Statement "CREATE SCHEMA IF NOT EXISTS $cat.$sch" | Out-Null
  Invoke-DatabricksSql -Config $cfg -Statement "CREATE TABLE IF NOT EXISTS $cat.$sch.orders (id INT, amount DECIMAL(10,2), ts TIMESTAMP)" | Out-Null
  $count = [int](Invoke-DatabricksSql -Config $cfg -Statement "SELECT COUNT(*) AS n FROM $cat.$sch.orders").n
  if ($count -eq 0) {
    Invoke-DatabricksSql -Config $cfg -Statement "INSERT INTO $cat.$sch.orders VALUES (1, 10.50, current_timestamp()), (2, 20.00, current_timestamp())" | Out-Null
    Write-Log 'Inserted 2 rows into orders'
  } else { Write-Log "orders already has $count rows; not inserting" }

  Invoke-DatabricksSql -Config $cfg -Statement "GRANT USE CATALOG ON CATALOG $cat TO ``$spn``" | Out-Null
  Invoke-DatabricksSql -Config $cfg -Statement "GRANT USE SCHEMA, EXTERNAL USE SCHEMA ON SCHEMA $cat.$sch TO ``$spn``" | Out-Null
  Invoke-DatabricksSql -Config $cfg -Statement "GRANT SELECT ON SCHEMA $cat.$sch TO ``$spn``" | Out-Null

  $grants = @(Invoke-DatabricksSql -Config $cfg -Statement "SHOW GRANTS ``$spn`` ON SCHEMA $cat.$sch")
  $privs = @($grants | ForEach-Object { $p = $_.PSObject.Properties['ActionType']; if ($p) { $p.Value } })
  foreach ($need in 'USE SCHEMA', 'EXTERNAL USE SCHEMA', 'SELECT') {
    if ($privs -notcontains $need) { throw "Grant '$need' on $cat.$sch missing for $spn (found: $($privs -join ', '))" }
  }
  Write-Log "Grants present for $spn on $cat.$sch" -Level Pass

  # 3. Every table must live on the configured storage account
  $tables = @(Invoke-DatabricksSql -Config $cfg -Statement "SHOW TABLES IN $cat.$sch")
  $acct = "@$($cfg.storage.accountName).dfs.core.windows.net"
  foreach ($t in $tables) {
    $detail = Invoke-DatabricksSql -Config $cfg -Statement "DESCRIBE DETAIL $cat.$sch.$($t.tableName)" | Select-Object -First 1
    if ("$($detail.location)" -notlike "*$acct*") { throw "Table $($t.tableName) is at $($detail.location), not on $($cfg.storage.accountName)" }
    Write-Log "Table $($t.tableName) at $($detail.location)" -Level Pass
  }
}
