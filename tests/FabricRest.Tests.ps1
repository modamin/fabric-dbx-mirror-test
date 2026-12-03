#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

BeforeAll {
  Import-Module "$PSScriptRoot/../lib/FabricRest.psm1" -Force

  function New-FakeResponse {
    param([int]$Status, $Body, [hashtable]$Headers = @{})
    [pscustomobject]@{
      StatusCode = $Status
      Content    = if ($null -ne $Body) { $Body | ConvertTo-Json -Depth 10 } else { '' }
      Headers    = $Headers
    }
  }
}

Describe 'Invoke-FabricApi' {
  BeforeEach {
    Mock -ModuleName FabricRest Get-AzAccessToken { [pscustomobject]@{ Token = 'tok' } }
    Mock -ModuleName FabricRest Start-Sleep { }
  }

  It 'returns the parsed body on 200' {
    Mock -ModuleName FabricRest Invoke-WebRequest { New-FakeResponse 200 @{ id = 'w1' } }
    (Invoke-FabricApi -Path 'workspaces/w1').id | Should -Be 'w1'
  }

  It 'returns the parsed body on 201 and builds the full URL' {
    Mock -ModuleName FabricRest Invoke-WebRequest { New-FakeResponse 201 @{ id = 'g1' } }
    (Invoke-FabricApi -Method POST -Path 'gateways' -Body @{ a = 1 }).id | Should -Be 'g1'
    Should -Invoke -ModuleName FabricRest Invoke-WebRequest -Times 1 -ParameterFilter {
      $Uri -eq 'https://api.fabric.microsoft.com/v1/gateways' -and $Method -eq 'POST' -and $Body -match '"a"'
    }
  }

  It 'sends a fresh bearer token on every attempt' {
    $script:n = 0
    Mock -ModuleName FabricRest Invoke-WebRequest { $script:n++; if ($script:n -eq 1) { New-FakeResponse 429 $null } else { New-FakeResponse 200 @{} } }
    $null = Invoke-FabricApi -Path 'x'
    Should -Invoke -ModuleName FabricRest Get-AzAccessToken -Times 2 -Exactly
  }

  It 'polls a 202 and returns the operation when -HasResult is not set' {
    Mock -ModuleName FabricRest Invoke-WebRequest -ParameterFilter { $Uri -like '*/operations/op1' } { New-FakeResponse 200 @{ status = 'Succeeded' } }
    Mock -ModuleName FabricRest Invoke-WebRequest -ParameterFilter { $Uri -like '*/provisionIdentity' } {
      New-FakeResponse 202 $null @{ Location = @('https://api.fabric.microsoft.com/v1/operations/op1'); 'Retry-After' = @('1') }
    }
    (Invoke-FabricApi -Method POST -Path 'workspaces/w/provisionIdentity').status | Should -Be 'Succeeded'
    Should -Invoke -ModuleName FabricRest Invoke-WebRequest -Times 0 -ParameterFilter { $Uri -like '*/result' }
  }

  It 'fetches /result after a 202 when -HasResult is set' {
    Mock -ModuleName FabricRest Invoke-WebRequest -ParameterFilter { $Uri -like '*/operations/op2/result' } { New-FakeResponse 200 @{ id = 'item' } }
    Mock -ModuleName FabricRest Invoke-WebRequest -ParameterFilter { $Uri -like '*/operations/op2' } { New-FakeResponse 200 @{ status = 'Succeeded' } }
    Mock -ModuleName FabricRest Invoke-WebRequest -ParameterFilter { $Uri -like '*/items' } {
      New-FakeResponse 202 $null @{ Location = @('https://api.fabric.microsoft.com/v1/operations/op2') }
    }
    (Invoke-FabricApi -Method POST -Path 'workspaces/w/items' -HasResult).id | Should -Be 'item'
  }

  It 'falls back to x-ms-operation-id when Location is missing' {
    Mock -ModuleName FabricRest Invoke-WebRequest -ParameterFilter { $Uri -eq 'https://api.fabric.microsoft.com/v1/operations/op3' } { New-FakeResponse 200 @{ status = 'Succeeded' } }
    Mock -ModuleName FabricRest Invoke-WebRequest -ParameterFilter { $Uri -like '*/refresh' } { New-FakeResponse 202 $null @{ 'x-ms-operation-id' = @('op3') } }
    (Invoke-FabricApi -Method POST -Path 'refresh').status | Should -Be 'Succeeded'
  }

  It 'throws with the operation error when the LRO fails' {
    Mock -ModuleName FabricRest Invoke-WebRequest -ParameterFilter { $Uri -like '*/operations/op4' } {
      New-FakeResponse 200 @{ status = 'Failed'; error = @{ errorCode = 'Boom'; message = 'bad' } }
    }
    Mock -ModuleName FabricRest Invoke-WebRequest -ParameterFilter { $Uri -like '*/go' } {
      New-FakeResponse 202 $null @{ Location = @('https://api.fabric.microsoft.com/v1/operations/op4') }
    }
    $err = { Invoke-FabricApi -Method POST -Path 'go' } | Should -Throw -PassThru
    $err.Exception.Message | Should -Match 'Operation failed.*Boom'
    $err.Exception.Data['ErrorCode'] | Should -Be 'Boom'
  }

  It 'returns the raw 202 response with -NoWait' {
    Mock -ModuleName FabricRest Invoke-WebRequest { New-FakeResponse 202 $null @{ Location = @('https://x/operations/o') } }
    (Invoke-FabricApi -Method POST -Path 'go' -NoWait).StatusCode | Should -Be 202
  }

  It 'honours Retry-After on 429' {
    $script:n = 0
    Mock -ModuleName FabricRest Invoke-WebRequest { $script:n++; if ($script:n -eq 1) { New-FakeResponse 429 $null @{ 'Retry-After' = @('7') } } else { New-FakeResponse 200 @{ ok = $true } } }
    (Invoke-FabricApi -Path 'x').ok | Should -BeTrue
    Should -Invoke -ModuleName FabricRest Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 7 }
  }

  It 'backs off exponentially on 429 without Retry-After (no hot loop)' {
    $script:n = 0
    Mock -ModuleName FabricRest Invoke-WebRequest { $script:n++; if ($script:n -le 2) { New-FakeResponse 429 $null } else { New-FakeResponse 200 @{} } }
    $null = Invoke-FabricApi -Path 'x'
    Should -Invoke -ModuleName FabricRest Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 2 }
    Should -Invoke -ModuleName FabricRest Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 4 }
  }

  It 'retries a 5xx GET' {
    $script:n = 0
    Mock -ModuleName FabricRest Invoke-WebRequest { $script:n++; if ($script:n -eq 1) { New-FakeResponse 503 @{ errorCode = 'Unavailable' } } else { New-FakeResponse 200 @{ ok = 1 } } }
    (Invoke-FabricApi -Path 'x').ok | Should -Be 1
    Should -Invoke -ModuleName FabricRest Invoke-WebRequest -Times 2 -Exactly
  }

  It 'does not retry a plain 5xx POST' {
    Mock -ModuleName FabricRest Invoke-WebRequest { New-FakeResponse 500 @{ errorCode = 'InternalError'; message = 'oops'; requestId = 'r1' } }
    { Invoke-FabricApi -Method POST -Path 'x' -Body @{} } | Should -Throw
    Should -Invoke -ModuleName FabricRest Invoke-WebRequest -Times 1 -Exactly
  }

  It 'retries a POST when the error says isRetriable' {
    $script:n = 0
    Mock -ModuleName FabricRest Invoke-WebRequest { $script:n++; if ($script:n -eq 1) { New-FakeResponse 500 @{ errorCode = 'Busy'; isRetriable = $true } } else { New-FakeResponse 201 @{ id = 'c' } } }
    (Invoke-FabricApi -Method POST -Path 'x' -Body @{}).id | Should -Be 'c'
  }

  It 'puts status, errorCode and requestId on the exception' {
    Mock -ModuleName FabricRest Invoke-WebRequest { New-FakeResponse 409 @{ errorCode = 'DuplicateGatewayName'; message = 'dup'; requestId = 'req-42' } }
    $err = { Invoke-FabricApi -Method POST -Path 'gateways' -Body @{} } | Should -Throw -PassThru
    $err.Exception.Message | Should -Match 'requestId req-42'
    Get-FabricErrorCode $err | Should -Be 'DuplicateGatewayName'
    Get-FabricStatusCode $err | Should -Be 409
  }

  It 'stops after MaxAttempts' {
    Mock -ModuleName FabricRest Invoke-WebRequest { New-FakeResponse 429 $null }
    { Invoke-FabricApi -Path 'x' -MaxAttempts 3 } | Should -Throw '*429*'
    Should -Invoke -ModuleName FabricRest Invoke-WebRequest -Times 3 -Exactly
  }
}

Describe 'Get-FabricAll / Get-FabricByName' {
  BeforeEach {
    Mock -ModuleName FabricRest Get-AzAccessToken { [pscustomobject]@{ Token = 'tok' } }
    Mock -ModuleName FabricRest Start-Sleep { }
    Mock -ModuleName FabricRest Invoke-WebRequest -ParameterFilter { $Uri -eq 'https://api.fabric.microsoft.com/v1/gateways' } {
      New-FakeResponse 200 @{ value = @(@{ id = '1'; displayName = 'a' }, @{ id = 'p'; type = 'OnPremisesPersonal' }); continuationUri = 'https://api.fabric.microsoft.com/v1/gateways?continuationToken=t' }
    }
    Mock -ModuleName FabricRest Invoke-WebRequest -ParameterFilter { $Uri -like '*continuationToken=t' } {
      New-FakeResponse 200 @{ value = @(@{ id = '2'; displayName = 'b' }) }
    }
  }

  It 'follows continuationUri across pages' {
    $all = @(Get-FabricAll -Path 'gateways')
    $all.Count | Should -Be 3
    ($all | ForEach-Object id) -join ',' | Should -Be '1,p,2'
  }

  It 'finds by displayName on a later page and tolerates items without displayName' {
    (Get-FabricByName -Path 'gateways' -DisplayName 'b').id | Should -Be '2'
    Get-FabricByName -Path 'gateways' -DisplayName 'missing' | Should -BeNullOrEmpty
  }

  It 'returns an empty result for an empty page' {
    Mock -ModuleName FabricRest Invoke-WebRequest { New-FakeResponse 200 @{ value = @() } }
    @(Get-FabricAll -Path 'connections').Count | Should -Be 0
  }
}

Describe 'Get-RetryDelay' {
  It 'caps exponential backoff at 60 seconds' {
    Get-RetryDelay -Response ([pscustomobject]@{ Headers = @{} }) -Attempt 10 | Should -Be 60
  }
}
