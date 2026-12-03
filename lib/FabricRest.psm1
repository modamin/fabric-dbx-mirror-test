Set-StrictMode -Version 3.0

$script:FabricBase = 'https://api.fabric.microsoft.com/v1'

function Get-FabricToken {
  if ($env:FABRIC_DBX_AUTH -eq 'AzCli') {   # Az PowerShell access-token logins can't mint tokens for other resources
    $t = & az account get-access-token --resource 'https://api.fabric.microsoft.com' --query accessToken -o tsv --only-show-errors 2>$null
    if ($LASTEXITCODE -or -not $t) { throw "Couldn't get a Fabric token from the Azure CLI. Run 'az login'." }
    return "$t".Trim()
  }
  $t = Get-AzAccessToken -ResourceUrl 'https://api.fabric.microsoft.com'
  if ($t.Token -is [securestring]) { return ($t.Token | ConvertFrom-SecureString -AsPlainText) }
  return $t.Token
}

function Get-HeaderValue {   # first value of a response header, or $null (strict-mode safe; headers may be absent)
  param($Response, [Parameter(Mandatory)][string]$Name)
  if ($null -eq $Response -or -not $Response.PSObject.Properties['Headers'] -or $null -eq $Response.Headers) { return $null }
  $v = $Response.Headers[$Name]
  if ($null -eq $v) { return $null }
  @($v)[0]
}

function Get-RetryDelay {     # honour Retry-After; otherwise capped exponential backoff
  param($Response, [int]$Attempt)
  $ra = Get-HeaderValue $Response 'Retry-After'
  if ($ra) { return [int]$ra }
  [int][math]::Min(60, [math]::Pow(2, $Attempt))
}

function New-FabricApiException {
  param([string]$Message, [int]$StatusCode, $ErrorBody)
  $ex = [System.Exception]::new($Message)
  $ex.Data['StatusCode'] = $StatusCode
  $ex.Data['ErrorCode']  = if ($ErrorBody -and $ErrorBody.PSObject.Properties['errorCode']) { $ErrorBody.errorCode } else { $null }
  $ex.Data['RequestId']  = if ($ErrorBody -and $ErrorBody.PSObject.Properties['requestId']) { $ErrorBody.requestId } else { $null }
  $ex
}

function Get-FabricErrorCode {
  <# Returns the Fabric errorCode from an ErrorRecord/Exception thrown by Invoke-FabricApi, or $null. #>
  param([Parameter(Mandatory)]$ErrorRecord)
  $ex = if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) { $ErrorRecord.Exception } else { $ErrorRecord }
  if ($ex -and $ex.Data.Contains('ErrorCode')) { return $ex.Data['ErrorCode'] }
  $null
}

function Get-FabricStatusCode {
  param([Parameter(Mandatory)]$ErrorRecord)
  $ex = if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) { $ErrorRecord.Exception } else { $ErrorRecord }
  if ($ex -and $ex.Data.Contains('StatusCode')) { return [int]$ex.Data['StatusCode'] }
  $null
}

function Invoke-FabricApi {
  [CmdletBinding()]
  param(
    [ValidateSet('GET','POST','PATCH','PUT','DELETE')][string]$Method = 'GET',
    [Parameter(Mandatory)][string]$Path,          # e.g. 'workspaces' or full URL
    [object]$Body,
    [switch]$NoWait,                              # return 202 without polling
    [switch]$HasResult,                           # LRO exposes GET {operation}/result (e.g. item create)
    [int]$LroTimeoutMinutes = 30,
    [int]$MaxAttempts = 6
  )
  $uri  = if ($Path -match '^https://') { $Path } else { "$script:FabricBase/$Path" }
  $json = if ($null -ne $Body) { $Body | ConvertTo-Json -Depth 20 } else { $null }

  for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
    $headers = @{ Authorization = "Bearer $(Get-FabricToken)" }   # re-read each attempt; tokens expire during long runs
    $resp = Invoke-WebRequest -Method $Method -Uri $uri -Headers $headers -Body $json `
              -ContentType 'application/json' -SkipHttpErrorCheck
    $code = [int]$resp.StatusCode
    if ($code -in 200, 201) { return ($resp.Content ? ($resp.Content | ConvertFrom-Json) : $null) }
    if ($code -eq 202) {
      if ($NoWait) { return $resp }
      $loc = Get-HeaderValue $resp 'Location'
      if (-not $loc) { $loc = "$script:FabricBase/operations/$(Get-HeaderValue $resp 'x-ms-operation-id')" }
      return Wait-FabricOperation -Location $loc -RetryAfter (Get-RetryDelay $resp 3) `
               -HasResult:$HasResult -TimeoutMinutes $LroTimeoutMinutes
    }
    $err = $null
    if ($resp.Content) { $err = $resp.Content | ConvertFrom-Json -ErrorAction SilentlyContinue }
    $retriable = $err -and $err.PSObject.Properties['isRetriable'] -and $err.isRetriable
    # 429 and isRetriable are always safe; plain 5xx only for non-POST (a POST may have been applied)
    $retry = $code -eq 429 -or $retriable -or ($code -ge 500 -and $Method -ne 'POST')
    if ($retry -and $attempt -lt $MaxAttempts) { Start-Sleep -Seconds (Get-RetryDelay $resp $attempt); continue }
    $ec  = if ($err -and $err.PSObject.Properties['errorCode']) { $err.errorCode } else { '' }
    $msg = if ($err -and $err.PSObject.Properties['message']) { $err.message } else { '' }
    $rid = if ($err -and $err.PSObject.Properties['requestId']) { $err.requestId } else { '' }
    throw (New-FabricApiException -StatusCode $code -ErrorBody $err `
      -Message "Fabric API $Method ${uri} failed: $code $ec $msg (requestId $rid)")
  }
  throw (New-FabricApiException -StatusCode 0 -Message "Fabric API $Method ${uri}: retries exhausted")
}

function Wait-FabricOperation {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Location, [int]$RetryAfter = 15, [switch]$HasResult, [int]$TimeoutMinutes = 30)
  $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
  do {
    Start-Sleep -Seconds ([math]::Max($RetryAfter, 5))
    $op = Invoke-FabricApi -Path $Location
    switch ($op.status) {
      'Succeeded' { if ($HasResult) { return Invoke-FabricApi -Path "$Location/result" } else { return $op } }
      'Failed' {
        $opErr = if ($op.PSObject.Properties['error']) { $op.error } else { $null }
        throw (New-FabricApiException -StatusCode 0 -ErrorBody $opErr `
          -Message "Operation failed: $($opErr | ConvertTo-Json -Depth 10 -Compress)")
      }
    }
  } while ((Get-Date) -lt $deadline)
  throw (New-FabricApiException -StatusCode 0 -Message "Operation timed out after $TimeoutMinutes min: $Location")
}

function Get-FabricAll {      # follows continuationUri
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Path)
  $items = [System.Collections.Generic.List[object]]::new()
  $next = $Path
  while ($next) {
    $page = Invoke-FabricApi -Path $next
    if ($page -and $page.PSObject.Properties['value'] -and $page.value) { $items.AddRange([object[]]@($page.value)) }
    $next = if ($page -and $page.PSObject.Properties['continuationUri']) { $page.continuationUri } else { $null }
  }
  $items.ToArray()
}

function Get-FabricByName {   # idempotency helper
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$DisplayName)
  (Get-FabricAll -Path $Path) |
    Where-Object { $_.PSObject.Properties['displayName'] -and $_.displayName -eq $DisplayName } | Select-Object -First 1
}

Export-ModuleMember -Function Get-FabricToken, Get-RetryDelay, Invoke-FabricApi, Wait-FabricOperation,
  Get-FabricAll, Get-FabricByName, Get-FabricErrorCode, Get-FabricStatusCode
