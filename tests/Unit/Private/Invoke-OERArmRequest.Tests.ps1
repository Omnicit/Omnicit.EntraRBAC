BeforeAll {
    Import-Module Omnicit.EntraRBAC -Force
    . "$PSScriptRoot/../TestHelpers/OERTransportTripwire.ps1"
    Install-OERTransportTripwire
    . "$PSScriptRoot/../TestHelpers/OERConfirmHost.ps1"
}

AfterAll {
    try { Assert-OERTransportTripwire } finally { Uninstall-OERTransportTripwire }
}

Describe 'Invoke-OERArmRequest' {
    BeforeEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                AuthMethod     = 'Interactive'
                TenantId       = 'organizations'
                Access         = 'ReadWrite'
                ArmToken       = (ConvertTo-SecureString 'fake-arm-token' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
        }
    }

    It 'returns the parsed JSON body on success' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest {
                [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"/subscriptions/abc"}]}' }
            }
            $Result = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'
            @($Result.value)[0].id | Should -Be '/subscriptions/abc'
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'GET' -and
                $Uri -eq 'https://management.azure.com/subscriptions?api-version=2022-12-01' -and
                $Headers.Authorization -like 'Bearer *' -and
                $SkipHttpErrorCheck -eq $true
            }
        }
    }

    It 'sends the cached bearer token to the ARM host' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{}' } }
            $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $Headers.Authorization -eq 'Bearer fake-arm-token' -and
                $Uri -like 'https://management.azure.com/*'
            }
        }
    }

    It 'serializes -Body to a JSON payload with the json content type' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 201; Content = '{"id":"x"}' } }
            $null = Invoke-OERArmRequest -Method PUT -Path '/x?api-version=2022-04-01' -Body @{ properties = @{ principalId = 'p1' } }
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'PUT' -and
                ($Body | ConvertFrom-Json).properties.principalId -eq 'p1' -and
                $ContentType -eq 'application/json'
            }
        }
    }

    It 'returns $null for an empty 204 response' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 204; Content = '' } }
            Invoke-OERArmRequest -Method DELETE -Path '/x?api-version=2022-04-01' | Should -BeNullOrEmpty
        }
    }

    It 'throws a converted ErrorRecord on a non-2xx response' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest {
                [PSCustomObject]@{ StatusCode = 403; Content = '{"error":{"code":"AuthorizationFailed","message":"denied"}}' }
            }
            { Invoke-OERArmRequest -Path '/x?api-version=2022-12-01' } |
                Should -Throw -ErrorId 'AuthorizationFailed'
        }
    }

    It 'forces re-auth and retries once on 401 for interactive sessions' {
        InModuleScope Omnicit.EntraRBAC {
            $script:ArmCallCount = 0
            Mock Initialize-OERAuth { }
            Mock Invoke-WebRequest {
                $script:ArmCallCount++
                if ($script:ArmCallCount -eq 1) { [PSCustomObject]@{ StatusCode = 401; Content = '' } }
                else { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[]}' } }
            }
            $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'
            Should -Invoke Invoke-WebRequest -Times 2 -Exactly
            Should -Invoke Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh -and $IncludeARM }
        }
    }

    It 'forwards the cached ClientId when force-refreshing after a 401' {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                TenantId       = 'contoso.onmicrosoft.com'
                AuthMethod     = 'ManagedIdentity'
                ClientId       = 'aaaa0000-0000-0000-0000-000000000099'
                ArmToken       = (ConvertTo-SecureString 'token' -AsPlainText -Force)
                ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                ArmResourceUrl = 'https://management.azure.com'
            }
            $script:ArmCallCount = 0
            Mock Invoke-WebRequest {
                $script:ArmCallCount++
                if ($script:ArmCallCount -eq 1) { [PSCustomObject]@{ StatusCode = 401; Content = '{}' } }
                else { [PSCustomObject]@{ StatusCode = 200; Content = '{"id":"ok"}' } }
            }
            $script:CapturedRefreshParams = $null
            # An explicit param() block is required here: Pester's mock body does not populate
            # $PSBoundParameters unless the scriptblock declares matching parameters (verified --
            # without this, $PSBoundParameters.Keys is empty even though the splat was passed).
            Mock Initialize-OERAuth {
                param($TenantId, $AuthMethod, $ClientId, $ClientSecret, $Certificate, $CertificatePath, $IncludeARM, $ClaimsChallenge, $ForceRefresh)
                $script:CapturedRefreshParams = $PSBoundParameters
            }

            $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'

            $script:CapturedRefreshParams.ContainsKey('ClientId') | Should -BeTrue
            $script:CapturedRefreshParams['ClientId'] | Should -Be 'aaaa0000-0000-0000-0000-000000000099'
        }
    }

    It 'omits ClientId when the cached state has none' {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                TenantId       = 'contoso.onmicrosoft.com'
                AuthMethod     = 'Interactive'
                ClientId       = $null
                ArmToken       = (ConvertTo-SecureString 'token' -AsPlainText -Force)
                ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                ArmResourceUrl = 'https://management.azure.com'
            }
            $script:ArmCallCount = 0
            Mock Invoke-WebRequest {
                $script:ArmCallCount++
                if ($script:ArmCallCount -eq 1) { [PSCustomObject]@{ StatusCode = 401; Content = '{}' } }
                else { [PSCustomObject]@{ StatusCode = 200; Content = '{"id":"ok"}' } }
            }
            $script:CapturedRefreshParams = $null
            # An explicit param() block is required here: Pester's mock body does not populate
            # $PSBoundParameters unless the scriptblock declares matching parameters (verified --
            # without this, $PSBoundParameters.Keys is empty even though the splat was passed).
            Mock Initialize-OERAuth {
                param($TenantId, $AuthMethod, $ClientId, $ClientSecret, $Certificate, $CertificatePath, $IncludeARM, $ClaimsChallenge, $ForceRefresh)
                $script:CapturedRefreshParams = $PSBoundParameters
            }

            $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'

            $script:CapturedRefreshParams.ContainsKey('ClientId') | Should -BeFalse
        }
    }

    It 'does not retry 401 for app-only sessions and throws a clear error' {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState.AuthMethod = 'ClientSecret'
            Mock Initialize-OERAuth { }
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 401; Content = '' } }
            { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } |
                Should -Throw -ErrorId 'AppOnlyTokenRefreshUnsatisfiable'
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly
            Should -Invoke Initialize-OERAuth -Times 0 -Exactly
        }
    }

    It 'wraps a transport-level exception as ArmTransportError without chaining or leaving the raw record' {
        $global:Error.Clear()
        InModuleScope Omnicit.EntraRBAC {
            $TransportException = [System.Exception]::new('socket failure carrying Authorization: Bearer LEAKED')
            Mock Invoke-WebRequest { throw $TransportException }

            $Caught = $null
            try {
                Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'
            } catch {
                Remove-OERErrorRecord -Record $PSItem
                $Caught = $PSItem
            }

            $Caught.FullyQualifiedErrorId | Should -Match 'ArmTransportError'
            $Caught.Exception.InnerException | Should -BeNullOrEmpty
            @($global:Error | Where-Object { [object]::ReferenceEquals($PSItem.Exception, $TransportException) }) |
                Should -BeNullOrEmpty
        }
    }

    It 'converts a second 401 after the retry instead of looping' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Initialize-OERAuth { }
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 401; Content = '' } }
            { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } |
                Should -Throw -ErrorId 'Unauthorized'
            Should -Invoke Invoke-WebRequest -Times 2 -Exactly
            Should -Invoke Initialize-OERAuth -Times 1 -Exactly
        }
    }

    It 'aggregates pages across nextLink with -All, converting absolute URLs to paths' {
        InModuleScope Omnicit.EntraRBAC {
            $script:ArmCallCount = 0
            Mock Invoke-WebRequest {
                $script:ArmCallCount++
                if ($script:ArmCallCount -eq 1) {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subscriptions?api-version=2022-12-01&$skipToken=t1"}' }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}]}' }
                }
            }
            $Result = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All
            @($Result.value).Count | Should -Be 2
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $Uri -eq 'https://management.azure.com/subscriptions?api-version=2022-12-01&$skipToken=t1'
            }
        }
    }

    It 'throws the converted error when a later page fails during -All paging' {
        InModuleScope Omnicit.EntraRBAC {
            $script:ArmCallCount = 0
            Mock Invoke-WebRequest {
                $script:ArmCallCount++
                if ($script:ArmCallCount -eq 1) {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subscriptions?api-version=2022-12-01&$skipToken=t1"}' }
                } else {
                    [PSCustomObject]@{ StatusCode = 500; Content = '{"error":{"code":"InternalServerError","message":"boom"}}' }
                }
            }
            { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All } |
                Should -Throw -ErrorId 'InternalServerError'
        }
    }

    It 'follows @nextLink (management group list shape) with -All' {
        InModuleScope Omnicit.EntraRBAC {
            $script:ArmCallCount = 0
            Mock Invoke-WebRequest {
                $script:ArmCallCount++
                if ($script:ArmCallCount -eq 1) {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"mg1"}],"@nextLink":"https://management.azure.com/providers/Microsoft.Management/managementGroups?api-version=2020-05-01&$skiptoken=t2"}' }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"mg2"}],"@nextLink":null}' }
                }
            }
            $Result = Invoke-OERArmRequest -Path '/providers/Microsoft.Management/managementGroups?api-version=2020-05-01' -All
            @($Result.value).Count | Should -Be 2
        }
    }

    # Entities - List (Get-OERManagementGroupParent) is a POST that pages: each later page must go
    # out as the first request did, with POST and here no body, never as a GET.
    It 'sends every page of a POST -All with POST and no body, as the first request, and aggregates both pages' {
        InModuleScope Omnicit.EntraRBAC {
            $script:ArmCallCount = 0
            Mock Invoke-WebRequest {
                $script:ArmCallCount++
                if ($script:ArmCallCount -eq 1) {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"mg-a"}],"nextLink":"https://management.azure.com/providers/Microsoft.Management/getEntities?api-version=2020-05-01&$view=GroupsOnly&$skiptoken=t3"}' }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"mg-b"}],"nextLink":null}' }
                }
            }

            $Result = Invoke-OERArmRequest -Method POST -Path '/providers/Microsoft.Management/getEntities?api-version=2020-05-01&$view=GroupsOnly' -All

            @($Result.value.id) | Should -Be @('mg-a', 'mg-b')
            Should -Invoke Invoke-WebRequest -Times 2 -Exactly
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $Uri -eq 'https://management.azure.com/providers/Microsoft.Management/getEntities?api-version=2020-05-01&$view=GroupsOnly' -and
                $Method -eq 'POST' -and $null -eq $Body -and $null -eq $ContentType
            }
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $Uri -eq 'https://management.azure.com/providers/Microsoft.Management/getEntities?api-version=2020-05-01&$view=GroupsOnly&$skiptoken=t3' -and
                $Method -eq 'POST' -and $null -eq $Body -and $null -eq $ContentType
            }
        }
    }

    It 'force-refreshes and retries once when a PAGE fetch 401s, and does not refresh twice' {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                TenantId       = 'contoso'
                AuthMethod     = 'Interactive'
                ClientId       = ''
                ArmToken       = [System.Net.NetworkCredential]::new('', 'tok').SecurePassword
                ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                ArmResourceUrl = 'https://management.azure.com'
            }
            Mock Initialize-OERAuth { }

            # Page 1 OK (with a nextLink), page 2 401 once, then OK after the refresh.
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                switch ($script:Call) {
                    1 { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skip=1"}' } }
                    2 { [PSCustomObject]@{ StatusCode = 401; Content = '{"error":{"code":"ExpiredAuthenticationToken"}}' } }
                    default { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}]}' } }
                }
            }

            $Result = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All

            @($Result.value).Count | Should -Be 2
            @($Result.value.id)    | Should -Be @('a', 'b')
            Should -Invoke Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh -and $IncludeARM }
            Should -Invoke Invoke-WebRequest -Times 3 -Exactly
        }
    }

    It 'surfaces an app-only page 401 as AppOnlyTokenRefreshUnsatisfiable instead of refreshing' {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                TenantId       = 'contoso'
                AuthMethod     = 'ClientSecret'
                ClientId       = 'app-id'
                ArmToken       = [System.Net.NetworkCredential]::new('', 'tok').SecurePassword
                ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                ArmResourceUrl = 'https://management.azure.com'
            }
            Mock Initialize-OERAuth { }
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call -eq 1) {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skip=1"}' }
                } else {
                    [PSCustomObject]@{ StatusCode = 401; Content = '{"error":{"code":"ExpiredAuthenticationToken"}}' }
                }
            }

            { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All } |
                Should -Throw -ErrorId 'AppOnlyTokenRefreshUnsatisfiable'
            Should -Invoke Initialize-OERAuth -Times 0
        }
    }

    It 'budgets exactly one refresh across a two-page 401 walk, not one refresh per page' {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                TenantId       = 'contoso'
                AuthMethod     = 'Interactive'
                ClientId       = ''
                ArmToken       = [System.Net.NetworkCredential]::new('', 'tok').SecurePassword
                ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                ArmResourceUrl = 'https://management.azure.com'
            }
            # Count refresh invocations directly in the mock body. Should -Invoke -Times can make
            # this assertion too, but ONLY with -Exactly: a bare -Times is "at least N" (Pester
            # 5.7.1 Mock.ps1) and would not catch a per-page refresh. Never drop -Exactly from one.
            # (-Times 0 is the single exception: Pester treats a zero count as exact either way.)
            # The counter is kept because it ALSO proves the mock body ran at all, which is the
            # control this test's "exactly one refresh" claim rests on.
            $script:RefreshCount = 0
            Mock Initialize-OERAuth { $script:RefreshCount++ }

            # Page 1 OK (nextLink), page 2 401 once then OK (nextLink), page 3 401 again. The single
            # per-call refresh budget was already spent recovering page 2, so page 3's 401 is NOT
            # retried -- it converts to a thrown error instead of triggering a second refresh.
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                switch ($script:Call) {
                    1 { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skip=1"}' } }
                    2 { [PSCustomObject]@{ StatusCode = 401; Content = '{"error":{"code":"ExpiredAuthenticationToken"}}' } }
                    3 { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skip=2"}' } }
                    default { [PSCustomObject]@{ StatusCode = 401; Content = '{"error":{"code":"ExpiredAuthenticationToken"}}' } }
                }
            }

            { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All } |
                Should -Throw -ErrorId 'ExpiredAuthenticationToken'
            $script:RefreshCount | Should -Be 1
        }
    }

    It 'carries the response headers through the normalization to the status logic' {
        InModuleScope Omnicit.EntraRBAC {
            # The header value is proved to have SURVIVED by the only observable that depends on it:
            # a 429 whose Retry-After says 7 produces a 7-second wait. Without the Headers property
            # on the normalized shape there is no 7 to find, and the wait would be the exponential
            # fallback of 1 s instead.
            Mock Start-Sleep { }
            $script:ArmCallCount = 0
            Mock Invoke-WebRequest {
                $script:ArmCallCount++
                if ($script:ArmCallCount -eq 1) {
                    [PSCustomObject]@{
                        StatusCode = 429
                        Content    = '{"error":{"code":"TooManyRequests","message":"slow down"}}'
                        Headers    = @{ 'Retry-After' = @('7') }
                    }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[]}'; Headers = @{} }
                }
            }
            $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 7 }
        }
    }

    It 'still forces re-auth and retries once on 401 when the response carries headers' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Initialize-OERAuth { }
            $script:ArmCallCount = 0
            Mock Invoke-WebRequest {
                $script:ArmCallCount++
                if ($script:ArmCallCount -eq 1) {
                    [PSCustomObject]@{ StatusCode = 401; Content = ''; Headers = @{ 'x-ms-request-id' = @('r1') } }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[]}'; Headers = @{ 'x-ms-request-id' = @('r2') } }
                }
            }
            $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'
            Should -Invoke Invoke-WebRequest -Times 2 -Exactly
            Should -Invoke Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh -and $IncludeARM }
        }
    }

    It 'still converts a non-2xx response that carries headers' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest {
                [PSCustomObject]@{
                    StatusCode = 403
                    Content    = '{"error":{"code":"AuthorizationFailed","message":"denied"}}'
                    Headers    = @{ 'x-ms-request-id' = @('r1'); 'Authorization' = @('Bearer LEAKED') }
                }
            }
            { Invoke-OERArmRequest -Path '/x?api-version=2022-12-01' } |
                Should -Throw -ErrorId 'AuthorizationFailed'
        }
    }

    It 'still aggregates pages when every page carries headers' {
        InModuleScope Omnicit.EntraRBAC {
            $script:ArmCallCount = 0
            Mock Invoke-WebRequest {
                $script:ArmCallCount++
                if ($script:ArmCallCount -eq 1) {
                    [PSCustomObject]@{
                        StatusCode = 200
                        Content    = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subscriptions?api-version=2022-12-01&$skipToken=t1"}'
                        Headers    = @{ 'x-ms-request-id' = @('r1') }
                    }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}]}'; Headers = @{ 'x-ms-request-id' = @('r2') } }
                }
            }
            $Result = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All
            @($Result.value).Count | Should -Be 2
        }
    }

    It 'never writes header material to the verbose stream' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest {
                [PSCustomObject]@{
                    StatusCode = 200
                    Content    = '{}'
                    Headers    = @{
                        'Authorization'              = @('Bearer NOT-A-REAL-TOKEN-super-secret')
                        'x-ms-request-id'            = @('11111111-2222-3333-4444-555555555555')
                        'client-request-id'          = @('66666666-7777-8888-9999-000000000000')
                        'x-ms-correlation-request-id' = @('abcdefab-cdef-abcd-efab-cdefabcdefab')
                    }
                }
            }
            $Verbose = (Invoke-OERArmRequest -Path '/x?api-version=2022-12-01' -Verbose 4>&1) |
                Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }
            $Text = $Verbose.Message -join "`n"
            $Text | Should -Not -Match '(?i)bearer'
            $Text | Should -Not -Match '11111111-2222-3333-4444-555555555555'
            $Text | Should -Not -Match '66666666-7777-8888-9999-000000000000'
            $Text | Should -Not -Match 'abcdefab-cdef-abcd-efab-cdefabcdefab'
            # Control: the verbose stream was NOT empty, so the four negative assertions above had
            # something to be false about. Without this a wrapper that emitted nothing would pass.
            $Text | Should -Match '\[Invoke-OERArmRequest\] GET /x'
        }
    }
}

Describe 'Invoke-OERArmRequest verbose output' {
    BeforeEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                AuthMethod     = 'Interactive'
                TenantId       = 'organizations'
                ArmToken       = (ConvertTo-SecureString 'fake-arm-token' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
        }
    }

    It 'emits one verbose line naming the method and path' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest {
                [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[]}' }
            }
            $Verbose = (Invoke-OERArmRequest -Method GET -Path '/subscriptions?api-version=2022-12-01' -Verbose 4>&1) |
                Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }
            ($Verbose.Message -join "`n") | Should -Match '\[Invoke-OERArmRequest\] GET /subscriptions\?api-version=2022-12-01'
        }
    }

    It 'never writes the request body or a bearer token to the verbose stream' {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState.ArmToken = (ConvertTo-SecureString 'NOT-A-REAL-TOKEN-super-secret' -AsPlainText -Force)
            Mock Invoke-WebRequest {
                [PSCustomObject]@{ StatusCode = 200; Content = '{}' }
            }
            $Verbose = (Invoke-OERArmRequest -Method PUT -Path '/x?api-version=2022-04-01' -Body @{ secretish = 'do-not-log-me' } -Verbose 4>&1) |
                Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }
            $Text = $Verbose.Message -join "`n"
            $Text | Should -Not -Match 'do-not-log-me'
            $Text | Should -Not -Match 'NOT-A-REAL-TOKEN-super-secret'
            $Text | Should -Not -Match '(?i)bearer'
        }
    }

    It 'emits a verbose line per page when paging' {
        InModuleScope Omnicit.EntraRBAC {
            $script:ArmCallCount = 0
            Mock Invoke-WebRequest {
                $script:ArmCallCount++
                if ($script:ArmCallCount -eq 1) {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[1],"nextLink":"https://management.azure.com/next?api-version=2022-12-01"}' }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[2]}' }
                }
            }
            $Verbose = (Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All -Verbose 4>&1) |
                Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }
            @($Verbose | Where-Object { $_.Message -match '\[Invoke-OERArmRequest\] GET ' }).Count | Should -Be 2
        }
    }
}

Describe 'Invoke-OERArmRequest throttling' {
    BeforeEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                AuthMethod     = 'Interactive'
                TenantId       = 'organizations'
                ArmToken       = (ConvertTo-SecureString 'fake-arm-token' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
        }
    }

    It 'retries a 429 and honours Retry-After in seconds' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }          # MUST be mocked: a real sleep makes the gate slow and flaky
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call -eq 1) {
                    [PSCustomObject]@{ StatusCode = 429; Content = '{"error":{"code":"TooManyRequests"}}'; Headers = @{ 'Retry-After' = @('60') } }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}]}'; Headers = @{} }
                }
            }
            $Result = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'
            @($Result.value)[0].id | Should -Be 'a'
            Should -Invoke Invoke-WebRequest -Times 2 -Exactly
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 60 }
        }
    }

    It 'reads Retry-After case-insensitively' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call -eq 1) {
                    [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{ 'retry-after' = @('11') } }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{}'; Headers = @{} }
                }
            }
            $null = Invoke-OERArmRequest -Path '/x?api-version=2022-12-01'
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 11 }
        }
    }

    It 'honours an HTTP-date Retry-After rather than reading it as zero seconds' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            $HttpDate = [DateTime]::UtcNow.AddSeconds(45).ToString('R')
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call -eq 1) {
                    [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{ 'Retry-After' = @($HttpDate) } }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{}'; Headers = @{} }
                }
            }
            $null = Invoke-OERArmRequest -Path '/x?api-version=2022-12-01'
            # A ~45 s date, allowing for clock drift and rounding across the call.
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -ge 40 -and $Seconds -le 46 }
        }
    }

    It 'falls back to exponential backoff when a 429 carries no Retry-After' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call -le 2) {
                    [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{} }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{}'; Headers = @{} }
                }
            }
            $null = Invoke-OERArmRequest -Path '/x?api-version=2022-12-01'
            # 2^0 = 1, then 2^1 = 2.
            Should -Invoke Start-Sleep -Times 2 -Exactly
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 1 }
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 2 }
        }
    }

    It 'falls back to exponential backoff when Retry-After cannot be parsed, never to zero' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call -eq 1) {
                    [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{ 'Retry-After' = @('not-a-number') } }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{}'; Headers = @{} }
                }
            }
            $null = Invoke-OERArmRequest -Path '/x?api-version=2022-12-01'
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 1 }
            Should -Invoke Start-Sleep -Times 0 -ParameterFilter { $Seconds -le 0 }
        }
    }

    It 'clamps a single wait to 120 seconds' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call -eq 1) {
                    [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{ 'Retry-After' = @('100000') } }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{}'; Headers = @{} }
                }
            }
            $null = Invoke-OERArmRequest -Path '/x?api-version=2022-12-01'
            # Unfiltered TOTAL first. Without it the two filtered assertions below only say "one wait
            # of 120 s happened and none over 120 s", which a path that ALSO slept some third, smaller
            # value would satisfy. Pinning the total to one closes that.
            Should -Invoke Start-Sleep -Times 1 -Exactly
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 120 }
            Should -Invoke Start-Sleep -Times 0 -ParameterFilter { $Seconds -gt 120 }
        }
    }

    It 'clamps a Retry-After of 0 up to one second so the budget is always spent' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call -eq 1) {
                    [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{ 'Retry-After' = @('0') } }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{}'; Headers = @{} }
                }
            }
            $null = Invoke-OERArmRequest -Path '/x?api-version=2022-12-01'
            # Unfiltered TOTAL first, for the same reason as the 120 s clamp above: a filtered
            # assertion alone cannot see a second sleep at some other value.
            Should -Invoke Start-Sleep -Times 1 -Exactly
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 1 }
        }
    }

    It 'retries a 503 that carries Retry-After' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call -eq 1) {
                    [PSCustomObject]@{ StatusCode = 503; Content = '{}'; Headers = @{ 'Retry-After' = @('5') } }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"ok":true}'; Headers = @{} }
                }
            }
            $Result = Invoke-OERArmRequest -Path '/x?api-version=2022-12-01'
            $Result.ok | Should -BeTrue
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 5 }
        }
    }

    It 'does NOT retry a 503 with no Retry-After' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            Mock Invoke-WebRequest {
                [PSCustomObject]@{ StatusCode = 503; Content = '{"error":{"code":"ServiceUnavailable","message":"down"}}'; Headers = @{} }
            }
            { Invoke-OERArmRequest -Path '/x?api-version=2022-12-01' } |
                Should -Throw -ErrorId 'ServiceUnavailable'
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly
            Should -Invoke Start-Sleep -Times 0
        }
    }

    It 'does not retry an ordinary failure such as 403' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            Mock Invoke-WebRequest {
                [PSCustomObject]@{ StatusCode = 403; Content = '{"error":{"code":"AuthorizationFailed","message":"denied"}}'; Headers = @{ 'Retry-After' = @('30') } }
            }
            { Invoke-OERArmRequest -Path '/x?api-version=2022-12-01' } |
                Should -Throw -ErrorId 'AuthorizationFailed'
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly
            Should -Invoke Start-Sleep -Times 0
        }
    }

    It 'gives up when the per-REQUEST wait budget cannot cover the next wait, and says so' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            # 120 s per wait (clamped from 300). 300 s of budget buys exactly two waits; the third
            # request's 120 s wait does not fit in the 60 s left, so the loop gives up.
            Mock Invoke-WebRequest {
                [PSCustomObject]@{ StatusCode = 429; Content = '{"error":{"code":"TooManyRequests"}}'; Headers = @{ 'Retry-After' = @('300') } }
            }
            # No -Verbose 4>&1 here on purpose: nothing reads the verbose stream in this test, and a
            # redirection inside a { } | Should -Throw scriptblock discards the records it captures,
            # so leaving it in would read as a capture that is not one.
            { Invoke-OERArmRequest -Path '/x?api-version=2022-12-01' } |
                Should -Throw -ErrorId 'TooManyRequests'
            Should -Invoke Start-Sleep -Times 2 -Exactly
            Should -Invoke Invoke-WebRequest -Times 3 -Exactly
        }
    }

    It 'names the per-REQUEST budget in the give-up verbose line' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            Mock Invoke-WebRequest {
                [PSCustomObject]@{ StatusCode = 429; Content = '{"error":{"code":"TooManyRequests"}}'; Headers = @{ 'Retry-After' = @('300') } }
            }
            # Accumulate into a List as the records STREAM out, never with "$Records = <expr>":
            # the command ends by throwing, and an assignment whose right-hand side throws never
            # completes, so every verbose record emitted before the throw would be discarded and
            # the assertion below would run against an empty string -- passing only for -Not
            # matches and failing for real ones. The List is mutated in place, so what arrived
            # before the throw survives.
            $Records = [System.Collections.Generic.List[object]]::new()
            try { Invoke-OERArmRequest -Path '/x?api-version=2022-12-01' -Verbose 4>&1 | ForEach-Object { $Records.Add($PSItem) } }
            catch { Remove-OERErrorRecord -Record $PSItem }
            $Text = (@($Records | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }).Message) -join "`n"
            # Control first, so the give-up assertion below cannot pass on an empty capture.
            $Text | Should -Match 'Throttled'
            $Text | Should -Match 'per-REQUEST budget remain'
        }
    }

    It 'stops at the hard cap of 10 retries when Retry-After stays small' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            Mock Invoke-WebRequest {
                [PSCustomObject]@{ StatusCode = 429; Content = '{"error":{"code":"TooManyRequests"}}'; Headers = @{ 'Retry-After' = @('1') } }
            }
            { Invoke-OERArmRequest -Path '/x?api-version=2022-12-01' } |
                Should -Throw -ErrorId 'TooManyRequests'
            # 10 waits of 1 s spends only 10 s of the 300 s budget: the cap is what binds, and
            # without it this server would be hammered ~300 times.
            Should -Invoke Start-Sleep -Times 10 -Exactly
            Should -Invoke Invoke-WebRequest -Times 11 -Exactly
        }
    }

    It 'backs off on the -All paging path too' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                switch ($script:Call) {
                    1 { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skip=1"}'; Headers = @{} } }
                    2 { [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{ 'Retry-After' = @('9') } } }
                    default { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}]}'; Headers = @{} } }
                }
            }
            $Result = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All
            @($Result.value.id) | Should -Be @('a', 'b')
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 9 }
        }
    }

    It 'gives each PAGE its own per-request budget while sharing the per-call deadline' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            # Two pages, each throttled once for 120 s. A shared per-request budget would still
            # allow both; what this proves is that page 2 is not refused merely since page 1 spent
            # 120 s -- the per-REQUEST budget resets per page.
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                switch ($script:Call) {
                    1 { [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{ 'Retry-After' = @('120') } } }
                    2 { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skip=1"}'; Headers = @{} } }
                    3 { [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{ 'Retry-After' = @('120') } } }
                    default { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}]}'; Headers = @{} } }
                }
            }
            $Result = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All
            @($Result.value.id) | Should -Be @('a', 'b')
            Should -Invoke Start-Sleep -Times 2 -Exactly -ParameterFilter { $Seconds -eq 120 }
        }
    }

    It 'enforces the per-CALL deadline across pages and never returns a truncated collection' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            # Every page answers 429 with a 120 s Retry-After forever. The per-request budget lets
            # each page spend at most 240 s (two waits; the third does not fit in the 60 s left), so
            # the 900 s per-CALL deadline binds on page 4 and the whole call fails. It must THROW,
            # not return the pages already aggregated.
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                # Odd calls: a page that succeeds and points at the next. Even calls: a throttle.
                if ($script:Call % 2 -eq 1) {
                    [PSCustomObject]@{ StatusCode = 200; Content = ('{"value":[{"id":"p"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skip=' + $script:Call + '"}'); Headers = @{} }
                } else {
                    [PSCustomObject]@{ StatusCode = 429; Content = '{"error":{"code":"TooManyRequests"}}'; Headers = @{ 'Retry-After' = @('120') } }
                }
            }
            { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All } |
                Should -Throw -ErrorId 'TooManyRequests'
            # 900 s of per-CALL deadline at 120 s a wait: 7 waits fit (840 s), the 8th does not.
            Should -Invoke Start-Sleep -Times 7 -Exactly
        }
    }

    It 'names the per-CALL deadline in the give-up verbose line' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call % 2 -eq 1) {
                    [PSCustomObject]@{ StatusCode = 200; Content = ('{"value":[{"id":"p"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skip=' + $script:Call + '"}'); Headers = @{} }
                } else {
                    [PSCustomObject]@{ StatusCode = 429; Content = '{"error":{"code":"TooManyRequests"}}'; Headers = @{ 'Retry-After' = @('120') } }
                }
            }
            # Streamed into a List for the same reason as the per-REQUEST test above: the call ends
            # by throwing, so "$Records = <expr>" would leave $Records empty.
            $Records = [System.Collections.Generic.List[object]]::new()
            try { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All -Verbose 4>&1 | ForEach-Object { $Records.Add($PSItem) } }
            catch { Remove-OERErrorRecord -Record $PSItem }
            $Text = (@($Records | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }).Message) -join "`n"
            $Text | Should -Match 'per-CALL budget remain|per-CALL'
            # The line above also matches an ordinary retry line, which names both budgets. Pin the
            # GIVE-UP line the test is named for as well: only that one ends with "Giving up."
            $Text | Should -Match 'per-CALL budget remain\. Giving up\.'
        }
    }

    It 'emits one verbose line per retry naming the delay, the attempt and the value source' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call -eq 1) {
                    [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{ 'Retry-After' = @('30') } }
                } elseif ($script:Call -eq 2) {
                    [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{} }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{}'; Headers = @{} }
                }
            }
            $Verbose = (Invoke-OERArmRequest -Path '/x?api-version=2022-12-01' -Verbose 4>&1) |
                Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }
            $Lines = @($Verbose.Message | Where-Object { $_ -match 'Throttled' })
            $Lines.Count | Should -Be 2
            $Lines[0] | Should -Match 'Waiting 30 s \(server-directed\) before retry 1'
            # Attempt 1 already spent, so the fallback exponent is 2^1 = 2.
            $Lines[1] | Should -Match 'Waiting 2 s \(exponential fallback\) before retry 2'
        }
    }

    It 'never writes header material to the verbose stream while backing off' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call -eq 1) {
                    [PSCustomObject]@{
                        StatusCode = 429
                        Content    = '{}'
                        Headers    = @{
                            'Retry-After'                 = @('3')
                            'Authorization'               = @('Bearer NOT-A-REAL-TOKEN-super-secret')
                            'x-ms-request-id'             = @('11111111-2222-3333-4444-555555555555')
                            'client-request-id'           = @('66666666-7777-8888-9999-000000000000')
                            'x-ms-ratelimit-remaining-subscription-reads' = @('11999')
                        }
                    }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{}'; Headers = @{} }
                }
            }
            $Verbose = (Invoke-OERArmRequest -Path '/x?api-version=2022-12-01' -Verbose 4>&1) |
                Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }
            $Text = $Verbose.Message -join "`n"
            # Control first: the backoff DID run, so the negatives below are not vacuous.
            $Text | Should -Match 'Waiting 3 s'
            $Text | Should -Not -Match '(?i)bearer'
            $Text | Should -Not -Match '11111111-2222-3333-4444-555555555555'
            $Text | Should -Not -Match '66666666-7777-8888-9999-000000000000'
            $Text | Should -Not -Match 'x-ms-ratelimit'
            $Text | Should -Not -Match '11999'
        }
    }

    It 'does not let a throttled response consume the 401 refresh budget' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            $script:RefreshCount = 0
            Mock Initialize-OERAuth { $script:RefreshCount++ }
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call -le 3) {
                    [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{ 'Retry-After' = @('2') } }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{}'; Headers = @{} }
                }
            }
            $null = Invoke-OERArmRequest -Path '/x?api-version=2022-12-01'
            $script:RefreshCount | Should -Be 0
            Should -Invoke Start-Sleep -Times 3 -Exactly
        }
    }

    It 'still allows exactly one 401 refresh after a throttle, and does not compound the two loops' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Start-Sleep { }
            $script:RefreshCount = 0
            Mock Initialize-OERAuth { $script:RefreshCount++ }
            # 429 -> retry -> 401 -> refresh -> 401 again (budget spent) -> converts and throws.
            # If the refresh budget were per-throttle-attempt, or the throttle loop restarted the
            # refresh, this would spin.
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call -eq 1) {
                    [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{ 'Retry-After' = @('2') } }
                } else {
                    [PSCustomObject]@{ StatusCode = 401; Content = '{"error":{"code":"ExpiredAuthenticationToken"}}'; Headers = @{} }
                }
            }
            { Invoke-OERArmRequest -Path '/x?api-version=2022-12-01' } |
                Should -Throw -ErrorId 'ExpiredAuthenticationToken'
            $script:RefreshCount | Should -Be 1
            Should -Invoke Start-Sleep -Times 1 -Exactly
            # 1 (429) + 1 (401) + 1 (retry after refresh) = 3. Bounded.
            Should -Invoke Invoke-WebRequest -Times 3 -Exactly
        }
    }
}

Describe 'Invoke-OERArmRequest sign-in latch gate (A19)' {
    # A command whose sign-in was refused carries on past the refusal when no try is active up the
    # call stack, and would send the ARM token an earlier sign-in left. Initialize-OERAuth latches the
    # command that called it, and the wrapper refuses every request made while a latched command is on
    # the call stack. These tests latch a command the way Initialize-OERAuth does, through a stand-in
    # function that calls Lock-OERSignIn.
    BeforeAll {
        # Latches the innermost frame of the named command on the current call stack, as
        # Lock-OERSignIn latches the command that called Initialize-OERAuth. The 401 refresh calls
        # Initialize-OERAuth from Invoke-ArmCallWithRefresh, so a refused refresh latches that frame
        # (Ruling R5). A Pester mock body runs several frames further in than that caller, so a mock of
        # Initialize-OERAuth cannot call Lock-OERSignIn itself.
        function script:Lock-NamedFrame {
            param([Parameter(Mandatory)][string]$Name)
            $Frame = @(Get-PSCallStack | Where-Object { $null -ne $_.InvocationInfo -and $_.InvocationInfo.MyCommand.Name -eq $Name })[0]
            if ($null -eq $Frame) { throw "Lock-NamedFrame: no frame of '$Name' is on the call stack." }
            & (Get-Module Omnicit.EntraRBAC) {
                param($Invocation)
                if ($null -eq $script:_OERSignInLatch) {
                    $script:_OERSignInLatch = [System.Runtime.CompilerServices.ConditionalWeakTable[object, object]]::new()
                }
                $script:_OERSignInLatch.AddOrUpdate($Invocation, $true)
            } $Frame.InvocationInfo
        }
    }

    BeforeEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                AuthMethod     = 'Interactive'
                TenantId       = '44444444-4444-4444-4444-444444444444'
                ArmToken       = (ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
        }
    }

    AfterEach {
        InModuleScope Omnicit.EntraRBAC { $script:_OERAuthState = $null }
    }

    It 'A1: refuses a request made for a latched command with SignInRefused, sending nothing' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{}' } }

        $Caught = InModuleScope Omnicit.EntraRBAC {
            function Initialize-StandIn { $null = Lock-OERSignIn }
            function Invoke-RefusedCommand {
                [CmdletBinding()]
                param()
                Initialize-StandIn
                $Caught = $null
                try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-RefusedCommand
        }

        $Caught | Should -Not -BeNullOrEmpty
        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInRefused*'
        $Caught.CategoryInfo.Category | Should -Be 'AuthenticationError'
        $Caught.TargetObject | Should -BeExactly 'Invoke-RefusedCommand'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
    }

    It 'A2: refuses a request a latched command makes through a nested command whose own sign-in succeeded' {
        # The apply handlers' shape (Ruling R1): Get-OERRoleAssignment signs in again from the cache
        # and releases its OWN latch only.
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{}' } }

        $Caught = InModuleScope Omnicit.EntraRBAC {
            function Initialize-StandIn { Lock-OERSignIn }
            function Invoke-NestedCommand {
                [CmdletBinding()]
                param()
                $Own = Initialize-StandIn
                Unlock-OERSignIn -Invocation $Own
                $Caught = $null
                try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } catch { $Caught = $PSItem }
                $Caught
            }
            function Invoke-RefusedCommand {
                [CmdletBinding()]
                param()
                $null = Initialize-StandIn
                Invoke-NestedCommand
            }
            Invoke-RefusedCommand
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInRefused*'
        $Caught.TargetObject | Should -BeExactly 'Invoke-RefusedCommand'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
    }

    It 'A3: sends the request when the latch table was never created' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{"id":"sent"}' } }

        $Result = InModuleScope Omnicit.EntraRBAC {
            Remove-Variable -Scope Script -Name _OERSignInLatch -ErrorAction Ignore
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'
        }

        $Result.id | Should -Be 'sent'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
    }

    It 'A4: sends the request when the table holds only a command that is not on the call stack' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{"id":"sent"}' } }

        $R = InModuleScope Omnicit.EntraRBAC {
            function Initialize-StandIn { Lock-OERSignIn }
            function Invoke-RefusedCommand {
                [CmdletBinding()]
                param()
                Initialize-StandIn
            }
            function Invoke-LaterCommand {
                [CmdletBinding()]
                param()
                Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'
            }
            # Held here, so the weak table cannot drop the entry before the call below.
            $Other = Invoke-RefusedCommand
            $Value = $null
            $Held = $script:_OERSignInLatch.TryGetValue($Other, [ref]$Value)
            @{ Held = $Held; Result = (Invoke-LaterCommand) }
        }

        # Not vacuous: the table holds the other command while the later one sends.
        $R.Held | Should -BeTrue
        $R.Result.id | Should -Be 'sent'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
    }

    It 'A5: refuses the 401 retry when the refresh leaves the wrapper latched' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 401; Content = '{}' } }
        # The refresh's sign-in is refused: Initialize-OERAuth latches its caller, and that caller
        # carries on past the refusal when no try is active up the call stack.
        Mock -ModuleName Omnicit.EntraRBAC Initialize-OERAuth { Lock-NamedFrame -Name 'Invoke-ArmCallWithRefresh' }

        $Caught = InModuleScope Omnicit.EntraRBAC {
            $Caught = $null
            try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } catch { $Caught = $PSItem }
            $Caught
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInRefused*'
        $Caught.TargetObject | Should -BeExactly 'Invoke-ArmCallWithRefresh'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh -and $IncludeARM }
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
    }

    It 'A6: reads no ARM token from the state for a refused request, before the bearer would be built' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{}' } }

        $R = InModuleScope Omnicit.EntraRBAC {
            # The ARM token is read through a counting property, so the test sees whether the bearer
            # was materialized for a request that is never sent.
            $State = [pscustomobject]@{
                AuthMethod     = 'Interactive'
                TenantId       = '44444444-4444-4444-4444-444444444444'
                ArmResourceUrl = 'https://management.azure.com/'
                TokenReads     = 0
            }
            $State | Add-Member -MemberType ScriptProperty -Name ArmToken -Value {
                $this.TokenReads = $this.TokenReads + 1
                ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force
            }
            $script:_OERAuthState = $State
            function Initialize-StandIn { $null = Lock-OERSignIn }
            function Invoke-RefusedCommand {
                [CmdletBinding()]
                param()
                Initialize-StandIn
                $Caught = $null
                try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } catch { $Caught = $PSItem }
                $Caught
            }
            function Invoke-OpenCommand {
                [CmdletBinding()]
                param()
                $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'
            }
            $Caught = Invoke-RefusedCommand
            $ReadsRefused = $State.TokenReads
            Invoke-OpenCommand
            @{ Caught = $Caught; ReadsRefused = $ReadsRefused; ReadsOpen = $State.TokenReads - $ReadsRefused }
        }

        $R.Caught.FullyQualifiedErrorId | Should -BeLike 'SignInRefused*'
        $R.ReadsRefused | Should -Be 0
        # Not vacuous: the same state's token is read once for a request that is sent.
        $R.ReadsOpen | Should -Be 1
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
    }

    It 'A7: refuses before any ARM request, outside any try, when a latched command runs the wrapper under -ErrorAction SilentlyContinue' {
        # The hit list is shared by the whole file, so each runspace test counts its own delta.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            & (Get-Module Omnicit.EntraRBAC) {
                $script:_OERAuthState = @{
                    Access = 'ReadWrite'
                    AuthMethod     = 'Interactive'
                    TenantId       = '44444444-4444-4444-4444-444444444444'
                    ArmToken       = (ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force)
                    ArmResourceUrl = 'https://management.azure.com/'
                }
            }
            # Under SilentlyContinue, with no try up the call stack, a function carries on past its own
            # throw: only the gate's return keeps the request from going out. No stub answers it, so a
            # request that went out would reach the tripwire.
            $Result = & (Get-Module Omnicit.EntraRBAC) {
                function Initialize-StandIn { $null = Lock-OERSignIn }
                function Invoke-RefusedCommand {
                    [CmdletBinding()]
                    param()
                    Initialize-StandIn
                    Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction SilentlyContinue
                }
                Invoke-RefusedCommand
            }
            'RESULT IS NULL: {0}' -f ($null -eq $Result)
            'ERROR IDS: {0}' -f ((@($Error) | ForEach-Object { [string]$_.FullyQualifiedErrorId }) -join ' | ')
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'RESULT IS NULL: True'
        # The gate was reached: SilentlyContinue keeps the refusal off the error stream, not out of $Error.
        @($R.Output | Where-Object { "$_" -like 'ERROR IDS: *' })[0] | Should -Match 'SignInRefused'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no ARM request may leave for a command whose sign-in was refused'
    }

    It 'A8: refuses the 401 retry, outside any try, when the refresh''s own sign-in fails, under -ErrorAction SilentlyContinue' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            # An interactive state: a 401 takes the forced refresh through the real Initialize-OERAuth,
            # which latches its caller -- the wrapper's Invoke-ArmCallWithRefresh -- before the token call.
            & (Get-Module Omnicit.EntraRBAC) {
                $script:_OERAuthState = @{
                    Access = 'ReadWrite'
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                    ClientId = ''; Environment = 'Global'; GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force
                    ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    ArmResourceUrl = 'https://management.azure.com/'
                    ArmTokenTenantId = '44444444-4444-4444-4444-444444444444'
                }
            }
            $global:OERLatchArmCalls = 0
            $global:OERLatchTokenCalls = 0
            # MODULE-scope stubs, so neither call reaches the tripwire's global function; both are
            # removed again below, before the runspace check reads the module scope. Every request is
            # answered 401, and the token call fails, so the refresh's sign-in is refused. Hang guards:
            # exit past five calls.
            & (Get-Module Omnicit.EntraRBAC) {
                function script:Invoke-WebRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Headers, [switch]$SkipHttpErrorCheck, $Body, $ContentType, $MaximumRedirection)
                    $global:OERLatchArmCalls++
                    if ($global:OERLatchArmCalls -gt 5) { exit }
                    [pscustomobject]@{ StatusCode = 401; Content = '{}'; Headers = @{} }
                }
                function script:Get-AzToken {
                    $global:OERLatchTokenCalls++
                    if ($global:OERLatchTokenCalls -gt 5) { exit }
                    throw [System.Exception]::new('AADSTS50076: interaction required.')
                }
            }
            $Result = & (Get-Module Omnicit.EntraRBAC) { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction SilentlyContinue }
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) {
                Remove-Item -Path function:Invoke-WebRequest
                Remove-Item -Path function:Get-AzToken
            }
            $Restored = foreach ($Name in 'Invoke-WebRequest', 'Get-AzToken') {
                $Resolved = & (Get-Module Omnicit.EntraRBAC) { param($N) Get-Command -Name $N -CommandType Function -ErrorAction Ignore } $Name
                [bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE')
            }
            'TRIPWIRE RESTORED: {0}' -f (@($Restored) -notcontains $false)
            'RESULT IS NULL: {0}' -f ($null -eq $Result)
            'ARM CALLS: {0}' -f $global:OERLatchArmCalls
            'TOKEN CALLS: {0}' -f $global:OERLatchTokenCalls
            'ERROR IDS: {0}' -f ((@($Error) | ForEach-Object { [string]$_.FullyQualifiedErrorId }) -join ' | ')
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'TOKEN CALLS: 1'
        # One request, the rejected one: the retry after the refused refresh never goes out.
        $R.Output | Should -Contain 'ARM CALLS: 1'
        $Ids = @($R.Output | Where-Object { "$_" -like 'ERROR IDS: *' })[0]
        $Ids | Should -Match 'GraphTokenAcquisitionFailed'
        $Ids | Should -Match 'SignInRefused'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no request may leave over a refused refresh'
    }
}

Describe 'Invoke-OERArmRequest sign-in supersession gate (A20)' {
    # In a pipeline every begin block runs first, so a command's process block acts under the state a
    # later command's sign-in switched to -- with the ARM token that sign-in cached, for another tenant.
    # Initialize-OERAuth therefore remembers which identity each command signed in as, and the wrapper
    # refuses every request made while a command on the call stack remembers another identity than the
    # state carries. These tests remember an identity the way Initialize-OERAuth does, from a stand-in
    # command that calls Register-OERSignInIdentity with its own invocation, and then change the state
    # the way a later sign-in would.
    BeforeAll {
        # What a later command's successful sign-in leaves behind: the state names another tenant.
        function script:Switch-SupersessionTenant {
            & (Get-Module Omnicit.EntraRBAC) { $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777' }
        }

        # Runs one probe in a runspace with no try: a stand-in command remembers the identity of an
        # interactive state, so a 401 takes the forced refresh, and calls the wrapper under
        # -ErrorAction SilentlyContinue. The fresh import holds no latch table, so only the
        # supersession gate can refuse.
        #   -Respond is pasted into a MODULE-scope Invoke-WebRequest stub, after its counter
        #     ($global:OERSupArmCalls) and its hang guard (exit past five calls). The stub is removed
        #     again, unqualified from the module scope, before the runspace check reads the module scope.
        #   -BeforeCall runs in the stand-in after it remembered its identity and before the request.
        # Initialize-OERAuth is replaced in the module scope by a sign-in that succeeds and changes the
        # state's identity: it latches its caller (the wrapper's Invoke-ArmCallWithRefresh), switches
        # the tenant, then releases and remembers that caller, exactly where the real function does.
        # Hang guard: exit past five calls. It is not a transport name, so the runspace check does not
        # read it, and the runspace is discarded with it. The records are read from $Error, cleared just
        # before the call: SilentlyContinue keeps a suppressed throw off the error stream, not out of
        # $Error.
        function script:Invoke-SupersessionArmProbe {
            param(
                [Parameter(Mandatory)][scriptblock]$Respond,
                [scriptblock]$BeforeCall = {}
            )
            $Text = @'
Import-Module Omnicit.EntraRBAC
& (Get-Module Omnicit.EntraRBAC) {
    $script:_OERAuthState = @{
        Access = 'ReadWrite'
        TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
        ClientId = ''; Environment = 'Global'; GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
        ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force
        ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
        ArmResourceUrl = 'https://management.azure.com/'
        ArmTokenTenantId = '44444444-4444-4444-4444-444444444444'
    }
}
$global:OERSupArmCalls = 0
$global:OERSupInitCalls = 0
& (Get-Module Omnicit.EntraRBAC) {
    function script:Invoke-WebRequest {
        [CmdletBinding()]
        param($Method, $Uri, $Headers, [switch]$SkipHttpErrorCheck, $Body, $ContentType, $MaximumRedirection)
        $global:OERSupArmCalls++
        if ($global:OERSupArmCalls -gt 5) { exit }
__RESPOND__
    }
    function script:Initialize-OERAuth {
        [CmdletBinding()]
        param($TenantId, $AuthMethod, $ClientId, $ClaimsChallenge, [switch]$ForceRefresh, [switch]$IncludeARM)
        $global:OERSupInitCalls++
        if ($global:OERSupInitCalls -gt 5) { exit }
        $Caller = Lock-OERSignIn
        $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
        Unlock-OERSignIn -Invocation $Caller
        Register-OERSignInIdentity -Invocation $Caller
    }
}
$Error.Clear()
$Result = @(& (Get-Module Omnicit.EntraRBAC) {
    function Invoke-SignedInCommand {
        [CmdletBinding()]
        param()
        Register-OERSignInIdentity -Invocation $MyInvocation
__BEFORECALL__
        Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction SilentlyContinue
    }
    Invoke-SignedInCommand
})
$Records = @($Error | ForEach-Object { '{0} | {1}' -f [string]$_.FullyQualifiedErrorId, [string]$_.TargetObject })
# Unqualified, from the module scope: removes the nearest definition, which is the stub.
& (Get-Module Omnicit.EntraRBAC) { Remove-Item -Path function:Invoke-WebRequest }
$Resolved = & (Get-Module Omnicit.EntraRBAC) { Get-Command -Name Invoke-WebRequest -CommandType Function -ErrorAction Ignore }
'TRIPWIRE RESTORED: {0}' -f ([bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE'))
'RESULT COUNT: {0}' -f $Result.Count
'ARM CALLS: {0}' -f $global:OERSupArmCalls
'INIT CALLS: {0}' -f $global:OERSupInitCalls
foreach ($Record in $Records) { 'ERROR: {0}' -f $Record }
'END OF SCRIPT REACHED'
'@
            $Text = $Text.Replace('__RESPOND__', $Respond.ToString()).Replace('__BEFORECALL__', $BeforeCall.ToString())
            Invoke-OERWithConfirmAnswer -Answer '&No' -Script ([scriptblock]::Create($Text))
        }

        # The 'id | target' of every record a probe found in $Error.
        function script:Get-SupersessionProbeRecord {
            param([Parameter(Mandatory)]$Probe)
            @($Probe.Output | Where-Object { "$_" -like 'ERROR: *' } | ForEach-Object { "$_" -replace '^ERROR: ', '' })
        }
    }

    BeforeEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                AuthMethod     = 'Interactive'
                TenantId       = '44444444-4444-4444-4444-444444444444'
                ClientId       = ''
                Environment    = 'Global'
                ArmToken       = (ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
        }
    }

    AfterEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = $null
            Remove-Variable -Scope Script -Name _OERSignInIdentity -ErrorAction Ignore
        }
    }

    It 'B1: refuses a request made while a command runs whose remembered identity differs from the state, with SignInSuperseded, sending nothing' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{}' } }

        $Caught = InModuleScope Omnicit.EntraRBAC {
            function Invoke-SupersededCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                # A later command's sign-in switches the state to another tenant.
                $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
                $Caught = $null
                try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-SupersededCommand
        }

        $Caught | Should -Not -BeNullOrEmpty
        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInSuperseded*'
        $Caught.CategoryInfo.Category | Should -Be 'AuthenticationError'
        $Caught.TargetObject | Should -BeExactly 'Invoke-SupersededCommand'
        $Caught.Exception.Message | Should -Match 'Run the commands as separate statements'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
    }

    It 'B2: refuses a request a nested command makes, naming the outer command whose remembered identity differs' {
        # The nested command signs in again without -TenantId, inherits the switched state and
        # remembers it, so its own frame matches the state and the walk must go on past it.
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{}' } }

        $R = InModuleScope Omnicit.EntraRBAC {
            function Invoke-NestedCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $Value = $null
                $Held = $script:_OERSignInIdentity.TryGetValue($MyInvocation, [ref]$Value)
                $Caught = $null
                try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } catch { $Caught = $PSItem }
                @{ NestedHeld = $Held; NestedEquals = $Value -eq (Get-OERSignInIdentity); Caught = $Caught }
            }
            function Invoke-OuterCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
                Invoke-NestedCommand
            }
            Invoke-OuterCommand
        }

        $R.NestedHeld | Should -BeTrue
        $R.NestedEquals | Should -BeTrue
        $R.Caught.FullyQualifiedErrorId | Should -BeLike 'SignInSuperseded*'
        $R.Caught.TargetObject | Should -BeExactly 'Invoke-OuterCommand'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
    }

    It 'B3: sends the request when the identity table was never created' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{"id":"sent"}' } }

        $R = InModuleScope Omnicit.EntraRBAC {
            Remove-Variable -Scope Script -Name _OERSignInIdentity -ErrorAction Ignore
            $Result = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'
            @{ Result = $Result; TableExists = $null -ne $script:_OERSignInIdentity }
        }

        $R.Result.id | Should -Be 'sent'
        $R.TableExists | Should -BeFalse
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
    }

    It 'B4: sends the request when the remembering command''s identity equals the state' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{"id":"sent"}' } }

        $R = InModuleScope Omnicit.EntraRBAC {
            function Invoke-SignedInCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $Value = $null
                $Held = $script:_OERSignInIdentity.TryGetValue($MyInvocation, [ref]$Value)
                @{ Held = $Held; Result = (Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01') }
            }
            Invoke-SignedInCommand
        }

        # Not vacuous: the command remembers an identity, so it was compared.
        $R.Held | Should -BeTrue
        $R.Result.id | Should -Be 'sent'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
    }

    It 'B5: refuses the 401 retry when the refresh''s sign-in changes the state''s identity' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 401; Content = '{}' } }
        Mock -ModuleName Omnicit.EntraRBAC Initialize-OERAuth { Switch-SupersessionTenant }

        $Caught = InModuleScope Omnicit.EntraRBAC {
            function Invoke-SignedInCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $Caught = $null
                try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-SignedInCommand
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInSuperseded*'
        $Caught.TargetObject | Should -BeExactly 'Invoke-SignedInCommand'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh -and $IncludeARM }
        # The first request, the rejected one: the retry never goes out.
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
    }

    It 'B6: reads no ARM token from the state for a refused request, before the bearer would be built' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{}' } }

        $R = InModuleScope Omnicit.EntraRBAC {
            # The ARM token is read through a counting property, so the test sees whether the bearer
            # was materialized for a request that is never sent.
            $State = [pscustomobject]@{
                AuthMethod     = 'Interactive'
                TenantId       = '44444444-4444-4444-4444-444444444444'
                ClientId       = ''
                Environment    = 'Global'
                ArmResourceUrl = 'https://management.azure.com/'
                TokenReads     = 0
            }
            $State | Add-Member -MemberType ScriptProperty -Name ArmToken -Value {
                $this.TokenReads = $this.TokenReads + 1
                ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force
            }
            $script:_OERAuthState = $State
            function Invoke-SupersededCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
                $Caught = $null
                try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } catch { $Caught = $PSItem }
                $Caught
            }
            function Invoke-OpenCommand {
                [CmdletBinding()]
                param()
                $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'
            }
            $Caught = Invoke-SupersededCommand
            $ReadsRefused = $State.TokenReads
            Invoke-OpenCommand
            @{ Caught = $Caught; ReadsRefused = $ReadsRefused; ReadsOpen = $State.TokenReads - $ReadsRefused }
        }

        $R.Caught.FullyQualifiedErrorId | Should -BeLike 'SignInSuperseded*'
        $R.ReadsRefused | Should -Be 0
        # Not vacuous: the same state's token is read once for a request that is sent.
        $R.ReadsOpen | Should -Be 1
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
    }

    It 'B7: reports a command that is latched as well as superseded as SignInRefused' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{}' } }

        $R = InModuleScope Omnicit.EntraRBAC {
            function Initialize-StandIn { $null = Lock-OERSignIn }
            function Invoke-RefusedCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                Initialize-StandIn
                $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
                $Caught = $null
                try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } catch { $Caught = $PSItem }
                @{ Caught = $Caught; Supersession = Get-OERSignInSupersession }
            }
            Invoke-RefusedCommand
        }

        # Not vacuous: the supersession gate alone would refuse this command.
        $R.Supersession | Should -BeExactly 'Invoke-RefusedCommand'
        $R.Caught.FullyQualifiedErrorId | Should -BeLike 'SignInRefused*'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
    }

    It 'B8: refuses before any ARM request, outside any try, when a superseded command runs the wrapper under -ErrorAction SilentlyContinue' {
        # The hit list is shared by the whole file, so each runspace test counts its own delta.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionArmProbe -Respond {
            [pscustomobject]@{ StatusCode = 200; Content = '{"id":"sent"}'; Headers = @{} }
        } -BeforeCall {
            # A later command's sign-in switches the state to another tenant.
            $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        # Under SilentlyContinue, with no try up the call stack, a function carries on past its own
        # throw: only the gate's return keeps the bearer from being built and sent.
        $R.Output | Should -Contain 'ARM CALLS: 0'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        # The gate was reached: SilentlyContinue keeps the refusal off the error stream, not out of $Error.
        Get-SupersessionProbeRecord -Probe $R | Should -Be @('SignInSuperseded | Invoke-SignedInCommand')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'B9: refuses the 401 retry, outside any try, when the refresh''s sign-in changes the identity, under -ErrorAction SilentlyContinue' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionArmProbe -Respond {
            if ($global:OERSupArmCalls -eq 1) { return [pscustomobject]@{ StatusCode = 401; Content = '{}'; Headers = @{} } }
            [pscustomobject]@{ StatusCode = 200; Content = '{"id":"after-refresh"}'; Headers = @{} }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'INIT CALLS: 1'
        # One request, the rejected one: the retry after the refresh never goes out.
        $R.Output | Should -Contain 'ARM CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        # The refresh remembered the new identity for the wrapper's own frame; the walk went on past it.
        Get-SupersessionProbeRecord -Probe $R | Should -Be @('SignInSuperseded | Invoke-SignedInCommand')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }
}

Describe 'Invoke-OERArmRequest -All never returns a partial walk and never loops (BL-71, BL-73, BL-24)' {
    # A -All walk that cannot be completed FAILS with ArmPagingIncomplete and carries what it had read
    # (PartialValue, NextLink, PageNumber) on the EXCEPTION; a 2xx body that cannot be parsed fails with
    # ArmResponseUnreadable; no page is requested twice. Mirror of the Graph wrapper's suite.
    BeforeEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                AuthMethod     = 'Interactive'
                TenantId       = 'organizations'
                ArmToken       = (ConvertTo-SecureString 'fake-arm-token' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
        }
    }

    Context 'a 2xx body that cannot be read as JSON (BL-73)' {
        It 'refuses an unparsable single response with ArmResponseUnreadable, naming the path and never the body' {
            InModuleScope Omnicit.EntraRBAC {
                Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = 'SECRET-BODY-TEXT <html> not json' } }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'ArmResponseUnreadable'
                $Err.CategoryInfo.Category | Should -Be 'InvalidData'
                $Err.TargetObject | Should -Be '/subscriptions?api-version=2022-12-01'
                $Err.Exception.Message | Should -Match ([regex]::Escape('/subscriptions?api-version=2022-12-01'))
                $Err.Exception.Message | Should -Not -Match 'SECRET-BODY-TEXT'
                # A single request carries no walk facts.
                $Err.Exception.PSObject.Properties['PartialValue'] | Should -BeNullOrEmpty
                Should -Invoke Invoke-WebRequest -Times 1 -Exactly
            }
        }

        It 'refuses an unparsable first page under -All and attaches the three facts (nothing aggregated, the -Path, page 1)' {
            InModuleScope Omnicit.EntraRBAC {
                Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[' } }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'ArmResponseUnreadable'
                $Err.CategoryInfo.Category | Should -Be 'InvalidData'
                @($Err.Exception.PartialValue).Count | Should -Be 0
                $Err.Exception.PartialValue -is [object[]] | Should -BeTrue
                $Err.Exception.NextLink | Should -Be '/subscriptions?api-version=2022-12-01'
                $Err.Exception.PageNumber | Should -Be 1
                Should -Invoke Invoke-WebRequest -Times 1 -Exactly
            }
        }

        It 'refuses an unparsable later page with the items read so far, the path of that page and its number' {
            InModuleScope Omnicit.EntraRBAC {
                $script:Call = 0
                Mock Invoke-WebRequest {
                    $script:Call++
                    if ($script:Call -eq 1) {
                        [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"},{"id":"b"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p2"}' }
                    } else {
                        [PSCustomObject]@{ StatusCode = 200; Content = 'SECRET-BODY-TEXT not json' }
                    }
                }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'ArmResponseUnreadable'
                $Err.CategoryInfo.Category | Should -Be 'InvalidData'
                $Err.TargetObject | Should -Be '/subs?api-version=2022-12-01&$skiptoken=p2'
                $Err.Exception.Message | Should -Not -Match 'SECRET-BODY-TEXT'
                @($Err.Exception.PartialValue.id) | Should -Be @('a', 'b')
                $Err.Exception.NextLink | Should -Be '/subs?api-version=2022-12-01&$skiptoken=p2'
                $Err.Exception.PageNumber | Should -Be 2
                Should -Invoke Invoke-WebRequest -Times 2 -Exactly
            }
        }
    }

    Context 'a later page that is not a page of the collection (BL-71)' {
        It 'refuses a later page with an empty body with ArmPagingIncomplete and never requests it again' {
            InModuleScope Omnicit.EntraRBAC {
                $script:Call = 0
                Mock Invoke-WebRequest {
                    $script:Call++
                    if ($script:Call -eq 1) {
                        [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p2"}' }
                    } else {
                        [PSCustomObject]@{ StatusCode = 200; Content = '' }
                    }
                }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'ArmPagingIncomplete'
                $Err.CategoryInfo.Category | Should -Be 'InvalidResult'
                $Err.Exception.Message | Should -Match 'empty body'
                @($Err.Exception.PartialValue.id) | Should -Be @('a')
                $Err.Exception.NextLink | Should -Be 'https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p2'
                $Err.Exception.PageNumber | Should -Be 2
                Should -Invoke Invoke-WebRequest -Times 2 -Exactly
            }
        }

        It 'refuses a later page whose body is JSON null' {
            InModuleScope Omnicit.EntraRBAC {
                $script:Call = 0
                Mock Invoke-WebRequest {
                    $script:Call++
                    if ($script:Call -eq 1) {
                        [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p2"}' }
                    } else {
                        [PSCustomObject]@{ StatusCode = 200; Content = 'null' }
                    }
                }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'ArmPagingIncomplete'
                $Err.Exception.Message | Should -Match 'JSON null'
                @($Err.Exception.PartialValue.id) | Should -Be @('a')
                $Err.Exception.PageNumber | Should -Be 2
                Should -Invoke Invoke-WebRequest -Times 2 -Exactly
            }
        }

        It 'refuses a later page that has no value member' {
            InModuleScope Omnicit.EntraRBAC {
                $script:Call = 0
                Mock Invoke-WebRequest {
                    $script:Call++
                    if ($script:Call -eq 1) {
                        [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p2"}' }
                    } else {
                        [PSCustomObject]@{ StatusCode = 200; Content = '{"count":0}' }
                    }
                }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'ArmPagingIncomplete'
                @($Err.Exception.PartialValue.id) | Should -Be @('a')
                $Err.Exception.PageNumber | Should -Be 2
                Should -Invoke Invoke-WebRequest -Times 2 -Exactly
            }
        }

        It 'treats a later page whose value is an empty array as a normal page and aggregates the page after it' {
            InModuleScope Omnicit.EntraRBAC {
                $script:Call = 0
                Mock Invoke-WebRequest {
                    $script:Call++
                    switch ($script:Call) {
                        1 { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p2"}' } }
                        2 { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p3"}' } }
                        default { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}]}' } }
                    }
                }
                $Result = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All
                @($Result.value.id) | Should -Be @('a', 'b')
                Should -Invoke Invoke-WebRequest -Times 3 -Exactly
            }
        }
    }

    Context 'a walk that would request a page twice, or never end' {
        It 'refuses a next link that repeats the page just read, requesting each page exactly once' {
            InModuleScope Omnicit.EntraRBAC {
                $script:Call = 0
                Mock Invoke-WebRequest {
                    $script:Call++
                    if ($script:Call -eq 1) {
                        [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p2"}' }
                    } else {
                        [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p2"}' }
                    }
                }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'ArmPagingIncomplete'
                $Err.CategoryInfo.Category | Should -Be 'InvalidResult'
                @($Err.Exception.PartialValue.id) | Should -Be @('a', 'b')
                $Err.Exception.PageNumber | Should -Be 3
                Should -Invoke Invoke-WebRequest -Times 2 -Exactly
                Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $Uri -eq 'https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p2' }
            }
        }

        It 'counts the path of the FIRST request: a next link that names it is refused, not requested' {
            InModuleScope Omnicit.EntraRBAC {
                $script:Call = 0
                Mock Invoke-WebRequest {
                    $script:Call++
                    if ($script:Call -eq 1) {
                        [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01"}' }
                    } else {
                        [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"unexpected"}]}' }
                    }
                }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'ArmPagingIncomplete'
                @($Err.Exception.PartialValue.id) | Should -Be @('a')
                $Err.Exception.PageNumber | Should -Be 2
                Should -Invoke Invoke-WebRequest -Times 1 -Exactly
            }
        }

        It 'compares requested paths ordinally: a next link differing only in case is a different page' {
            InModuleScope Omnicit.EntraRBAC {
                $script:Call = 0
                Mock Invoke-WebRequest {
                    $script:Call++
                    switch ($script:Call) {
                        1 { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=AbC"}' } }
                        2 { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=abc"}' } }
                        default { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"c"}]}' } }
                    }
                }
                $Result = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All
                @($Result.value.id) | Should -Be @('a', 'b', 'c')
            }
        }

        It 'refuses a walk past the page limit (the owner mocked at 3), reading the limit once and requesting no page past it' {
            InModuleScope Omnicit.EntraRBAC {
                Mock Get-OERPageWalkLimit { 3 }
                $script:Call = 0
                Mock Invoke-WebRequest {
                    $script:Call++
                    [PSCustomObject]@{ StatusCode = 200; Content = ('{"value":[{"id":"p' + $script:Call + '"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=t' + $script:Call + '"}') }
                }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'ArmPagingIncomplete'
                $Err.CategoryInfo.Category | Should -Be 'InvalidResult'
                @($Err.Exception.PartialValue.id) | Should -Be @('p1', 'p2', 'p3')
                $Err.Exception.PageNumber | Should -Be 4
                $Err.Exception.NextLink | Should -Be 'https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=t3'
                Should -Invoke Invoke-WebRequest -Times 3 -Exactly
                Should -Invoke Get-OERPageWalkLimit -Times 1 -Exactly
            }
        }

        It 'lets a walk of exactly the page limit complete' {
            InModuleScope Omnicit.EntraRBAC {
                Mock Get-OERPageWalkLimit { 3 }
                $script:Call = 0
                Mock Invoke-WebRequest {
                    $script:Call++
                    if ($script:Call -lt 3) {
                        [PSCustomObject]@{ StatusCode = 200; Content = ('{"value":[{"id":"p' + $script:Call + '"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=t' + $script:Call + '"}') }
                    } else {
                        [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"p3"}]}' }
                    }
                }
                $Result = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All
                @($Result.value.id) | Should -Be @('p1', 'p2', 'p3')
            }
        }

        It 'refuses a next link that is not an absolute http or https URI, requesting nothing from it: <Name>' -ForEach @(
            @{ Name = 'a path with no host'; Link = 'subs?api-version=2022-12-01&$skiptoken=p2' }
            @{ Name = 'a rooted path with no host'; Link = '/subs?api-version=2022-12-01&$skiptoken=p2' }
            @{ Name = 'a file URI'; Link = 'file:///subs?api-version=2022-12-01&$skiptoken=p2' }
        ) {
            InModuleScope Omnicit.EntraRBAC -Parameters @{ Link = $Link } {
                param($Link)
                $script:LinkUnderTest = $Link
                Mock Invoke-WebRequest {
                    [PSCustomObject]@{ StatusCode = 200; Content = ('{"value":[{"id":"a"}],"nextLink":"' + $script:LinkUnderTest + '"}') }
                }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'ArmPagingIncomplete'
                $Err.CategoryInfo.Category | Should -Be 'InvalidResult'
                @($Err.Exception.PartialValue.id) | Should -Be @('a')
                $Err.Exception.NextLink | Should -Be $Link
                $Err.Exception.PageNumber | Should -Be 2
                Should -Invoke Invoke-WebRequest -Times 1 -Exactly
            }
        }
    }

    Context 'a failed page carries what was read (BL-24)' {
        It 'attaches the three facts to a non-2xx later page and still throws the ARM error' {
            InModuleScope Omnicit.EntraRBAC {
                $script:Call = 0
                Mock Invoke-WebRequest {
                    $script:Call++
                    if ($script:Call -eq 1) {
                        [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"},{"id":"b"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p2"}' }
                    } else {
                        [PSCustomObject]@{ StatusCode = 500; Content = '{"error":{"code":"InternalServerError","message":"boom"}}' }
                    }
                }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'InternalServerError'
                @($Err.Exception.PartialValue.id) | Should -Be @('a', 'b')
                $Err.Exception.NextLink | Should -Be 'https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p2'
                $Err.Exception.PageNumber | Should -Be 2
            }
        }

        It 'attaches the three facts to a transport failure on a later page' {
            InModuleScope Omnicit.EntraRBAC {
                $script:Call = 0
                Mock Invoke-WebRequest {
                    $script:Call++
                    if ($script:Call -eq 1) {
                        [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p2"}' }
                    } else {
                        throw [System.Exception]::new('The response ended prematurely.')
                    }
                }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'ArmTransportError'
                @($Err.Exception.PartialValue.id) | Should -Be @('a')
                $Err.Exception.NextLink | Should -Be 'https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p2'
                $Err.Exception.PageNumber | Should -Be 2
            }
        }

        It 'attaches the facts of the first page (nothing aggregated, the -Path, page 1) to a non-2xx first page under -All' {
            InModuleScope Omnicit.EntraRBAC {
                Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 403; Content = '{"error":{"code":"AuthorizationFailed","message":"denied"}}' } }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'AuthorizationFailed'
                @($Err.Exception.PartialValue).Count | Should -Be 0
                $Err.Exception.PartialValue -is [object[]] | Should -BeTrue
                $Err.Exception.NextLink | Should -Be '/subs?api-version=2022-12-01'
                $Err.Exception.PageNumber | Should -Be 1
            }
        }

        It 'attaches the facts of the first page to a transport failure on the first request under -All' {
            InModuleScope Omnicit.EntraRBAC {
                Mock Invoke-WebRequest { throw [System.Exception]::new('No such host is known.') }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'ArmTransportError'
                @($Err.Exception.PartialValue).Count | Should -Be 0
                $Err.Exception.NextLink | Should -Be '/subs?api-version=2022-12-01'
                $Err.Exception.PageNumber | Should -Be 1
            }
        }

        It 'attaches no facts to a failed single request' {
            InModuleScope Omnicit.EntraRBAC {
                $script:Call = 0
                Mock Invoke-WebRequest {
                    $script:Call++
                    if ($script:Call -eq 1) {
                        [PSCustomObject]@{ StatusCode = 403; Content = '{"error":{"code":"AuthorizationFailed","message":"denied"}}' }
                    } else {
                        throw [System.Exception]::new('No such host is known.')
                    }
                }
                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'AuthorizationFailed'
                $Err.Exception.PSObject.Properties['PartialValue'] | Should -BeNullOrEmpty
                $Err.Exception.PSObject.Properties['NextLink'] | Should -BeNullOrEmpty
                $Err.Exception.PSObject.Properties['PageNumber'] | Should -BeNullOrEmpty

                $Err = $null
                try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' } catch { $Err = $PSItem }
                $Err.FullyQualifiedErrorId | Should -Be 'ArmTransportError'
                $Err.Exception.PSObject.Properties['PartialValue'] | Should -BeNullOrEmpty
            }
        }
    }

    Context 'unchanged on purpose' {
        It 'still returns $null for an empty first body, single and -All (204)' {
            InModuleScope Omnicit.EntraRBAC {
                Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 204; Content = '' } }
                Invoke-OERArmRequest -Method DELETE -Path '/x?api-version=2022-04-01' | Should -BeNullOrEmpty
                Invoke-OERArmRequest -Path '/x?api-version=2022-04-01' -All | Should -BeNullOrEmpty
            }
        }

        It 'returns $null for a first page whose body is JSON null or white space, under -All as for the empty body' -ForEach @(
            @{ Body = 'null' }
            @{ Body = '   ' }
        ) {
            InModuleScope Omnicit.EntraRBAC -Parameters @{ Body = $Body } {
                $script:FirstBody = $Body
                Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = $script:FirstBody } }
                $Err = $null
                $Out = @(Invoke-OERArmRequest -Path '/x?api-version=2022-04-01' -All -ErrorAction SilentlyContinue -ErrorVariable Err)
                @($Err).Count | Should -Be 0
                $Out.Count | Should -Be 1
                $Out[0] | Should -BeNullOrEmpty
                Should -Invoke Invoke-WebRequest -Times 1 -Exactly
            }
        }
    }

    Context 'every page carries the call''s own method and body (BL-120 point 2)' {
        It 'sends a POST -All with a body as a POST with the same body on page 2' {
            InModuleScope Omnicit.EntraRBAC {
                $script:Call = 0
                $script:SentMethods = [System.Collections.Generic.List[string]]::new()
                $script:SentBodies = [System.Collections.Generic.List[string]]::new()
                $script:SentContentTypes = [System.Collections.Generic.List[string]]::new()
                Mock Invoke-WebRequest {
                    $script:Call++
                    $script:SentMethods.Add([string]$Method)
                    $script:SentBodies.Add([string]$Body)
                    $script:SentContentTypes.Add([string]$ContentType)
                    if ($script:Call -eq 1) {
                        [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/providers/x/list?api-version=2022-12-01&$skiptoken=p2"}' }
                    } else {
                        [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}]}' }
                    }
                }
                $Result = Invoke-OERArmRequest -Method POST -Path '/providers/x/list?api-version=2022-12-01' -Body @{ query = 'resources' } -All
                @($Result.value.id) | Should -Be @('a', 'b')
                $script:SentMethods.Count | Should -Be 2
                @($script:SentMethods | Select-Object -Unique) | Should -Be @('POST')
                $script:SentBodies.Count | Should -Be 2
                $script:SentBodies[0] | Should -Not -BeNullOrEmpty
                ($script:SentBodies[0] | ConvertFrom-Json).query | Should -Be 'resources'
                $script:SentBodies[1] | Should -BeExactly $script:SentBodies[0]
                @($script:SentContentTypes | Select-Object -Unique) | Should -Be @('application/json')
            }
        }
    }
}

Describe 'Invoke-OERArmRequest -RequireValue refuses an answer that is not a list (BL-167a)' {
    # Mirror of the Graph wrapper's -RequireValue, which also covers a single request here (the role
    # definition name lookup is a single list request). Without the switch nothing changes.
    BeforeEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                AuthMethod     = 'Interactive'
                TenantId       = 'organizations'
                ArmToken       = (ConvertTo-SecureString 'fake-arm-token' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
        }
    }

    It 'refuses <Name> with ArmPagingIncomplete (page 1, empty partial value, the -Path), one request, nothing returned' -ForEach @(
        @{ Name = 'an empty 200 body, single'; Status = 200; Body = ''; All = $false; Cause = 'empty body' }
        @{ Name = 'an empty 200 body, -All'; Status = 200; Body = ''; All = $true; Cause = 'empty body' }
        @{ Name = 'an empty 204 body, single'; Status = 204; Body = ''; All = $false; Cause = 'empty body' }
        @{ Name = 'an empty 204 body, -All'; Status = 204; Body = ''; All = $true; Cause = 'empty body' }
        @{ Name = 'a JSON null body, single'; Status = 200; Body = 'null'; All = $false; Cause = 'JSON null' }
        @{ Name = 'a JSON null body, -All'; Status = 200; Body = 'null'; All = $true; Cause = 'JSON null' }
        @{ Name = 'an empty array body, single'; Status = 200; Body = '[]'; All = $false; Cause = 'JSON null' }
        @{ Name = 'an empty array body, -All'; Status = 200; Body = '[]'; All = $true; Cause = 'JSON null' }
        @{ Name = 'a body with no value member, single'; Status = 200; Body = '{"other":1}'; All = $false; Cause = 'no value member' }
        @{ Name = 'a body with no value member, -All'; Status = 200; Body = '{"other":1}'; All = $true; Cause = 'no value member' }
    ) {
        InModuleScope Omnicit.EntraRBAC -Parameters @{ Status = $Status; Body = $Body; All = $All; Cause = $Cause } {
            $script:RvStatus = $Status
            $script:RvBody = $Body
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = $script:RvStatus; Content = $script:RvBody } }
            $Path = '/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01'
            $Err = $null
            $Out = $null
            try {
                if ($All) { $Out = Invoke-OERArmRequest -Path $Path -All -RequireValue -ErrorAction Stop }
                else { $Out = Invoke-OERArmRequest -Path $Path -RequireValue -ErrorAction Stop }
            } catch { $Err = $PSItem }
            $Out | Should -BeNullOrEmpty
            $Err.FullyQualifiedErrorId | Should -Be 'ArmPagingIncomplete'
            $Err.CategoryInfo.Category | Should -Be 'InvalidResult'
            $Err.TargetObject | Should -Be $Path
            $Err.Exception.Message | Should -Match ([regex]::Escape($Cause))
            if ($All) {
                $Err.Exception.Message | Should -Match 'page 1 of this enumeration cannot be read as part of a complete walk'
            } else {
                # A single request has no earlier pages and no walk: the message says so (ruling R-1).
                $Err.Exception.Message | Should -Match '^The answer of Azure Resource Manager to this list request cannot be read as a list: '
                $Err.Exception.Message | Should -Match 'It is refused rather than read as an empty list\.$'
                $Err.Exception.Message | Should -Not -Match 'complete walk|earlier pages|enumeration'
            }
            @($Err.Exception.PartialValue).Count | Should -Be 0
            $Err.Exception.NextLink | Should -Be $Path
            $Err.Exception.PageNumber | Should -Be 1
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly
        }
    }

    It 'still returns an empty value array, single and -All, with the switch' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[]}' } }
            $Single = Invoke-OERArmRequest -Path '/x?api-version=1' -RequireValue
            @($Single.value).Count | Should -Be 0
            $Walk = Invoke-OERArmRequest -Path '/x?api-version=1' -All -RequireValue
            @($Walk.value).Count | Should -Be 0
        }
    }

    It 'does not refuse a body whose value member is null' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":null}' } }
            $Err = $null
            $null = Invoke-OERArmRequest -Path '/x?api-version=1' -RequireValue -ErrorAction SilentlyContinue -ErrorVariable Err
            @($Err).Count | Should -Be 0
            $null = Invoke-OERArmRequest -Path '/x?api-version=1' -All -RequireValue -ErrorAction SilentlyContinue -ErrorVariable Err
            @($Err).Count | Should -Be 0
        }
    }

    It 'returns a body that carries values, single and -All' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}]}' } }
            @((Invoke-OERArmRequest -Path '/x?api-version=1' -RequireValue).value.id) | Should -Be @('a')
            @((Invoke-OERArmRequest -Path '/x?api-version=1' -All -RequireValue).value.id) | Should -Be @('a')
        }
    }

    It 'still refuses a body that is not JSON as ArmResponseUnreadable' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = 'not json <html>' } }
            $Err = $null
            try { $null = Invoke-OERArmRequest -Path '/x?api-version=1' -RequireValue -ErrorAction Stop } catch { $Err = $PSItem }
            $Err.FullyQualifiedErrorId | Should -Be 'ArmResponseUnreadable'
        }
    }

    It 'keeps the later-page refusal cause when page 2 of a -All walk is empty' {
        InModuleScope Omnicit.EntraRBAC {
            $script:Call = 0
            Mock Invoke-WebRequest {
                $script:Call++
                if ($script:Call -eq 1) {
                    [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/subs?api-version=2022-12-01&$skiptoken=p2"}' }
                } else {
                    [PSCustomObject]@{ StatusCode = 200; Content = '' }
                }
            }
            $Err = $null
            try { $null = Invoke-OERArmRequest -Path '/subs?api-version=2022-12-01' -All -RequireValue -ErrorAction Stop } catch { $Err = $PSItem }
            $Err.FullyQualifiedErrorId | Should -Be 'ArmPagingIncomplete'
            $Err.Exception.Message | Should -Match 'although the page before it carried a next link'
            $Err.Exception.PageNumber | Should -Be 2
            Should -Invoke Invoke-WebRequest -Times 2 -Exactly
        }
    }

    It 'without the switch an empty single body returns $null and raises no record' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '' } }
            $Err = $null
            $Out = @(Invoke-OERArmRequest -Path '/x?api-version=1' -ErrorAction SilentlyContinue -ErrorVariable Err)
            @($Err).Count | Should -Be 0
            $Out[0] | Should -BeNullOrEmpty
        }
    }

    It 'without the switch a JSON null first page under -All returns $null and raises no record' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = 'null' } }
            $Err = $null
            $Out = @(Invoke-OERArmRequest -Path '/x?api-version=1' -All -ErrorAction SilentlyContinue -ErrorVariable Err)
            @($Err).Count | Should -Be 0
            $Out[0] | Should -BeNullOrEmpty
        }
    }

    It 'without the switch a single body with no value member is returned as parsed' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{"other":1}' } }
            (Invoke-OERArmRequest -Path '/x?api-version=1').other | Should -Be 1
        }
    }
}

Describe 'Invoke-OERArmRequest stops at each of its own throws, outside any try (F3)' {
    # Under -ErrorAction SilentlyContinue or Ignore, with no try up the call stack, a function carries
    # on past its own throw to its next statement, and a throw inside a CATCH block resumes after the
    # whole try statement. Pester's It is a try, so each test runs the wrapper in a runspace with no
    # try and observes what the statement after the throw would do: send a second request, hand back
    # an error body or a partial collection as the answer, or raise a second record for the failure.
    #
    # None of the nested functions here is called inside a try, so a suppressed throw in one of them
    # also lets every caller above it carry on. A request that got no response therefore reaches the
    # top of the wrapper as no object at all, and the wrapper ends there instead of converting it.
    BeforeAll {
        # Runs one probe in a runspace with no try, on an ARM state Initialize-OERAuth did not build
        # (the fresh import holds no latch table, so the latch gate refuses nothing).
        #   -Respond is pasted into a MODULE-scope Invoke-WebRequest stub, after its counter
        #     ($global:OERStopArmCalls) and its hang guard (exit past five calls). The stub is removed
        #     again, unqualified from the module scope, before the runspace check reads the module
        #     scope.
        #   -Call runs in the module scope inside @(), so an explicit $null on the success channel
        #     counts as one item and nothing counts as none.
        # Initialize-OERAuth is replaced in the module scope by a counter that succeeds without signing
        # anything in (hang guard: exit past five calls): the retry after it would be sent. It is not a
        # transport name, so the runspace check does not read it, and the runspace is discarded with it.
        # The error ids are read from $Error, cleared just before the call: SilentlyContinue keeps a
        # suppressed throw off the error stream, not out of $Error.
        function script:Invoke-ArmStopProbe {
            param(
                [Parameter(Mandatory)][ValidateSet('Interactive', 'ClientCertificate')][string]$AuthMethod,
                [Parameter(Mandatory)][scriptblock]$Respond,
                [Parameter(Mandatory)][scriptblock]$Call
            )
            $Text = @'
Import-Module Omnicit.EntraRBAC
& (Get-Module Omnicit.EntraRBAC) {
    param($Method)
    $script:_OERAuthState = @{
        Access = 'ReadWrite'
        TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = $Method
        ClientId = '33333333-3333-3333-3333-333333333333'; Environment = 'Global'
        ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force
        ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
        ArmResourceUrl = 'https://management.azure.com/'
    }
} '__AUTHMETHOD__'
$global:OERStopArmCalls = 0
$global:OERStopInitCalls = 0
& (Get-Module Omnicit.EntraRBAC) {
    function script:Invoke-WebRequest {
        [CmdletBinding()]
        param($Method, $Uri, $Headers, [switch]$SkipHttpErrorCheck, $Body, $ContentType, $MaximumRedirection)
        $global:OERStopArmCalls++
        if ($global:OERStopArmCalls -gt 5) { exit }
__RESPOND__
    }
    function script:Initialize-OERAuth {
        [CmdletBinding()]
        param($TenantId, $AuthMethod, $ClientId, $ClaimsChallenge, [switch]$ForceRefresh, [switch]$IncludeARM)
        $global:OERStopInitCalls++
        if ($global:OERStopInitCalls -gt 5) { exit }
    }
}
$Error.Clear()
$Result = @(& (Get-Module Omnicit.EntraRBAC) {
__CALL__
})
$Ids = @($Error | ForEach-Object { [string]$_.FullyQualifiedErrorId })
# Unqualified, from the module scope: removes the nearest definition, which is the stub.
& (Get-Module Omnicit.EntraRBAC) { Remove-Item -Path function:Invoke-WebRequest }
$Resolved = & (Get-Module Omnicit.EntraRBAC) { Get-Command -Name Invoke-WebRequest -CommandType Function -ErrorAction Ignore }
'TRIPWIRE RESTORED: {0}' -f ([bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE'))
'RESULT COUNT: {0}' -f $Result.Count
'ARM CALLS: {0}' -f $global:OERStopArmCalls
'INIT CALLS: {0}' -f $global:OERStopInitCalls
foreach ($Id in $Ids) { 'ERROR ID: {0}' -f $Id }
'END OF SCRIPT REACHED'
'@
            $Text = $Text.Replace('__AUTHMETHOD__', $AuthMethod).Replace('__RESPOND__', $Respond.ToString()).Replace('__CALL__', $Call.ToString())
            Invoke-OERWithConfirmAnswer -Answer '&No' -Script ([scriptblock]::Create($Text))
        }

        # The FullyQualifiedErrorId of every record a probe found in $Error.
        function script:Get-StopProbeErrorId {
            param([Parameter(Mandatory)]$Probe)
            @($Probe.Output | Where-Object { "$_" -like 'ERROR ID: *' } | ForEach-Object { "$_" -replace '^ERROR ID: ', '' })
        }
    }

    It 'S1: a request that gets no response leaves ArmTransportError as the only record, and nothing returned' {
        # Carrying on past the throw in Invoke-ArmCall's catch built a status-0 response out of the
        # request that never got one, and the wrapper converted that into a second record (ArmError).
        # Ending Invoke-ArmCall there hands its callers no object; converting THAT at the top of the
        # wrapper would raise a parameter-binding record instead.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond {
            throw [System.Exception]::new('No such host is known.')
        } -Call {
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('ArmTransportError')
        $R.Output | Should -Contain 'ARM CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S2: an app-only rejected token ends the call: one request, no refresh, nothing returned' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod ClientCertificate -Respond {
            if ($global:OERStopArmCalls -eq 1) { return [pscustomobject]@{ StatusCode = 401; Content = '{}'; Headers = @{} } }
            [pscustomobject]@{ StatusCode = 200; Content = '{"value":["after-refresh"]}'; Headers = @{} }
        } -Call {
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('AppOnlyTokenRefreshUnsatisfiable')
        $R.Output | Should -Contain 'INIT CALLS: 0'
        $R.Output | Should -Contain 'ARM CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S3: a non-2xx answer ends the call without handing back its error body as data' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond {
            [pscustomobject]@{ StatusCode = 403; Content = '{"error":{"code":"AuthorizationFailed","message":"denied"}}'; Headers = @{} }
        } -Call {
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('AuthorizationFailed')
        $R.Output | Should -Contain 'ARM CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S4: a non-2xx later page ends the paged read without the partial collection' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopArmCalls -eq 1) {
                return [pscustomobject]@{
                    StatusCode = 200; Headers = @{}
                    Content    = '{"value":["a","b"],"nextLink":"https://management.azure.com/subscriptions?api-version=2022-12-01&$skiptoken=p2"}'
                }
            }
            [pscustomobject]@{ StatusCode = 500; Content = '{"error":{"code":"InternalServerError","message":"boom"}}'; Headers = @{} }
        } -Call {
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('InternalServerError')
        $R.Output | Should -Contain 'ARM CALLS: 2'
        # Nothing on the success channel: two items must never read as the whole collection.
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S5: a later page that gets no response leaves ArmTransportError as the only record, and nothing returned' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopArmCalls -eq 1) {
                return [pscustomobject]@{
                    StatusCode = 200; Headers = @{}
                    Content    = '{"value":["a","b"],"nextLink":"https://management.azure.com/subscriptions?api-version=2022-12-01&$skiptoken=p2"}'
                }
            }
            throw [System.Exception]::new('The response ended prematurely.')
        } -Call {
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('ArmTransportError')
        $R.Output | Should -Contain 'ARM CALLS: 2'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }
    It 'S-R1: a redirect refusal ends the call with ArmRedirectRefused as the only record, one request, nothing returned' {
        # The stub raises the measured MaximumRedirectExceeded record the way the real cmdlet does
        # (WriteError under the splat's -ErrorAction Stop); its target is a real request message
        # carrying the token.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond {
            $Request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, 'https://management.azure.com/subscriptions?api-version=2022-12-01')
            $null = $Request.Headers.TryAddWithoutValidation('Authorization', 'Bearer NOT-A-REAL-TOKEN-redirect')
            $Record = [System.Management.Automation.ErrorRecord]::new(
                [System.InvalidOperationException]::new('Operation is not valid due to the current state of the object.'),
                'MaximumRedirectExceeded,Microsoft.PowerShell.Commands.InvokeWebRequestCommand',
                [System.Management.Automation.ErrorCategory]::InvalidOperation, $Request)
            $PSCmdlet.WriteError($Record)
        } -Call {
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('ArmRedirectRefused')
        $R.Output | Should -Contain 'ARM CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S-R2: a redirect refusal on page 2 of an -All walk ends it: ArmRedirectRefused only, two requests, nothing returned' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopArmCalls -eq 1) {
                return [pscustomobject]@{
                    StatusCode = 200; Headers = @{}
                    Content    = '{"value":["a","b"],"nextLink":"https://management.azure.com/subscriptions?api-version=2022-12-01&$skiptoken=p2"}'
                }
            }
            $Request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, 'https://management.azure.com/subscriptions?api-version=2022-12-01')
            $null = $Request.Headers.TryAddWithoutValidation('Authorization', 'Bearer NOT-A-REAL-TOKEN-redirect')
            $Record = [System.Management.Automation.ErrorRecord]::new(
                [System.InvalidOperationException]::new('Operation is not valid due to the current state of the object.'),
                'MaximumRedirectExceeded,Microsoft.PowerShell.Commands.InvokeWebRequestCommand',
                [System.Management.Automation.ErrorCategory]::InvalidOperation, $Request)
            $PSCmdlet.WriteError($Record)
        } -Call {
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('ArmRedirectRefused')
        $R.Output | Should -Contain 'ARM CALLS: 2'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }
    It 'S6: a later page with an empty body ends the paged read with ArmPagingIncomplete: no further request, nothing returned' {
        # Before BL-71 an empty later page left the previous page in $Page and the walk requested its
        # next link again, for ever (the probe's hang guard exits past five requests).
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopArmCalls -eq 1) {
                return [pscustomobject]@{
                    StatusCode = 200; Headers = @{}
                    Content    = '{"value":["a","b"],"nextLink":"https://management.azure.com/subscriptions?api-version=2022-12-01&$skiptoken=p2"}'
                }
            }
            [pscustomobject]@{ StatusCode = 200; Content = ''; Headers = @{} }
        } -Call {
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('ArmPagingIncomplete')
        $R.Output | Should -Contain 'ARM CALLS: 2'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S7: an unparsable later page ends the paged read with ArmResponseUnreadable: no further request, nothing returned' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopArmCalls -eq 1) {
                return [pscustomobject]@{
                    StatusCode = 200; Headers = @{}
                    Content    = '{"value":["a","b"],"nextLink":"https://management.azure.com/subscriptions?api-version=2022-12-01&$skiptoken=p2"}'
                }
            }
            [pscustomobject]@{ StatusCode = 200; Content = '{"value":['; Headers = @{} }
        } -Call {
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('ArmResponseUnreadable')
        $R.Output | Should -Contain 'ARM CALLS: 2'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S8: an unparsable single response leaves ArmResponseUnreadable as the only record, and nothing returned' {
        # Unparsed, the body was handed on as $null or as an empty collection.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond {
            [pscustomobject]@{ StatusCode = 200; Content = '{"value":['; Headers = @{} }
        } -Call {
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('ArmResponseUnreadable')
        $R.Output | Should -Contain 'ARM CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S9: a repeated next link ends the paged read with ArmPagingIncomplete: the page is not requested again, nothing returned' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond {
            [pscustomobject]@{
                StatusCode = 200; Headers = @{}
                Content    = '{"value":["a"],"nextLink":"https://management.azure.com/subscriptions?api-version=2022-12-01&$skiptoken=p2"}'
            }
        } -Call {
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('ArmPagingIncomplete')
        # The first request, and the one page its next link names; that page's own next link is the same.
        $R.Output | Should -Contain 'ARM CALLS: 2'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S10: a transport failure on the THIRD page ends the paged read: no earlier page is read again, nothing returned' {
        # From page three on, the variable holding the previous response still holds a response; carrying
        # on past the failed fetch would aggregate that page a second time.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopArmCalls -eq 1) {
                return [pscustomobject]@{
                    StatusCode = 200; Headers = @{}
                    Content    = '{"value":["a"],"nextLink":"https://management.azure.com/subscriptions?api-version=2022-12-01&$skiptoken=p2"}'
                }
            }
            if ($global:OERStopArmCalls -eq 2) {
                return [pscustomobject]@{
                    StatusCode = 200; Headers = @{}
                    Content    = '{"value":["b"],"nextLink":"https://management.azure.com/subscriptions?api-version=2022-12-01&$skiptoken=p3"}'
                }
            }
            throw [System.Exception]::new('The response ended prematurely.')
        } -Call {
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('ArmTransportError')
        $R.Output | Should -Contain 'ARM CALLS: 3'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S11: a transport failure on the first request of a -All walk leaves ArmTransportError as the only record, and nothing returned' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond {
            throw [System.Exception]::new('No such host is known.')
        } -Call {
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('ArmTransportError')
        $R.Output | Should -Contain 'ARM CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S12: <Name> ends the paged read with ArmPagingIncomplete: no further request, nothing returned' -ForEach @(
        @{ Name = 'a later page whose body is JSON null'; Link = 'https://management.azure.com/subscriptions?api-version=2022-12-01&$skiptoken=p2'; Page2 = 'null'; Prelude = ''; Calls = 2 }
        @{ Name = 'a later page with no value member'; Link = 'https://management.azure.com/subscriptions?api-version=2022-12-01&$skiptoken=p2'; Page2 = '{"count":0}'; Prelude = ''; Calls = 2 }
        @{ Name = 'a next link with no host'; Link = '/subscriptions?api-version=2022-12-01&$skiptoken=p2'; Page2 = '{"value":["x"]}'; Prelude = ''; Calls = 1 }
        @{ Name = 'a walk past the page limit'; Link = 'https://management.azure.com/subscriptions?api-version=2022-12-01&$skiptoken=p2'
            Page2 = '{"value":["c"],"nextLink":"https://management.azure.com/subscriptions?api-version=2022-12-01&$skiptoken=p3"}'
            Prelude = 'function script:Get-OERPageWalkLimit { 2 }'; Calls = 2 }
    ) {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $RespondText = @'
if ($global:OERStopArmCalls -eq 1) {
    return [pscustomobject]@{ StatusCode = 200; Headers = @{}; Content = '{"value":["a","b"],"nextLink":"__LINK__"}' }
}
[pscustomobject]@{ StatusCode = 200; Headers = @{}; Content = '__PAGE2__' }
'@.Replace('__LINK__', $Link).Replace('__PAGE2__', $Page2)
        # The limit is read from the module scope, so a stub of its owner is defined there (the probe's
        # runspace is discarded with it).
        $CallText = "& (Get-Module Omnicit.EntraRBAC) { $Prelude }`n" +
            "Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All -ErrorAction SilentlyContinue"
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond ([scriptblock]::Create($RespondText)) -Call ([scriptblock]::Create($CallText))
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('ArmPagingIncomplete')
        $R.Output | Should -Contain "ARM CALLS: $Calls"
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S13: a failed first request of a -All walk ends the call even when an earlier $Response stands in the caller''s scope: that response is never read as the answer' {
        # The probe's call runs in a module-scope script block that holds a stale 200 response under
        # the wrapper's own variable name $Response. If a failed first request left the wrapper's
        # $Response unassigned, reading it would find that stale response by dynamic scoping and the
        # walk would hand back its value as the answer. MEASURED (PowerShell 7.6, 2026-10-21): it does
        # not -- a failed assignment leaves the target $null, so the null check after the first-page
        # try ends the call as well, and deleting the `if ($FirstFailed) { return }` guard turns
        # nothing red (an equivalent mutant: the guard states the intent, the null check backs it).
        # This case holds the observable result either way: the stale value is never read.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond {
            throw [System.Exception]::new('No such host is known.')
        } -Call {
            $Response = [pscustomobject]@{ StatusCode = 200; Content = '{"value":["stale"]}'; Headers = @{} }
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('ArmTransportError')
        $R.Output | Should -Contain 'ARM CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S14: a first page of JSON null under -All is an empty answer: one request, no record, the walk does not read a next link from nothing' {
        # Reading the next link of a $null first page threw "Cannot index into a null array"; with no
        # try up the stack the call then handed back an empty collection after a runtime error.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond {
            [pscustomobject]@{ StatusCode = 200; Content = 'null'; Headers = @{} }
        } -Call {
            Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        @(Get-StopProbeErrorId -Probe $R).Count | Should -Be 0
        $R.Output | Should -Contain 'ARM CALLS: 1'
        # The empty first body returns $null, which counts as one item.
        $R.Output | Should -Contain 'RESULT COUNT: 1'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S15 (BL-167a): -RequireValue with <Name> ends the call with ArmPagingIncomplete as the only record: one request, nothing returned' -ForEach @(
        @{ Name = 'an empty body, single request'; Body = ''; Switches = '' }
        @{ Name = 'an empty body, -All'; Body = ''; Switches = '-All' }
        @{ Name = 'a JSON null body, single request'; Body = 'null'; Switches = '' }
        @{ Name = 'a JSON null body, -All'; Body = 'null'; Switches = '-All' }
        @{ Name = 'a body with no value member, single request'; Body = '{"other":1}'; Switches = '' }
        @{ Name = 'a body with no value member, -All'; Body = '{"other":1}'; Switches = '-All' }
    ) {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $RespondText = "[pscustomobject]@{ StatusCode = 200; Headers = @{}; Content = '$Body' }"
        $CallText = "Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' $Switches -RequireValue -ErrorAction SilentlyContinue"
        $R = Invoke-ArmStopProbe -AuthMethod Interactive -Respond ([scriptblock]::Create($RespondText)) -Call ([scriptblock]::Create($CallText))
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('ArmPagingIncomplete')
        $R.Output | Should -Contain 'ARM CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

}

Describe 'Invoke-OERArmRequest sends nothing without an ARM token (BL-65, BL-96)' {
    # The wrapper sent "Authorization: Bearer " when the session held no ARM token: no state, no
    # ArmToken key, a null token and an empty or blank SecureString all materialize to an empty string.
    # A request without a token is refused after the two gates and before the send, with the existing
    # ArmTokenAcquisitionFailed (decision A8). These tests build each shape of "no token" by hand and
    # call the wrapper through the module scope, with Invoke-WebRequest mocked at the module boundary.
    BeforeAll {
        $script:NoTokenMessage = 'No Azure Resource Manager request was sent: the module''s session holds no Azure Resource Manager token. Run Connect-OER -IncludeARM to acquire one -- for an app-only session with its certificate or client secret -- and run the command again.'
        $script:NoTokenPath = '/subscriptions?api-version=2022-12-01'

        function script:New-ArmTestState {
            param([Parameter(Mandatory)][string]$Shape)
            $State = @{
                AuthMethod     = 'Interactive'
                TenantId       = '44444444-4444-4444-4444-444444444444'
                ClientId       = ''
                Environment    = 'Global'
                ArmResourceUrl = 'https://management.azure.com/'
            }
            switch ($Shape) {
                'NoKey' { }
                'Null' { $State.ArmToken = $null }
                'Empty' { $State.ArmToken = [securestring]::new() }
                'Blank' { $State.ArmToken = ConvertTo-SecureString '   ' -AsPlainText -Force }
                'WithToken' { $State.ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force }
                'NoState' { return $null }
            }
            $State
        }

        function script:Set-ArmTestState {
            param([AllowNull()]$State)
            & (Get-Module Omnicit.EntraRBAC) { param($S) $script:_OERAuthState = $S } $State
        }

        # The record the wrapper throws, caught in the module scope; $null when it threw nothing.
        function script:Get-ArmRequestError {
            & (Get-Module Omnicit.EntraRBAC) {
                param($P)
                try { $null = Invoke-OERArmRequest -Path $P } catch { $PSItem }
            } $script:NoTokenPath
        }
    }

    AfterEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = $null
            Remove-Variable -Scope Script -Name _OERSignInIdentity -ErrorAction Ignore
        }
    }

    It 'refuses a session with <Shape> as its ARM token before any request, with ArmTokenAcquisitionFailed' -ForEach @(
        @{ Shape = 'NoKey' }
        @{ Shape = 'Null' }
        @{ Shape = 'Empty' }
        @{ Shape = 'Blank' }
        @{ Shape = 'NoState' }
    ) {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{}' } }
        Set-ArmTestState -State (New-ArmTestState -Shape $Shape)

        $Caught = Get-ArmRequestError

        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
        $Caught | Should -Not -BeNullOrEmpty
        $Caught.FullyQualifiedErrorId | Should -BeExactly 'ArmTokenAcquisitionFailed'
        $Caught.CategoryInfo.Category | Should -Be 'AuthenticationError'
        $Caught.TargetObject | Should -BeExactly $script:NoTokenPath
        $Caught.Exception.Message | Should -BeExactly $script:NoTokenMessage
    }

    It 'sends the request with its Bearer header, once, when the session holds a token' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{"id":"sent"}' } }
        Set-ArmTestState -State (New-ArmTestState -Shape 'WithToken')

        $Result = & (Get-Module Omnicit.EntraRBAC) { param($P) Invoke-OERArmRequest -Path $P } $script:NoTokenPath

        $Result.id | Should -Be 'sent'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
            $Headers.Authorization -eq 'Bearer NOT-A-REAL-TOKEN-arm' -and
            $Uri -eq 'https://management.azure.com/subscriptions?api-version=2022-12-01'
        }
    }

    It 'reads SignInRefused, not ArmTokenAcquisitionFailed, for a latched command without a token (the gates come first)' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{}' } }
        Set-ArmTestState -State (New-ArmTestState -Shape 'NoKey')

        $Caught = InModuleScope Omnicit.EntraRBAC {
            function Initialize-StandIn { $null = Lock-OERSignIn }
            function Invoke-RefusedCommand {
                [CmdletBinding()]
                param()
                Initialize-StandIn
                $Caught = $null
                try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-RefusedCommand
        }

        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
        $Caught | Should -Not -BeNullOrEmpty
        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInRefused*'
        $Caught.TargetObject | Should -BeExactly 'Invoke-RefusedCommand'
    }

    It 'reads SignInSuperseded, not ArmTokenAcquisitionFailed, for a superseded command without a token (the gates come first)' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{}' } }
        Set-ArmTestState -State (New-ArmTestState -Shape 'NoKey')

        $Caught = InModuleScope Omnicit.EntraRBAC {
            function Invoke-SupersededCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                # A later command's sign-in switches the state to another tenant.
                $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
                $Caught = $null
                try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-SupersededCommand
        }

        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
        $Caught | Should -Not -BeNullOrEmpty
        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInSuperseded*'
        $Caught.TargetObject | Should -BeExactly 'Invoke-SupersededCommand'
    }

    It 'sends one request, then refuses the 401 retry, when the refresh leaves the session without an ARM token' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 401; Content = '{}' } }
        # An interactive session whose forced refresh succeeds but leaves no ARM token behind: the
        # retry has nothing to send. Initialize-OERAuth is mocked, so nothing signs in.
        Mock -ModuleName Omnicit.EntraRBAC Initialize-OERAuth { & (Get-Module Omnicit.EntraRBAC) { $script:_OERAuthState.Remove('ArmToken') } }
        Set-ArmTestState -State (New-ArmTestState -Shape 'WithToken')

        $Caught = Get-ArmRequestError

        Should -Invoke -ModuleName Omnicit.EntraRBAC Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh -and $IncludeARM }
        # The rejected first request only: the retry is never sent.
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
        $Caught | Should -Not -BeNullOrEmpty
        $Caught.FullyQualifiedErrorId | Should -BeExactly 'ArmTokenAcquisitionFailed'
        $Caught.CategoryInfo.Category | Should -Be 'AuthenticationError'
        $Caught.TargetObject | Should -BeExactly $script:NoTokenPath
    }
}

Describe 'Invoke-OERArmRequest takes its host from the session''s cloud (BL-65)' {
    # A state that records no ArmResourceUrl used to send to the public cloud, whatever cloud the
    # session was in. The host now comes from the state's Environment. This is defence in depth: no
    # state the module builds holds a token without a url (Initialize-OERAuth clears ArmToken and
    # ArmResourceUrl together, and a state without a token is refused before the host matters), so
    # every state here is hand-built, with a token and without a recorded host.
    BeforeAll {
        function script:New-HostTestState {
            param([hashtable]$Extra = @{})
            $State = @{
                AuthMethod = 'Interactive'
                TenantId   = '44444444-4444-4444-4444-444444444444'
                ArmToken   = (ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force)
            }
            foreach ($Key in $Extra.Keys) { $State[$Key] = $Extra[$Key] }
            $State
        }

        # The Uri the wrapper sent for a state, captured by the Invoke-WebRequest mock. A mock body does
        # not run in the module's script scope, so it hands the Uri over through a global of its own.
        function script:Get-SentArmUri {
            param([Parameter(Mandatory)]$State)
            $global:OERArmHostTestUri = $null
            & (Get-Module Omnicit.EntraRBAC) {
                param($S)
                $script:_OERAuthState = $S
                $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01'
            } $State
            $global:OERArmHostTestUri
        }

        # The ARM resource url the cloud table holds for a cloud, read here and never hardcoded twice.
        function script:Get-CloudArmResource {
            param([Parameter(Mandatory)][string]$Cloud)
            & (Get-Module Omnicit.EntraRBAC) { param($C) (Get-OERCloudEndpoint -Environment $C).ArmResource } $Cloud
        }
    }

    BeforeEach {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest {
            $global:OERArmHostTestUri = [string]$Uri
            [PSCustomObject]@{ StatusCode = 200; Content = '{}' }
        }
    }

    AfterEach {
        Remove-Variable -Scope Global -Name OERArmHostTestUri -ErrorAction Ignore
        InModuleScope Omnicit.EntraRBAC { $script:_OERAuthState = $null }
    }

    It 'uses the USGov ARM host for a USGov session without ArmResourceUrl' {
        $Sent = Get-SentArmUri -State (New-HostTestState -Extra @{ Environment = 'USGov' })
        $Sent | Should -BeExactly 'https://management.usgovcloudapi.net/subscriptions?api-version=2022-12-01'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
    }

    It 'uses the China ARM host for a China session without ArmResourceUrl' {
        $Sent = Get-SentArmUri -State (New-HostTestState -Extra @{ Environment = 'China' })
        $Sent | Should -BeExactly 'https://management.chinacloudapi.cn/subscriptions?api-version=2022-12-01'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
    }

    It 'uses the table''s ARM host for a USGovDoD session without ArmResourceUrl' {
        $Expected = (Get-CloudArmResource -Cloud 'USGovDoD').TrimEnd('/')
        $Expected | Should -Not -BeNullOrEmpty
        $Sent = Get-SentArmUri -State (New-HostTestState -Extra @{ Environment = 'USGovDoD' })
        $Sent | Should -BeExactly "$Expected/subscriptions?api-version=2022-12-01"
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
    }

    It 'uses the cloud''s host for a state with a token and an ArmResourceUrl key holding null (no recorded host)' {
        $Sent = Get-SentArmUri -State (New-HostTestState -Extra @{ Environment = 'USGov'; ArmResourceUrl = $null })
        $Sent | Should -BeExactly 'https://management.usgovcloudapi.net/subscriptions?api-version=2022-12-01'
    }

    It 'uses the public-cloud host for a session with <Case> as its Environment, never an exception' -ForEach @(
        @{ Case = 'no key'; Extra = @{} }
        @{ Case = 'an empty value'; Extra = @{ Environment = '' } }
        @{ Case = 'a null value'; Extra = @{ Environment = $null } }
    ) {
        $Sent = Get-SentArmUri -State (New-HostTestState -Extra $Extra)
        $Sent | Should -BeExactly 'https://management.azure.com/subscriptions?api-version=2022-12-01'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
    }

    It 'prefers the session''s own ArmResourceUrl over the cloud table' {
        $Sent = Get-SentArmUri -State (New-HostTestState -Extra @{ Environment = 'USGov'; ArmResourceUrl = 'https://management.chinacloudapi.cn/' })
        $Sent | Should -BeExactly 'https://management.chinacloudapi.cn/subscriptions?api-version=2022-12-01'
    }

    It 'sends nothing, and never falls back to the public cloud, for a cloud the table does not know' {
        $Caught = & (Get-Module Omnicit.EntraRBAC) {
            param($S)
            $script:_OERAuthState = $S
            try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' } catch { $PSItem }
        } (New-HostTestState -Extra @{ Environment = 'Germany' })

        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
        $Caught | Should -Not -BeNullOrEmpty
        $Caught.Exception.Message | Should -BeLike "*no endpoint table entry for cloud environment 'Germany'*"
    }
}

Describe 'Invoke-OERArmRequest sends nothing without an ARM token, outside any try (BL-65, BL-96)' {
    # Under -ErrorAction SilentlyContinue or Ignore, with no try up the call stack, a function carries
    # on past its own throw to its next statement, so the refusal's own return is what keeps the request
    # from going out with an empty bearer. Pester's It is a try, so the wrapper runs in a runspace with
    # no try. The probe is the F3 probe's twin, with the state under test pasted in; the shared probe
    # above is left as it is.
    BeforeAll {
        # Runs one probe in a runspace with no try. -State is pasted into a module-scope block that
        # sets the session state; a MODULE-scope Invoke-WebRequest stub counts its calls
        # ($global:OERNoTokenArmCalls), answers 200 (hang guard: exit past five calls) and is removed
        # again, unqualified from the module scope, before the runspace check reads the module scope.
        # The error ids are read from $Error, cleared just before the call: SilentlyContinue keeps a
        # suppressed throw off the error stream, not out of $Error.
        function script:Invoke-ArmNoTokenProbe {
            param([Parameter(Mandatory)][scriptblock]$State)
            $Text = @'
Import-Module Omnicit.EntraRBAC
& (Get-Module Omnicit.EntraRBAC) {
__STATE__
}
$global:OERNoTokenArmCalls = 0
& (Get-Module Omnicit.EntraRBAC) {
    function script:Invoke-WebRequest {
        [CmdletBinding()]
        param($Method, $Uri, $Headers, [switch]$SkipHttpErrorCheck, $Body, $ContentType, $MaximumRedirection)
        $global:OERNoTokenArmCalls++
        if ($global:OERNoTokenArmCalls -gt 5) { exit }
        [pscustomobject]@{ StatusCode = 200; Content = '{"value":["sent"]}'; Headers = @{} }
    }
}
$Error.Clear()
$Result = @(& (Get-Module Omnicit.EntraRBAC) {
    Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction SilentlyContinue
})
$Ids = @($Error | ForEach-Object { [string]$_.FullyQualifiedErrorId })
# Unqualified, from the module scope: removes the nearest definition, which is the stub.
& (Get-Module Omnicit.EntraRBAC) { Remove-Item -Path function:Invoke-WebRequest }
$Resolved = & (Get-Module Omnicit.EntraRBAC) { Get-Command -Name Invoke-WebRequest -CommandType Function -ErrorAction Ignore }
'TRIPWIRE RESTORED: {0}' -f ([bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE'))
'RESULT COUNT: {0}' -f $Result.Count
'ARM CALLS: {0}' -f $global:OERNoTokenArmCalls
foreach ($Id in $Ids) { 'ERROR ID: {0}' -f $Id }
'END OF SCRIPT REACHED'
'@
            $Text = $Text.Replace('__STATE__', $State.ToString())
            Invoke-OERWithConfirmAnswer -Answer '&No' -Script ([scriptblock]::Create($Text))
        }

        # The FullyQualifiedErrorId of every record a probe found in $Error.
        function script:Get-NoTokenProbeErrorId {
            param([Parameter(Mandatory)]$Probe)
            @($Probe.Output | Where-Object { "$_" -like 'ERROR ID: *' } | ForEach-Object { "$_" -replace '^ERROR ID: ', '' })
        }
    }

    It 'N1: a session with no ARM token key sends no request and leaves ArmTokenAcquisitionFailed as the only record' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmNoTokenProbe -State {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                ClientId = ''; Environment = 'Global'
                ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                ArmResourceUrl = 'https://management.azure.com/'
            }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'ARM CALLS: 0'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        Get-NoTokenProbeErrorId -Probe $R | Should -Be @('ArmTokenAcquisitionFailed')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'N2: a session whose ARM token is blank sends no request and leaves ArmTokenAcquisitionFailed as the only record' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmNoTokenProbe -State {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                ClientId = ''; Environment = 'Global'
                ArmToken = ConvertTo-SecureString '   ' -AsPlainText -Force
                ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                ArmResourceUrl = 'https://management.azure.com/'
            }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'ARM CALLS: 0'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        Get-NoTokenProbeErrorId -Probe $R | Should -Be @('ArmTokenAcquisitionFailed')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'N3: a call with no session state at all sends no request to the public-cloud fallback and leaves ArmTokenAcquisitionFailed as the only record' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmNoTokenProbe -State {
            $script:_OERAuthState = $null
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'ARM CALLS: 0'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        Get-NoTokenProbeErrorId -Probe $R | Should -Be @('ArmTokenAcquisitionFailed')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }
}

Describe 'Invoke-OERArmRequest refreshes a device code session with Force (A17, BL-112)' {
    # Every device code token request carries Force (A17): a device code credential AzAuth stored and
    # reused for a later request never returns, and Force makes AzAuth build a new one, which prints a
    # new code. The 401 refresh this wrapper makes runs through the real Initialize-OERAuth here, end to
    # end: Get-AzToken, Connect-MgGraph, Get-MgContext and the sender, Invoke-WebRequest, are mocked in
    # the module scope, and nothing else is. The session is a device code sign-in with -IncludeARM for an
    # invented GUID tenant, so no domain lookup runs, and the list of token requests is emptied after it,
    # so only the refresh's requests count.
    BeforeEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = $null
            $script:_OERSessionUncertain = $null
            $script:_OERLastAuthorityHost = $null
            $script:_OERLastTokenRequest = $null
        }
        $script:A17Tenant = '33333333-3333-3333-3333-333333333333'
        $script:A17Calls = [System.Collections.Generic.List[object]]::new()
        $script:A17ArmRequests = 0
        # One stable Graph SDK session, which is the module's own once it has connected.
        $script:A17Context = [pscustomobject]@{
            AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
            ClientId = '11111111-1111-1111-1111-111111111111'; TenantId = '33333333-3333-3333-3333-333333333333'
            Account = 'admin@contoso.com'; AppName = 'oer-test-app'; Environment = 'Global'
            Scopes = @('Group.ReadWrite.All')
        }
        Mock -ModuleName Omnicit.EntraRBAC Get-MgContext { $script:A17Context }
        Mock -ModuleName Omnicit.EntraRBAC Connect-MgGraph { }
        # Every parameter the module passes, since a mock body without a param() block sees an empty
        # $PSBoundParameters. Each request is recorded as its resource and the parameter names it bound,
        # and answered with a token issued for the tenant it named.
        Mock -ModuleName Omnicit.EntraRBAC Get-AzToken {
            param($ClientId, $ClientSecret, $Resource, $Tenant, $ErrorAction, $WarningAction, $Interactive,
                  $DeviceCode, $ManagedIdentity, $ClientCertificate, $ClientCertificatePath,
                  $Scope, $Force, $Claim)
            $script:A17Calls.Add([pscustomobject]@{ Resource = $Resource; Keys = @($PSBoundParameters.Keys) })
            [pscustomobject]@{
                Token     = 'NOT-A-REAL-TOKEN-a17'
                ExpiresOn = [DateTimeOffset]::UtcNow.AddHours(1)
                Identity  = 'admin@contoso.com'
                TenantId  = $Tenant
            }
        }
        InModuleScope Omnicit.EntraRBAC -Parameters @{ T = $script:A17Tenant } {
            param($T)
            Initialize-OERAuth -TenantId $T -AuthMethod 'DeviceCode' -IncludeARM
        }
        # The session's own sign-in made a Microsoft Graph and an Azure Resource Manager token request;
        # only the refresh counts below.
        $script:A17Calls.Count | Should -Be 2
        $script:A17Calls.Clear()
    }

    It 'E3: a rejected Azure Resource Manager token refreshes with Force on the Azure Resource Manager token request, and sends the retry once' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest {
            $script:A17ArmRequests++
            if ($script:A17ArmRequests -eq 1) { [PSCustomObject]@{ StatusCode = 401; Content = '' } }
            else { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[]}' } }
        }

        $null = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' }

        # The rejected request and one retry.
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 2 -Exactly
        # The refresh renews both tokens (-ForceRefresh -IncludeARM): one Microsoft Graph and one Azure
        # Resource Manager token request, and no other.
        $script:A17Calls.Count | Should -Be 2 -Because 'the refresh renews the Microsoft Graph and the Azure Resource Manager token'
        $Arm = @($script:A17Calls | Where-Object { [string]$_.Resource -like '*management*' })
        $Arm.Count | Should -Be 1 -Because 'the refresh requests one Azure Resource Manager token'
        ($Arm[0].Keys -contains 'DeviceCode') | Should -BeTrue -Because 'the refresh keeps the device code sign-in'
        ($Arm[0].Keys -contains 'Force') | Should -BeTrue -Because 'the refresh''s device code Azure Resource Manager token request builds a new credential'
    }
}

Describe 'Invoke-OERArmRequest sends the token only to the cloud''s own host (BL-177, A9)' {
    # The address is "$BaseUrl$CallPath" and callers put a value they were given first in the path, so
    # a path that begins with a host suffix, '@host' or ':port@host' names ANOTHER host and the request
    # would carry the bearer token there. The wrapper parses the address and refuses anything but https,
    # no user information, and exactly the host and port of the session's Azure Resource Manager
    # address, after the two sign-in gates and before the token is read at all. The state's ArmToken is
    # a ScriptProperty that counts its reads, so "the token was not read" is observable.
    BeforeAll {
        function script:New-GuardState {
            param(
                [string]$Environment = 'Global',
                [string]$ArmResourceUrl,
                [switch]$NoToken
            )
            $State = [PSCustomObject]@{
                AuthMethod  = 'Interactive'
                TenantId    = '44444444-4444-4444-4444-444444444444'
                Environment = $Environment
            }
            if ($ArmResourceUrl) { Add-Member -InputObject $State -NotePropertyName ArmResourceUrl -NotePropertyValue $ArmResourceUrl }
            if (-not $NoToken) {
                Add-Member -InputObject $State -MemberType ScriptProperty -Name ArmToken -Value {
                    $global:OERArmGuardTokenReads++
                    ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force
                }
            }
            $State
        }

        # One wrapper call in the module scope: the result and the terminating record it threw, if any.
        function script:Invoke-GuardedArm {
            param(
                [AllowNull()]$State,
                [Parameter(Mandatory)][string]$Path,
                [switch]$All
            )
            & (Get-Module Omnicit.EntraRBAC) {
                param($S, $P, $A)
                $script:_OERAuthState = $S
                $Out = @{ Result = $null; Error = $null }
                try {
                    $Out.Result = if ($A) { Invoke-OERArmRequest -Path $P -All } else { Invoke-OERArmRequest -Path $P }
                } catch {
                    $Out.Error = $PSItem
                }
                $Out
            } $State $Path $All.IsPresent
        }

        # The ARM resource url the cloud table holds for a cloud, read here and never hardcoded twice.
        function script:Get-GuardCloudArm {
            param([Parameter(Mandatory)][string]$Cloud)
            & (Get-Module Omnicit.EntraRBAC) { param($C) (Get-OERCloudEndpoint -Environment $C).ArmResource } $Cloud
        }

        # The ErrorId, before the first comma.
        function script:Get-GuardErrorId {
            param([Parameter(Mandatory)]$ErrorRecord)
            ($ErrorRecord.FullyQualifiedErrorId -split ',')[0]
        }
    }

    BeforeEach {
        $global:OERArmGuardTokenReads = 0
        $global:OERArmGuardUris = [System.Collections.Generic.List[object]]::new()
        $global:OERArmGuardKeptAuth = $false
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest {
            $global:OERArmGuardUris.Add($Uri)
            if ($PesterBoundParameters.ContainsKey('PreserveAuthorizationOnRedirect')) { $global:OERArmGuardKeptAuth = $true }
            [PSCustomObject]@{ StatusCode = 200; Content = '{}' }
        }
        Mock -ModuleName Omnicit.EntraRBAC Start-Sleep { }
    }

    AfterEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = $null
            Remove-Variable -Scope Script -Name _OERSignInIdentity -ErrorAction Ignore
        }
        Remove-Variable -Scope Global -Name OERArmGuardTokenReads, OERArmGuardUris, OERArmGuardPage, OERArmGuardKeptAuth -ErrorAction Ignore
    }

    It 'refuses <Name> (<Path>) with ArmRequestOutsideCloudHost, sending nothing and never reading the token' -ForEach @(
        @{ Name = 'a host suffix'; Path = '.contoso.invalid/x?api-version=1' }
        @{ Name = 'an at host'; Path = '@contoso.invalid/x?api-version=1' }
        @{ Name = 'a port at host'; Path = (':443' + '@contoso.invalid/x?api-version=1') }  # split so the line holds no email-shaped literal
        @{ Name = 'an absolute address to another host'; Path = 'https://contoso.invalid/x?api-version=1' }
        @{ Name = 'another port on the host'; Path = ':8443/x?api-version=1' }
        @{ Name = 'user information on the own host'; Path = '@management.azure.com/x' }
        @{ Name = 'no leading slash'; Path = 'subscriptions/x?api-version=1' }
        @{ Name = 'an unparsable port'; Path = ':notaport/x' }
        @{ Name = 'a trailing dot on the host'; Path = './x' }
        @{ Name = 'a backslash then a host suffix'; Path = '.contoso.invalid\x' }
    ) {
        $R = Invoke-GuardedArm -State (New-GuardState -ArmResourceUrl 'https://management.azure.com/') -Path $Path

        $R.Error | Should -Not -BeNullOrEmpty
        Get-GuardErrorId -ErrorRecord $R.Error | Should -BeExactly 'ArmRequestOutsideCloudHost'
        $R.Error.CategoryInfo.Category | Should -Be 'InvalidArgument'
        $R.Error.TargetObject | Should -BeExactly $Path
        $R.Error.Exception.Message | Should -BeLike '*https://management.azure.com*'
        $R.Error.Exception.Message | Should -Not -BeLike '*NOT-A-REAL-TOKEN*'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
        $global:OERArmGuardTokenReads | Should -Be 0
    }

    It 'refuses a session whose own ARM address is http, since only https is sent to' {
        $R = Invoke-GuardedArm -State (New-GuardState -ArmResourceUrl 'http://management.azure.com') -Path '/x'

        Get-GuardErrorId -ErrorRecord $R.Error | Should -BeExactly 'ArmRequestOutsideCloudHost'
        $R.Error.CategoryInfo.Category | Should -Be 'InvalidArgument'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
        $global:OERArmGuardTokenReads | Should -Be 0
    }

    It 'sends a path to the <Cloud> host once when the session has <Source>, and reads the token once' -ForEach @(
        @{ Cloud = 'USGov'; Source = 'no ArmResourceUrl'; WithUrl = $false }
        @{ Cloud = 'USGovDoD'; Source = 'no ArmResourceUrl'; WithUrl = $false }
        @{ Cloud = 'China'; Source = 'no ArmResourceUrl'; WithUrl = $false }
        @{ Cloud = 'USGov'; Source = 'its ArmResourceUrl'; WithUrl = $true }
        @{ Cloud = 'USGovDoD'; Source = 'its ArmResourceUrl'; WithUrl = $true }
        @{ Cloud = 'China'; Source = 'its ArmResourceUrl'; WithUrl = $true }
    ) {
        $Arm = Get-GuardCloudArm -Cloud $Cloud
        $Arm | Should -Not -BeNullOrEmpty
        $State = if ($WithUrl) { New-GuardState -Environment $Cloud -ArmResourceUrl $Arm } else { New-GuardState -Environment $Cloud }

        $R = Invoke-GuardedArm -State $State -Path '/subscriptions?api-version=2022-12-01'

        $R.Error | Should -BeNullOrEmpty
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
        [string]$global:OERArmGuardUris[0] | Should -BeExactly "$($Arm.TrimEnd('/'))/subscriptions?api-version=2022-12-01"
        $global:OERArmGuardTokenReads | Should -Be 1
    }

    It 'refuses a host suffix on a <Cloud> session with <Source>, never reading the token' -ForEach @(
        @{ Cloud = 'USGov'; Source = 'no ArmResourceUrl'; WithUrl = $false }
        @{ Cloud = 'USGovDoD'; Source = 'no ArmResourceUrl'; WithUrl = $false }
        @{ Cloud = 'China'; Source = 'no ArmResourceUrl'; WithUrl = $false }
        @{ Cloud = 'USGov'; Source = 'its ArmResourceUrl'; WithUrl = $true }
        @{ Cloud = 'USGovDoD'; Source = 'its ArmResourceUrl'; WithUrl = $true }
        @{ Cloud = 'China'; Source = 'its ArmResourceUrl'; WithUrl = $true }
    ) {
        $Arm = Get-GuardCloudArm -Cloud $Cloud
        $State = if ($WithUrl) { New-GuardState -Environment $Cloud -ArmResourceUrl $Arm } else { New-GuardState -Environment $Cloud }

        $R = Invoke-GuardedArm -State $State -Path '.contoso.invalid/x'

        Get-GuardErrorId -ErrorRecord $R.Error | Should -BeExactly 'ArmRequestOutsideCloudHost'
        $R.Error.Exception.Message | Should -BeLike "*$($Arm.TrimEnd('/'))*"
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
        $global:OERArmGuardTokenReads | Should -Be 0
    }

    It 'refuses the public-cloud host as an absolute address on a USGov session' {
        $R = Invoke-GuardedArm -State (New-GuardState -Environment 'USGov') -Path 'https://management.azure.com/x'

        Get-GuardErrorId -ErrorRecord $R.Error | Should -BeExactly 'ArmRequestOutsideCloudHost'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
        $global:OERArmGuardTokenReads | Should -Be 0
    }

    It 'sends <Path> once to management.azure.com and reads the token once' -ForEach @(
        @{ Path = '/subscriptions?api-version=2022-12-01' }
        @{ Path = '/providers/Microsoft.Management/managementGroups?api-version=2021-04-01' }
        @{ Path = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&$filter=atScope()' }
    ) {
        $R = Invoke-GuardedArm -State (New-GuardState -ArmResourceUrl 'https://management.azure.com/') -Path $Path

        $R.Error | Should -BeNullOrEmpty
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
        # The mock's typed -Uri coerces a string, so the kill for a string address is probe H2's 'URI TYPE'.
        $global:OERArmGuardUris[0] | Should -BeOfType ([System.Uri])
        $global:OERArmGuardUris[0].Host | Should -BeExactly 'management.azure.com'
        $global:OERArmGuardTokenReads | Should -Be 1
        # A redirect drops the Authorization header only while the wrapper does not ask to keep it.
        # The positive control is the single send asserted above.
        $global:OERArmGuardKeptAuth | Should -BeFalse
    }

    It 'sends a path that names the default port of the own host, since host and port are the same' {
        $R = Invoke-GuardedArm -State (New-GuardState -ArmResourceUrl 'https://management.azure.com/') -Path ':443/subscriptions?api-version=2022-12-01'

        $R.Error | Should -BeNullOrEmpty
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
        $global:OERArmGuardUris[0].Host | Should -BeExactly 'management.azure.com'
        $global:OERArmGuardTokenReads | Should -Be 1
    }

    It 'follows a next link naming another host to the own host only, and returns both pages' {
        $global:OERArmGuardPage = 0
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest {
            $global:OERArmGuardUris.Add($Uri)
            $global:OERArmGuardPage++
            if ($global:OERArmGuardPage -eq 1) {
                [PSCustomObject]@{ StatusCode = 200; Content = '{"value":["one"],"nextLink":"https://contoso.invalid/subscriptions?api-version=2022-12-01&$skiptoken=2"}' }
            } else {
                [PSCustomObject]@{ StatusCode = 200; Content = '{"value":["two"]}' }
            }
        }

        $R = Invoke-GuardedArm -State (New-GuardState -ArmResourceUrl 'https://management.azure.com/') -Path '/subscriptions?api-version=2022-12-01' -All

        $R.Error | Should -BeNullOrEmpty
        @($R.Result.value) | Should -Be @('one', 'two')
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 2 -Exactly
        @($global:OERArmGuardUris | Where-Object { $_.Host -eq 'management.azure.com' }).Count | Should -Be 2
        @($global:OERArmGuardUris | Where-Object { $_.Host -like '*invalid' }).Count | Should -Be 0
        $global:OERArmGuardTokenReads | Should -Be 2
    }

    It 'follows a next link on the cloud''s own host in a USGov session, to that host' {
        $Arm = (Get-GuardCloudArm -Cloud 'USGov').TrimEnd('/')
        $global:OERArmGuardPage = 0
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest {
            $global:OERArmGuardUris.Add($Uri)
            $global:OERArmGuardPage++
            if ($global:OERArmGuardPage -eq 1) {
                [PSCustomObject]@{ StatusCode = 200; Content = ('{"value":["one"],"nextLink":"' + $global:OERArmGuardNext + '"}') }
            } else {
                [PSCustomObject]@{ StatusCode = 200; Content = '{"value":["two"]}' }
            }
        }
        $global:OERArmGuardNext = "$Arm/subscriptions?api-version=2022-12-01&`$skiptoken=2"
        try {
            $R = Invoke-GuardedArm -State (New-GuardState -Environment 'USGov') -Path '/subscriptions?api-version=2022-12-01' -All
        } finally {
            Remove-Variable -Scope Global -Name OERArmGuardNext -ErrorAction Ignore
        }

        $R.Error | Should -BeNullOrEmpty
        @($R.Result.value) | Should -Be @('one', 'two')
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 2 -Exactly
        @($global:OERArmGuardUris | Where-Object { "$($_.Scheme)://$($_.Host)" -eq $Arm }).Count | Should -Be 2
    }

    It 'passes the guard on each throttled retry: a 429 then a 200 is two sends and two token reads' {
        $global:OERArmGuardPage = 0
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest {
            $global:OERArmGuardUris.Add($Uri)
            $global:OERArmGuardPage++
            if ($global:OERArmGuardPage -eq 1) {
                [PSCustomObject]@{ StatusCode = 429; Content = ''; Headers = @{ 'Retry-After' = '1' } }
            } else {
                [PSCustomObject]@{ StatusCode = 200; Content = '{"value":["ok"]}' }
            }
        }

        $R = Invoke-GuardedArm -State (New-GuardState -ArmResourceUrl 'https://management.azure.com/') -Path '/subscriptions?api-version=2022-12-01'

        $R.Error | Should -BeNullOrEmpty
        @($R.Result.value) | Should -Be @('ok')
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 2 -Exactly
        Should -Invoke -ModuleName Omnicit.EntraRBAC Start-Sleep -Times 1 -Exactly
        $global:OERArmGuardTokenReads | Should -Be 2
    }

    It 'refuses the first page of an -All walk with the three facts on the exception, sending nothing' {
        $Path = '.contoso.invalid/x?api-version=1'
        $R = Invoke-GuardedArm -State (New-GuardState -ArmResourceUrl 'https://management.azure.com/') -Path $Path -All

        Get-GuardErrorId -ErrorRecord $R.Error | Should -BeExactly 'ArmRequestOutsideCloudHost'
        @($R.Error.Exception.PartialValue).Count | Should -Be 0
        $R.Error.Exception.NextLink | Should -BeExactly $Path
        $R.Error.Exception.PageNumber | Should -Be 1
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
        $global:OERArmGuardTokenReads | Should -Be 0
    }

    It 'refuses a host suffix against the fallback host when there is no session state at all' {
        $R = Invoke-GuardedArm -State $null -Path '.contoso.invalid/x'

        Get-GuardErrorId -ErrorRecord $R.Error | Should -BeExactly 'ArmRequestOutsideCloudHost'
        $R.Error.Exception.Message | Should -BeLike '*https://management.azure.com*'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
    }

    It 'still refuses an ordinary path with ArmTokenAcquisitionFailed when there is no session state at all' {
        $R = Invoke-GuardedArm -State $null -Path '/subscriptions?api-version=2022-12-01'

        Get-GuardErrorId -ErrorRecord $R.Error | Should -BeExactly 'ArmTokenAcquisitionFailed'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
    }

    It 'refuses a host suffix with ArmRequestOutsideCloudHost, not the missing token, when the session holds no ARM token' {
        $R = Invoke-GuardedArm -State (New-GuardState -ArmResourceUrl 'https://management.azure.com/' -NoToken) -Path '.contoso.invalid/x'

        Get-GuardErrorId -ErrorRecord $R.Error | Should -BeExactly 'ArmRequestOutsideCloudHost'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
    }

    It 'still refuses an ordinary path with ArmTokenAcquisitionFailed when the session holds no ARM token (positive control)' {
        $R = Invoke-GuardedArm -State (New-GuardState -ArmResourceUrl 'https://management.azure.com/' -NoToken) -Path '/subscriptions?api-version=2022-12-01'

        Get-GuardErrorId -ErrorRecord $R.Error | Should -BeExactly 'ArmTokenAcquisitionFailed'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
    }

    It 'order: a latched command with a host suffix is still told SignInRefused' {
        $Caught = InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                AuthMethod     = 'Interactive'
                TenantId       = '44444444-4444-4444-4444-444444444444'
                ArmToken       = (ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
            function Initialize-StandIn { $null = Lock-OERSignIn }
            function Invoke-RefusedCommand {
                [CmdletBinding()]
                param()
                Initialize-StandIn
                $Caught = $null
                try { $null = Invoke-OERArmRequest -Path '.contoso.invalid/x' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-RefusedCommand
        }

        $Caught | Should -Not -BeNullOrEmpty
        ($Caught.FullyQualifiedErrorId -split ',')[0] | Should -BeExactly 'SignInRefused'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
    }

    It 'order: a superseded command with a host suffix is still told SignInSuperseded' {
        $Caught = InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                AuthMethod     = 'Interactive'
                TenantId       = '44444444-4444-4444-4444-444444444444'
                ArmToken       = (ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
            function Invoke-SupersededCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
                $Caught = $null
                try { $null = Invoke-OERArmRequest -Path '.contoso.invalid/x' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-SupersededCommand
        }

        $Caught | Should -Not -BeNullOrEmpty
        ($Caught.FullyQualifiedErrorId -split ',')[0] | Should -BeExactly 'SignInSuperseded'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 0
    }
}

Describe 'Invoke-OERArmRequest refuses another host and stops, outside any try (BL-177, A9)' {
    # Under -ErrorAction SilentlyContinue, with no try up the call stack, a function carries on past its
    # own throw, so the refusal's own return is what keeps the request from going out with the token.
    # Pester's It is a try, so the wrapper runs in a runspace with no try; the shape of
    # Invoke-ArmNoTokenProbe, with a session that holds a token.
    BeforeAll {
        function script:Invoke-ArmHostProbe {
            param([Parameter(Mandatory)][string]$ProbePath)
            $Text = @'
Import-Module Omnicit.EntraRBAC
& (Get-Module Omnicit.EntraRBAC) {
    $script:_OERAuthState = @{
        Access = 'ReadWrite'
        TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
        ClientId = ''; Environment = 'Global'
        ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force
        ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
        ArmResourceUrl = 'https://management.azure.com/'
    }
}
$global:OERGuardProbeArmCalls = 0
& (Get-Module Omnicit.EntraRBAC) {
    function script:Invoke-WebRequest {
        [CmdletBinding()]
        param($Method, $Uri, $Headers, [switch]$SkipHttpErrorCheck, $Body, $ContentType, $MaximumRedirection)
        $global:OERGuardProbeArmCalls++
        $global:OERGuardProbeUriType = $Uri.GetType().FullName
        if ($global:OERGuardProbeArmCalls -gt 5) { exit }
        [pscustomobject]@{ StatusCode = 200; Content = '{"value":["sent"]}'; Headers = @{} }
    }
}
$Error.Clear()
$Result = @(& (Get-Module Omnicit.EntraRBAC) {
    Invoke-OERArmRequest -Path '__PATH__' -ErrorAction SilentlyContinue
})
$Ids = @($Error | ForEach-Object { [string]$_.FullyQualifiedErrorId })
# Unqualified, from the module scope: removes the nearest definition, which is the stub.
& (Get-Module Omnicit.EntraRBAC) { Remove-Item -Path function:Invoke-WebRequest }
$Resolved = & (Get-Module Omnicit.EntraRBAC) { Get-Command -Name Invoke-WebRequest -CommandType Function -ErrorAction Ignore }
'TRIPWIRE RESTORED: {0}' -f ([bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE'))
'RESULT COUNT: {0}' -f $Result.Count
'ARM CALLS: {0}' -f $global:OERGuardProbeArmCalls
'URI TYPE: {0}' -f $global:OERGuardProbeUriType
foreach ($Id in $Ids) { 'ERROR ID: {0}' -f $Id }
'END OF SCRIPT REACHED'
'@
            $Text = $Text.Replace('__PATH__', $ProbePath)
            Invoke-OERWithConfirmAnswer -Answer '&No' -Script ([scriptblock]::Create($Text))
        }

        function script:Get-HostProbeErrorId {
            param([Parameter(Mandatory)]$Probe)
            @($Probe.Output | Where-Object { "$_" -like 'ERROR ID: *' } | ForEach-Object { ("$_" -replace '^ERROR ID: ', '' -split ',')[0] })
        }
    }

    It 'H1: a host suffix sends no request, returns nothing and leaves ArmRequestOutsideCloudHost as the only record' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmHostProbe -ProbePath '.contoso.invalid/x'

        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'ARM CALLS: 0'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        Get-HostProbeErrorId -Probe $R | Should -Be @('ArmRequestOutsideCloudHost')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'H2: an ordinary path in the same runspace is sent once (positive control for H1)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-ArmHostProbe -ProbePath '/subscriptions?api-version=2022-12-01'

        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'ARM CALLS: 1'
        # An untyped stub parameter receives the object the wrapper handed over, so this is the parsed address.
        $R.Output | Should -Contain 'URI TYPE: System.Uri'
        $R.Output | Should -Contain 'RESULT COUNT: 1'
        Get-HostProbeErrorId -Probe $R | Should -BeNullOrEmpty
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }
}

Describe 'Invoke-OERArmRequest follows no redirect: the measured parameters and MaximumRedirection 0 (Sprint 15 step 1, A3; Sprint 16 step 1, A9)' {
    # Measured 2026-11-10 in pwsh 7.6.9 against loopback listeners (docs/development/rationale.md,
    # #arm-transport, "Sprint 15 step 1"): Invoke-WebRequest, called with exactly the parameters below,
    # followed a 302 to another port, another host and the same origin, and a 307 (a PUT) to another
    # port, and sent the Authorization header on the first request only. That was measured for THIS
    # parameter set. Sprint 16 step 1 (BL-185, A9) then measured that -MaximumRedirection 0 with
    # -ErrorAction Stop makes PowerShell stop with MaximumRedirectExceeded and send nothing to the next
    # host, so every send binds it. These tests pin the set and the 0 on every send: a parameter added
    # to the send -- the token moved out of -Headers, PreserveAuthorizationOnRedirect, a web session --
    # or a different MaximumRedirection turns them red until it has been measured too.
    BeforeEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                AuthMethod     = 'Interactive'
                TenantId       = 'organizations'
                ArmToken       = (ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
        }
        $global:OERRedirectArmSends = [System.Collections.Generic.List[object]]::new()
        $global:OERRedirectArmPage = 0
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest {
            $global:OERRedirectArmSends.Add([PSCustomObject]@{
                    Names       = @($PesterBoundParameters.Keys | Sort-Object)
                    MaxRedirect = $PesterBoundParameters['MaximumRedirection']
                    HeaderNames = @(@($PesterBoundParameters['Headers'].Keys) | Sort-Object)
                })
            $global:OERRedirectArmPage++
            if ($global:OERRedirectArmPage -eq 1 -and [string]$Uri -like '*paged*') {
                return [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/paged?api-version=2022-12-01&$skiptoken=X"}' }
            }
            [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}]}' }
        }
        Mock -ModuleName Omnicit.EntraRBAC Start-Sleep { }
    }

    AfterEach {
        InModuleScope Omnicit.EntraRBAC { $script:_OERAuthState = $null }
        Remove-Variable -Scope Global -Name OERRedirectArmSends, OERRedirectArmPage -ErrorAction Ignore
    }

    It 'sends a read with exactly the measured parameters, the token in -Headers alone' {
        $null = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' }

        $global:OERRedirectArmSends.Count | Should -Be 1
        $global:OERRedirectArmSends[0].Names | Should -Be @('ErrorAction', 'Headers', 'MaximumRedirection', 'Method', 'SkipHttpErrorCheck', 'Uri', 'Verbose')
        $global:OERRedirectArmSends[0].HeaderNames | Should -Be @('Authorization')
        $global:OERRedirectArmSends[0].MaxRedirect | Should -Be 0
    }

    It 'sends a write with exactly the measured parameters and its body' {
        $null = InModuleScope Omnicit.EntraRBAC {
            Invoke-OERArmRequest -Method PUT -Path '/subscriptions/x/providers/y?api-version=2022-04-01' -Body @{ properties = @{ x = 1 } }
        }

        $global:OERRedirectArmSends.Count | Should -Be 1
        $global:OERRedirectArmSends[0].Names | Should -Be @('Body', 'ContentType', 'ErrorAction', 'Headers', 'MaximumRedirection', 'Method', 'SkipHttpErrorCheck', 'Uri', 'Verbose')
        $global:OERRedirectArmSends[0].HeaderNames | Should -Be @('Authorization')
        $global:OERRedirectArmSends[0].MaxRedirect | Should -Be 0
    }

    It 'sends every page of an -All walk with exactly the measured parameters' {
        $null = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/paged?api-version=2022-12-01' -All }

        $global:OERRedirectArmSends.Count | Should -Be 2
        foreach ($Send in $global:OERRedirectArmSends) {
            $Send.Names | Should -Be @('ErrorAction', 'Headers', 'MaximumRedirection', 'Method', 'SkipHttpErrorCheck', 'Uri', 'Verbose')
            $Send.HeaderNames | Should -Be @('Authorization')
            $Send.MaxRedirect | Should -Be 0
        }
    }

    It 'sends the 401 retry with the same parameters and MaximumRedirection 0 on every send' {
        Mock -ModuleName Omnicit.EntraRBAC Initialize-OERAuth { }
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest {
            $global:OERRedirectArmSends.Add([PSCustomObject]@{
                    Names       = @($PesterBoundParameters.Keys | Sort-Object)
                    HeaderNames = @(@($PesterBoundParameters['Headers'].Keys) | Sort-Object)
                    MaxRedirect = $PesterBoundParameters['MaximumRedirection']
                })
            if ($global:OERRedirectArmSends.Count -eq 1) { return [PSCustomObject]@{ StatusCode = 401; Content = '{}'; Headers = @{} } }
            [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}]}'; Headers = @{} }
        }

        $null = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' }

        $global:OERRedirectArmSends.Count | Should -Be 2
        Should -Invoke -ModuleName Omnicit.EntraRBAC Initialize-OERAuth -Times 1 -Exactly
        foreach ($Send in $global:OERRedirectArmSends) {
            $Send.Names | Should -Be @('ErrorAction', 'Headers', 'MaximumRedirection', 'Method', 'SkipHttpErrorCheck', 'Uri', 'Verbose')
            $Send.HeaderNames | Should -Be @('Authorization')
            $Send.MaxRedirect | Should -Be 0
        }
    }

    It 'sends the 429 retry with the same parameters and MaximumRedirection 0 on every send' {
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest {
            $global:OERRedirectArmSends.Add([PSCustomObject]@{
                    Names       = @($PesterBoundParameters.Keys | Sort-Object)
                    HeaderNames = @(@($PesterBoundParameters['Headers'].Keys) | Sort-Object)
                    MaxRedirect = $PesterBoundParameters['MaximumRedirection']
                })
            if ($global:OERRedirectArmSends.Count -eq 1) { return [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{ 'Retry-After' = '1' } } }
            [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}]}'; Headers = @{} }
        }

        $null = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' }

        $global:OERRedirectArmSends.Count | Should -Be 2
        foreach ($Send in $global:OERRedirectArmSends) {
            $Send.Names | Should -Be @('ErrorAction', 'Headers', 'MaximumRedirection', 'Method', 'SkipHttpErrorCheck', 'Uri', 'Verbose')
            $Send.HeaderNames | Should -Be @('Authorization')
            $Send.MaxRedirect | Should -Be 0
        }
    }

    It 'binds no parameter that decides what a redirect carries, and MaximumRedirection is 0' {
        $null = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' }

        $global:OERRedirectArmSends.Count | Should -Be 1
        $global:OERRedirectArmSends[0].MaxRedirect | Should -Be 0
        foreach ($Name in @('PreserveAuthorizationOnRedirect', 'AllowInsecureRedirect',
                'WebSession', 'SessionVariable', 'Authentication', 'Token', 'Credential', 'UseDefaultCredentials')) {
            $global:OERRedirectArmSends[0].Names | Should -Not -Contain $Name
        }
    }
}

Describe 'Invoke-OERArmRequest refuses a redirect (Sprint 16 step 1, BL-185, A9)' {
    # Measured 2026-11-12: with -MaximumRedirection 0 and -ErrorAction Stop, Invoke-WebRequest stops with
    # MaximumRedirectExceeded (category InvalidOperation, target the request message, which carries the
    # Authorization header) and keeps no status, headers or body. The wrapper refuses it as
    # ArmRedirectRefused, targets the path, and names nothing of the original record.
    BeforeAll {
        $global:OERRedirMessage = 'Azure Resource Manager answered this request with a redirect. The redirect was refused: it was not followed, and no request was sent on.'
        # Builds the measured record around a fresh request; the request is kept in $global:OERRedirRequest.
        function global:New-OERRedirMeasuredRecord ([string]$Id = 'MaximumRedirectExceeded,Microsoft.PowerShell.Commands.InvokeWebRequestCommand') {
            $Request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, 'https://management.azure.com/subscriptions?api-version=2022-12-01')
            $null = $Request.Headers.TryAddWithoutValidation('Authorization', 'Bearer NOT-A-REAL-TOKEN-redirect')
            $global:OERRedirRequest = $Request
            $Record = [System.Management.Automation.ErrorRecord]::new(
                [System.InvalidOperationException]::new('Operation is not valid due to the current state of the object.'),
                $Id, [System.Management.Automation.ErrorCategory]::InvalidOperation, $Request)
            $Record.ErrorDetails = [System.Management.Automation.ErrorDetails]::new('The maximum redirection count has been exceeded. To increase the number of redirections allowed, supply a higher value to the -MaximumRedirection parameter.')
            $global:OERRedirOriginal = $Record
            $Record
        }
        # Asserts the request lost its token and that no record in $Error carries it.
        function global:Assert-OERRedirNoToken {
            $global:OERRedirRequest.Headers.Authorization | Should -BeNullOrEmpty
            $global:OERRedirRequest.Headers.Contains('Authorization') | Should -BeFalse
            foreach ($Rec in @($global:Error)) {
                $Rec.TargetObject -is [System.Net.Http.HttpRequestMessage] | Should -BeFalse
                [object]::ReferenceEquals($Rec.Exception, $global:OERRedirOriginal.Exception) | Should -BeFalse
                foreach ($Text in @(($Rec | Out-String), $Rec.Exception.ToString(), [string]$Rec.ErrorDetails, [string]$Rec.TargetObject)) {
                    $Text | Should -Not -BeLike '*NOT-A-REAL-TOKEN*'
                }
            }
        }
    }

    AfterAll {
        Remove-Item -Path function:global:New-OERRedirMeasuredRecord, function:global:Assert-OERRedirNoToken -ErrorAction Ignore
        Remove-Variable -Scope Global -Name OERRedirMessage, OERRedirRequest, OERRedirOriginal, OERRedirThrowOn, OERRedirCalls, OERRedirId -ErrorAction Ignore
    }

    BeforeEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                Access = 'ReadWrite'
                AuthMethod     = 'Interactive'
                TenantId       = 'organizations'
                ArmToken       = (ConvertTo-SecureString 'NOT-A-REAL-TOKEN-arm' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
        }
        $global:OERRedirCalls = 0
        $global:OERRedirThrowOn = 1
        $global:OERRedirId = 'MaximumRedirectExceeded,Microsoft.PowerShell.Commands.InvokeWebRequestCommand'
        Mock -ModuleName Omnicit.EntraRBAC Initialize-OERAuth { }
        Mock -ModuleName Omnicit.EntraRBAC Start-Sleep { }
        # Sends before $global:OERRedirThrowOn answer by the script in $global:OERRedirPre (a 200 page
        # with a next link, a 401, a 429); the send numbered OERRedirThrowOn raises the measured record.
        Mock -ModuleName Omnicit.EntraRBAC Invoke-WebRequest {
            $global:OERRedirCalls++
            if ($global:OERRedirCalls -eq $global:OERRedirThrowOn) { throw (New-OERRedirMeasuredRecord -Id $global:OERRedirId) }
            & $global:OERRedirPre $global:OERRedirCalls
        }
        $global:OERRedirPre = { param($N) [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[]}'; Headers = @{} } }
        $global:Error.Clear()
    }

    AfterEach {
        InModuleScope Omnicit.EntraRBAC { $script:_OERAuthState = $null }
        Remove-Variable -Scope Global -Name OERRedirPre -ErrorAction Ignore
    }

    It 'R1: a single read is refused as ArmRedirectRefused, targets the path and leaves no token anywhere' {
        $Caught = $null
        try {
            $null = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction Stop }
        } catch { $Caught = $PSItem }

        ($Caught.FullyQualifiedErrorId -split ',')[0] | Should -BeExactly 'ArmRedirectRefused'
        $Caught.CategoryInfo.Category | Should -Be ([System.Management.Automation.ErrorCategory]::InvalidResult)
        $Caught.TargetObject | Should -BeOfType ([string])
        $Caught.TargetObject | Should -BeExactly '/subscriptions?api-version=2022-12-01'
        $Caught.Exception.InnerException | Should -BeNullOrEmpty
        $Caught.Exception.Message | Should -BeExactly $global:OERRedirMessage
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
        Assert-OERRedirNoToken
    }

    It 'R2: a write with a body is refused the same way, with one send and no second' {
        $Caught = $null
        try {
            $null = InModuleScope Omnicit.EntraRBAC {
                Invoke-OERArmRequest -Method PUT -Path '/subscriptions/x/providers/y?api-version=2022-04-01' -Body @{ properties = @{ x = 1 } } -ErrorAction Stop
            }
        } catch { $Caught = $PSItem }

        ($Caught.FullyQualifiedErrorId -split ',')[0] | Should -BeExactly 'ArmRedirectRefused'
        $Caught.TargetObject | Should -BeExactly '/subscriptions/x/providers/y?api-version=2022-04-01'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
        Assert-OERRedirNoToken
    }

    It 'R3: a redirect on page 2 of an -All walk is refused with PageNumber 2 and the first page as PartialValue' {
        $global:OERRedirThrowOn = 2
        $global:OERRedirPre = { param($N) [PSCustomObject]@{ StatusCode = 200; Headers = @{}
                Content = '{"value":[{"id":"a"}],"nextLink":"https://management.azure.com/paged?api-version=2022-12-01&$skiptoken=X"}' } }
        $Caught = $null
        try {
            $null = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/paged?api-version=2022-12-01' -All -ErrorAction Stop }
        } catch { $Caught = $PSItem }

        ($Caught.FullyQualifiedErrorId -split ',')[0] | Should -BeExactly 'ArmRedirectRefused'
        $Caught.Exception.PageNumber | Should -Be 2
        @($Caught.Exception.PartialValue).Count | Should -Be 1
        @($Caught.Exception.PartialValue)[0].id | Should -BeExactly 'a'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 2 -Exactly
        Assert-OERRedirNoToken
    }

    It 'R4: a redirect on the first request of an -All walk is refused with PageNumber 1' {
        $Caught = $null
        try {
            $null = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/paged?api-version=2022-12-01' -All -ErrorAction Stop }
        } catch { $Caught = $PSItem }

        ($Caught.FullyQualifiedErrorId -split ',')[0] | Should -BeExactly 'ArmRedirectRefused'
        $Caught.Exception.PageNumber | Should -Be 1
        @($Caught.Exception.PartialValue).Count | Should -Be 0
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
        Assert-OERRedirNoToken
    }

    It 'R5: a redirect on the 401 retry is refused after exactly one refresh' {
        $global:OERRedirThrowOn = 2
        $global:OERRedirPre = { param($N) [PSCustomObject]@{ StatusCode = 401; Content = '{}'; Headers = @{} } }
        $Caught = $null
        try {
            $null = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction Stop }
        } catch { $Caught = $PSItem }

        ($Caught.FullyQualifiedErrorId -split ',')[0] | Should -BeExactly 'ArmRedirectRefused'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 2 -Exactly
        Should -Invoke -ModuleName Omnicit.EntraRBAC Initialize-OERAuth -Times 1 -Exactly
        Assert-OERRedirNoToken
    }

    It 'R6: a redirect on the retry after a 429 is refused' {
        $global:OERRedirThrowOn = 2
        $global:OERRedirPre = { param($N) [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{ 'Retry-After' = '1' } } }
        $Caught = $null
        try {
            $null = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction Stop }
        } catch { $Caught = $PSItem }

        ($Caught.FullyQualifiedErrorId -split ',')[0] | Should -BeExactly 'ArmRedirectRefused'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 2 -Exactly
        Assert-OERRedirNoToken
    }

    It 'R7: <Id> is <Expected>' -ForEach @(
        @{ Id = 'MaximumRedirectExceededX,Microsoft.PowerShell.Commands.InvokeWebRequestCommand'; Expected = 'ArmTransportError'; Category = 'ConnectionError' }
        @{ Id = 'maximumredirectexceeded,Microsoft.PowerShell.Commands.InvokeWebRequestCommand'; Expected = 'ArmTransportError'; Category = 'ConnectionError' }
        @{ Id = ',MaximumRedirectExceeded'; Expected = 'ArmTransportError'; Category = 'ConnectionError' }
        @{ Id = 'WebCmdletWebResponseException,Microsoft.PowerShell.Commands.InvokeWebRequestCommand'; Expected = 'ArmTransportError'; Category = 'ConnectionError' }
        @{ Id = 'XMaximumRedirectExceeded,Microsoft.PowerShell.Commands.InvokeWebRequestCommand'; Expected = 'ArmTransportError'; Category = 'ConnectionError' }
        @{ Id = 'MaximumRedirectExceeded'; Expected = 'ArmRedirectRefused'; Category = 'InvalidResult' }
    ) {
        $global:OERRedirId = $Id
        $Caught = $null
        try {
            $null = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction Stop }
        } catch { $Caught = $PSItem }

        ($Caught.FullyQualifiedErrorId -split ',')[0] | Should -BeExactly $Expected
        $Caught.CategoryInfo.Category | Should -Be ([System.Management.Automation.ErrorCategory]$Category)
        $Caught.TargetObject | Should -BeExactly '/subscriptions?api-version=2022-12-01'
        Assert-OERRedirNoToken
    }

    It 'R8a: a 2xx answer is returned unchanged' {
        $global:OERRedirThrowOn = 0
        $global:OERRedirPre = { param($N) [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}]}'; Headers = @{} } }
        $Out = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction Stop }
        $Out.value[0].id | Should -BeExactly 'b'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
    }

    It 'R8b: an app-only 401 is still AppOnlyTokenRefreshUnsatisfiable after one send' {
        $global:OERRedirThrowOn = 0
        $global:OERRedirPre = { param($N) [PSCustomObject]@{ StatusCode = 401; Content = '{}'; Headers = @{} } }
        InModuleScope Omnicit.EntraRBAC { $script:_OERAuthState.AuthMethod = 'ClientCertificate' }
        $Caught = $null
        try {
            $null = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction Stop }
        } catch { $Caught = $PSItem }
        ($Caught.FullyQualifiedErrorId -split ',')[0] | Should -BeExactly 'AppOnlyTokenRefreshUnsatisfiable'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 1 -Exactly
    }

    It 'R8c: a 429 that recovers to 200 returns the data after two sends' {
        $global:OERRedirThrowOn = 0
        $global:OERRedirPre = { param($N)
            if ($N -eq 1) { return [PSCustomObject]@{ StatusCode = 429; Content = '{}'; Headers = @{ 'Retry-After' = '1' } } }
            [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}]}'; Headers = @{} } }
        $Out = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction Stop }
        $Out.value[0].id | Should -BeExactly 'b'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 2 -Exactly
    }

    It 'R8d: a 503 with Retry-After that recovers returns the data after two sends' {
        $global:OERRedirThrowOn = 0
        $global:OERRedirPre = { param($N)
            if ($N -eq 1) { return [PSCustomObject]@{ StatusCode = 503; Content = '{}'; Headers = @{ 'Retry-After' = '1' } } }
            [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[{"id":"b"}]}'; Headers = @{} } }
        $Out = InModuleScope Omnicit.EntraRBAC { Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01' -ErrorAction Stop }
        $Out.value[0].id | Should -BeExactly 'b'
        Should -Invoke -ModuleName Omnicit.EntraRBAC Invoke-WebRequest -Times 2 -Exactly
    }
}

Describe 'Invoke-OERArmRequest access gate (read-only session)' {
    BeforeEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = $null
            Remove-Variable -Scope Script -Name _OERSignInIdentity -ErrorAction Ignore
        }
    }

    AfterEach {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = $null
            Remove-Variable -Scope Script -Name _OERSignInIdentity -ErrorAction Ignore
        }
    }

    It 'refuses a <Method> write on a session whose Access is <Label>, sending nothing and reading no token, with ReadOnlySession' -ForEach @(
        @{ Label = 'Read'; Method = 'PUT'; Access = 'Read'; HasState = $true }
        @{ Label = 'Read'; Method = 'PATCH'; Access = 'Read'; HasState = $true }
        @{ Label = 'Read'; Method = 'DELETE'; Access = 'Read'; HasState = $true }
        @{ Label = 'Read'; Method = 'POST'; Access = 'Read'; HasState = $true }
        @{ Label = 'absent (a state without Access)'; Method = 'PUT'; Access = $null; HasState = $true }
        @{ Label = 'empty'; Method = 'PUT'; Access = ''; HasState = $true }
        @{ Label = 'readwrite in another letter case'; Method = 'PUT'; Access = 'readwrite'; HasState = $true }
        @{ Label = 'null (no state at all)'; Method = 'PUT'; Access = $null; HasState = $false }
    ) {
        InModuleScope Omnicit.EntraRBAC -Parameters @{ M = $Method; A = $Access; H = $HasState } {
            param($M, $A, $H)
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{}' } }
            # The state holds NO ArmToken: a gate placed after the token read would raise
            # ArmTokenAcquisitionFailed, so the id below tells a refusal before the token read from one
            # after it, and Invoke-WebRequest proves nothing was sent.
            if ($H) {
                $script:_OERAuthState = @{ AuthMethod = 'Interactive'; TenantId = 'organizations' }
                if ($null -ne $A) { $script:_OERAuthState.Access = $A }
            } else {
                $script:_OERAuthState = $null
            }
            $Caught = $null
            try { $null = Invoke-OERArmRequest -Method $M -Path '/subscriptions/x/resourceGroups/rg?api-version=2025-04-01' -Body @{ a = 1 } } catch { $Caught = $PSItem }
            $Caught | Should -Not -BeNullOrEmpty
            $Caught.FullyQualifiedErrorId | Should -BeLike 'ReadOnlySession*'
            $Caught.CategoryInfo.Category | Should -Be 'PermissionDenied'
            Should -Invoke Invoke-WebRequest -Times 0
        }
    }
    It 'sends a write on a session whose Access is ReadWrite' {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                AuthMethod     = 'Interactive'
                TenantId       = 'organizations'
                Access         = 'ReadWrite'
                ArmToken       = (ConvertTo-SecureString 'fake-arm-token' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 201; Content = '{"id":"x"}' } }
            (Invoke-OERArmRequest -Method PUT -Path '/x?api-version=2022-04-01' -Body @{ a = 1 }).id | Should -Be 'x'
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $Method -eq 'PUT' }
        }
    }

    It 'sends a GET on a read-only session' {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                AuthMethod     = 'Interactive'
                TenantId       = 'organizations'
                Access         = 'Read'
                ArmToken       = (ConvertTo-SecureString 'fake-arm-token' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[1]}' } }
            @((Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01').value) | Should -Be @(1)
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $Method -eq 'GET' }
        }
    }

    It 'sends the read POST getEntities on a read-only session' {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                AuthMethod     = 'Interactive'
                TenantId       = 'organizations'
                Access         = 'Read'
                ArmToken       = (ConvertTo-SecureString 'fake-arm-token' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{"value":[1]}' } }
            $null = Invoke-OERArmRequest -Method POST -Path '/providers/Microsoft.Management/getEntities?api-version=2020-05-01&$view=GroupsOnly' -All
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $Method -eq 'POST' }
        }
    }

    It 'refuses a POST to another path on a read-only session' {
        InModuleScope Omnicit.EntraRBAC {
            $script:_OERAuthState = @{
                AuthMethod     = 'Interactive'
                TenantId       = 'organizations'
                Access         = 'Read'
                ArmToken       = (ConvertTo-SecureString 'fake-arm-token' -AsPlainText -Force)
                ArmResourceUrl = 'https://management.azure.com/'
            }
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{}' } }
            $Caught = $null
            try { $null = Invoke-OERArmRequest -Method POST -Path '/subscriptions/x/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01' -Body @{} } catch { $Caught = $PSItem }
            $Caught.FullyQualifiedErrorId | Should -BeLike 'ReadOnlySession*'
            Should -Invoke Invoke-WebRequest -Times 0
        }
    }

    It 'stands after the supersession gate: a write on a read-only session that is also superseded is refused as SignInSuperseded' {
        InModuleScope Omnicit.EntraRBAC {
            Mock Invoke-WebRequest { [PSCustomObject]@{ StatusCode = 200; Content = '{}' } }
            function Invoke-SupersededArmWriter {
                [CmdletBinding()]
                param()
                $script:_OERAuthState = @{
                    AuthMethod     = 'Interactive'
                    TenantId       = '44444444-4444-4444-4444-444444444444'
                    ClientId       = ''
                    Environment    = 'Global'
                    Access         = 'Read'
                    ArmToken       = (ConvertTo-SecureString 'fake-arm-token' -AsPlainText -Force)
                    ArmResourceUrl = 'https://management.azure.com/'
                }
                Register-OERSignInIdentity -Invocation $MyInvocation
                $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
                $Caught = $null
                try { $null = Invoke-OERArmRequest -Method PUT -Path '/x?api-version=2022-04-01' -Body @{} } catch { $Caught = $PSItem }
                $Caught
            }
            $Caught = Invoke-SupersededArmWriter
            $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInSuperseded*'
            Should -Invoke Invoke-WebRequest -Times 0
        }
    }
}
