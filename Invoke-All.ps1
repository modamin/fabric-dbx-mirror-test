<#
.SYNOPSIS
  Runs the phases in dependency order. Each phase is a child pwsh process (the Az context is shared via
  context autosave); after 00, three branches run in parallel:
    A: 10-Network -> 20-Dns -> 50-FabricGateway   (50 needs the subnet from 10 and capacityId from 00)
    B: 30-UnityCatalog                            (only with -InsideNetwork)
    C: 40-FabricWorkspace -> 60-StorageTrustedAccess
  then 70-FabricConnections -> 80-Mirror -> 90-Validate -> 91-NegativeTests.
.EXAMPLE
  ./Invoke-All.ps1 -AuthMode Existing
  ./Invoke-All.ps1 -AuthMode ServicePrincipal -InsideNetwork -IncludeAutoSync
#>
[CmdletBinding()]
param(
  [string]$ConfigPath,
  [ValidateSet('ServicePrincipal', 'Interactive', 'Existing', 'AzCli')][string]$AuthMode = 'Existing',
  [switch]$InsideNetwork,
  [switch]$Sequential,
  [switch]$SkipNegative,
  [switch]$IncludeAutoSync,
  [switch]$AllowPublicAccess
)
$ErrorActionPreference = 'Stop'
if ($AuthMode -eq 'AzCli') { $env:FABRIC_DBX_AUTH = 'AzCli' }   # inherited by every phase process
if ($AllowPublicAccess) { $env:FABRIC_DBX_ALLOW_PUBLIC = '1' }  # -InsideNetwork phases tolerate a public workspace URL
Import-Module "$PSScriptRoot/lib/Common.psm1" -Force
if ($ConfigPath) { $ConfigPath = (Resolve-Path $ConfigPath).Path }
$null = Get-TestConfig -Path $ConfigPath   # fail fast on config problems
$scripts = Join-Path $PSScriptRoot 'scripts'
$pwshExe = (Get-Process -Id $PID).Path

function Get-PhaseArgs {
  param([string]$Script)
  $a = @()
  if ($ConfigPath) { $a += '-ConfigPath', $ConfigPath }
  switch -Regex ($Script) {
    '^00' { $a += '-AuthMode', $AuthMode; if ($InsideNetwork) { $a += '-InsideNetwork' } }
    '^20' { if ($AllowPublicAccess) { $a += '-AllowPublicAccess' } }
    '^30|^91' { if ($InsideNetwork) { $a += '-InsideNetwork' } }
    '^90' { if ($InsideNetwork) { $a += '-InsideNetwork' }; if ($IncludeAutoSync) { $a += '-IncludeAutoSync' } }
  }
  , $a
}

function Invoke-PhaseProcess {
  param([string]$Script)
  $phaseArgs = Get-PhaseArgs $Script
  & $pwshExe -NoProfile -NonInteractive -File (Join-Path $scripts $Script) @phaseArgs
  if ($LASTEXITCODE -ne 0) { throw "$Script failed (exit $LASTEXITCODE)" }
}

$branches = [ordered]@{
  A = @('10-Network.ps1', '20-Dns.ps1', '50-FabricGateway.ps1')
  B = @(if ($InsideNetwork) { '30-UnityCatalog.ps1' })
  C = @('40-FabricWorkspace.ps1', '60-StorageTrustedAccess.ps1')
}
$tail = @('70-FabricConnections.ps1', '80-Mirror.ps1', '90-Validate.ps1')
if (-not $SkipNegative) { $tail += '91-NegativeTests.ps1' }
if (-not $InsideNetwork) {
  Write-Log '30-UnityCatalog skipped (no -InsideNetwork): the catalog, data and grants must already exist. Run it on a VNet-connected runner.' -Level Warn
}

$started = Get-Date
Invoke-PhaseProcess '00-Prereqs.ps1'

if ($Sequential) {
  foreach ($s in @($branches.Values | ForEach-Object { $_ })) { Invoke-PhaseProcess $s }
} else {
  $jobs = foreach ($name in $branches.Keys) {
    $list = @($branches[$name])
    if (-not $list) { continue }
    Start-ThreadJob -Name "branch-$name" -ScriptBlock {
      param($List, $Exe, $Dir, $ArgMap)
      foreach ($s in $List) {
        $a = @($ArgMap[$s])
        & $Exe -NoProfile -NonInteractive -File (Join-Path $Dir $s) @a 2>&1 | ForEach-Object { "[$s] $_" }
        if ($LASTEXITCODE -ne 0) { throw "$s failed (exit $LASTEXITCODE)" }
      }
    } -ArgumentList $list, $pwshExe, $scripts, (& {
      $m = @{}; foreach ($s in $list) { $m[$s] = Get-PhaseArgs $s }; $m
    })
  }
  $failed = @()
  foreach ($j in $jobs) {
    $null = Wait-Job $j
    Receive-Job $j -ErrorAction Continue -ErrorVariable jobErr | Write-Host
    if ($j.State -ne 'Completed' -or $jobErr) { $failed += "$($j.Name): $($jobErr -join '; ')" }
    Remove-Job $j
  }
  if ($failed) { throw "Parallel branch failure(s): $($failed -join ' | ')" }
}

foreach ($s in $tail) { Invoke-PhaseProcess $s }
Write-Log ("All phases done in {0:N0} min" -f ((Get-Date) - $started).TotalMinutes) -Level Pass
