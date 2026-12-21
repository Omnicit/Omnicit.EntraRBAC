BeforeAll {
    $script:moduleName = 'Omnicit.EntraRBAC'
    Get-Module $script:moduleName | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module $script:moduleName -Force -ErrorAction Stop
    . "$PSScriptRoot/../TestHelpers/OERTransportTripwire.ps1"
    Install-OERTransportTripwire
    . "$PSScriptRoot/../TestHelpers/OERConfirmHost.ps1"
}

AfterAll {
    try { Assert-OERTransportTripwire } finally { Uninstall-OERTransportTripwire }
}

Describe 'Invoke-OERGraphRequest' {
    It 'returns the response from Invoke-MgGraphRequest on success' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @('ok') } }
        InModuleScope $script:moduleName {
            $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups'
            $Result.value | Should -Be 'ok'
        }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1
    }

    It 'converts a graph error and removes the bearer-carrying record from the callers $global:Error' {
        # The record Invoke-MgGraphRequest produces carries the raw HttpRequestMessage in
        # TargetObject, and that message holds "Authorization: Bearer <token>" in plain text.
        # Remove-OERErrorRecord matches on Exception REFERENCE identity against $global:Error,
        # so the assertion must be made against $global:Error filtered by ReferenceEquals -- a
        # module-scoped $Error.Count delta would prove nothing (the module's $Error is a private
        # list that never held the record).
        $global:Error.Clear()
        InModuleScope $script:moduleName {
            # NOTE: the fake token below is planted inside the Graph error MESSAGE text, which
            # Convert-GraphHttpException legitimately reuses verbatim as the sanitized record's
            # Detail/Message (see Convert-GraphHttpException.ps1:106-109) -- so the resulting
            # $Caught record still contains the literal "Bearer ...NOT-A-REAL-TOKEN-LEAKED" string below. That is an
            # artifact of this synthetic fixture (a real Graph error body never carries the caller's
            # own bearer token back to it), not a leak. Do not "fix" the converter to strip it.
            $BearerException = [System.Exception]::new(
                '{"error":{"code":"Forbidden","message":"Authorization: Bearer eyJ0eXAiOiJKV1QiLCJhbGciOiJSUzI1NiJ9.NOT-A-REAL-TOKEN-LEAKED"}}')
            Mock Invoke-MgGraphRequest { throw $BearerException }

            $Caught = $null
            try {
                Invoke-OERGraphRequest -Uri 'v1.0/groups'
            } catch {
                Remove-OERErrorRecord -Record $PSItem
                $Caught = $PSItem
            }

            $Caught | Should -Not -BeNullOrEmpty
            $Caught.FullyQualifiedErrorId | Should -Be 'Forbidden'

            @($global:Error | Where-Object { [object]::ReferenceEquals($PSItem.Exception, $BearerException) }) |
                Should -BeNullOrEmpty
        }
    }

    It 'does not chain the bearer-carrying exception into the converted record it throws' {
        # Convert-GraphHttpException builds a NEW exception from the response text only. If it ever
        # chained the original, the token would travel inside the sanitized record's InnerException.
        InModuleScope $script:moduleName {
            $BearerException = [System.Exception]::new(
                '{"error":{"code":"Forbidden","message":"Authorization: Bearer eyJ0eXAiOiJKV1QiLCJhbGciOiJSUzI1NiJ9.NOT-A-REAL-TOKEN-LEAKED"}}')
            Mock Invoke-MgGraphRequest { throw $BearerException }

            $Caught = $null
            try {
                Invoke-OERGraphRequest -Uri 'v1.0/groups'
            } catch {
                Remove-OERErrorRecord -Record $PSItem
                $Caught = $PSItem
            }

            $Caught.Exception.InnerException | Should -BeNullOrEmpty
            [object]::ReferenceEquals($Caught.Exception, $BearerException) | Should -BeFalse
        }
    }

    It 'performs ACRS step-up and retries once on a claims challenge' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null }
        }
        $script:Attempt = 0
        Mock -ModuleName $script:moduleName Initialize-OERAuth {}
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:Attempt++
            if ($script:Attempt -eq 1) {
                throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"')
            }
            @{ value = @('after-stepup') }
        }
        InModuleScope $script:moduleName {
            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'after-stepup'
        }
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ClaimsChallenge }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 2 -Exactly
    }

    It 'forwards the cached ClientId on the ACRS claims-challenge step-up call' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{
                TenantId   = 'contoso.onmicrosoft.com'
                AuthMethod = 'ManagedIdentity'
                ClientId   = 'aaaa0000-0000-0000-0000-000000000099'
            }
        }
        $script:Attempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:Attempt++
            if ($script:Attempt -eq 1) {
                throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"')
            }
            @{ value = @('after-stepup') }
        }
        $script:CapturedRefreshParams = $null
        # An explicit param() block is required here: Pester's mock body does not populate
        # $PSBoundParameters unless the scriptblock declares matching parameters (verified --
        # without this, $PSBoundParameters.Keys is empty even though the splat was passed).
        Mock -ModuleName $script:moduleName Initialize-OERAuth {
            param($TenantId, $AuthMethod, $ClientId, $ClientSecret, $Certificate, $CertificatePath, $IncludeARM, $ClaimsChallenge, $ForceRefresh)
            $script:CapturedRefreshParams = $PSBoundParameters
        }

        InModuleScope $script:moduleName {
            $null = Invoke-OERGraphRequest -Uri 'v1.0/groups'
        }

        $script:CapturedRefreshParams.ContainsKey('ClientId') | Should -BeTrue
        $script:CapturedRefreshParams['ClientId'] | Should -Be 'aaaa0000-0000-0000-0000-000000000099'
    }

    It 'forces a refresh and retries once on a 401 without a claims challenge (delegated)' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null }
        }
        $script:Attempt = 0
        Mock -ModuleName $script:moduleName Initialize-OERAuth {}
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:Attempt++
            if ($script:Attempt -eq 1) { throw [System.Exception]::new('InvalidAuthenticationToken: token is expired') }
            @{ value = @('after-refresh') }
        }
        InModuleScope $script:moduleName {
            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'after-refresh'
        }
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh }
    }

    It 'forwards the cached ClientId when force-refreshing after a 401' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{
                TenantId   = 'contoso.onmicrosoft.com'
                AuthMethod = 'ManagedIdentity'
                ClientId   = 'aaaa0000-0000-0000-0000-000000000099'
            }
        }
        $script:Attempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:Attempt++
            if ($script:Attempt -eq 1) { throw [System.Exception]::new('InvalidAuthenticationToken: token is expired') }
            @{ value = @('after-refresh') }
        }
        $script:CapturedRefreshParams = $null
        # An explicit param() block is required here: Pester's mock body does not populate
        # $PSBoundParameters unless the scriptblock declares matching parameters (verified --
        # without this, $PSBoundParameters.Keys is empty even though the splat was passed).
        Mock -ModuleName $script:moduleName Initialize-OERAuth {
            param($TenantId, $AuthMethod, $ClientId, $ClientSecret, $Certificate, $CertificatePath, $IncludeARM, $ClaimsChallenge, $ForceRefresh)
            $script:CapturedRefreshParams = $PSBoundParameters
        }

        InModuleScope $script:moduleName {
            $null = Invoke-OERGraphRequest -Uri 'v1.0/groups'
        }

        $script:CapturedRefreshParams.ContainsKey('ClientId') | Should -BeTrue
        $script:CapturedRefreshParams['ClientId'] | Should -Be 'aaaa0000-0000-0000-0000-000000000099'
    }

    It 'omits ClientId when force-refreshing and the cached state has none' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso.onmicrosoft.com'; AuthMethod = 'Interactive'; ClientId = $null }
        }
        $script:Attempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:Attempt++
            if ($script:Attempt -eq 1) { throw [System.Exception]::new('InvalidAuthenticationToken: token is expired') }
            @{ value = @('after-refresh') }
        }
        $script:CapturedRefreshParams = $null
        # An explicit param() block is required here: Pester's mock body does not populate
        # $PSBoundParameters unless the scriptblock declares matching parameters (verified --
        # without this, $PSBoundParameters.Keys is empty even though the splat was passed).
        Mock -ModuleName $script:moduleName Initialize-OERAuth {
            param($TenantId, $AuthMethod, $ClientId, $ClientSecret, $Certificate, $CertificatePath, $IncludeARM, $ClaimsChallenge, $ForceRefresh)
            $script:CapturedRefreshParams = $PSBoundParameters
        }

        InModuleScope $script:moduleName {
            $null = Invoke-OERGraphRequest -Uri 'v1.0/groups'
        }

        $script:CapturedRefreshParams.ContainsKey('ClientId') | Should -BeFalse
    }

    It 'does not attempt an interactive step-up for an app-only (ClientSecret) session' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'ClientSecret'; ClientId = 'cid' }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth {}
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"')
        }
        InModuleScope $script:moduleName {
            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } |
                Should -Throw -ErrorId 'AppOnlyClaimsChallengeUnsatisfiable'
        }
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 0
    }

    It 'does not step up a 401 claims challenge when the module holds no sign-in state (BL-124 O1)' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            # No ValidateSet on AuthMethod in the mock: a step-up that carried on with no state would
            # bind a null AuthMethod, and the count below, not a binding error, must be what fails.
            Mock Initialize-OERAuth -RemoveParameterValidation AuthMethod { }
            Mock Invoke-MgGraphRequest {
                throw [System.Exception]::new('HTTP 401. WWW-Authenticate: Bearer error="insufficient_claims", claims="eyJhY2Nlc3MiOnt9fQ"')
            }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } | Should -Throw -ExpectedMessage '*insufficient_claims*'
            Should -Invoke Initialize-OERAuth -Times 0 -Exactly
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
        }
    }

    It 'does not step up a PIM 400 claims body when the module holds no sign-in state (BL-124 O1)' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            # No ValidateSet on AuthMethod in the mock: a step-up that carried on with no state would
            # bind a null AuthMethod, and the count below, not a binding error, must be what fails.
            Mock Initialize-OERAuth -RemoveParameterValidation AuthMethod { }
            # The PIM shape: a 400 whose body carries the claims URL-encoded.
            Mock Invoke-MgGraphRequest {
                throw [System.Exception]::new('{"error":{"code":"RoleAssignmentRequestAcrsValidationFailed","message":"Authentication context required. claims=%7B%22access_token%22%3A%7B%22acrs%22%3A%7B%22essential%22%3Atrue%2C%22value%22%3A%22c1%22%7D%7D%7D"}}')
            }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } | Should -Throw -ErrorId 'RoleAssignmentRequestAcrsValidationFailed*'
            Should -Invoke Initialize-OERAuth -Times 0 -Exactly
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
        }
    }

    It 'still steps up a PIM 400 claims body when the module holds a sign-in state (control)' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null }
            Mock Initialize-OERAuth { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) {
                    throw [System.Exception]::new('{"error":{"code":"RoleAssignmentRequestAcrsValidationFailed","message":"Authentication context required. claims=%7B%22access_token%22%3A%7B%22acrs%22%3A%7B%22essential%22%3Atrue%2C%22value%22%3A%22c1%22%7D%7D%7D"}}')
                }
                @{ value = @('after-stepup') }
            }

            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'after-stepup'
            Should -Invoke Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ClaimsChallenge -like '{*acrs*' }
            Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly
        }
    }

    It 'short-circuits an app-only 401 with no claims as AppOnlyTokenRefreshUnsatisfiable' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'ClientSecret'; ClientId = 'cid' }
            Mock Initialize-OERAuth { }
            # No claims= anywhere, so Get-ClaimsFromException returns $null and the TokenInvalid
            # message test fires instead of the claims branch.
            Mock Invoke-MgGraphRequest {
                throw [System.Exception]::new('InvalidAuthenticationToken: token is expired')
            }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } |
                Should -Throw -ErrorId 'AppOnlyTokenRefreshUnsatisfiable'
            Should -Invoke Initialize-OERAuth -Times 0
            # -Exactly matters here: without it, Should -Invoke -Times N is only a floor check in
            # Pester v5 (passes on >= N calls), so a regression that called the mock more than once
            # would still satisfy "at least 1" and pass silently.
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
        }
    }

    It 'honours Retry-After on a 429 and retries, without ever sleeping in the test' {
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }          # MUST be mocked: a real sleep makes the gate slow and flaky
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) {
                    $Resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
                    $Resp.Headers.Add('Retry-After', '7')
                    $Ex = [System.Exception]::new('{"error":{"code":"TooManyRequests","message":"throttled"}}')
                    Add-Member -InputObject $Ex -NotePropertyName Response -NotePropertyValue $Resp
                    throw $Ex
                }
                @{ value = @('after-backoff') }
            }

            $Result = Invoke-OERGraphRequest -Uri 'v1.0/identityGovernance/accessReviews/definitions'

            $Result.value | Should -Be 'after-backoff'
            # -Exactly on both: Pester v5 Should -Invoke -Times N is AT-LEAST semantics unless N is
            # 0, so without it a regression that retried more often, or slept 7 s more than once,
            # would still satisfy "at least 2" / "at least 1" and pass silently.
            Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly
            # The wait came from the header, not from a hardcoded constant.
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 7 }
        }
    }

    It 'bounds 429 retries at the hard cap when the server keeps asking for a one-second wait' {
        # A one-second Retry-After repeated forever is the ONE regime the 300 s wait budget alone
        # does not bound usefully: 300 retries in five minutes against an endpoint that is already
        # throttling us. $ThrottleRetryHardCap exists for exactly this shape and nothing else, and
        # this is the only test that reaches it.
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            Mock Invoke-MgGraphRequest {
                $Resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
                $Resp.Headers.Add('Retry-After', '1')
                $Ex = [System.Exception]::new('{"error":{"code":"TooManyRequests","message":"throttled"}}')
                Add-Member -InputObject $Ex -NotePropertyName Response -NotePropertyValue $Resp
                throw $Ex
            }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } | Should -Throw -ErrorId 'TooManyRequests'
            # 1 initial attempt + 10 capped retries. Never unbounded.
            # -Exactly matters here: the mock 429s unconditionally, so nothing but the hard cap
            # bounds the count. Without -Exactly this is only a floor check (Pester v5
            # Should -Invoke -Times N passes on >= N calls unless N is 0), so a regression that
            # LOOSENED the cap would still satisfy "at least 11" / "at least 10" and pass silently.
            Should -Invoke Invoke-MgGraphRequest -Times 11 -Exactly
            Should -Invoke Start-Sleep -Times 10 -Exactly
            # Every wait was the server's own one second -- the cap, not the budget, ended this.
            Should -Invoke Start-Sleep -Times 10 -Exactly -ParameterFilter { $Seconds -eq 1 }
        }
    }

    It 'honours a server-directed Retry-After of 60 s, which the old three-retry ceiling could not' {
        # THE REGRESSION THIS BRANCH EXISTS FOR, on the .Response (secondary) shape. The previous
        # bound was three retries over a 1 + 2 + 4 exponential fallback -- a total tolerance of seven
        # seconds -- so a single 60 s server instruction was unsatisfiable even when it WAS readable.
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -le 2) {
                    $Resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
                    $Resp.Headers.Add('Retry-After', '60')
                    $Ex = [System.Exception]::new('{"error":{"code":"TooManyRequests","message":"throttled"}}')
                    Add-Member -InputObject $Ex -NotePropertyName Response -NotePropertyValue $Resp
                    throw $Ex
                }
                @{ value = @('after-two-minutes') }
            }

            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'after-two-minutes'
            Should -Invoke Invoke-MgGraphRequest -Times 3 -Exactly
            Should -Invoke Start-Sleep -Times 2 -Exactly -ParameterFilter { $Seconds -eq 60 }
        }
    }

    It 'gives up once the next server-directed wait no longer fits the remaining budget' {
        # The budget is a DEADLINE, not a clamp-and-continue: retrying earlier than the server asked
        # would only earn another throttle. 300 s budget / 120 s per-sleep clamp means an absurd
        # Retry-After is clamped to 120, slept twice (240 s spent), and the third 120 s no longer
        # fits in the 60 s that remain -- so the call gives up with the Graph error intact.
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            Mock Invoke-MgGraphRequest {
                $Resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
                $Resp.Headers.Add('Retry-After', '3600')
                $Ex = [System.Exception]::new('{"error":{"code":"TooManyRequests","message":"throttled"}}')
                Add-Member -InputObject $Ex -NotePropertyName Response -NotePropertyValue $Resp
                throw $Ex
            }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } | Should -Throw -ErrorId 'TooManyRequests'
            Should -Invoke Invoke-MgGraphRequest -Times 3 -Exactly
            Should -Invoke Start-Sleep -Times 2 -Exactly -ParameterFilter { $Seconds -eq 120 }
            # The clamp still holds: an hour-long header never becomes an hour-long sleep.
            Should -Invoke Start-Sleep -Times 0 -ParameterFilter { $Seconds -gt 120 }
        }
    }

    It 'does not back off on a non-429 failure' {
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            Mock Invoke-MgGraphRequest {
                throw [System.Exception]::new('{"error":{"code":"Forbidden","message":"denied"}}')
            }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } | Should -Throw -ErrorId 'Forbidden'
            Should -Invoke Start-Sleep -Times 0
            # -Exactly: this exception exposes no HTTP status, so it lands on the SAME code/message
            # classification branch the status-less throttle uses. If that branch ever widened to
            # treat any unrecognised failure as retryable, this call count is what catches it.
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
        }
    }

    It 'does not back off on a 403 whose HTTP status IS reachable' {
        # The other half of the 403 guard: here the status resolves, so classification must stop at
        # the status and never consult the code/message fallback at all.
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            Mock Invoke-MgGraphRequest {
                $Resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Forbidden)
                $Ex = [System.Exception]::new('{"error":{"code":"Forbidden","message":"denied"}}')
                Add-Member -InputObject $Ex -NotePropertyName Response -NotePropertyValue $Resp
                throw $Ex
            }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } | Should -Throw -ErrorId 'Forbidden'
            Should -Invoke Start-Sleep -Times 0
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
        }
    }
}

Describe 'Invoke-OERGraphRequest throttle detection without a reachable HTTP status' {
    # REGRESSION SUITE. The documented "bounded Retry-After backoff" was structurally inert in
    # production for the shape Microsoft Graph actually produces on a throttle.
    #
    # What really happens: this wrapper never sees a bare 429. Kiota's RetryHandler, installed in
    # Microsoft.Graph.Authentication's HTTP pipeline, consumes the 429, retries it internally, and on
    # exhaustion throws
    #     AggregateException('Too many retries performed. More than {n} retries encountered while
    #                         sending the request.',
    #                        ApiException('HTTP request failed with status code: {status}.{body}'))
    # (verified by disassembling RetryHandler.SendRetryAsync / RetryHandler.GetInnerExceptionAsync in
    # Microsoft.Kiota.Http.HttpClientLibrary and InvokeMgGraphRequest.ProcessRecordAsync in
    # Microsoft.Graph.Authentication 2.36.0). Neither AggregateException nor Kiota's ApiException has
    # a .Response member, so [int]$Err.Exception.Response.StatusCode does NOT throw -- in PowerShell
    # $null.StatusCode is $null and [int]$null is 0 -- and the old status-only test silently saw 0.
    # Result: the throttle delay helper returned $null, the loop broke on the first failure, no
    # Start-Sleep ran, and the caller got TooManyRequests immediately. The error CODE still read
    # correctly because Convert-GraphHttpException falls back to the exception message, which is the
    # asymmetry these tests pin down.
    #
    # SCOPE OF THIS SUITE, and what it deliberately does NOT cover. Every inner exception below is a
    # plain System.Exception carrying only the message text GetInnerExceptionAsync emits verbatim
    # (AggregateException.Message appends each inner message in parentheses, which is how the JSON
    # body reaches the caller). That fixture exercises exactly one thing: classification from the
    # message when NO HTTP fact is reachable at all.
    #
    # It is NOT a fixture for Retry-After. A plain System.Exception has neither .Response nor
    # .ResponseHeaders, so nothing here can prove a header is honoured -- and for a long time these
    # tests asserted the exponential fallback here as though that were the design rather than the
    # bug. The Retry-After contract is proved in
    # 'Invoke-OERGraphRequest Retry-After on the production Kiota exception shape' below, which
    # builds the REAL Microsoft.Kiota.Abstractions.ApiException and sets its ResponseStatusCode and
    # ResponseHeaders. The module itself still takes no dependency on that type: it reads both
    # members by NAME through the PowerShell property bag.

    It 'falls back to exponential backoff when the throttle genuinely carries NO Retry-After' {
        # REWRITTEN. This test used to carry the comment "No Retry-After is reachable on this shape,
        # so the exponential fallback supplies the wait" -- an accurate description of the DEFECT,
        # pinned as though it were the design. The shape below now genuinely carries no header at
        # all (a plain System.Exception has neither .Response nor .ResponseHeaders), so its job is
        # the opposite one: prove the fallback still fires when Graph really said nothing. The
        # companion tests further down prove the header WINS when Graph does send one.
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }          # MUST be mocked: a real sleep makes the gate slow and flaky
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) {
                    $Inner = [System.Exception]::new(
                        'HTTP request failed with status code: TooManyRequests.{"error":{"code":"TooManyRequests","message":"Too many requests. Please try again later."}}')
                    throw [System.AggregateException]::new(
                        'Too many retries performed. More than 3 retries encountered while sending the request.',
                        [System.Exception[]]@($Inner))
                }
                @{ value = @('after-backoff') }
            }

            $Result = Invoke-OERGraphRequest -Uri 'v1.0/identityGovernance/accessReviews/definitions'

            $Result.value | Should -Be 'after-backoff'
            Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly
            # Exponential fallback: [Math]::Pow(2, 0) on the first retry.
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 1 }
        }
    }

    It 'spends the whole wait budget on the exponential fallback and still converts to TooManyRequests' {
        # REWRITTEN. This test used to assert "1 initial attempt + 3 bounded retries" with the
        # comment "Exponential fallback, not a constant: 2^0, 2^1, 2^2" -- the 1 + 2 + 4 = 7 second
        # total tolerance that made a real 429 unsurvivable. The bound is now the 300 s WAIT BUDGET.
        # Nothing here carries a Retry-After, so the fallback doubles until the next wait no longer
        # fits: 1 + 2 + 4 + 8 + 16 + 32 + 64 = 127, then 2^7 = 128 clamped to 120 (247 s spent), and
        # 2^8 clamped to 120 does not fit the 53 s that remain. Eight sleeps, nine attempts.
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            Mock Invoke-MgGraphRequest {
                $Inner = [System.Exception]::new(
                    'HTTP request failed with status code: TooManyRequests.{"error":{"code":"TooManyRequests","message":"Too many requests. Please try again later."}}')
                throw [System.AggregateException]::new(
                    'Too many retries performed. More than 3 retries encountered while sending the request.',
                    [System.Exception[]]@($Inner))
            }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } | Should -Throw -ErrorId 'TooManyRequests'
            Should -Invoke Invoke-MgGraphRequest -Times 9 -Exactly
            Should -Invoke Start-Sleep -Times 8 -Exactly
            # Exponential, not a constant, and clamped at the top end. Written out one per line
            # rather than looped: a -ParameterFilter scriptblock is evaluated LATER, in the mock's
            # own scope, so a loop variable read inside it is not the value the loop meant.
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 1 }
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 2 }
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 4 }
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 8 }
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 16 }
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 32 }
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 64 }
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 120 }
            # The budget, not a retry count, is what stopped it: nothing waited past the clamp.
            Should -Invoke Start-Sleep -Times 0 -ParameterFilter { $Seconds -gt 120 }
        }
    }

    It 'recognises a throttle reported only in prose, with no JSON error code' {
        # Graph gateways and the SDK's own aggregate text do not always carry a parseable
        # error.code. The message is then the only evidence of a throttle there is.
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) { throw [System.Exception]::new('Too many requests. Please try again later.') }
                @{ value = @('recovered') }
            }

            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'recovered'
            Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly
            Should -Invoke Start-Sleep -Times 1 -Exactly
        }
    }

    It 'still refuses to retry a 503 that carries no Retry-After' {
        # Rule preserved from the status-carrying path: a 503 is retryable ONLY when the service
        # actually asked for a wait. Nothing on this shape can supply one, so it must fail at once.
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            Mock Invoke-MgGraphRequest {
                $Inner = [System.Exception]::new(
                    'HTTP request failed with status code: ServiceUnavailable.{"error":{"code":"ServiceUnavailable","message":"Service is unavailable."}}')
                throw [System.AggregateException]::new(
                    'Too many retries performed. More than 3 retries encountered while sending the request.',
                    [System.Exception[]]@($Inner))
            }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } | Should -Throw -ErrorId 'ServiceUnavailable'
            Should -Invoke Start-Sleep -Times 0
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
        }
    }

    It 'does not spend the single-shot claims-challenge retry on the throttle path' {
        # The throttle loop and the ACRS step-up read the same $AttemptError. A throttled request
        # that later hits a claims challenge must still get exactly ONE step-up, and a throttle must
        # never trigger one.
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null }
            Mock Start-Sleep { }
            Mock Initialize-OERAuth { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) {
                    $Inner = [System.Exception]::new(
                        'HTTP request failed with status code: TooManyRequests.{"error":{"code":"TooManyRequests","message":"Too many requests. Please try again later."}}')
                    throw [System.AggregateException]::new(
                        'Too many retries performed. More than 3 retries encountered while sending the request.',
                        [System.Exception[]]@($Inner))
                }
                if ($script:Attempt -eq 2) { throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"') }
                @{ value = @('after-stepup') }
            }

            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'after-stepup'

            # 1 throttled + 1 claims-challenged + 1 success.
            Should -Invoke Invoke-MgGraphRequest -Times 3 -Exactly
            Should -Invoke Start-Sleep -Times 1 -Exactly
            Should -Invoke Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ClaimsChallenge }
        }
    }
}

Describe 'Invoke-OERGraphRequest Retry-After on the production Kiota exception shape' {
    # THE SHAPE THE MODULE ACTUALLY MEETS IN A TENANT, built from the REAL Graph SDK type.
    #
    # Every other throttle fixture in this file is hand-built: either a synthetic
    # HttpResponseMessage Add-Member'd onto an exception as .Response (a shape Microsoft Graph never
    # produces) or a plain System.Exception carrying only message text. Both are useful, and both
    # are exactly why a green suite and a code review shipped a Retry-After reader that had never
    # once fired: nothing in the suite used the type Kiota really throws.
    #
    # Microsoft.Kiota.Abstractions.ApiException has NO .Response member. Its HTTP facts are
    # ResponseStatusCode ([int]) and ResponseHeaders (IDictionary[string, IEnumerable[string]]).
    # These tests construct that type from the assembly shipped inside the pinned
    # Microsoft.Graph.Authentication, so if a future SDK bump renames either member the extraction
    # goes inert and THESE TESTS GO RED instead of the module silently losing the fix again.
    BeforeAll {
        $ModuleBase = (Get-Module Microsoft.Graph.Authentication | Select-Object -First 1).ModuleBase
        if (-not $ModuleBase) {
            $ModuleBase = (Get-Module Microsoft.Graph.Authentication -ListAvailable |
                Sort-Object Version -Descending | Select-Object -First 1).ModuleBase
        }
        $script:KiotaDll = $null
        if ($ModuleBase) {
            $DllSearch = @{
                LiteralPath = $ModuleBase
                Recurse     = $true
                File        = $true
                Filter      = 'Microsoft.Kiota.Abstractions.dll'
                ErrorAction = 'SilentlyContinue'
            }
            $script:KiotaDll = Get-ChildItem @DllSearch | Select-Object -First 1
        }
        $script:ApiExceptionType = $null
        if ($script:KiotaDll) {
            # LoadFrom is idempotent for a path already loaded, and nothing in this suite makes a
            # real Graph call, so nothing depends on which load context the assembly lands in.
            $script:ApiExceptionType = [System.Reflection.Assembly]::LoadFrom($script:KiotaDll.FullName).
                GetType('Microsoft.Kiota.Abstractions.ApiException')
        }

        # Builds the exception Kiota's RetryHandler throws on retry exhaustion:
        #   AggregateException('Too many retries performed. ...', ApiException(...))
        function New-KiotaThrottleException {
            param(
                [hashtable]$Header,
                [int]$StatusCode = 0,
                [int]$NestingDepth = 1
            )
            $Api = [Activator]::CreateInstance($script:ApiExceptionType, @(
                    'HTTP request failed with status code: TooManyRequests.{"error":{"code":"TooManyRequests","message":"Too many requests. Please try again later."}}'))
            if ($Header) {
                $Headers = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.IEnumerable[string]]]::new()
                foreach ($Key in $Header.Keys) { $Headers[$Key] = [string[]]@($Header[$Key]) }
                $Api.ResponseHeaders = $Headers
            }
            if ($StatusCode) { $Api.ResponseStatusCode = $StatusCode }

            $Wrapped = [System.Exception]$Api
            for ($Level = 0; $Level -lt $NestingDepth; $Level++) {
                $Wrapped = [System.AggregateException]::new(
                    'Too many retries performed. More than 3 retries encountered while sending the request.',
                    [System.Exception[]]@($Wrapped))
            }
            return $Wrapped
        }
    }

    It 'pins the Kiota ApiException member contract the extraction is written against' {
        # If this goes red, Retry-After honouring is inert again -- fix the extraction, do not
        # relax the assertion. The dll lookup failing is itself a failure: a skip here would make
        # every test below vacuous.
        $script:ApiExceptionType | Should -Not -BeNullOrEmpty -Because (
            'Microsoft.Kiota.Abstractions.dll must be resolvable from the installed ' +
            'Microsoft.Graph.Authentication module; without it nothing below proves anything')

        $Names = $script:ApiExceptionType.GetProperties().Name
        $Names | Should -Contain 'ResponseStatusCode'
        $Names | Should -Contain 'ResponseHeaders'
        # The whole defect in one assertion: there is no .Response to read a header off.
        $Names | Should -Not -Contain 'Response'

        $script:ApiExceptionType.GetProperty('ResponseStatusCode').PropertyType.FullName |
            Should -Be 'System.Int32'
        $script:ApiExceptionType.GetProperty('ResponseHeaders').PropertyType.Name |
            Should -Be 'IDictionary`2'
    }

    It 'honours a server-directed Retry-After of 60 s on the real AggregateException/ApiException' {
        $Throttle = New-KiotaThrottleException -Header @{ 'Retry-After' = '60' } -StatusCode 429
        InModuleScope $script:moduleName -Parameters @{ Throttle = $Throttle } {
            # Copied to module scope because a Pester mock body is evaluated later, in the module's
            # own session state, and does not close over this block's locals.
            $script:Throttle = $Throttle
            Mock Start-Sleep { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) { throw $script:Throttle }
                @{ value = @('after-server-directed-wait') }
            }

            (Invoke-OERGraphRequest -Uri 'v1.0/identityGovernance/accessReviews/definitions').value |
                Should -Be 'after-server-directed-wait'

            Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 60 }
            # The header WON. Before this fix the extraction never reached this shape and the
            # exponential fallback supplied 2^0 = 1 every time.
            Should -Invoke Start-Sleep -Times 0 -ParameterFilter { $Seconds -eq 1 }
        }
    }

    It 'reads Retry-After through more than one level of exception nesting' {
        $Throttle = New-KiotaThrottleException -Header @{ 'Retry-After' = '45' } -StatusCode 429 -NestingDepth 3
        InModuleScope $script:moduleName -Parameters @{ Throttle = $Throttle } {
            $script:Throttle = $Throttle
            Mock Start-Sleep { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) { throw $script:Throttle }
                @{ value = @('deep') }
            }

            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'deep'
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 45 }
        }
    }

    It 'still finds the header at a nesting depth of 10, well past anything Graph produces' {
        # REGRESSION PIN for an exponential blow-up in the walk. AggregateException.InnerException
        # IS InnerExceptions[0] (ReferenceEquals-verified), so enqueuing from both members
        # duplicated every level and the queue grew 2^depth against the visit ceiling. Measured
        # before the fix: depth 5 found the header, depth 6 returned $null -- a header that was
        # PRESENT, silently not found, with a green suite, because the deepest fixture was depth 3.
        # That is this branch's own defect reappearing one level down, so the pin is set at a depth
        # nothing realistic will ever reach rather than at the depth that happened to break.
        $Throttle = New-KiotaThrottleException -Header @{ 'Retry-After' = '75' } -StatusCode 429 -NestingDepth 10
        InModuleScope $script:moduleName -Parameters @{ Throttle = $Throttle } {
            $script:Throttle = $Throttle
            Mock Start-Sleep { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) { throw $script:Throttle }
                @{ value = @('very-deep') }
            }

            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'very-deep'
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 75 }
            # Not the 2^0 fallback: the header really was read out of the depth-10 chain.
            Should -Invoke Start-Sleep -Times 0 -ParameterFilter { $Seconds -eq 1 }
        }
    }

    It 'surfaces the real Graph error when a chain member carries a non-numeric ResponseStatusCode' {
        # The status is read with -as, never a cast. A cast would THROW here, and because this walk
        # runs on the wrapper's failure path that cast error would escape and REPLACE the Graph
        # error the caller needs -- turning a diagnosable Forbidden into an unrelated type-conversion
        # failure. Nothing about this shape is retryable, so it must also not sleep.
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            Mock Invoke-MgGraphRequest {
                $Ex = [System.Exception]::new('{"error":{"code":"Forbidden","message":"denied"}}')
                Add-Member -InputObject $Ex -NotePropertyName ResponseStatusCode -NotePropertyValue 'not-a-number'
                throw $Ex
            }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } | Should -Throw -ErrorId 'Forbidden'
            Should -Invoke Start-Sleep -Times 0
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
        }
    }

    It 'honours Retry-After even when ResponseStatusCode is unset and only the message names the throttle' {
        # Isolates HEADER extraction from STATUS extraction: Kiota leaves ResponseStatusCode at 0
        # when it never saw a response, so classification falls through to Convert-GraphHttpException
        # and the header must still be found and used.
        $Throttle = New-KiotaThrottleException -Header @{ 'Retry-After' = '90' }
        InModuleScope $script:moduleName -Parameters @{ Throttle = $Throttle } {
            $script:Throttle = $Throttle
            Mock Start-Sleep { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) { throw $script:Throttle }
                @{ value = @('status-less') }
            }

            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'status-less'
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 90 }
            Should -Invoke Start-Sleep -Times 0 -ParameterFilter { $Seconds -eq 1 }
        }
    }

    It 'accepts the HTTP-date form of Retry-After as well as delta-seconds' {
        # RFC 9110 allows both. The .Response path already handled both; the Kiota path must too.
        $Throttle = New-KiotaThrottleException -Header @{ 'Retry-After' = ([DateTime]::UtcNow.AddSeconds(100).ToString('R')) } -StatusCode 429
        InModuleScope $script:moduleName -Parameters @{ Throttle = $Throttle } {
            $script:Throttle = $Throttle
            Mock Start-Sleep { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) { throw $script:Throttle }
                @{ value = @('dated') }
            }

            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'dated'
            # A window, not an equality: the HTTP-date format has one-second resolution and real
            # time passes between building the fixture and reading it.
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -ge 95 -and $Seconds -le 100 }
            Should -Invoke Start-Sleep -Times 0 -ParameterFilter { $Seconds -eq 1 }
        }
    }

    It 'matches Retry-After case-insensitively even though Kiota keys the dictionary ordinally' {
        $Throttle = New-KiotaThrottleException -Header @{ 'retry-after' = '30' } -StatusCode 429
        InModuleScope $script:moduleName -Parameters @{ Throttle = $Throttle } {
            $script:Throttle = $Throttle
            Mock Start-Sleep { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) { throw $script:Throttle }
                @{ value = @('lowercased') }
            }

            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'lowercased'
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 30 }
        }
    }

    It 'still falls back exponentially when the real shape carries headers but no Retry-After' {
        $Throttle = New-KiotaThrottleException -Header @{ 'request-id' = 'abc-123' } -StatusCode 429
        InModuleScope $script:moduleName -Parameters @{ Throttle = $Throttle } {
            $script:Throttle = $Throttle
            Mock Start-Sleep { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) { throw $script:Throttle }
                @{ value = @('fell-back') }
            }

            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'fell-back'
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 1 }
        }
    }

    It 'reports the wait, its provenance and the remaining budget, and never the header collection' {
        # SECURITY (CLAUDE.md rule 6): this change newly reaches into a response header collection.
        # The fixture plants an Authorization value and a correlation header beside Retry-After;
        # neither may ever reach any stream.
        $Throttle = New-KiotaThrottleException -StatusCode 429 -Header @{
            'Retry-After'   = '60'
            'Authorization' = 'Bearer eyJ0eXAiOiJKV1QiLCJhbGciOiJSUzI1NiJ9.NOT-A-REAL-TOKEN-MUST-NOT-BE-LOGGED'
            'client-request-id' = 'correlation-MUST-NOT-BE-LOGGED'
        }
        $Verbose = InModuleScope $script:moduleName -Parameters @{ Throttle = $Throttle } {
            $script:Throttle = $Throttle
            Mock Start-Sleep { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) { throw $script:Throttle }
                @{ value = @('ok') }
            }
            (Invoke-OERGraphRequest -Uri 'v1.0/groups' -Verbose 4>&1) |
                Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }
        }
        $Text = $Verbose.Message -join "`n"

        # The one observation that proves the fix in a live run: the server's value, named as such,
        # with what is left of the budget after paying it (300 - 60 = 240).
        $Text | Should -Match 'Throttled\. Waiting 60 s \(server-directed\) before retry 1; 240 s of per-REQUEST and 840 s of per-CALL budget remain\.'
        $Text | Should -Not -Match 'MUST-NOT-BE-LOGGED'
        $Text | Should -Not -Match '(?i)authorization'
        $Text | Should -Not -Match '(?i)bearer'
    }

    It 'names the exponential fallback as the source when it supplies the wait' {
        $Throttle = New-KiotaThrottleException -StatusCode 429
        $Verbose = InModuleScope $script:moduleName -Parameters @{ Throttle = $Throttle } {
            $script:Throttle = $Throttle
            Mock Start-Sleep { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) { throw $script:Throttle }
                @{ value = @('ok') }
            }
            (Invoke-OERGraphRequest -Uri 'v1.0/groups' -Verbose 4>&1) |
                Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }
        }
        ($Verbose.Message -join "`n") |
            Should -Match 'Waiting 1 s \(exponential fallback\) before retry 1; 299 s of per-REQUEST and 899 s of per-CALL budget remain\.'
    }

    It 'absorbs a 60 s wait FIVE times over -- the budget the old three-retry ceiling could not buy' {
        # The hard requirement for this branch: one server-directed 60 s wait plus a subsequent
        # retry must fit. 300 s of budget buys five of them, and the sixth does not fit.
        $Throttle = New-KiotaThrottleException -Header @{ 'Retry-After' = '60' } -StatusCode 429
        InModuleScope $script:moduleName -Parameters @{ Throttle = $Throttle } {
            $script:Throttle = $Throttle
            Mock Start-Sleep { }
            Mock Invoke-MgGraphRequest { throw $script:Throttle }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } | Should -Throw -ErrorId 'TooManyRequests'
            # 1 initial attempt + 5 retries; the 6th 60 s wait does not fit the 0 s left.
            Should -Invoke Invoke-MgGraphRequest -Times 6 -Exactly
            Should -Invoke Start-Sleep -Times 5 -Exactly -ParameterFilter { $Seconds -eq 60 }
        }
    }
}

Describe 'Invoke-OERGraphRequest -All paging' {
    It 'follows @odata.nextLink and aggregates every page when -All is set' {
        InModuleScope $script:moduleName {
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                $script:Page++
                switch ($script:Page) {
                    1 { @{ value = @('a', 'b'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=X' } }
                    2 { @{ value = @('c');      '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=Y' } }
                    default { @{ value = @('d') } }
                }
            }

            $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All

            @($Result.value) | Should -Be @('a', 'b', 'c', 'd')
            Should -Invoke Invoke-MgGraphRequest -Times 3 -Exactly
        }
    }

    It 'feeds the absolute nextLink URL straight back as the next -Uri' {
        InModuleScope $script:moduleName {
            $script:Uris = [System.Collections.Generic.List[string]]::new()
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                param($Uri)
                $script:Uris.Add([string]$Uri)
                $script:Page++
                if ($script:Page -eq 1) {
                    @{ value = @('a'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=ABC' }
                } else {
                    @{ value = @('b') }
                }
            }

            $null = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All

            $script:Uris[0] | Should -Be 'v1.0/groups'
            $script:Uris[1] | Should -Be 'https://graph.microsoft.com/v1.0/groups?$skiptoken=ABC'
        }
    }

    It 'reads only the first page WITHOUT -All (the switch is strictly opt-in)' {
        InModuleScope $script:moduleName {
            Mock Invoke-MgGraphRequest {
                @{ value = @('a'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=X' }
            }

            $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups'

            @($Result.value) | Should -Be @('a')
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
        }
    }

    It 'gives each page its own bounded throttle backoff' {
        # The paging loop must wrap the single-request logic, not sit inside it: each page fetch
        # gets a fresh ThrottleWaitBudgetSeconds budget. This mock makes every page need 2 throttled
        # retries before it succeeds (3 calls per page). If the retry budget were instead shared
        # across pages (e.g. the paging loop nested inside the retry loop, or the throttle counter
        # otherwise carried over), page 2's retries would exhaust the shared budget and the call
        # would throw TooManyRequests instead of returning both pages.
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            $script:PageNum = 1
            $script:AttemptInPage = 0
            Mock Invoke-MgGraphRequest {
                $script:AttemptInPage++
                if ($script:AttemptInPage -le 2) {
                    $Resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
                    $Resp.Headers.Add('Retry-After', '1')
                    $Ex = [System.Exception]::new('{"error":{"code":"TooManyRequests","message":"throttled"}}')
                    Add-Member -InputObject $Ex -NotePropertyName Response -NotePropertyValue $Resp
                    throw $Ex
                }
                $script:AttemptInPage = 0
                if ($script:PageNum -eq 1) {
                    $script:PageNum = 2
                    @{ value = @('a'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=X' }
                } else {
                    @{ value = @('b') }
                }
            }

            $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All

            @($Result.value) | Should -Be @('a', 'b')
            # 2 failed attempts + 1 success, per page, times 2 pages.
            Should -Invoke Invoke-MgGraphRequest -Times 6 -Exactly
        }
    }

    It 'bounds a throttled paged read by the per-CALL budget, not by page count' {
        # THE REASON THE PER-PAGE BUDGET IS NOT ENOUGH ON ITS OWN. Invoke-GraphSingle throws out of
        # the paging loop and $AllValues is discarded, so a paged read is all-or-nothing: a per-page
        # budget alone would buy a LONGER WAIT FOR THE SAME TOTAL FAILURE, and the 61-request
        # Get-OERAccessReviewInstance fan-out could pin a session past an hour before throwing.
        #
        # Every page here is throttled twice (Retry-After 3600, clamped to 120) and then succeeds,
        # and the nextLink never runs out, so nothing but the per-call budget can stop it. 900 s
        # buys seven 120 s waits (840 s); the eighth does not fit the 60 s left, so the fourth page
        # gives up on its SECOND attempt. Page count never enters the arithmetic.
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            $script:AttemptInPage = 0
            $script:PageNum = 0
            Mock Invoke-MgGraphRequest {
                $script:AttemptInPage++
                if ($script:AttemptInPage -le 2) {
                    $Resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
                    $Resp.Headers.Add('Retry-After', '3600')
                    $Ex = [System.Exception]::new('{"error":{"code":"TooManyRequests","message":"throttled"}}')
                    Add-Member -InputObject $Ex -NotePropertyName Response -NotePropertyValue $Resp
                    throw $Ex
                }
                $script:AttemptInPage = 0
                $script:PageNum++
                @{ value = @("page$($script:PageNum)"); '@odata.nextLink' = "https://graph.microsoft.com/v1.0/groups?`$skiptoken=P$($script:PageNum + 1)" }
            }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' -All } | Should -Throw -ErrorId 'TooManyRequests'

            # 3 + 3 + 3 attempts for the three pages that recover, then 2 for the page that cannot.
            Should -Invoke Invoke-MgGraphRequest -Times 11 -Exactly
            # 7 waits of 120 s = 840 s, inside the 900 s ceiling; the 8th is refused.
            Should -Invoke Start-Sleep -Times 7 -Exactly -ParameterFilter { $Seconds -eq 120 }
            Should -Invoke Start-Sleep -Times 7 -Exactly
        }
    }

    It 'names the per-CALL budget, not the per-request one, when the call budget is what stopped it' {
        # "Why did this take fifteen minutes" is the question an operator actually asks, so the two
        # budgets must be distinguishable in the verbose stream. In this scenario the per-request
        # budget never runs out -- each page recovers well inside its 300 s -- so a per-REQUEST
        # give-up line appearing here would mean the wrong bound was reported.
        $Verbose = InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            $script:AttemptInPage = 0
            $script:PageNum = 0
            Mock Invoke-MgGraphRequest {
                $script:AttemptInPage++
                if ($script:AttemptInPage -le 2) {
                    $Resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
                    $Resp.Headers.Add('Retry-After', '3600')
                    $Ex = [System.Exception]::new('{"error":{"code":"TooManyRequests","message":"throttled"}}')
                    Add-Member -InputObject $Ex -NotePropertyName Response -NotePropertyValue $Resp
                    throw $Ex
                }
                $script:AttemptInPage = 0
                $script:PageNum++
                @{ value = @("page$($script:PageNum)"); '@odata.nextLink' = "https://graph.microsoft.com/v1.0/groups?`$skiptoken=P$($script:PageNum + 1)" }
            }
            # Collected into a List rather than captured from a parenthesised subexpression: this
            # call is EXPECTED to end in a terminating TooManyRequests, and a parenthesised
            # ( ... 4>&1 ) must complete before it yields, so the throw would discard every verbose
            # record and leave the assertions below matching against an empty string -- passing or
            # failing for reasons that have nothing to do with the budget. A List is mutated as the
            # records stream past and survives the throw intact.
            $Records = [System.Collections.Generic.List[object]]::new()
            try {
                Invoke-OERGraphRequest -Uri 'v1.0/groups' -All -Verbose 4>&1 |
                    ForEach-Object { if ($_ -is [System.Management.Automation.VerboseRecord]) { $Records.Add($_) } }
            } catch {
                # Expected: the per-call budget gives up and the Graph error surfaces. The verbose
                # stream, not the error, is what this test is about.
            }
            $Records
        }
        @($Verbose).Count | Should -BeGreaterThan 0 -Because 'an empty verbose capture would make every match below vacuous'
        $Text = $Verbose.Message -join "`n"

        $Text | Should -Match 'only 60 s of the 900 s per-CALL budget remain\. Giving up\.'
        $Text | Should -Not -Match 'per-REQUEST budget remain\. Giving up\.'
        # Each wait line reports both budgets so the remaining call time is visible as it drains.
        $Text | Should -Match 's of per-REQUEST and \d+ s of per-CALL budget remain\.'
    }

    It 'refuses a null page after the first (empty GET body) instead of ending the walk as complete (BL-72)' {
        # Page 1 carried a next link, so an empty answer to the request it names is a read that did
        # not complete. The old guard ended the walk there and returned pages 1..N-1 as the whole
        # collection. The call fails; what was read rides on the EXCEPTION (F1), never the record.
        # NOTE: `{ } | Should -Throw` opens a NEW scope, so this uses try/catch plus explicit checks.
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                $script:Page++
                if ($script:Page -eq 1) {
                    @{ value = @('a', 'b'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=X' }
                } else {
                    $null
                }
            }

            $Caught = $null
            $Result = $null
            try {
                $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All
            } catch {
                $Caught = $PSItem
            }

            $Caught | Should -Not -BeNullOrEmpty
            $Caught.FullyQualifiedErrorId | Should -Be 'GraphPagingIncomplete'
            $Caught.CategoryInfo.Category | Should -Be ([System.Management.Automation.ErrorCategory]::InvalidResult)
            @($Caught.Exception.PartialValue) | Should -Be @('a', 'b')
            $Caught.Exception.NextLink | Should -Be 'https://graph.microsoft.com/v1.0/groups?$skiptoken=X'
            $Caught.Exception.PageNumber | Should -Be 2
            # The message names the page and the count, never the next link (it can carry a skiptoken).
            $Caught.Exception.Message | Should -Match 'page 2'
            $Caught.Exception.Message | Should -Match '2 item\(s\)'
            $Caught.Exception.Message | Should -Not -Match 'skiptoken'
            $Result | Should -BeNullOrEmpty
            Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly
        }
    }

    It 'still treats a null FIRST page (empty GET body) as an empty collection, with no error' {
        $global:Error.Clear()
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            Mock Invoke-MgGraphRequest { $null }

            $Caught = $null
            $Result = $null
            try {
                $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All
            } catch {
                $Caught = $PSItem
            }

            $Caught | Should -BeNullOrEmpty
            @($Result.value).Count | Should -Be 0
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
            $global:Error.Count | Should -Be 0
        }
    }

    It 'refuses a later page that has no value member' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                $script:Page++
                if ($script:Page -eq 1) {
                    @{ value = @('a', 'b'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=X' }
                } else {
                    @{ '@odata.context' = 'https://graph.microsoft.com/v1.0/$metadata#groups' }
                }
            }

            $Caught = $null
            $Result = $null
            try {
                $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All
            } catch {
                $Caught = $PSItem
            }

            $Caught | Should -Not -BeNullOrEmpty
            $Caught.FullyQualifiedErrorId | Should -Be 'GraphPagingIncomplete'
            @($Caught.Exception.PartialValue) | Should -Be @('a', 'b')
            $Caught.Exception.NextLink | Should -Be 'https://graph.microsoft.com/v1.0/groups?$skiptoken=X'
            $Caught.Exception.PageNumber | Should -Be 2
            $Result | Should -BeNullOrEmpty
            Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly
        }
    }

    It 'refuses a later page that is an object without a value property' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                $script:Page++
                if ($script:Page -eq 1) {
                    @{ value = @('a'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=X' }
                } else {
                    [PSCustomObject]@{ Other = 1 }
                }
            }

            $Caught = $null
            try { $null = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All } catch { $Caught = $PSItem }

            $Caught | Should -Not -BeNullOrEmpty
            $Caught.FullyQualifiedErrorId | Should -Be 'GraphPagingIncomplete'
            @($Caught.Exception.PartialValue) | Should -Be @('a')
            $Caught.Exception.PageNumber | Should -Be 2
        }
    }

    It 'refuses a FIRST page that is <Label> under -All -RequireValue with GraphPagingIncomplete on page 1 (BL-140e)' -ForEach @(
        @{ Label = 'null'; Answer = $null; Cause = 'empty body' }
        @{ Label = 'an empty hashtable'; Answer = @{ }; Cause = 'no value member' }
        @{ Label = 'an object without a value property'; Answer = [PSCustomObject]@{ Other = 1 }; Cause = 'no value member' }
    ) {
        InModuleScope $script:moduleName -Parameters @{ Answer = $Answer; Cause = $Cause } {
            param($Answer, $Cause)
            $script:_OERAuthState = $null
            $script:FirstAnswer = $Answer
            Mock Invoke-MgGraphRequest { $script:FirstAnswer }

            $Caught = $null
            $Result = $null
            try { $Result = Invoke-OERGraphRequest -Uri 'v1.0/x' -All -RequireValue } catch { $Caught = $PSItem }

            $Caught | Should -Not -BeNullOrEmpty
            $Caught.FullyQualifiedErrorId | Should -Be 'GraphPagingIncomplete'
            $Caught.CategoryInfo.Category | Should -Be ([System.Management.Automation.ErrorCategory]::InvalidResult)
            $Caught.Exception.PageNumber | Should -Be 1
            @($Caught.Exception.PartialValue).Count | Should -Be 0
            $Caught.Exception.Message | Should -Match 'page 1 '
            $Caught.Exception.Message | Should -Match $Cause
            $Result | Should -BeNullOrEmpty
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
        }
    }

    It 'still hands back an empty collection for a FIRST page that is <Label> without -RequireValue (BL-140e)' -ForEach @(
        @{ Label = 'null'; Answer = $null }
        @{ Label = 'an empty hashtable'; Answer = @{ } }
    ) {
        InModuleScope $script:moduleName -Parameters @{ Answer = $Answer } {
            param($Answer)
            $script:_OERAuthState = $null
            $script:FirstAnswer = $Answer
            Mock Invoke-MgGraphRequest { $script:FirstAnswer }

            $Result = Invoke-OERGraphRequest -Uri 'v1.0/x' -All

            @($Result.value).Count | Should -Be 0
            $Result.ContainsKey('value') | Should -BeTrue
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
        }
    }

    It 'accepts a FIRST page whose value is an empty array under -RequireValue as a successful empty read (BL-140e)' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            Mock Invoke-MgGraphRequest { @{ value = @() } }

            $Result = Invoke-OERGraphRequest -Uri 'v1.0/x' -All -RequireValue

            $Result.ContainsKey('value') | Should -BeTrue
            @($Result.value).Count | Should -Be 0
        }
    }

    It 'aggregates a multi-page walk unchanged under -RequireValue (BL-140e)' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                $script:Page++
                if ($script:Page -eq 1) {
                    @{ value = @('a'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/x?$skiptoken=X' }
                } else {
                    @{ value = @('b') }
                }
            }

            $Result = Invoke-OERGraphRequest -Uri 'v1.0/x' -All -RequireValue

            @($Result.value) | Should -Be @('a', 'b')
        }
    }

    It 'treats a later page whose value is an empty array as a normal page and keeps walking' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                $script:Page++
                switch ($script:Page) {
                    1 { @{ value = @('a'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P2' } }
                    2 { @{ value = @(); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P3' } }
                    default { @{ value = @('b') } }
                }
            }

            $Caught = $null
            $Result = $null
            try {
                $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All
            } catch {
                $Caught = $PSItem
            }

            $Caught | Should -BeNullOrEmpty
            @($Result.value) | Should -Be @('a', 'b')
            Should -Invoke Invoke-MgGraphRequest -Times 3 -Exactly
        }
    }

    It 'refuses a next link already requested in this walk, and never requests that page again' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                $script:Page++
                switch ($script:Page) {
                    1 { @{ value = @('a'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P2' } }
                    2 { @{ value = @('b'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P3' } }
                    3 { @{ value = @('c'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P2' } }
                    default { @{ value = @('never') } }
                }
            }

            $Caught = $null
            $Result = $null
            try {
                $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All
            } catch {
                $Caught = $PSItem
            }

            $Caught | Should -Not -BeNullOrEmpty
            $Caught.FullyQualifiedErrorId | Should -Be 'GraphPagingIncomplete'
            @($Caught.Exception.PartialValue) | Should -Be @('a', 'b', 'c')
            $Caught.Exception.NextLink | Should -Be 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P2'
            $Caught.Exception.PageNumber | Should -Be 4
            $Caught.Exception.Message | Should -Not -Match 'skiptoken'
            $Result | Should -BeNullOrEmpty
            # Pages 1-3 only: the repeated page is refused before it is requested.
            Should -Invoke Invoke-MgGraphRequest -Times 3 -Exactly
        }
    }

    It 'refuses a next link equal to the original -Uri (page 1 counts as requested)' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                $script:Page++
                # Hang guard, not part of the scenario: a walk that requests the repeat ends here.
                if ($script:Page -gt 10) { return @{ value = @("overrun$($script:Page)") } }
                @{ value = @("p$($script:Page)"); '@odata.nextLink' = 'v1.0/groups' }
            }

            $Caught = $null
            try { $null = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All } catch { $Caught = $PSItem }

            $Caught | Should -Not -BeNullOrEmpty
            $Caught.FullyQualifiedErrorId | Should -Be 'GraphPagingIncomplete'
            @($Caught.Exception.PartialValue) | Should -Be @('p1')
            $Caught.Exception.PageNumber | Should -Be 2
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
        }
    }

    It 'compares next links ordinally: links differing only in case are different pages' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                $script:Page++
                switch ($script:Page) {
                    1 { @{ value = @('a'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=AbC' } }
                    2 { @{ value = @('b'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=abc' } }
                    default { @{ value = @('c') } }
                }
            }

            $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All

            @($Result.value) | Should -Be @('a', 'b', 'c')
            Should -Invoke Invoke-MgGraphRequest -Times 3 -Exactly
        }
    }

    It 'refuses a walk past the page limit before requesting the page after it (limit mocked to 3)' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            Mock Get-OERPageWalkLimit { 3 }
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                $script:Page++
                $N = $script:Page
                # A hang guard, not part of the scenario: a walk that ignores the limit ends here
                # instead of paging for ever, and then fails the assertions below.
                if ($N -gt 10) { return @{ value = @("overrun$N") } }
                @{ value = @("item$N"); '@odata.nextLink' = "https://graph.microsoft.com/v1.0/groups?`$skiptoken=P$($N + 1)" }
            }

            $Caught = $null
            $Result = $null
            try {
                $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All
            } catch {
                $Caught = $PSItem
            }

            $Caught | Should -Not -BeNullOrEmpty
            $Caught.FullyQualifiedErrorId | Should -Be 'GraphPagingIncomplete'
            $Caught.CategoryInfo.Category | Should -Be ([System.Management.Automation.ErrorCategory]::InvalidResult)
            @($Caught.Exception.PartialValue) | Should -Be @('item1', 'item2', 'item3')
            $Caught.Exception.NextLink | Should -Be 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P4'
            $Caught.Exception.PageNumber | Should -Be 4
            $Caught.Exception.Message | Should -Match 'limit of 3 page'
            $Caught.Exception.Message | Should -Not -Match 'skiptoken'
            $Result | Should -BeNullOrEmpty
            Should -Invoke Invoke-MgGraphRequest -Times 3 -Exactly
            # Read once per call, before the loop.
            Should -Invoke Get-OERPageWalkLimit -Times 1 -Exactly
        }
    }

    It 'lets a walk of exactly the page limit complete' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            Mock Get-OERPageWalkLimit { 3 }
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                $script:Page++
                $N = $script:Page
                if ($N -lt 3) {
                    @{ value = @("item$N"); '@odata.nextLink' = "https://graph.microsoft.com/v1.0/groups?`$skiptoken=P$($N + 1)" }
                } else {
                    @{ value = @("item$N") }
                }
            }

            $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All

            @($Result.value) | Should -Be @('item1', 'item2', 'item3')
            Should -Invoke Invoke-MgGraphRequest -Times 3 -Exactly
        }
    }
}

Describe 'Invoke-OERGraphRequest -All sends a next link only to the session''s Graph host (BL-179, A10)' {
    # The SDK requests a next link wherever it points, and its allowed-hosts list (read in Sprint 15
    # step 1) NAMES the Graph host of every cloud, so the SDK does not stop a link to another cloud's
    # Graph host (inferred from the list, not measured); this check is what keeps a link inside the
    # session's cloud. Page 1 is the caller's literal -Uri; only a later page is judged.
    # The state is built by hand, the cloud as each case names it; no state reads the Global cloud.
    BeforeAll {
        $script:HostStateText = @'
@{
    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
    ClientId = '33333333-3333-3333-3333-333333333333'; Environment = '__ENV__'
    GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
}
'@
    }

    Context 'a next link off the session''s Graph address is refused and never requested' {
        It 'refuses <Name> (<Env>)' -ForEach @(
            @{ Name = 'a host that starts with the Graph host'; Env = 'Global'; Link = 'https://graph.microsoft.com.contoso.invalid/v1.0/groups?$skiptoken=X'; Named = 'https://graph.microsoft.com)' }
            @{ Name = 'a Graph host before an @ (user info)'; Env = 'Global'; Link = ('https://graph.microsoft.com' + '@' + 'contoso.invalid/v1.0/groups?$skiptoken=X'); Named = 'https://graph.microsoft.com)' }
            @{ Name = 'user info on the Graph host'; Env = 'Global'; Link = ('https://user' + '@' + 'graph.microsoft.com/v1.0/groups?$skiptoken=X'); Named = 'https://graph.microsoft.com)' }
            @{ Name = 'http'; Env = 'Global'; Link = 'http://graph.microsoft.com/v1.0/groups?$skiptoken=X'; Named = 'https://graph.microsoft.com)' }
            @{ Name = 'http on the https port'; Env = 'Global'; Link = 'http://graph.microsoft.com:443/v1.0/groups?$skiptoken=X'; Named = 'https://graph.microsoft.com)' }
            @{ Name = 'another port'; Env = 'Global'; Link = 'https://graph.microsoft.com:8443/v1.0/groups?$skiptoken=X'; Named = 'https://graph.microsoft.com)' }
            @{ Name = 'another host'; Env = 'Global'; Link = 'https://contoso.invalid/v1.0/groups?$skiptoken=X'; Named = 'https://graph.microsoft.com)' }
            @{ Name = 'a relative link'; Env = 'Global'; Link = 'v1.0/groups?$skiptoken=X'; Named = 'https://graph.microsoft.com)' }
            @{ Name = 'a UNC-shaped link'; Env = 'Global'; Link = '\\contoso.invalid\x'; Named = 'https://graph.microsoft.com)' }
            @{ Name = 'a Global link in a USGov session'; Env = 'USGov'; Link = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=X'; Named = 'https://graph.microsoft.us)' }
            @{ Name = 'a USGov link in a Global session'; Env = 'Global'; Link = 'https://graph.microsoft.us/v1.0/groups?$skiptoken=X'; Named = 'https://graph.microsoft.com)' }
            @{ Name = 'a USGov link with no session state (the Global fallback)'; Env = ''; Link = 'https://graph.microsoft.us/v1.0/groups?$skiptoken=X'; Named = 'https://graph.microsoft.com)' }
        ) {
            InModuleScope $script:moduleName -Parameters @{ Link = $Link; Env = $Env; Named = $Named; StateText = $script:HostStateText } {
                param($Link, $Env, $Named, $StateText)
                $script:_OERAuthState = if ($Env) { & ([scriptblock]::Create($StateText.Replace('__ENV__', $Env))) } else { $null }
                $script:Page = 0
                $script:NextLink = $Link
                Mock Invoke-MgGraphRequest {
                    $script:Page++
                    if ($script:Page -gt 5) { return @{ value = @("overrun$($script:Page)") } }
                    if ($script:Page -eq 1) { return @{ value = @('p1'); '@odata.nextLink' = $script:NextLink } }
                    @{ value = @('p2') }
                }

                $Caught = $null
                $Result = $null
                try { $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All } catch { $Caught = $PSItem }

                $Caught | Should -Not -BeNullOrEmpty
                $Caught.FullyQualifiedErrorId | Should -Be 'GraphPagingIncomplete'
                $Caught.Exception.PageNumber | Should -Be 2
                @($Caught.Exception.PartialValue) | Should -Be @('p1')
                $Caught.Exception.Message | Should -BeLike "*does not address the Microsoft Graph host of the session's cloud ($Named*"
                $Caught.Exception.Message | Should -Not -Match 'skiptoken'
                $Result | Should -BeNullOrEmpty
                Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
            }
        }
    }

    Context 'a next link on the session''s Graph address is requested as the string it came in' {
        It 'follows <Name> (<Env>)' -ForEach @(
            @{ Name = 'a v1.0 link'; Env = 'Global'; Link = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=X' }
            @{ Name = 'a beta link'; Env = 'Global'; Link = 'https://graph.microsoft.com/beta/identityGovernance/x?$skiptoken=X' }
            @{ Name = 'a link in another host case'; Env = 'Global'; Link = 'https://GRAPH.microsoft.com/v1.0/groups?$skiptoken=X' }
            @{ Name = 'a link with an explicit :443'; Env = 'Global'; Link = 'https://graph.microsoft.com:443/v1.0/groups?$skiptoken=X' }
            @{ Name = 'a link with an escaped skiptoken'; Env = 'Global'; Link = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=a%2Bb%20c' }
            @{ Name = 'a USGov link'; Env = 'USGov'; Link = 'https://graph.microsoft.us/v1.0/groups?$skiptoken=X' }
            @{ Name = 'a USGovDoD beta link'; Env = 'USGovDoD'; Link = 'https://dod-graph.microsoft.us/beta/x?$skiptoken=X' }
            @{ Name = 'a China link'; Env = 'China'; Link = 'https://microsoftgraph.chinacloudapi.cn/v1.0/x?$skiptoken=X' }
            @{ Name = 'a Global link with no session state'; Env = ''; Link = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=X' }
            @{ Name = 'a Global link with a state that has no Environment key'; Env = 'NOKEY'; Link = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=X' }
        ) {
            InModuleScope $script:moduleName -Parameters @{ Link = $Link; Env = $Env; StateText = $script:HostStateText } {
                param($Link, $Env, $StateText)
                $script:_OERAuthState = if ($Env -eq 'NOKEY') {
                    $State = & ([scriptblock]::Create($StateText.Replace('__ENV__', 'Global')))
                    $State.Remove('Environment')
                    $State
                } elseif ($Env) { & ([scriptblock]::Create($StateText.Replace('__ENV__', $Env))) } else { $null }
                $script:Page = 0
                $script:NextLink = $Link
                $script:Sent = [System.Collections.Generic.List[string]]::new()
                Mock Invoke-MgGraphRequest {
                    param($Uri)
                    # The mock binds the SDK's [uri] -Uri like the real command; OriginalString is the
                    # text it was converted from (ToString() would unescape and lower-case).
                    $script:Sent.Add($(if ($Uri -is [System.Uri]) { $Uri.OriginalString } else { [string]$Uri }))
                    $script:Page++
                    if ($script:Page -gt 5) { return @{ value = @("overrun$($script:Page)") } }
                    if ($script:Page -eq 1) { return @{ value = @('p1'); '@odata.nextLink' = $script:NextLink } }
                    @{ value = @('p2') }
                }

                $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All

                @($Result.value) | Should -Be @('p1', 'p2')
                Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly
                # Byte for byte, case included: never Uri.ToString().
                $script:Sent[1] | Should -BeExactly $Link
            }
        }
    }

    Context 'order of the checks' {
        It 'refuses a link that repeats page 1''s -Uri as a repeat, not as a foreign host' {
            InModuleScope $script:moduleName {
                $script:_OERAuthState = $null
                $script:Page = 0
                Mock Invoke-MgGraphRequest {
                    $script:Page++
                    if ($script:Page -gt 5) { return @{ value = @("overrun$($script:Page)") } }
                    @{ value = @("p$($script:Page)"); '@odata.nextLink' = 'v1.0/groups' }
                }

                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All } catch { $Caught = $PSItem }

                $Caught.FullyQualifiedErrorId | Should -Be 'GraphPagingIncomplete'
                $Caught.Exception.Message | Should -Match 'repeats a page already requested'
                $Caught.Exception.Message | Should -Not -Match 'does not address'
                Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
            }
        }

        It 'reports the page limit, not the host, for a walk past the limit given a foreign link' {
            InModuleScope $script:moduleName {
                $script:_OERAuthState = $null
                Mock Get-OERPageWalkLimit { 1 }
                $script:Page = 0
                Mock Invoke-MgGraphRequest {
                    $script:Page++
                    if ($script:Page -gt 5) { return @{ value = @("overrun$($script:Page)") } }
                    @{ value = @('p1'); '@odata.nextLink' = 'https://contoso.invalid/v1.0/groups?$skiptoken=X' }
                }

                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All } catch { $Caught = $PSItem }

                $Caught.FullyQualifiedErrorId | Should -Be 'GraphPagingIncomplete'
                $Caught.Exception.Message | Should -Match 'limit of 1 page'
                $Caught.Exception.Message | Should -Not -Match 'does not address'
                Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
            }
        }

        It 'does not judge page 1: a first -Uri that is not on the Graph host is the caller''s own' {
            InModuleScope $script:moduleName {
                $script:_OERAuthState = $null
                Mock Invoke-MgGraphRequest { @{ value = @('p1') } }

                $Result = Invoke-OERGraphRequest -Uri 'https://contoso.invalid/v1.0/groups' -All

                @($Result.value) | Should -Be @('p1')
                Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
            }
        }
    }
}

Describe 'Invoke-OERGraphRequest verbose output' {
    It 'emits one verbose line naming the method and uri' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }
        $Verbose = InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ Access = 'ReadWrite' }
            try {
                (Invoke-OERGraphRequest -Method POST -Uri 'v1.0/groups' -Body @{ displayName = 'x' } -Verbose 4>&1) |
                    Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }
            } finally { $script:_OERAuthState = $null }
        }
        ($Verbose.Message -join "`n") | Should -Match '\[Invoke-OERGraphRequest\] POST v1\.0/groups'
    }

    It 'never writes the request body or an authorization header to the verbose stream' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }
        $Verbose = InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ Access = 'ReadWrite' }
            try {
                (Invoke-OERGraphRequest -Method POST -Uri 'v1.0/groups' -Body @{ secretish = 'do-not-log-me' } -Verbose 4>&1) |
                    Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }
            } finally { $script:_OERAuthState = $null }
        }
        $Text = $Verbose.Message -join "`n"
        $Text | Should -Not -Match 'do-not-log-me'
        $Text | Should -Not -Match '(?i)bearer'
        $Text | Should -Not -Match '(?i)authorization'
    }

    It 'emits no verbose line when -Verbose is not requested' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }
        $Verbose = InModuleScope $script:moduleName {
            (Invoke-OERGraphRequest -Uri 'v1.0/groups' 4>&1) |
                Where-Object { $_ -is [System.Management.Automation.VerboseRecord] }
        }
        $Verbose | Should -BeNullOrEmpty
    }

    It 'still returns the response unchanged when verbose is on' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @('a', 'b') } }
        $Result = InModuleScope $script:moduleName {
            Invoke-OERGraphRequest -Uri 'v1.0/groups' -Verbose 4>$null
        }
        $Result.value.Count | Should -Be 2
    }
}

Describe 'Invoke-OERGraphRequest header-collection shapes (live-run regression)' {
    # A live Get-OERInventory read of 100 groups returned 288 error records. One in three was this:
    #
    #   MethodInvocationException: Exception calling "GetValues" with "1" argument(s):
    #   "The given header was not found."
    #
    # System.Net.Http.Headers.HttpResponseHeaders.GetValues(name) THROWS when the header is absent,
    # and absent is the normal case on every non-throttled failure. The throw was caught, but
    # -ErrorVariable is populated by the ENGINE from the error stream and captures records raised
    # inside nested calls even when an inner catch swallowed them, so it still reached the caller.
    # That half of the defect is proved end to end in Get-OERGroup.Tests.ps1, where the live read
    # actually happened.
    #
    # The second half is silent, and is what this Describe pins. HttpResponseHeaders has NO .Keys
    # member: '$Headers.Keys' neither throws nor enumerates header names -- PowerShell member
    # enumeration simply yields nothing -- so the old 'foreach ($Key in @($Headers.Keys))' walk in
    # Get-ResponseFactFromException iterated once over $null and MISSED a Retry-After that was
    # genuinely present. Every fixture in the suite above used either the Kiota dictionary (which
    # does have .Keys) or the strongly typed .Response.Headers.RetryAfter property, so the suite was
    # green while the walk was inert on the remaining shape. Both shapes now go through the single
    # owner Get-RetryAfterHeaderValue, which discriminates on PSObject.Properties['Keys'].
    BeforeAll {
        Mock -ModuleName $script:moduleName Initialize-OERAuth { }
    }

    It 'honours a Retry-After carried on an HttpResponseHeaders reached through .ResponseHeaders' {
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }          # MUST be mocked: a real sleep makes the gate slow and flaky
            $script:HeaderShapeAttempt = 0
            Mock Invoke-MgGraphRequest {
                $script:HeaderShapeAttempt++
                if ($script:HeaderShapeAttempt -eq 1) {
                    $Headers = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests).Headers
                    $Headers.TryAddWithoutValidation('Retry-After', '9') | Out-Null
                    $Ex = [System.Exception]::new('HTTP request failed with status code: TooManyRequests.')
                    Add-Member -InputObject $Ex -NotePropertyName ResponseStatusCode -NotePropertyValue 429
                    Add-Member -InputObject $Ex -NotePropertyName ResponseHeaders -NotePropertyValue $Headers
                    throw $Ex
                }
                @{ value = @('recovered') }
            }

            $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups'

            $Result.value | Should -Be 'recovered'
            # -Exactly on both: Should -Invoke -Times N is at-least semantics in Pester v5.
            Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly
            # 9, not 1. A 1 here means the header was missed and the exponential fallback ran
            # instead -- which is exactly what the .Keys walk did on this shape.
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 9 }
        }
    }

    It 'still honours a Retry-After carried on the documented Kiota dictionary shape' {
        # The other half of the pair, and the reason the reader cannot simply be rewritten to
        # enumerate: PowerShell's foreach does NOT enumerate a dictionary element-by-element -- a
        # dictionary is a single item to foreach -- so a reader written only for HttpResponseHeaders
        # would break the shape the module was originally fixed for.
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            $script:DictShapeAttempt = 0
            Mock Invoke-MgGraphRequest {
                $script:DictShapeAttempt++
                if ($script:DictShapeAttempt -eq 1) {
                    $Headers = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.IEnumerable[string]]]::new(
                        [System.StringComparer]::Ordinal)
                    $Headers['Retry-After'] = [string[]]@('11')
                    $Ex = [System.Exception]::new('HTTP request failed with status code: TooManyRequests.')
                    Add-Member -InputObject $Ex -NotePropertyName ResponseStatusCode -NotePropertyValue 429
                    Add-Member -InputObject $Ex -NotePropertyName ResponseHeaders -NotePropertyValue $Headers
                    throw $Ex
                }
                @{ value = @('recovered') }
            }

            $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups'

            $Result.value | Should -Be 'recovered'
            Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 11 }
        }
    }

    It 'reads Retry-After case-insensitively on the ordinal-comparer dictionary, as HTTP requires' {
        # Kiota builds its dictionary with the ORDINAL comparer, so an indexer lookup by literal
        # name would be casing-sensitive; HTTP header names are not.
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            $script:CasingAttempt = 0
            Mock Invoke-MgGraphRequest {
                $script:CasingAttempt++
                if ($script:CasingAttempt -eq 1) {
                    $Headers = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.IEnumerable[string]]]::new(
                        [System.StringComparer]::Ordinal)
                    $Headers['retry-after'] = [string[]]@('13')
                    $Ex = [System.Exception]::new('HTTP request failed with status code: TooManyRequests.')
                    Add-Member -InputObject $Ex -NotePropertyName ResponseStatusCode -NotePropertyValue 429
                    Add-Member -InputObject $Ex -NotePropertyName ResponseHeaders -NotePropertyValue $Headers
                    throw $Ex
                }
                @{ value = @('recovered') }
            }

            $null = Invoke-OERGraphRequest -Uri 'v1.0/groups'

            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 13 }
        }
    }

    It 'returns no Retry-After, and does not throw, on a header collection of neither shape' {
        # The reader runs on the wrapper's FAILURE path, where an escaping exception would REPLACE
        # the real Graph error the caller needs to see. A string is neither a dictionary nor an
        # HttpResponseHeaders; it must yield nothing and stay silent. A 503 is retried ONLY when it
        # carries a Retry-After, so "no sleep, real error surfaced" is the observable proof.
        InModuleScope $script:moduleName {
            Mock Start-Sleep { }
            Mock Invoke-MgGraphRequest {
                $Ex = [System.Exception]::new('{"error":{"code":"ServiceUnavailable","message":"down"}}')
                Add-Member -InputObject $Ex -NotePropertyName ResponseStatusCode -NotePropertyValue 503
                Add-Member -InputObject $Ex -NotePropertyName ResponseHeaders -NotePropertyValue 'not-a-header-collection'
                throw $Ex
            }
            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } | Should -Throw -ErrorId 'ServiceUnavailable'
            Should -Invoke Start-Sleep -Times 0 -Exactly
        }
    }
}

Describe 'Invoke-OERGraphRequest -ExpectedErrorCode' {
    # WHY THE TRANSPORT IS A PLAIN FUNCTION STUB HERE AND NOT A PESTER MOCK.
    #
    # -StatusCodeVariable and -ResponseHeadersVariable are set by the SDK in the scope that INVOKED
    # the cmdlet -- a binary cmdlet pushes no scope of its own. A Pester mock body runs several
    # frames below the module function, so nothing it sets with Set-Variable can land where the
    # wrapper reads. A plain function declared in this block is resolved through the same dynamic
    # scope chain the real cmdlet would be, so "-Scope 1" from inside it is exactly one frame up --
    # Invoke-GraphAttempt -- which is where the real cmdlet writes.
    #
    # The stub is declared WITHOUT a script: or global: qualifier, so it lives only for the
    # InModuleScope block that declares it. A leaked stub of a real cmdlet name shadows that cmdlet
    # for the rest of the Pester process; do not "tidy" these into a shared BeforeAll.
    #
    # Every Remove-Item sits in a FINALLY rather than after the assertions. Measured, that is
    # belt-and-braces today and not a bug fix: an It whose assertion fails before reaching its
    # Remove-Item still leaves the cmdlet name bound to the real Cmdlet, in the same Describe and in
    # a later one, so the unqualified declaration really is block-scoped. The finally is here so the
    # line MEANS what it reads as -- cleanup that a failing assertion cannot skip -- and so that a
    # stub written with a script:/global: qualifier some day cannot quietly outlive its block.
    BeforeAll {
        $script:NotOnboardedBody =
        '{"error":{"code":"ResourceTypeNotSupported","message":"Resource type not supported for onboarding"}}'
    }

    It 'returns a marker and raises NOTHING into the caller''s -ErrorVariable for a declared code' {
        # The headline assertion, and the whole point of the parameter. A live
        # Get-OERInventory -Include Groups read of 100 groups, 96 of them not onboarded, put 261
        # records into the caller's -ErrorVariable for an entirely normal read. Counting the
        # collection is the only proof that holds: -ErrorVariable is filled by the ENGINE and
        # collects records raised inside nested calls even when an inner catch swallowed them, so
        # asserting on what this function PUBLISHED would pass with the whole feature deleted.
        $Body = $script:NotOnboardedBody
        InModuleScope $script:moduleName -Parameters @{ Body = $Body } {
            param($Body)
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    # Both halves of InvokeMgGraphRequest.cs, so removing the switch from the wrapper
                    # restores the raising behaviour and this test moves for the right reason.
                    if (-not $SkipHttpErrorCheck) { throw [System.Exception]::new($script:ExpectedBody) }
                    Set-Variable -Name $StatusCodeVariable -Value 400 -Scope 1
                    return ($script:ExpectedBody | ConvertFrom-Json -AsHashtable)
                }
                $script:ExpectedBody = $Body

                $Err = $null
                $Result = Invoke-OERGraphRequest -Uri 'beta/x' -ExpectedErrorCode 'ResourceTypeNotSupported' `
                    -ErrorAction SilentlyContinue -ErrorVariable Err

                @($Result.PSObject.TypeNames) -contains 'Omnicit.EntraRBAC.GraphExpectedError' |
                    Should -BeTrue -Because 'a declared code is an answer and must come back as data'
                $Result.ExpectedErrorCode | Should -Be 'ResourceTypeNotSupported'
                $Result.StatusCode | Should -Be 400
                @($Err).Count | Should -Be 0 -Because 'an expected answer must leave the caller''s error collection untouched'
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }

    It 'asks the SDK to skip its HTTP error check ONLY when a code is declared' {
        # -SkipHttpErrorCheck is what stops the SDK's own ThrowTerminatingError, and that throw is
        # the source of the two records no catch in this module can suppress. Measured: without it
        # the best a swallowed error can do is 2 records per failure; with it, 0.
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    $Seen.Add([bool]$SkipHttpErrorCheck)
                    return @{ value = @('ok') }
                }
                $Seen = [System.Collections.Generic.List[bool]]::new()

                $null = Invoke-OERGraphRequest -Uri 'v1.0/groups'
                $null = Invoke-OERGraphRequest -Uri 'beta/x' -ExpectedErrorCode 'ResourceTypeNotSupported'

                @($Seen).Count | Should -Be 2
                $Seen[0] | Should -BeFalse -Because 'every existing call site must keep the exact -ErrorAction Stop transport it has always had'
                $Seen[1] | Should -BeTrue
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }

    It 'still throws a DIFFERENT Graph code on the very same call' {
        # An over-broad softening here would hide real failures across the whole module. Only the
        # codes the caller named may be answered as data.
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    Set-Variable -Name $StatusCodeVariable -Value 403 -Scope 1
                    return ('{"error":{"code":"Authorization_RequestDenied","message":"Insufficient privileges"}}' |
                            ConvertFrom-Json -AsHashtable)
                }

                { Invoke-OERGraphRequest -Uri 'beta/x' -ExpectedErrorCode 'ResourceTypeNotSupported' } |
                    Should -Throw -ErrorId 'Authorization_RequestDenied'
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }

    It 'refuses a longer code that merely STARTS with the declared text' {
        # ResourceTypeNotSupportedInThisTenant is a different failure. A prefix match would report
        # it as "no eligibility" and turn a failed read into a silent empty fact -- issue #76.
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    Set-Variable -Name $StatusCodeVariable -Value 400 -Scope 1
                    return ('{"error":{"code":"ResourceTypeNotSupportedInThisTenant","message":"different failure"}}' |
                            ConvertFrom-Json -AsHashtable)
                }

                { Invoke-OERGraphRequest -Uri 'beta/x' -ExpectedErrorCode 'ResourceTypeNotSupported' } |
                    Should -Throw -ErrorId 'ResourceTypeNotSupportedInThisTenant'
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }

    It 'still honours Retry-After and retries a 429 that arrives as DATA' {
        # The soft-failure path must feed the SAME throttle machinery, not bypass it. Under
        # -SkipHttpErrorCheck a 429 is no longer an exception, so a wrapper that only inspected
        # thrown records would hand the caller a throttle body as though it were a result.
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    $Calls.Add(1)
                    if ($Calls.Count -eq 1) {
                        $Headers = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.IEnumerable[string]]]::new(
                            [System.StringComparer]::OrdinalIgnoreCase)
                        $Headers['Retry-After'] = [string[]]@('17')
                        Set-Variable -Name $StatusCodeVariable -Value 429 -Scope 1
                        Set-Variable -Name $ResponseHeadersVariable -Value $Headers -Scope 1
                        return ('{"error":{"code":"TooManyRequests","message":"Too many requests"}}' |
                                ConvertFrom-Json -AsHashtable)
                    }
                    Set-Variable -Name $StatusCodeVariable -Value 200 -Scope 1
                    return @{ value = @('recovered') }
                }
                Mock Start-Sleep { }
                $Calls = [System.Collections.Generic.List[int]]::new()

                $Result = Invoke-OERGraphRequest -Uri 'beta/x' -ExpectedErrorCode 'ResourceTypeNotSupported'
                $Result.value | Should -Be 'recovered'
                @($Calls).Count | Should -Be 2
                Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 17 }
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }

    It 'returns an ordinary response unchanged when the status variable never resolves' {
        # $null -as [int] is 0, NOT $null, so a naive read makes an unset status look like the
        # literal status 0 and rebuilds EVERY answer -- successes included -- as a failure.
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    return @{ value = @('ok') }   # sets NO status variable at all
                }

                $Err = $null
                $Result = Invoke-OERGraphRequest -Uri 'beta/x' -ExpectedErrorCode 'ResourceTypeNotSupported' `
                    -ErrorAction SilentlyContinue -ErrorVariable Err
                $Result.value | Should -Be 'ok'
                @($Err).Count | Should -Be 0
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }

    It 'refuses to hand back a Graph ERROR BODY as data when the status variable never resolves' {
        # The failure direction that matters. If the status could not be read, treating the answer
        # as a success would return an error body as though it were a result -- a silent wrong
        # answer, far worse than the noisy one this parameter removes. A Graph error response always
        # carries a top-level 'error' object; an ordinary response never does.
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    return ('{"error":{"code":"Authorization_RequestDenied","message":"Insufficient privileges"}}' |
                            ConvertFrom-Json -AsHashtable)   # sets NO status variable
                }

                { Invoke-OERGraphRequest -Uri 'beta/x' -ExpectedErrorCode 'ResourceTypeNotSupported' } |
                    Should -Throw -ErrorId 'Authorization_RequestDenied'
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }

    It 'still answers with the marker when the SDK raises despite the switch' {
        # Graceful degradation, and the reason the catch keeps its own expected-code test. A
        # connection-level failure has no HTTP response to skip, and an SDK build that ignored
        # -SkipHttpErrorCheck would land here too. The caller still gets its answer; only the two
        # records the SDK itself raises, which no code in this module can suppress, remain.
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    throw [System.Exception]::new(
                        '{"error":{"code":"ResourceTypeNotSupported","message":"Resource type not supported for onboarding"}}')
                }

                $Result = Invoke-OERGraphRequest -Uri 'beta/x' -ExpectedErrorCode 'ResourceTypeNotSupported'
                @($Result.PSObject.TypeNames) -contains 'Omnicit.EntraRBAC.GraphExpectedError' | Should -BeTrue
                $Result.ExpectedErrorCode | Should -Be 'ResourceTypeNotSupported'
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }

    It 'still hands the first-page marker back from -All -RequireValue, before the value check (BL-140e)' {
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    Set-Variable -Name $StatusCodeVariable -Value 400 -Scope 1
                    return ('{"error":{"code":"ResourceTypeNotSupported","message":"nope"}}' |
                            ConvertFrom-Json -AsHashtable)
                }

                $Result = Invoke-OERGraphRequest -Uri 'beta/x' -All -RequireValue -ExpectedErrorCode 'ResourceTypeNotSupported'
                @($Result.PSObject.TypeNames) -contains 'Omnicit.EntraRBAC.GraphExpectedError' | Should -BeTrue
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }

    It 'hands the marker back from -All instead of aggregating it as a page' {
        # The marker has no value property. Aggregating it would append @($null) and report one
        # phantom item -- a failed read recorded as a one-element fact.
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    Set-Variable -Name $StatusCodeVariable -Value 400 -Scope 1
                    return ('{"error":{"code":"ResourceTypeNotSupported","message":"nope"}}' |
                            ConvertFrom-Json -AsHashtable)
                }

                $Result = Invoke-OERGraphRequest -Uri 'beta/x' -All -ExpectedErrorCode 'ResourceTypeNotSupported'
                @($Result.PSObject.TypeNames) -contains 'Omnicit.EntraRBAC.GraphExpectedError' | Should -BeTrue
                $Result.PSObject.Properties.Name -contains 'value' |
                    Should -BeFalse -Because 'the marker is an answer about the read, never a page of it'
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }

    It 'matches a declared code carried only in a status-derived record''s detail text' {
        # Convert-GraphHttpException falls back to a STATUS-derived id ('BadRequest') whenever it
        # cannot extract error.code from the body, leaving the code only in the "<code>: <message>"
        # detail. Reading the id alone would miss it there.
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    Set-Variable -Name $StatusCodeVariable -Value 400 -Scope 1
                    # A body with an 'error' object but no extractable code, so the converter falls back
                    # to 'BadRequest' and the code survives only in the message text.
                    return @{ error = @{ message = 'ResourceTypeNotSupported: not onboarded' } }
                }

                $Result = Invoke-OERGraphRequest -Uri 'beta/x' -ExpectedErrorCode 'ResourceTypeNotSupported'
                @($Result.PSObject.TypeNames) -contains 'Omnicit.EntraRBAC.GraphExpectedError' | Should -BeTrue
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }
}

Describe 'Invoke-OERGraphRequest -ExpectedErrorCode refuses to soften a failure Graph named differently' {
    # THE DEFECT. The expected-code match used to read the record's detail text unconditionally and
    # split it on ':'. A genuine 403 whose PROSE happens to mention the declared code as a
    # colon-delimited token was therefore reported as the expected answer -- measured, this exact
    # body came back as the marker with StatusCode 403, and Get-OERGroup then recorded
    # PimEligibility = @(). That is a failed read stored as an empty fact: issue #76's own defect
    # class, reintroduced through the softening that was meant to be harmless.
    #
    # Graph NAMED this failure Authorization_RequestDenied. When Graph has named the failure, that
    # name is the answer and the message prose is not consulted; the detail text is read only when
    # the converter had to derive the id from the HTTP status instead.
    #
    # The stub is removed in a finally, not after the assertions, so a failing assertion cannot skip
    # the removal -- see the Describe above for what that is and is not worth.
    It 'throws a 403 whose message merely mentions the declared code as a colon-delimited token' {
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    Set-Variable -Name $StatusCodeVariable -Value 403 -Scope 1
                    return ('{"error":{"code":"Authorization_RequestDenied","message":"Insufficient privileges: ResourceTypeNotSupported"}}' |
                            ConvertFrom-Json -AsHashtable)
                }

                # The exact payload the reviewer measured being softened into an empty fact.
                { Invoke-OERGraphRequest -Uri 'beta/x' -ExpectedErrorCode 'ResourceTypeNotSupported' } |
                    Should -Throw -ErrorId 'Authorization_RequestDenied'
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }

    It 'returns no marker for that 403 under -All either' {
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    Set-Variable -Name $StatusCodeVariable -Value 403 -Scope 1
                    return ('{"error":{"code":"Authorization_RequestDenied","message":"Insufficient privileges: ResourceTypeNotSupported"}}' |
                            ConvertFrom-Json -AsHashtable)
                }

                $Thrown = $null
                $Result = $null
                try { $Result = Invoke-OERGraphRequest -Uri 'beta/x' -All -ExpectedErrorCode 'ResourceTypeNotSupported' }
                catch { $Thrown = $PSItem }

                $Thrown | Should -Not -BeNullOrEmpty -Because 'a genuine 403 must still terminate the read'
                $Thrown.FullyQualifiedErrorId | Should -Match 'Authorization_RequestDenied'
                @($Result.PSObject.TypeNames) -contains 'Omnicit.EntraRBAC.GraphExpectedError' |
                    Should -BeFalse -Because 'a failure Graph named itself is never an expected answer'
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }

    It 'still matches a declared code in the detail text when the id IS status-derived' {
        # The allowance the guard above must not break: the converter falls back to a status-derived
        # id whenever it cannot read error.code from the body, and the code then lives only in the
        # "<code>: <message>" detail. That is the one case where the prose is authoritative.
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    Set-Variable -Name $StatusCodeVariable -Value 400 -Scope 1
                    return @{ error = @{ message = 'ResourceTypeNotSupported: not onboarded' } }
                }

                $Result = Invoke-OERGraphRequest -Uri 'beta/x' -ExpectedErrorCode 'ResourceTypeNotSupported'
                @($Result.PSObject.TypeNames) -contains 'Omnicit.EntraRBAC.GraphExpectedError' | Should -BeTrue
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }
}

Describe 'Invoke-OERGraphRequest -All refuses to answer a partly-read enumeration with the marker' {
    # A declared code means "there is nothing here to read", which only the FIRST request of an
    # enumeration can honestly answer. Measured before the page gate: page 1 yielded 3 items, page 2
    # answered the declared code, and the marker went back to the caller verbatim -- Get-OERGroup
    # then reported the group as having no eligibility at all and three real items vanished. That is
    # the same "failed read recorded as an empty fact" the softening exists to avoid.
    It 'raises instead of discarding the pages already aggregated' {
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    $Pages.Add(1)
                    if ($Pages.Count -eq 1) {
                        Set-Variable -Name $StatusCodeVariable -Value 200 -Scope 1
                        return @{ value = @('a', 'b', 'c'); '@odata.nextLink' = 'https://graph.microsoft.com/beta/x?skip=3' }
                    }
                    Set-Variable -Name $StatusCodeVariable -Value 400 -Scope 1
                    return ('{"error":{"code":"ResourceTypeNotSupported","message":"nope"}}' |
                            ConvertFrom-Json -AsHashtable)
                }
                $Pages = [System.Collections.Generic.List[int]]::new()

                $Thrown = $null
                $Result = $null
                try { $Result = Invoke-OERGraphRequest -Uri 'beta/x' -All -ExpectedErrorCode 'ResourceTypeNotSupported' }
                catch { $Thrown = $PSItem }

                $Result | Should -BeNullOrEmpty -Because 'three real items must never be reported as an empty answer'
                $Thrown | Should -Not -BeNullOrEmpty
                $Thrown.FullyQualifiedErrorId | Should -Match 'GraphExpectedCodeOnLaterPage'
                # Deliberately NOT the Graph code. A caller's own last-line-of-defence match reads
                # the error id, so naming this record 'ResourceTypeNotSupported' would let the very
                # loss it reports be re-read as the expected answer.
                $Thrown.FullyQualifiedErrorId | Should -Not -Match 'ResourceTypeNotSupported'
                $Thrown.Exception.Message | Should -Match '3 item'
                @($Pages).Count | Should -Be 2
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }

    It 'still returns the marker when the very first page answers with the declared code' {
        # The other half of the gate. Page one HAS no aggregated items to lose, so the code is a
        # genuine "nothing here" answer and must stay soft -- this is the not-onboarded case the
        # whole parameter exists for.
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    $Pages.Add(1)
                    Set-Variable -Name $StatusCodeVariable -Value 400 -Scope 1
                    return ('{"error":{"code":"ResourceTypeNotSupported","message":"nope"}}' |
                            ConvertFrom-Json -AsHashtable)
                }
                $Pages = [System.Collections.Generic.List[int]]::new()

                $Err = $null
                $Result = Invoke-OERGraphRequest -Uri 'beta/x' -All -ExpectedErrorCode 'ResourceTypeNotSupported' `
                    -ErrorAction SilentlyContinue -ErrorVariable Err
                @($Result.PSObject.TypeNames) -contains 'Omnicit.EntraRBAC.GraphExpectedError' | Should -BeTrue
                @($Err).Count | Should -Be 0
                @($Pages).Count | Should -Be 1
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }
}

Describe 'Invoke-OERGraphRequest token-rejected 401 detection reads the real Kiota exception shape' {
    # Issue #75: the token-rejected/401 branch used to read
    # [int]$AttemptError.Exception.Response.StatusCode directly, a member
    # Microsoft.Kiota.Abstractions.ApiException does not have, so $StatusCode stayed $null against a
    # 401 wrapped in that shape and only the message-text regex could still recognize it. The fix
    # routes the status read through Get-ResponseFactFromException first (the SAME single helper
    # Get-ThrottleDelay uses), falling back to .Response.StatusCode only when the primary walk
    # returns $null.
    #
    # This Describe builds a REAL ApiException from the shipped DLL, the same technique as the
    # throttle Describe above (~line 545), but with its OWN BeforeAll and its OWN factory: per this
    # task's brief, it does not reach into that Describe's scope and does not modify it.
    BeforeAll {
        $ModuleBase = (Get-Module Microsoft.Graph.Authentication | Select-Object -First 1).ModuleBase
        if (-not $ModuleBase) {
            $ModuleBase = (Get-Module Microsoft.Graph.Authentication -ListAvailable |
                Sort-Object Version -Descending | Select-Object -First 1).ModuleBase
        }
        $script:TokenRejectedKiotaDll = $null
        if ($ModuleBase) {
            $DllSearch = @{
                LiteralPath = $ModuleBase
                Recurse     = $true
                File        = $true
                Filter      = 'Microsoft.Kiota.Abstractions.dll'
                ErrorAction = 'SilentlyContinue'
            }
            $script:TokenRejectedKiotaDll = Get-ChildItem @DllSearch | Select-Object -First 1
        }
        $script:TokenRejectedApiExceptionType = $null
        if ($script:TokenRejectedKiotaDll) {
            # LoadFrom is idempotent for a path already loaded, and nothing in this suite makes a
            # real Graph call, so nothing depends on which load context the assembly lands in.
            $script:TokenRejectedApiExceptionType = [System.Reflection.Assembly]::LoadFrom($script:TokenRejectedKiotaDll.FullName).
                GetType('Microsoft.Kiota.Abstractions.ApiException')
        }

        # Builds a real Microsoft.Kiota.Abstractions.ApiException carrying ResponseStatusCode -- the
        # shape a 401 arrives in when it survives Kiota's own RetryHandler (see the source comment at
        # the token-rejected branch for why that narrow case, not the ordinary 401, is the one this
        # fix closes). -NestingDepth 0 (default) returns the ApiException itself, which is also what
        # a claims-challenge fixture needs: Get-ClaimsFromException reads only the TOP-level
        # exception's Message, so wrapping would hide a challenge text planted on the inner instance.
        # -NestingDepth 1 wraps it in an AggregateException carrying the SAME message text, mirroring
        # AggregateException(ApiException(...)) -- the shape Kiota's RetryHandler actually throws on
        # exhaustion -- while keeping the top-level Message under the caller's control.
        function New-KiotaTokenRejectedException {
            param(
                [Parameter(Mandatory)]
                [string]$Message,
                [int]$StatusCode = 0,
                [int]$NestingDepth = 0
            )
            $Api = [Activator]::CreateInstance($script:TokenRejectedApiExceptionType, @($Message))
            if ($StatusCode) { $Api.ResponseStatusCode = $StatusCode }

            $Wrapped = [System.Exception]$Api
            for ($Level = 0; $Level -lt $NestingDepth; $Level++) {
                $Wrapped = [System.AggregateException]::new($Message, [System.Exception[]]@($Wrapped))
            }
            return $Wrapped
        }
    }

    It '2f: pins the Kiota ApiException member contract this Describe is written against' {
        # Non-vacuity first, same shape as the throttle Describe's own pin: the DLL/type lookup
        # failing is itself a failure, not a skip -- a skip here would make every test below vacuous.
        $script:TokenRejectedApiExceptionType | Should -Not -BeNullOrEmpty -Because (
            'Microsoft.Kiota.Abstractions.dll must be resolvable from the installed ' +
            'Microsoft.Graph.Authentication module; without it nothing below proves anything')

        $Names = $script:TokenRejectedApiExceptionType.GetProperties().Name
        $Names | Should -Contain 'ResponseStatusCode'
        $Names | Should -Contain 'ResponseHeaders'
        # The whole defect in one assertion: there is no .Response to read a status code off.
        $Names | Should -Not -Contain 'Response'
    }

    It '2a: recognizes a real AggregateException(ApiException(401)) whose message matches none of the four regex patterns' {
        # This is the regression the fix closes. Before the fix $StatusCode stayed $null (no
        # .Response member on ApiException) and the message-only regex was the sole detector; a
        # message naming none of the four patterns left TokenInvalid $false and the failure fell
        # straight through to the final "not recoverable" throw instead of refreshing and retrying.
        $Rejected = New-KiotaTokenRejectedException -NestingDepth 1 -StatusCode 401 -Message (
            'HTTP request failed with status code: Unauthorized.' +
            '{"error":{"code":"InvalidToken","message":"The presented access token is not from a trusted issuer."}}')

        InModuleScope $script:moduleName -Parameters @{ Rejected = $Rejected } {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null }
            $script:Rejected = $Rejected
            Mock Initialize-OERAuth { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) { throw $script:Rejected }
                @{ value = @('after-status-refresh') }
            }

            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'after-status-refresh'

            # -Exactly matters: without it, -Times N is a floor in Pester v5 and a regression that
            # refreshed repeatedly would still pass.
            Should -Invoke Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh }
            Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly
        }
    }

    It '2b: an app-only (ClientSecret) session throws AppOnlyTokenRefreshUnsatisfiable on the same shape, without calling Initialize-OERAuth' {
        $Rejected = New-KiotaTokenRejectedException -NestingDepth 1 -StatusCode 401 -Message (
            'HTTP request failed with status code: Unauthorized.' +
            '{"error":{"code":"InvalidToken","message":"The presented access token is not from a trusted issuer."}}')

        InModuleScope $script:moduleName -Parameters @{ Rejected = $Rejected } {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'ClientSecret'; ClientId = 'cid' }
            $script:Rejected = $Rejected
            Mock Initialize-OERAuth { }
            Mock Invoke-MgGraphRequest { throw $script:Rejected }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } |
                Should -Throw -ErrorId 'AppOnlyTokenRefreshUnsatisfiable'
            Should -Invoke Initialize-OERAuth -Times 0 -Exactly
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
        }
    }

    It '2b: an app-only (ClientCertificate) session throws AppOnlyTokenRefreshUnsatisfiable on the same shape, without calling Initialize-OERAuth' {
        $Rejected = New-KiotaTokenRejectedException -NestingDepth 1 -StatusCode 401 -Message (
            'HTTP request failed with status code: Unauthorized.' +
            '{"error":{"code":"InvalidToken","message":"The presented access token is not from a trusted issuer."}}')

        InModuleScope $script:moduleName -Parameters @{ Rejected = $Rejected } {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'ClientCertificate'; ClientId = 'cid' }
            $script:Rejected = $Rejected
            Mock Initialize-OERAuth { }
            Mock Invoke-MgGraphRequest { throw $script:Rejected }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } |
                Should -Throw -ErrorId 'AppOnlyTokenRefreshUnsatisfiable'
            Should -Invoke Initialize-OERAuth -Times 0 -Exactly
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
        }
    }

    It '2c: a claims challenge on the real ApiException shape still takes the claims path, not the token-rejected path' {
        # The claims block sits earlier in the same function and returns/throws before the
        # token-rejected code is reached. This proves the status fix did not pull a claims challenge
        # into the token-rejected branch. Un-wrapped (NestingDepth 0, the default): Get-ClaimsFromException
        # reads only the TOP-level exception's Message, so the challenge text has to live on the
        # object $AttemptError actually throws.
        $Challenge = New-KiotaTokenRejectedException -StatusCode 401 -Message (
            'HTTP request failed with status code: Unauthorized. WWW-Authenticate: Bearer ' +
            'authorization_uri="https://login.microsoftonline.com/common/oauth2/authorize", ' +
            'error="insufficient_claims", claims="eyJhY2Nlc3MiOnt9fQ"')

        InModuleScope $script:moduleName -Parameters @{ Challenge = $Challenge } {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null }
            $script:Challenge = $Challenge
            Mock Initialize-OERAuth { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) { throw $script:Challenge }
                @{ value = @('after-claims-stepup') }
            }

            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'after-claims-stepup'

            Should -Invoke Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ClaimsChallenge }
            Should -Invoke Initialize-OERAuth -Times 0 -ParameterFilter { $ForceRefresh }
        }
    }

    It '2d: the secondary .Response.StatusCode path still fires the refresh (guards a future cleanup deleting the fallback)' {
        # The synthetic HttpResponseMessage shape, not the Kiota type: this pins the FALLBACK read
        # that a plain HttpResponseException (which really does expose .Response) relies on.
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null }
            Mock Initialize-OERAuth { }
            $script:Attempt = 0
            Mock Invoke-MgGraphRequest {
                $script:Attempt++
                if ($script:Attempt -eq 1) {
                    $Ex = [System.Exception]::new('Response status code does not indicate success: 401 (Unauthorized).')
                    $Resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Unauthorized)
                    Add-Member -InputObject $Ex -NotePropertyName Response -NotePropertyValue $Resp
                    throw $Ex
                }
                @{ value = @('after-secondary-refresh') }
            }

            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'after-secondary-refresh'
            Should -Invoke Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh }
            Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly
        }
    }

    It '2e: a non-401 real ApiException (403) does not trigger a refresh and is surfaced to the caller' {
        $Forbidden = New-KiotaTokenRejectedException -StatusCode 403 -Message (
            'HTTP request failed with status code: Forbidden.' +
            '{"error":{"code":"Forbidden","message":"Access denied by Conditional Access policy."}}')

        InModuleScope $script:moduleName -Parameters @{ Forbidden = $Forbidden } {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null }
            $script:Forbidden = $Forbidden
            Mock Initialize-OERAuth { }
            Mock Invoke-MgGraphRequest { throw $script:Forbidden }

            { Invoke-OERGraphRequest -Uri 'v1.0/groups' } | Should -Throw -ErrorId 'Forbidden'
            Should -Invoke Initialize-OERAuth -Times 0 -Exactly
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
        }
    }
}

Describe 'Invoke-OERGraphRequest -All attaches partial-read facts to a failure partway through paging (issue #73)' {
    # Before this, a failure on page N propagated straight out of the paging loop and $AllValues --
    # everything pages 1..N-1 had already fetched -- was discarded with it: a re-run started over at
    # page 1 with nothing carried forward. The call still fails, deliberately and unchanged -- the
    # apply engine diffs against what it reads, and a short list reads as drift and provokes a write
    # -- so no partial collection is ever returned on the success channel and no resume mechanism is
    # built. What changed is that the thrown error's Exception now carries PartialValue, NextLink and
    # PageNumber for a caller that opts in to read them.
    #
    # F1 (docs/development/rationale.md#graph-wrapper), measured: a note property attached to an
    # ErrorRecord does NOT survive a `throw` -- PowerShell rebuilds the ErrorRecord and the catching
    # frame sees nothing. A note property attached to the EXCEPTION DOES survive a `throw`, including
    # across a module boundary, since the exception instance is carried by reference. That is why
    # every assertion below reads $Caught.Exception.<Member>, never $Caught.<Member>.

    It '3a: page 3 throws -- PartialValue holds pages 1 and 2 in order, NextLink is the page-3 URI, PageNumber is 3' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                $script:Page++
                switch ($script:Page) {
                    1 { @{ value = @('a', 'b'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P2' } }
                    2 { @{ value = @('c');      '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P3' } }
                    default {
                        $Ex = [System.Exception]::new('{"error":{"code":"InternalServerError","message":"boom"}}')
                        $Resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::InternalServerError)
                        Add-Member -InputObject $Ex -NotePropertyName Response -NotePropertyValue $Resp
                        throw $Ex
                    }
                }
            }

            $Caught = $null
            try { Invoke-OERGraphRequest -Uri 'v1.0/groups' -All } catch { $Caught = $PSItem }

            $Caught | Should -Not -BeNullOrEmpty
            @($Caught.Exception.PartialValue) | Should -Be @('a', 'b', 'c')
            $Caught.Exception.NextLink | Should -Be 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P3'
            $Caught.Exception.PageNumber | Should -Be 3
        }
    }

    It '3b: page 1 throws -- PartialValue is an empty array (never null), NextLink is the original -Uri, PageNumber is 1' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            Mock Invoke-MgGraphRequest {
                $Ex = [System.Exception]::new('{"error":{"code":"InternalServerError","message":"boom"}}')
                $Resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::InternalServerError)
                Add-Member -InputObject $Ex -NotePropertyName Response -NotePropertyValue $Resp
                throw $Ex
            }

            $Caught = $null
            try { Invoke-OERGraphRequest -Uri 'v1.0/groups' -All } catch { $Caught = $PSItem }

            $Caught | Should -Not -BeNullOrEmpty
            # Deliberately NOT -BeNullOrEmpty: an empty array IS "empty" to that assertion, and the
            # whole point of 3b is that PartialValue is an empty ARRAY, never $null.
            ($null -eq $Caught.Exception.PartialValue) | Should -BeFalse -Because (
                'PartialValue must be an empty array, never null, when the FIRST page itself fails')
            @($Caught.Exception.PartialValue).Count | Should -Be 0
            $Caught.Exception.NextLink | Should -Be 'v1.0/groups'
            $Caught.Exception.PageNumber | Should -Be 1
        }
    }

    It '3d: a partial read never reaches the success channel -- the call throws and nothing is returned' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                $script:Page++
                if ($script:Page -eq 1) {
                    @{ value = @('a', 'b'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P2' }
                } else {
                    $Ex = [System.Exception]::new('{"error":{"code":"InternalServerError","message":"boom"}}')
                    $Resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::InternalServerError)
                    Add-Member -InputObject $Ex -NotePropertyName Response -NotePropertyValue $Resp
                    throw $Ex
                }
            }

            $Output = [System.Collections.Generic.List[object]]::new()
            $Caught = $null
            try {
                Invoke-OERGraphRequest -Uri 'v1.0/groups' -All | ForEach-Object { $Output.Add($PSItem) }
            } catch {
                $Caught = $PSItem
            }

            $Caught | Should -Not -BeNullOrEmpty
            @($Output).Count | Should -Be 0 -Because (
                'nothing may reach the success channel when a paged read fails partway through')
        }
    }

    It '3e: GraphExpectedCodeOnLaterPage also carries PartialValue, NextLink and PageNumber' {
        # Same technique as the "-All refuses to answer a partly-read enumeration" Describe above: a
        # real function override rather than Mock, because -ExpectedErrorCode drives
        # -SkipHttpErrorCheck/-StatusCodeVariable, and Set-Variable -Scope 1 is how the fixture answers
        # those out-parameters.
        InModuleScope $script:moduleName {
            try {
                function Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
                        [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
                    $Pages.Add(1)
                    if ($Pages.Count -eq 1) {
                        Set-Variable -Name $StatusCodeVariable -Value 200 -Scope 1
                        return @{ value = @('a', 'b', 'c'); '@odata.nextLink' = 'https://graph.microsoft.com/beta/x?skip=3' }
                    }
                    Set-Variable -Name $StatusCodeVariable -Value 400 -Scope 1
                    return ('{"error":{"code":"ResourceTypeNotSupported","message":"nope"}}' |
                            ConvertFrom-Json -AsHashtable)
                }
                $Pages = [System.Collections.Generic.List[int]]::new()

                $Thrown = $null
                try { Invoke-OERGraphRequest -Uri 'beta/x' -All -ExpectedErrorCode 'ResourceTypeNotSupported' }
                catch { $Thrown = $PSItem }

                $Thrown | Should -Not -BeNullOrEmpty
                @($Thrown.Exception.PartialValue) | Should -Be @('a', 'b', 'c')
                $Thrown.Exception.NextLink | Should -Be 'https://graph.microsoft.com/beta/x?skip=3'
                $Thrown.Exception.PageNumber | Should -Be 2
            } finally {
                Remove-Item 'function:Invoke-MgGraphRequest'
            }
        }
    }

    It '3f: a successful multi-page read is unchanged -- no members attached anywhere, items returned in order' {
        InModuleScope $script:moduleName {
            $script:Page = 0
            Mock Invoke-MgGraphRequest {
                $script:Page++
                switch ($script:Page) {
                    1 { @{ value = @('a', 'b'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P2' } }
                    2 { @{ value = @('c');      '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P3' } }
                    default { @{ value = @('d') } }
                }
            }

            $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All

            @($Result.value) | Should -Be @('a', 'b', 'c', 'd')
            # The success path returns a plain hashtable, never an ErrorRecord/Exception, so there is
            # nothing for PartialValue/NextLink/PageNumber to attach TO. Pinning the negative case
            # anyway: a future change that started decorating the SUCCESS path too would be caught
            # here.
            @($Result.Keys) | Should -Not -Contain 'PartialValue'
            @($Result.Keys) | Should -Not -Contain 'NextLink'
            @($Result.Keys) | Should -Not -Contain 'PageNumber'
        }
    }
}

Describe 'Invoke-OERGraphRequest -All -- a 401 arriving on a LATER page (issues #75 and #73 composed)' {
    # The two fixes meet here and nowhere else in the suite. The #75 Describe above proves the status
    # read against a real Kiota ApiException, but only on a single-page call; the #73 Describe above
    # proves the partial-read facts, but it sets $script:_OERAuthState = $null so the refresh branch
    # can never run inside it. Neither one exercises the composition -- a 401 on page 3 of an -All
    # walk -- which is precisely where the two interact: Invoke-GraphSingle's refresh-and-retry
    # re-issues THAT PAGE's own URI, so a successful refresh must resume the walk from page 3's next
    # link (not restart at the original -Uri, and not skip page 3), while a refresh that FAILS must
    # leave the paging loop's catch to attach PartialValue/NextLink/PageNumber for page 3.
    #
    # The 401 is a REAL Microsoft.Kiota.Abstractions.ApiException, built the same way the #75
    # Describe builds one, with its own BeforeAll and its own factory (that Describe's BeforeAll
    # scope is not visible here). A [pscustomobject] stand-in would prove nothing: the whole point of
    # #75 is that this shape has no .Response member to read a status off, so the message text below
    # deliberately matches NONE of the four token-rejected regex patterns
    # ('InvalidAuthenticationToken|CompactToken|token is expired|Lifetime validation failed'). The
    # status walk is then the only thing that can recognize it as a 401.
    BeforeAll {
        $ModuleBase = (Get-Module Microsoft.Graph.Authentication | Select-Object -First 1).ModuleBase
        if (-not $ModuleBase) {
            $ModuleBase = (Get-Module Microsoft.Graph.Authentication -ListAvailable |
                Sort-Object Version -Descending | Select-Object -First 1).ModuleBase
        }
        $script:LaterPageKiotaDll = $null
        if ($ModuleBase) {
            $DllSearch = @{
                LiteralPath = $ModuleBase
                Recurse     = $true
                File        = $true
                Filter      = 'Microsoft.Kiota.Abstractions.dll'
                ErrorAction = 'SilentlyContinue'
            }
            $script:LaterPageKiotaDll = Get-ChildItem @DllSearch | Select-Object -First 1
        }
        $script:LaterPageApiExceptionType = $null
        if ($script:LaterPageKiotaDll) {
            $script:LaterPageApiExceptionType = [System.Reflection.Assembly]::LoadFrom($script:LaterPageKiotaDll.FullName).
                GetType('Microsoft.Kiota.Abstractions.ApiException')
        }

        function New-KiotaLaterPage401 {
            param(
                [Parameter(Mandatory)]
                [string]$Message,
                [int]$StatusCode = 401
            )
            $Api = [Activator]::CreateInstance($script:LaterPageApiExceptionType, @($Message))
            if ($StatusCode) { $Api.ResponseStatusCode = $StatusCode }
            # AggregateException(ApiException(...)) -- the shape Kiota's own RetryHandler throws on
            # exhaustion, and the shape #75 was filed against.
            return [System.AggregateException]::new($Message, [System.Exception[]]@([System.Exception]$Api))
        }

        # No wording from the four token-rejected regex patterns appears in this text on purpose.
        $script:LaterPage401Message = 'HTTP request failed with status code: Unauthorized.' +
            '{"error":{"code":"InvalidToken","message":"The presented access token is not from a trusted issuer."}}'
    }

    It '5a: pins the ApiException member contract these two tests are written against' {
        # Non-vacuity first: a failed DLL/type lookup is a failure, not a skip -- a skip would make
        # both tests below prove nothing at all.
        $script:LaterPageApiExceptionType | Should -Not -BeNullOrEmpty -Because (
            'Microsoft.Kiota.Abstractions.dll must be resolvable from the installed ' +
            'Microsoft.Graph.Authentication module; without it neither test below proves anything')
        $Names = $script:LaterPageApiExceptionType.GetProperties().Name
        $Names | Should -Contain 'ResponseStatusCode'
        $Names | Should -Not -Contain 'Response'
    }

    It '5b: page 3 answers 401, the refresh succeeds, and the walk resumes from page 3 own next link with every item in order' {
        $Rejected = New-KiotaLaterPage401 -Message $script:LaterPage401Message

        InModuleScope $script:moduleName -Parameters @{ Rejected = $Rejected } {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null }
            $script:Rejected = $Rejected
            $script:P2 = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P2'
            $script:P3 = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P3'
            $script:P4 = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P4'
            Mock Initialize-OERAuth { }
            $script:Uris = [System.Collections.Generic.List[string]]::new()
            $script:Call = 0
            Mock Invoke-MgGraphRequest {
                param($Uri)
                $script:Uris.Add([string]$Uri)
                $script:Call++
                switch ($script:Call) {
                    1 { @{ value = @('a', 'b'); '@odata.nextLink' = $script:P2 } }
                    2 { @{ value = @('c');      '@odata.nextLink' = $script:P3 } }
                    3 { throw $script:Rejected }
                    4 { @{ value = @('d');      '@odata.nextLink' = $script:P4 } }
                    default { @{ value = @('e') } }
                }
            }

            $Result = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All

            # The walk completes with every item from every page, in order: nothing was dropped by
            # the failed page and nothing was re-read into a duplicate.
            @($Result.value) | Should -Be @('a', 'b', 'c', 'd', 'e')
            # RESUMED, not restarted: the retry after the refresh re-issues page 3's OWN next link,
            # and page 4 follows from page 3's response.
            $script:Uris.Count | Should -Be 5
            $script:Uris[0] | Should -Be 'v1.0/groups'
            $script:Uris[1] | Should -Be $script:P2
            $script:Uris[2] | Should -Be $script:P3
            $script:Uris[3] | Should -Be $script:P3 -Because (
                'the refresh retry must re-issue the FAILING page, not restart the walk at the original -Uri')
            $script:Uris[4] | Should -Be $script:P4
            # -Exactly on both: -Times N alone is at-least semantics, so a regression that refreshed
            # once per page, or looped, would still pass without it.
            Should -Invoke Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh }
            Should -Invoke Invoke-MgGraphRequest -Times 5 -Exactly
        }
    }

    It '5c: page 3 answers 401 and the refresh FAILS -- the error still carries PartialValue, NextLink and PageNumber for page 3' {
        $Rejected = New-KiotaLaterPage401 -Message $script:LaterPage401Message

        InModuleScope $script:moduleName -Parameters @{ Rejected = $Rejected } {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null }
            $script:Rejected = $Rejected
            $script:P2 = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P2'
            $script:P3 = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=P3'
            # Initialize-OERAuth is called UNGUARDED on the refresh path, so its throw propagates out
            # of Invoke-GraphSingle and into the paging loop's own catch -- the catch that attaches
            # the three facts. This is the composition's failure half.
            Mock Initialize-OERAuth { throw [System.Exception]::new('AADSTS50076: refresh failed.') }
            $script:Call = 0
            Mock Invoke-MgGraphRequest {
                $script:Call++
                switch ($script:Call) {
                    1 { @{ value = @('a', 'b'); '@odata.nextLink' = $script:P2 } }
                    2 { @{ value = @('c');      '@odata.nextLink' = $script:P3 } }
                    default { throw $script:Rejected }
                }
            }

            $Caught = $null
            try { Invoke-OERGraphRequest -Uri 'v1.0/groups' -All } catch { $Caught = $PSItem }

            $Caught | Should -Not -BeNullOrEmpty
            # Read off the EXCEPTION, never the ErrorRecord: a note property attached to an
            # ErrorRecord does not survive a throw (docs/development/rationale.md#graph-wrapper).
            @($Caught.Exception.PartialValue) | Should -Be @('a', 'b', 'c')
            $Caught.Exception.NextLink | Should -Be $script:P3
            $Caught.Exception.PageNumber | Should -Be 3
            Should -Invoke Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh }
            Should -Invoke Invoke-MgGraphRequest -Times 3 -Exactly
        }
    }
}

Describe 'Invoke-OERGraphRequest Graph SDK session gate (A18)' {
    BeforeAll {
        # The session the module connected, and another Connect-MgGraph's: a certificate sign-in as
        # another app, in another tenant.
        $script:GateOwnContext = [pscustomobject]@{
            AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
            ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
            Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
        }
        $script:GateForeignContext = [pscustomobject]@{
            AuthType = 'AppOnly'; TokenCredentialType = 'ClientCertificate'
            ClientId = '55555555-5555-5555-5555-555555555555'; TenantId = '66666666-6666-6666-6666-666666666666'
            Account = $null; AppName = 'another-app'; Environment = 'Global'; Scopes = @()
        }

        # A state Initialize-OERAuth would have built: it carries the fingerprint of the module's own
        # session. Interactive, since an app-only state never reaches Initialize-OERAuth on a 401.
        function script:Set-TrackedGateState {
            InModuleScope $script:moduleName -Parameters @{ C = $script:GateOwnContext } {
                param($C)
                $script:_OERAuthState = @{
                    TenantId                = '44444444-4444-4444-4444-444444444444'
                    AuthMethod              = 'Interactive'
                    ClientId                = ''
                    Environment             = 'Global'
                    GraphTokenExpiry        = [DateTime]::UtcNow.AddHours(1)
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                }
            }
        }
    }

    BeforeEach {
        $script:GateCurrent = $script:GateOwnContext
        Mock -ModuleName $script:moduleName Get-MgContext { $script:GateCurrent }
    }

    AfterEach {
        InModuleScope $script:moduleName { $script:_OERAuthState = $null }
    }

    It 'G1: sends a call under the session the module connected, reading the session once' {
        Set-TrackedGateState
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }

        InModuleScope $script:moduleName { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' }

        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
        Should -Invoke -ModuleName $script:moduleName Get-MgContext -Times 1 -Exactly
    }

    It 'G2: reads the session once per page under -All' {
        Set-TrackedGateState
        $script:GatePage = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:GatePage++
            if ($script:GatePage -eq 1) {
                return @{ value = @('a'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=x' }
            }
            @{ value = @('b') }
        }

        $Result = InModuleScope $script:moduleName { Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' -All }

        @($Result.value) | Should -Be @('a', 'b')
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 2 -Exactly
        Should -Invoke -ModuleName $script:moduleName Get-MgContext -Times 2 -Exactly
    }

    It 'G3: refuses a call under another session with GraphSessionChanged, sending nothing' {
        Set-TrackedGateState
        $script:GateCurrent = $script:GateForeignContext
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }

        $Caught = InModuleScope $script:moduleName {
            $Caught = $null
            try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
            $Caught
        }

        $Caught | Should -Not -BeNullOrEmpty
        $Caught.FullyQualifiedErrorId | Should -BeLike 'GraphSessionChanged*'
        $Caught.CategoryInfo.Category | Should -Be 'AuthenticationError'
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 0
    }

    It 'G4: compares nothing for a state Initialize-OERAuth did not build, and sends the call' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'; ClientId = '' }
        }
        # Even another session in the process: an untracked state is not compared at all.
        $script:GateCurrent = $script:GateForeignContext
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }

        InModuleScope $script:moduleName { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' }

        Should -Invoke -ModuleName $script:moduleName Get-MgContext -Times 0
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'G5: refuses the token-rejected retry when the session changed during the refresh' {
        Set-TrackedGateState
        $script:GateAttempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:GateAttempt++
            if ($script:GateAttempt -eq 1) { throw [System.Exception]::new('InvalidAuthenticationToken: token is expired') }
            @{ value = @('after-refresh') }
        }
        # Another Connect-MgGraph replaces the session while the module re-authenticates.
        Mock -ModuleName $script:moduleName Initialize-OERAuth { $script:GateCurrent = $script:GateForeignContext }

        $Caught = InModuleScope $script:moduleName {
            $Caught = $null
            try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
            $Caught
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'GraphSessionChanged*'
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'G5b: refuses the claims-challenge retry when the session changed during the step-up' {
        Set-TrackedGateState
        $script:GateAttempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:GateAttempt++
            if ($script:GateAttempt -eq 1) { throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"') }
            @{ value = @('after-stepup') }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth { $script:GateCurrent = $script:GateForeignContext }

        $Caught = InModuleScope $script:moduleName {
            $Caught = $null
            try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
            $Caught
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'GraphSessionChanged*'
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ClaimsChallenge }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'G6: refuses before any Graph call when a plain call carries on past Initialize-OERAuth''s refusal' {
        # The hit list is shared by the whole file, so each runspace test counts its own delta.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'ClientCertificate'
                    ClientId = '33333333-3333-3333-3333-333333333333'; Environment = 'Global'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                }
            } $Own
            # Another Connect-MgGraph's session, as Get-MgContext would now return it. A global
            # function outranks the cmdlet for the module's unqualified call, as the tripwire's do.
            function global:Get-MgContext {
                [pscustomobject]@{
                    AuthType = 'AppOnly'; TokenCredentialType = 'ClientCertificate'
                    ClientId = '55555555-5555-5555-5555-555555555555'; TenantId = '66666666-6666-6666-6666-666666666666'
                    Account = $null; AppName = 'another-app'; Environment = 'Global'; Scopes = @()
                }
            }
            Get-OERGroup -Group 'oer-s84b-gate-probe'
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        ($R.Errors -join "`n") | Should -Match 'has changed since Omnicit\.EntraRBAC connected it'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no Graph request may leave under another session'
    }

    It 'G6b: an interactive state is refused by Initialize-OERAuth itself, before any token call, under -ErrorAction SilentlyContinue' {
        # G6's app-only state would also be stopped by AppOnlySessionCredentialUnavailable if the
        # refusal were ever continued past. An interactive state needs no credential material, so a
        # continued Initialize-OERAuth would reach Get-AzToken or Connect-MgGraph -- the tripwire.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                    ClientId = ''; Environment = 'Global'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                }
            } $Own
            function global:Get-MgContext {
                [pscustomobject]@{
                    AuthType = 'AppOnly'; TokenCredentialType = 'ClientCertificate'
                    ClientId = '55555555-5555-5555-5555-555555555555'; TenantId = '66666666-6666-6666-6666-666666666666'
                    Account = $null; AppName = 'another-app'; Environment = 'Global'; Scopes = @()
                }
            }
            Get-OERGroup -Group 'oer-s84b-gate-probe' -ErrorAction SilentlyContinue
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no token call and no Graph request may leave under another session'
    }

    It 'G7: refuses before any Graph call when the wrapper runs under -ErrorAction SilentlyContinue' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'ClientCertificate'
                    ClientId = '33333333-3333-3333-3333-333333333333'; Environment = 'Global'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                }
            } $Own
            function global:Get-MgContext {
                [pscustomobject]@{
                    AuthType = 'AppOnly'; TokenCredentialType = 'ClientCertificate'
                    ClientId = '55555555-5555-5555-5555-555555555555'; TenantId = '66666666-6666-6666-6666-666666666666'
                    Account = $null; AppName = 'another-app'; Environment = 'Global'; Scopes = @()
                }
            }
            # Under SilentlyContinue, with no try up the call stack, a function carries on past its
            # own throw: only the gate's return keeps the request from going out.
            & (Get-Module Omnicit.EntraRBAC) { Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' -ErrorAction SilentlyContinue }
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no Graph request may leave under another session'
    }

    It 'G8: a session that changes between pages ends the paged read with GraphSessionChanged, keeping the pages already read' {
        Set-TrackedGateState
        $script:GatePage = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            # Page 1 is answered; another Connect-MgGraph then replaces the session before page 2.
            # Only page 1 links on: with the loop-head gate lost, page 2 ends the walk and the test
            # fails on the missing refusal instead of paging forever.
            $script:GatePage++
            $script:GateCurrent = $script:GateForeignContext
            if ($script:GatePage -eq 1) {
                return @{ value = @('p1a', 'p1b'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=x' }
            }
            @{ value = @('p2a') }
        }

        $Caught = InModuleScope $script:moduleName {
            $Caught = $null
            try { $null = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All } catch { $Caught = $PSItem }
            $Caught
        }

        $Caught | Should -Not -BeNullOrEmpty
        $Caught.FullyQualifiedErrorId | Should -BeLike 'GraphSessionChanged*'
        @($Caught.Exception.PartialValue) | Should -Be @('p1a', 'p1b')
        $Caught.Exception.PageNumber | Should -Be 2
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'G9: a paged read refused partway through ends, outside any try, under -ErrorAction SilentlyContinue' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                    ClientId = ''; Environment = 'Global'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                }
            } $Own
            $global:OERGateStubCalls = 0
            $global:OERGateContextCalls = 0
            $global:OERGateSessionSwapped = $false
            # The module's own session until page 1 has been answered, then another Connect-MgGraph's.
            # The hang guard: exit is not governed by an error preference, so a loop that never ends
            # stops here and the script never reaches its last line.
            function global:Get-MgContext {
                $global:OERGateContextCalls++
                if ($global:OERGateContextCalls -gt 10) { exit }
                if (-not $global:OERGateSessionSwapped) {
                    return [pscustomobject]@{
                        AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                        ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                        Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
                    }
                }
                [pscustomobject]@{
                    AuthType = 'AppOnly'; TokenCredentialType = 'ClientCertificate'
                    ClientId = '55555555-5555-5555-5555-555555555555'; TenantId = '66666666-6666-6666-6666-666666666666'
                    Account = $null; AppName = 'another-app'; Environment = 'Global'; Scopes = @()
                }
            }
            # A MODULE-scope stub answers page 1, so the request never reaches the tripwire's global
            # function. It is removed again below, before the runspace check reads the module scope.
            # Only page 1 links on, and the stub has a hang guard of its own (exit past five calls):
            # with the loop-head gate lost, Get-MgContext is never called again, so its guard would
            # never fire.
            & (Get-Module Omnicit.EntraRBAC) {
                function script:Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Body)
                    $global:OERGateStubCalls++
                    if ($global:OERGateStubCalls -gt 5) { exit }
                    $global:OERGateSessionSwapped = $true
                    if ($global:OERGateStubCalls -eq 1) {
                        return @{ value = @('p1a', 'p1b'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=x' }
                    }
                    @{ value = @('p2a') }
                }
            }
            $Result = & (Get-Module Omnicit.EntraRBAC) { Invoke-OERGraphRequest -Uri 'v1.0/groups' -All -ErrorAction SilentlyContinue }
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) { Remove-Item -Path function:Invoke-MgGraphRequest }
            $Resolved = & (Get-Module Omnicit.EntraRBAC) { Get-Command -Name Invoke-MgGraphRequest -CommandType Function -ErrorAction Ignore }
            'TRIPWIRE RESTORED: {0}' -f ([bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE'))
            'RESULT IS NULL: {0}' -f ($null -eq $Result)
            'STUB CALLS: {0}' -f $global:OERGateStubCalls
            'CONTEXT CALLS: {0}' -f $global:OERGateContextCalls
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'STUB CALLS: 1'
        # Nothing on the success channel: a partial collection must never read as a complete one.
        $R.Output | Should -Contain 'RESULT IS NULL: True'
        $ContextCalls = [int](@($R.Output | Where-Object { "$_" -like 'CONTEXT CALLS: *' })[0] -replace '^CONTEXT CALLS: ', '')
        $ContextCalls | Should -BeLessOrEqual 3
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no Graph request may leave under another session'
    }
}

Describe 'Initialize-OERAuth refusal leaves no ARM token for another tenant (A18, R20)' {
    It 'G10: an Azure cmdlet naming another tenant, outside any try, sends no request with the cached token of the module''s own tenant' {
        # The final review's probe shape. The refusal at the cmdlet's entry ends Initialize-OERAuth and
        # the cmdlet carries on to its ARM calls, which send whatever ARM token the state holds.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            # Tenant A's session, with a cached ARM token for tenant A. Interactive, so an ARM 401 takes
            # the forced-refresh path through Initialize-OERAuth, not the app-only refusal.
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                    ClientId = ''; Environment = 'Global'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                    ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-tenant-A' -AsPlainText -Force
                    ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    ArmResourceUrl = 'https://management.azure.com/'
                    ArmTokenTenantId = '44444444-4444-4444-4444-444444444444'
                }
            } $Own
            function global:Get-MgContext {
                [pscustomobject]@{
                    AuthType = 'AppOnly'; TokenCredentialType = 'ClientCertificate'
                    ClientId = '55555555-5555-5555-5555-555555555555'; TenantId = '66666666-6666-6666-6666-666666666666'
                    Account = $null; AppName = 'another-app'; Environment = 'Global'; Scopes = @()
                }
            }
            $global:OERArmStubCalls = 0
            $global:OERArmStubTenantACalls = 0
            # A MODULE-scope stub answers the ARM transport's request, so it never reaches the
            # tripwire's global function. It records only WHETHER the bearer is tenant A's, never the
            # header itself, and answers 401. The hang guard: exit past five calls. It is removed again
            # below, before the runspace check reads the module scope.
            & (Get-Module Omnicit.EntraRBAC) {
                function script:Invoke-WebRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Headers, [switch]$SkipHttpErrorCheck, $Body, $ContentType, $MaximumRedirection)
                    $global:OERArmStubCalls++
                    if ($global:OERArmStubCalls -gt 5) { exit }
                    if ([string]$Headers['Authorization'] -like '*tenant-A*') { $global:OERArmStubTenantACalls++ }
                    [pscustomobject]@{ StatusCode = 401; Content = '{}'; Headers = @{} }
                }
            }
            # A plain call, as at a prompt: no try anywhere up the stack.
            Get-OERSubscription -TenantId '77777777-7777-7777-7777-777777777777'
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) { Remove-Item -Path function:Invoke-WebRequest }
            $Resolved = & (Get-Module Omnicit.EntraRBAC) { Get-Command -Name Invoke-WebRequest -CommandType Function -ErrorAction Ignore }
            'TRIPWIRE RESTORED: {0}' -f ([bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE'))
            'ARM CALLS: {0}' -f $global:OERArmStubCalls
            'ARM CALLS WITH THE TENANT A TOKEN: {0}' -f $global:OERArmStubTenantACalls
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'ARM CALLS WITH THE TENANT A TOKEN: 0'
        ($R.Errors -join "`n") | Should -Match 'has changed since Omnicit\.EntraRBAC connected it'
        # A Get-AzToken hit would be a sign-in for the other tenant over the changed session.
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no token call and no request may leave over the refusal'
    }
}

Describe 'Invoke-OERGraphRequest sign-in latch gate (A19)' {
    # A command whose sign-in was refused carries on past the refusal when no try is active up the
    # call stack. Initialize-OERAuth therefore latches the command that called it and releases it only
    # when the sign-in succeeds, and the wrapper refuses every request made while a latched command is
    # on the call stack. These tests latch a command the way Initialize-OERAuth does, through a
    # stand-in function that calls Lock-OERSignIn: the frame it latches is the command that called the
    # stand-in.
    BeforeAll {
        $script:LatchOwnContext = [pscustomobject]@{
            AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
            ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
            Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
        }
        $script:LatchForeignContext = [pscustomobject]@{
            AuthType = 'AppOnly'; TokenCredentialType = 'ClientCertificate'
            ClientId = '55555555-5555-5555-5555-555555555555'; TenantId = '66666666-6666-6666-6666-666666666666'
            Account = $null; AppName = 'another-app'; Environment = 'Global'; Scopes = @()
        }

        # A state Initialize-OERAuth would have built, carrying the fingerprint of the module's own
        # session. Interactive, so a 401 or a claims challenge reaches Initialize-OERAuth.
        function script:Set-TrackedLatchState {
            InModuleScope $script:moduleName -Parameters @{ C = $script:LatchOwnContext } {
                param($C)
                $script:_OERAuthState = @{
                    TenantId                = '44444444-4444-4444-4444-444444444444'
                    AuthMethod              = 'Interactive'
                    ClientId                = ''
                    Environment             = 'Global'
                    GraphTokenExpiry        = [DateTime]::UtcNow.AddHours(1)
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                }
            }
        }

        # Latches the innermost frame of the named command on the current call stack, as
        # Lock-OERSignIn latches the command that called Initialize-OERAuth. A refresh whose sign-in is
        # refused inside the wrapper latches the wrapper's nested Invoke-GraphSingle, the immediate
        # caller of Initialize-OERAuth there (Ruling R5). A Pester mock body runs several frames further
        # in than that caller, so a mock of Initialize-OERAuth cannot call Lock-OERSignIn itself.
        function script:Lock-NamedFrame {
            param([Parameter(Mandatory)][string]$Name)
            $Frame = @(Get-PSCallStack | Where-Object { $null -ne $_.InvocationInfo -and $_.InvocationInfo.MyCommand.Name -eq $Name })[0]
            if ($null -eq $Frame) { throw "Lock-NamedFrame: no frame of '$Name' is on the call stack." }
            & (Get-Module $script:moduleName) {
                param($Invocation)
                if ($null -eq $script:_OERSignInLatch) {
                    $script:_OERSignInLatch = [System.Runtime.CompilerServices.ConditionalWeakTable[object, object]]::new()
                }
                $script:_OERSignInLatch.AddOrUpdate($Invocation, $true)
            } $Frame.InvocationInfo
        }
    }

    BeforeEach {
        $script:LatchCurrent = $script:LatchOwnContext
        Mock -ModuleName $script:moduleName Get-MgContext { $script:LatchCurrent }
    }

    AfterEach {
        InModuleScope $script:moduleName { $script:_OERAuthState = $null }
    }

    It 'L1: refuses a call made for a latched command with SignInRefused, sending nothing' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }

        $Caught = InModuleScope $script:moduleName {
            function Initialize-StandIn { $null = Lock-OERSignIn }
            function Invoke-RefusedCommand {
                [CmdletBinding()]
                param()
                Initialize-StandIn
                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-RefusedCommand
        }

        $Caught | Should -Not -BeNullOrEmpty
        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInRefused*'
        $Caught.CategoryInfo.Category | Should -Be 'AuthenticationError'
        $Caught.TargetObject | Should -BeExactly 'Invoke-RefusedCommand'
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 0
    }

    It 'L2: refuses a call a latched command makes through a nested command whose own sign-in succeeded' {
        # A latched command on the call stack refuses a call made through a command whose own latch
        # was released (Ruling R1). Since BL-74 a sign-in under a refused command is refused before it
        # is made, so this is now the pipeline shape -- a downstream command whose begin block signed
        # in before the refused command's process block runs inside that command's output -- and
        # defence in depth for a nested call.
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }

        $Caught = InModuleScope $script:moduleName {
            function Initialize-StandIn { Lock-OERSignIn }
            function Invoke-NestedCommand {
                [CmdletBinding()]
                param()
                $Own = Initialize-StandIn
                Unlock-OERSignIn -Invocation $Own
                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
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
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 0
    }

    It 'L3: sends the call when the latch table was never created' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @('sent') } }

        $Result = InModuleScope $script:moduleName {
            Remove-Variable -Scope Script -Name _OERSignInLatch -ErrorAction Ignore
            Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups'
        }

        @($Result.value) | Should -Be @('sent')
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'L4: sends the call when the table holds only a command that is not on the call stack' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @('sent') } }

        $R = InModuleScope $script:moduleName {
            function Initialize-StandIn { Lock-OERSignIn }
            function Invoke-RefusedCommand {
                [CmdletBinding()]
                param()
                Initialize-StandIn
            }
            function Invoke-LaterCommand {
                [CmdletBinding()]
                param()
                Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups'
            }
            # Held here, so the weak table cannot drop the entry before the call below.
            $Other = Invoke-RefusedCommand
            $Value = $null
            $Held = $script:_OERSignInLatch.TryGetValue($Other, [ref]$Value)
            @{ Held = $Held; Result = (Invoke-LaterCommand) }
        }

        # Not vacuous: the table holds the other command while the later one sends.
        $R.Held | Should -BeTrue
        @($R.Result.value) | Should -Be @('sent')
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'L5: refuses the token-rejected retry when the refresh leaves the wrapper latched' {
        Set-TrackedLatchState
        $script:LatchAttempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:LatchAttempt++
            if ($script:LatchAttempt -eq 1) { throw [System.Exception]::new('InvalidAuthenticationToken: token is expired') }
            @{ value = @('after-refresh') }
        }
        # The refresh's sign-in is refused: Initialize-OERAuth latches its caller, and that caller
        # carries on past the refusal when no try is active up the call stack.
        Mock -ModuleName $script:moduleName Initialize-OERAuth { Lock-NamedFrame -Name 'Invoke-GraphSingle' }

        $Caught = InModuleScope $script:moduleName {
            $Caught = $null
            try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
            $Caught
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInRefused*'
        $Caught.TargetObject | Should -BeExactly 'Invoke-GraphSingle'
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'L6: refuses the claims-challenge retry when the step-up leaves the wrapper latched' {
        Set-TrackedLatchState
        $script:LatchAttempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:LatchAttempt++
            if ($script:LatchAttempt -eq 1) { throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"') }
            @{ value = @('after-stepup') }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth { Lock-NamedFrame -Name 'Invoke-GraphSingle' }

        $Caught = InModuleScope $script:moduleName {
            $Caught = $null
            try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
            $Caught
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInRefused*'
        $Caught.TargetObject | Should -BeExactly 'Invoke-GraphSingle'
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ClaimsChallenge }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'L7: reports a changed session as GraphSessionChanged when the command is latched as well' {
        Set-TrackedLatchState
        $script:LatchCurrent = $script:LatchForeignContext
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }

        $Caught = InModuleScope $script:moduleName {
            function Initialize-StandIn { $null = Lock-OERSignIn }
            function Invoke-RefusedCommand {
                [CmdletBinding()]
                param()
                Initialize-StandIn
                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-RefusedCommand
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'GraphSessionChanged*'
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 0
    }

    It 'L7b: reports a session changed during the refresh as GraphSessionChanged when the refresh also latched the wrapper' {
        Set-TrackedLatchState
        $script:LatchAttempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:LatchAttempt++
            if ($script:LatchAttempt -eq 1) { throw [System.Exception]::new('InvalidAuthenticationToken: token is expired') }
            @{ value = @('after-refresh') }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth {
            $script:LatchCurrent = $script:LatchForeignContext
            Lock-NamedFrame -Name 'Invoke-GraphSingle'
        }

        $Caught = InModuleScope $script:moduleName {
            $Caught = $null
            try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
            $Caught
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'GraphSessionChanged*'
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'L7c: reports a session changed during the step-up as GraphSessionChanged when the step-up also latched the wrapper' {
        Set-TrackedLatchState
        $script:LatchAttempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:LatchAttempt++
            if ($script:LatchAttempt -eq 1) { throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"') }
            @{ value = @('after-stepup') }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth {
            $script:LatchCurrent = $script:LatchForeignContext
            Lock-NamedFrame -Name 'Invoke-GraphSingle'
        }

        $Caught = InModuleScope $script:moduleName {
            $Caught = $null
            try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
            $Caught
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'GraphSessionChanged*'
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ClaimsChallenge }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'L8: refuses before any Graph call, outside any try, when a latched command runs the wrapper under -ErrorAction SilentlyContinue' {
        # The hit list is shared by the whole file, so each runspace test counts its own delta.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            # Under SilentlyContinue, with no try up the call stack, a function carries on past its own
            # throw: only the gate's return keeps the request from going out. No stub answers it, so a
            # request that went out would reach the tripwire.
            $Result = & (Get-Module Omnicit.EntraRBAC) {
                function Initialize-StandIn { $null = Lock-OERSignIn }
                function Invoke-RefusedCommand {
                    [CmdletBinding()]
                    param()
                    Initialize-StandIn
                    Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' -ErrorAction SilentlyContinue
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
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no Graph request may leave for a command whose sign-in was refused'
    }

    It 'L9: refuses the token-rejected retry, outside any try, when the refresh''s own sign-in fails, under -ErrorAction SilentlyContinue' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            # An interactive state: a 401 takes the forced refresh through the real Initialize-OERAuth,
            # which latches its caller -- the wrapper's own Invoke-GraphSingle -- before the token call.
            & (Get-Module Omnicit.EntraRBAC) {
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                    ClientId = ''; Environment = 'Global'; GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                }
            }
            $global:OERLatchGraphCalls = 0
            $global:OERLatchTokenCalls = 0
            # MODULE-scope stubs, so neither call reaches the tripwire's global function; both are
            # removed again below, before the runspace check reads the module scope. The first request
            # is rejected as an expired token, and a retry would be answered. The token call fails, so
            # the refresh's sign-in is refused. Hang guards: exit past five calls.
            & (Get-Module Omnicit.EntraRBAC) {
                function script:Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Body)
                    $global:OERLatchGraphCalls++
                    if ($global:OERLatchGraphCalls -gt 5) { exit }
                    if ($global:OERLatchGraphCalls -eq 1) { throw [System.Exception]::new('InvalidAuthenticationToken: token is expired') }
                    @{ value = @('after-refresh') }
                }
                function script:Get-AzToken {
                    $global:OERLatchTokenCalls++
                    if ($global:OERLatchTokenCalls -gt 5) { exit }
                    throw [System.Exception]::new('AADSTS50076: interaction required.')
                }
            }
            $Result = & (Get-Module Omnicit.EntraRBAC) { Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' -ErrorAction SilentlyContinue }
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) {
                Remove-Item -Path function:Invoke-MgGraphRequest
                Remove-Item -Path function:Get-AzToken
            }
            $Restored = foreach ($Name in 'Invoke-MgGraphRequest', 'Get-AzToken') {
                $Resolved = & (Get-Module Omnicit.EntraRBAC) { param($N) Get-Command -Name $N -CommandType Function -ErrorAction Ignore } $Name
                [bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE')
            }
            'TRIPWIRE RESTORED: {0}' -f (@($Restored) -notcontains $false)
            'RESULT IS NULL: {0}' -f ($null -eq $Result)
            'GRAPH CALLS: {0}' -f $global:OERLatchGraphCalls
            'TOKEN CALLS: {0}' -f $global:OERLatchTokenCalls
            'ERROR IDS: {0}' -f ((@($Error) | ForEach-Object { [string]$_.FullyQualifiedErrorId }) -join ' | ')
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'TOKEN CALLS: 1'
        # One request, the rejected one: the retry after the refused refresh never goes out.
        $R.Output | Should -Contain 'GRAPH CALLS: 1'
        $R.Output | Should -Contain 'RESULT IS NULL: True'
        $Ids = @($R.Output | Where-Object { "$_" -like 'ERROR IDS: *' })[0]
        $Ids | Should -Match 'GraphTokenAcquisitionFailed'
        $Ids | Should -Match 'SignInRefused'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no request may leave over a refused refresh'
    }

    It 'L10: refuses the claims-challenge retry, outside any try, when the step-up''s own sign-in fails, under -ErrorAction SilentlyContinue' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            & (Get-Module Omnicit.EntraRBAC) {
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                    ClientId = ''; Environment = 'Global'; GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                }
            }
            $global:OERLatchGraphCalls = 0
            $global:OERLatchTokenCalls = 0
            # As in L9, but the first request answers a claims challenge, so the step-up runs the real
            # Initialize-OERAuth with -ClaimsChallenge. Hang guards: exit past five calls.
            & (Get-Module Omnicit.EntraRBAC) {
                function script:Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Body)
                    $global:OERLatchGraphCalls++
                    if ($global:OERLatchGraphCalls -gt 5) { exit }
                    if ($global:OERLatchGraphCalls -eq 1) { throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"') }
                    @{ value = @('after-stepup') }
                }
                function script:Get-AzToken {
                    $global:OERLatchTokenCalls++
                    if ($global:OERLatchTokenCalls -gt 5) { exit }
                    throw [System.Exception]::new('AADSTS50076: interaction required.')
                }
            }
            $Result = & (Get-Module Omnicit.EntraRBAC) { Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' -ErrorAction SilentlyContinue }
            & (Get-Module Omnicit.EntraRBAC) {
                Remove-Item -Path function:Invoke-MgGraphRequest
                Remove-Item -Path function:Get-AzToken
            }
            $Restored = foreach ($Name in 'Invoke-MgGraphRequest', 'Get-AzToken') {
                $Resolved = & (Get-Module Omnicit.EntraRBAC) { param($N) Get-Command -Name $N -CommandType Function -ErrorAction Ignore } $Name
                [bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE')
            }
            'TRIPWIRE RESTORED: {0}' -f (@($Restored) -notcontains $false)
            'RESULT IS NULL: {0}' -f ($null -eq $Result)
            'GRAPH CALLS: {0}' -f $global:OERLatchGraphCalls
            'TOKEN CALLS: {0}' -f $global:OERLatchTokenCalls
            'ERROR IDS: {0}' -f ((@($Error) | ForEach-Object { [string]$_.FullyQualifiedErrorId }) -join ' | ')
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'TOKEN CALLS: 1'
        $R.Output | Should -Contain 'GRAPH CALLS: 1'
        $R.Output | Should -Contain 'RESULT IS NULL: True'
        $Ids = @($R.Output | Where-Object { "$_" -like 'ERROR IDS: *' })[0]
        $Ids | Should -Match 'GraphTokenAcquisitionFailed'
        $Ids | Should -Match 'SignInRefused'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no request may leave over a refused step-up'
    }
}

Describe 'Invoke-OERGraphRequest sign-in supersession gate (A20)' {
    # In a pipeline every begin block runs first, so a command's process block acts under the session a
    # later command's sign-in switched to, and both sign-ins succeeded. Initialize-OERAuth therefore
    # remembers which identity each command signed in as, and the wrapper refuses every request made
    # while a command on the call stack remembers another identity than the state carries. These tests
    # remember an identity the way Initialize-OERAuth does, from a stand-in command that calls
    # Register-OERSignInIdentity with its own invocation, and then change the state the way a later
    # sign-in would.
    BeforeAll {
        $script:SupOwnContext = [pscustomobject]@{
            AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
            ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
            Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
        }
        $script:SupForeignContext = [pscustomobject]@{
            AuthType = 'AppOnly'; TokenCredentialType = 'ClientCertificate'
            ClientId = '55555555-5555-5555-5555-555555555555'; TenantId = '66666666-6666-6666-6666-666666666666'
            Account = $null; AppName = 'another-app'; Environment = 'Global'; Scopes = @()
        }

        # What a later command's successful sign-in leaves behind: the state names another tenant.
        function script:Switch-SupersessionTenant {
            & (Get-Module $script:moduleName) { $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777' }
        }

        # Latches the innermost frame of the named command on the current call stack, as the latch
        # Describe's helper does: a refused refresh latches the wrapper's Invoke-GraphSingle, and a
        # Pester mock body runs too far in for Lock-OERSignIn to find that frame itself.
        function script:Lock-SupersessionNamedFrame {
            param([Parameter(Mandatory)][string]$Name)
            $Frame = @(Get-PSCallStack | Where-Object { $null -ne $_.InvocationInfo -and $_.InvocationInfo.MyCommand.Name -eq $Name })[0]
            if ($null -eq $Frame) { throw "Lock-SupersessionNamedFrame: no frame of '$Name' is on the call stack." }
            & (Get-Module $script:moduleName) {
                param($Invocation)
                if ($null -eq $script:_OERSignInLatch) {
                    $script:_OERSignInLatch = [System.Runtime.CompilerServices.ConditionalWeakTable[object, object]]::new()
                }
                $script:_OERSignInLatch.AddOrUpdate($Invocation, $true)
            } $Frame.InvocationInfo
        }

        # Runs one probe in a runspace with no try: a stand-in command remembers the identity of an
        # interactive state Initialize-OERAuth did not build (no session fingerprint, and the fresh
        # import holds no latch table), so only the supersession gate can refuse, and calls the wrapper
        # under -ErrorAction SilentlyContinue.
        #   -Respond is pasted into a MODULE-scope Invoke-MgGraphRequest stub, after its counter
        #     ($global:OERSupGraphCalls) and its hang guard (exit past five calls). The stub is removed
        #     again, unqualified from the module scope, before the runspace check reads the module scope.
        #   -BeforeCall runs in the stand-in after it remembered its identity and before the request.
        # Initialize-OERAuth is replaced in the module scope by a sign-in that succeeds and changes the
        # state's identity, as a step-up or refresh that switched tenants would: it latches its caller
        # (the wrapper's Invoke-GraphSingle), switches the tenant, then releases and remembers that
        # caller, exactly where the real function does. Hang guard: exit past five calls. It is not a
        # transport name, so the runspace check does not read it, and the runspace is discarded with it.
        # The records are read from $Error, cleared just before the call: SilentlyContinue keeps a
        # suppressed throw off the error stream, not out of $Error.
        function script:Invoke-SupersessionGraphProbe {
            param(
                [Parameter(Mandatory)][scriptblock]$Respond,
                [scriptblock]$BeforeCall = {}
            )
            $Text = @'
Import-Module Omnicit.EntraRBAC
& (Get-Module Omnicit.EntraRBAC) {
    $script:_OERAuthState = @{
        TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
        ClientId = ''; Environment = 'Global'; GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
    }
}
$global:OERSupGraphCalls = 0
$global:OERSupInitCalls = 0
& (Get-Module Omnicit.EntraRBAC) {
    function script:Invoke-MgGraphRequest {
        [CmdletBinding()]
        param([string]$Method, [string]$Uri, $Body)
        $global:OERSupGraphCalls++
        if ($global:OERSupGraphCalls -gt 5) { exit }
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
        Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' -ErrorAction SilentlyContinue
    }
    Invoke-SignedInCommand
})
$Records = @($Error | ForEach-Object { '{0} | {1}' -f [string]$_.FullyQualifiedErrorId, [string]$_.TargetObject })
# Unqualified, from the module scope: removes the nearest definition, which is the stub.
& (Get-Module Omnicit.EntraRBAC) { Remove-Item -Path function:Invoke-MgGraphRequest }
$Resolved = & (Get-Module Omnicit.EntraRBAC) { Get-Command -Name Invoke-MgGraphRequest -CommandType Function -ErrorAction Ignore }
'TRIPWIRE RESTORED: {0}' -f ([bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE'))
'RESULT COUNT: {0}' -f $Result.Count
'GRAPH CALLS: {0}' -f $global:OERSupGraphCalls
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
        $script:SupCurrent = $script:SupOwnContext
        Mock -ModuleName $script:moduleName Get-MgContext { $script:SupCurrent }
        # A state Initialize-OERAuth would have built, carrying the fingerprint of the module's own
        # session, so the session gate really compares. Interactive, so a 401 or a claims challenge
        # reaches Initialize-OERAuth.
        InModuleScope $script:moduleName -Parameters @{ C = $script:SupOwnContext } {
            param($C)
            $script:_OERAuthState = @{
                TenantId                = '44444444-4444-4444-4444-444444444444'
                AuthMethod              = 'Interactive'
                ClientId                = ''
                Environment             = 'Global'
                GraphTokenExpiry        = [DateTime]::UtcNow.AddHours(1)
                GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
            }
        }
    }

    AfterEach {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            Remove-Variable -Scope Script -Name _OERSignInIdentity -ErrorAction Ignore
        }
    }

    It 'S1: refuses a call made while a command runs whose remembered identity differs from the state, with SignInSuperseded, sending nothing' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }

        $Caught = InModuleScope $script:moduleName {
            function Invoke-SupersededCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                # A later command's sign-in switches the state to another tenant.
                $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-SupersededCommand
        }

        $Caught | Should -Not -BeNullOrEmpty
        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInSuperseded*'
        $Caught.CategoryInfo.Category | Should -Be 'AuthenticationError'
        $Caught.TargetObject | Should -BeExactly 'Invoke-SupersededCommand'
        $Caught.Exception.Message | Should -Match 'Run the commands as separate statements'
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 0
    }

    It 'S2: refuses a call a nested command makes, naming the outer command whose remembered identity differs' {
        # The nested command signs in again without -TenantId, inherits the switched state and
        # remembers it, so its own frame matches the state and the walk must go on past it.
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }

        $R = InModuleScope $script:moduleName {
            function Invoke-NestedCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $Value = $null
                $Held = $script:_OERSignInIdentity.TryGetValue($MyInvocation, [ref]$Value)
                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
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
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 0
    }

    It 'S3: sends the call when the identity table was never created' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @('sent') } }

        $R = InModuleScope $script:moduleName {
            Remove-Variable -Scope Script -Name _OERSignInIdentity -ErrorAction Ignore
            $Result = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups'
            @{ Result = $Result; TableExists = $null -ne $script:_OERSignInIdentity }
        }

        @($R.Result.value) | Should -Be @('sent')
        $R.TableExists | Should -BeFalse
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'S4: sends the call when the remembering command''s identity equals the state' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @('sent') } }

        $R = InModuleScope $script:moduleName {
            function Invoke-SignedInCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $Value = $null
                $Held = $script:_OERSignInIdentity.TryGetValue($MyInvocation, [ref]$Value)
                @{ Held = $Held; Result = (Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups') }
            }
            Invoke-SignedInCommand
        }

        # Not vacuous: the command remembers an identity, so it was compared.
        $R.Held | Should -BeTrue
        @($R.Result.value) | Should -Be @('sent')
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'S5: sends the call when the table holds only a command that has finished' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @('sent') } }

        $R = InModuleScope $script:moduleName {
            function Invoke-FinishedCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $MyInvocation
            }
            function Invoke-LaterCommand {
                [CmdletBinding()]
                param()
                Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups'
            }
            # Separate statements. Held here, so the weak table cannot drop the entry before the call.
            $Kept = Invoke-FinishedCommand
            $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
            $Value = $null
            $Held = $script:_OERSignInIdentity.TryGetValue($Kept, [ref]$Value)
            @{ Held = $Held; Differs = $Value -ne (Get-OERSignInIdentity); Result = (Invoke-LaterCommand) }
        }

        # Not vacuous: the table holds the finished command with an identity that differs from the
        # state, so only its absence from the call stack lets the later command send.
        $R.Held | Should -BeTrue
        $R.Differs | Should -BeTrue
        @($R.Result.value) | Should -Be @('sent')
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'S6: refuses the token-rejected retry when the refresh''s sign-in changes the state''s identity' {
        $script:SupAttempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:SupAttempt++
            if ($script:SupAttempt -eq 1) { throw [System.Exception]::new('InvalidAuthenticationToken: token is expired') }
            @{ value = @('after-refresh') }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth { Switch-SupersessionTenant }

        $Caught = InModuleScope $script:moduleName {
            function Invoke-SignedInCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-SignedInCommand
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInSuperseded*'
        $Caught.TargetObject | Should -BeExactly 'Invoke-SignedInCommand'
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh }
        # The first attempt, the rejected one: the retry never goes out.
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'S7: refuses the claims-challenge retry when the step-up''s sign-in changes the state''s identity' {
        $script:SupAttempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:SupAttempt++
            if ($script:SupAttempt -eq 1) { throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"') }
            @{ value = @('after-stepup') }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth { Switch-SupersessionTenant }

        $Caught = InModuleScope $script:moduleName {
            function Invoke-SignedInCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-SignedInCommand
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInSuperseded*'
        $Caught.TargetObject | Should -BeExactly 'Invoke-SignedInCommand'
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ClaimsChallenge }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'S8a: reports a command that is latched as well as superseded as SignInRefused' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }

        $R = InModuleScope $script:moduleName {
            function Initialize-StandIn { $null = Lock-OERSignIn }
            function Invoke-RefusedCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                Initialize-StandIn
                $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
                @{ Caught = $Caught; Supersession = Get-OERSignInSupersession }
            }
            Invoke-RefusedCommand
        }

        # Not vacuous: the supersession gate alone would refuse this command.
        $R.Supersession | Should -BeExactly 'Invoke-RefusedCommand'
        $R.Caught.FullyQualifiedErrorId | Should -BeLike 'SignInRefused*'
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 0
    }

    It 'S8b: reports a changed session as GraphSessionChanged when the command is superseded as well' {
        $script:SupCurrent = $script:SupForeignContext
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }

        $R = InModuleScope $script:moduleName {
            function Invoke-SupersededCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
                @{ Caught = $Caught; Supersession = Get-OERSignInSupersession }
            }
            Invoke-SupersededCommand
        }

        $R.Supersession | Should -BeExactly 'Invoke-SupersededCommand'
        $R.Caught.FullyQualifiedErrorId | Should -BeLike 'GraphSessionChanged*'
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 0
    }

    It 'S8c: reports a refresh that latched the wrapper and changed the identity as SignInRefused' {
        $script:SupAttempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:SupAttempt++
            if ($script:SupAttempt -eq 1) { throw [System.Exception]::new('InvalidAuthenticationToken: token is expired') }
            @{ value = @('after-refresh') }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth {
            Switch-SupersessionTenant
            Lock-SupersessionNamedFrame -Name 'Invoke-GraphSingle'
        }

        $Caught = InModuleScope $script:moduleName {
            function Invoke-SignedInCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-SignedInCommand
        }

        # The supersession gate alone would name Invoke-SignedInCommand (S6); the latch gate names the
        # latched retry's caller.
        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInRefused*'
        $Caught.TargetObject | Should -BeExactly 'Invoke-GraphSingle'
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'S8d: reports a session changed during the refresh as GraphSessionChanged when the refresh also changed the identity' {
        $script:SupAttempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:SupAttempt++
            if ($script:SupAttempt -eq 1) { throw [System.Exception]::new('InvalidAuthenticationToken: token is expired') }
            @{ value = @('after-refresh') }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth {
            Switch-SupersessionTenant
            $script:SupCurrent = $script:SupForeignContext
        }

        $Caught = InModuleScope $script:moduleName {
            function Invoke-SignedInCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-SignedInCommand
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'GraphSessionChanged*'
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ForceRefresh }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'S8e: reports a step-up that latched the wrapper and changed the identity as SignInRefused' {
        $script:SupAttempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:SupAttempt++
            if ($script:SupAttempt -eq 1) { throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"') }
            @{ value = @('after-stepup') }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth {
            Switch-SupersessionTenant
            Lock-SupersessionNamedFrame -Name 'Invoke-GraphSingle'
        }

        $Caught = InModuleScope $script:moduleName {
            function Invoke-SignedInCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-SignedInCommand
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInRefused*'
        $Caught.TargetObject | Should -BeExactly 'Invoke-GraphSingle'
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ClaimsChallenge }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'S8f: reports a session changed during the step-up as GraphSessionChanged when the step-up also changed the identity' {
        $script:SupAttempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:SupAttempt++
            if ($script:SupAttempt -eq 1) { throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"') }
            @{ value = @('after-stepup') }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth {
            Switch-SupersessionTenant
            $script:SupCurrent = $script:SupForeignContext
        }

        $Caught = InModuleScope $script:moduleName {
            function Invoke-SignedInCommand {
                [CmdletBinding()]
                param()
                Register-OERSignInIdentity -Invocation $MyInvocation
                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-SignedInCommand
        }

        $Caught.FullyQualifiedErrorId | Should -BeLike 'GraphSessionChanged*'
        Should -Invoke -ModuleName $script:moduleName Initialize-OERAuth -Times 1 -Exactly -ParameterFilter { $ClaimsChallenge }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'S9: refuses before any Graph call, outside any try, when a superseded command runs the wrapper under -ErrorAction SilentlyContinue' {
        # The hit list is shared by the whole file, so each runspace test counts its own delta.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionGraphProbe -Respond {
            @{ value = @('sent') }
        } -BeforeCall {
            # A later command's sign-in switches the state to another tenant.
            $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        # Under SilentlyContinue, with no try up the call stack, a function carries on past its own
        # throw: only the gate's return keeps the request from going out.
        $R.Output | Should -Contain 'GRAPH CALLS: 0'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        # The gate was reached: SilentlyContinue keeps the refusal off the error stream, not out of $Error.
        Get-SupersessionProbeRecord -Probe $R | Should -Be @('SignInSuperseded | Invoke-SignedInCommand')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S10: refuses the token-rejected retry, outside any try, when the refresh''s sign-in changes the identity, under -ErrorAction SilentlyContinue' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionGraphProbe -Respond {
            if ($global:OERSupGraphCalls -eq 1) { throw [System.Exception]::new('InvalidAuthenticationToken: token is expired') }
            @{ value = @('after-refresh') }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'INIT CALLS: 1'
        # One request, the rejected one: the retry after the refresh never goes out.
        $R.Output | Should -Contain 'GRAPH CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        # The refresh remembered the new identity for the wrapper's own frame; the walk went on past it.
        Get-SupersessionProbeRecord -Probe $R | Should -Be @('SignInSuperseded | Invoke-SignedInCommand')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S11: refuses the claims-challenge retry, outside any try, when the step-up''s sign-in changes the identity, under -ErrorAction SilentlyContinue' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionGraphProbe -Respond {
            if ($global:OERSupGraphCalls -eq 1) { throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"') }
            @{ value = @('after-stepup') }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'INIT CALLS: 1'
        $R.Output | Should -Contain 'GRAPH CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        Get-SupersessionProbeRecord -Probe $R | Should -Be @('SignInSuperseded | Invoke-SignedInCommand')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }
}

Describe 'A command whose sign-in was refused sends nothing through either transport (A19, F1)' {
    # Step 4b's finding F1: a terminating error from Initialize-OERAuth ends only Initialize-OERAuth.
    # Outside any try, the command that called it carries on, and its calls -- and those of every
    # public cmdlet it calls, which sign in again from the cache -- went out under the session the
    # previous sign-in left. For Invoke-OERStructure -TenantId that is one tenant's document planned,
    # or applied, against another tenant.
    It 'H1: Invoke-OERStructure naming another tenant, outside any try, sends no Graph and no ARM request when that sign-in fails' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            # Tenant A's interactive session, with a cached ARM token for tenant A: every public cmdlet
            # that signs in without -TenantId finds it in the cache.
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                    ClientId = ''; Environment = 'Global'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                    ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-tenant-A' -AsPlainText -Force
                    ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    ArmResourceUrl = 'https://management.azure.com/'
                    ArmTokenTenantId = '44444444-4444-4444-4444-444444444444'
                }
            } $Own
            # The process still holds the module's own session, so the A18 session gate passes: only
            # the sign-in latch can refuse these calls. A global function outranks the cmdlet for the
            # module's unqualified call, as the tripwire's do.
            function global:Get-MgContext {
                [pscustomobject]@{
                    AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                    ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                    Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
                }
            }
            $global:OERLatchTokenCalls = 0
            # A MODULE-scope stub: the sign-in for the other tenant fails at its token call, so
            # Initialize-OERAuth raises GraphTokenAcquisitionFailed. Removed again below, before the
            # runspace check reads the module scope. Hang guard: exit past five calls.
            & (Get-Module Omnicit.EntraRBAC) {
                # BL-150: the subscription home tenant check answers Home, so the role assignment entry takes the
                # path this scenario is about. It replaces the module's own function in this runspace's copy of
                # the module, which ends with the runspace.
                function script:Get-OERSubscriptionHomeTenant {
                    [pscustomobject]@{ Scope = $null; SubscriptionId = $null; DisplayName = $null; Verdict = 'Home'; HomeTenantId = $null; SessionTenantId = $null; Reason = $null; ErrorRecord = $null }
                }
                function script:Get-AzToken {
                    $global:OERLatchTokenCalls++
                    if ($global:OERLatchTokenCalls -gt 5) { exit }
                    throw [System.Exception]::new('AADSTS50076: interaction required.')
                }
            }
            # One group, read by the handler itself through Graph, and one role assignment, read by a
            # nested Get-OERRoleAssignment through ARM, whose own sign-in -- which tenant A's cache
            # would answer -- is refused since BL-74 (H3 covers it near the token's expiry). The scope,
            # the role and the principal are ids, so nothing else is resolved first.
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-a19-probe-{0}.json' -f [guid]::NewGuid().ToString('N'))
            Set-Content -Path $Doc -Encoding utf8 -Value (
                '{ "version": "1.0", "groups": [ { "displayName": "oer-a19-probe-group" } ], ' +
                '"roleAssignments": [ { "scope": "/subscriptions/88888888-8888-8888-8888-888888888888", ' +
                '"role": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "principal": "99999999-9999-9999-9999-999999999999" } ] }')
            # A plain call, as at a prompt: no try anywhere up the stack.
            $Rows = @(Invoke-OERStructure -TenantId '77777777-7777-7777-7777-777777777777' -Path $Doc -WhatIf)
            Remove-Item -Path $Doc
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) { Remove-Item -Path function:Get-AzToken }
            $Resolved = & (Get-Module Omnicit.EntraRBAC) { Get-Command -Name Get-AzToken -CommandType Function -ErrorAction Ignore }
            'TRIPWIRE RESTORED: {0}' -f ([bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE'))
            'TOKEN CALLS: {0}' -f $global:OERLatchTokenCalls
            foreach ($Row in $Rows) { 'ROW: {0} | {1} | {2}' -f $Row.Section, $Row.Action, $Row.Detail }
            'ERROR IDS: {0}' -f ((@($Error) | ForEach-Object { [string]$_.FullyQualifiedErrorId }) -join ' | ')
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        # One token call, the refused sign-in's: the nested cmdlet's sign-in made none.
        $R.Output | Should -Contain 'TOKEN CALLS: 1'
        $Text = $R.Errors -join "`n"
        $Text | Should -Match 'Failed to acquire a Microsoft Graph token'
        $Text | Should -Match 'sign-in for this command was refused'
        $Ids = @($R.Output | Where-Object { "$_" -like 'ERROR IDS: *' })[0]
        $Ids | Should -Match 'GraphTokenAcquisitionFailed'
        $Ids | Should -Match 'SignInRefused'
        $Rows = @($R.Output | Where-Object { "$_" -like 'ROW: *' })
        # Both sections answered, and neither was planned: a refused read is not an absent object.
        @($Rows | Where-Object { $_ -like 'ROW: groups | *' }).Count | Should -BeGreaterThan 0
        @($Rows | Where-Object { $_ -like 'ROW: roleAssignments | *' }).Count | Should -BeGreaterThan 0
        @($Rows | Where-Object { $_ -match '^ROW: [^|]+ \| (Created|Updated|Removed) \|' }) | Should -BeNullOrEmpty
        @($Rows | Where-Object { $_ -match 'would create' }) | Should -BeNullOrEmpty
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no Graph or ARM request, and no Microsoft Graph connection, may leave for a command whose sign-in failed'
    }

    It 'H2: after the refused one, a plain command without -TenantId sends nothing until a command names the tenant (A10)' {
        # BL-89: the refused sign-in leaves tenant A's session in place, and outside any try the script
        # carries on. A command that names no tenant would act on tenant A although the operator's last
        # sign-in was for another tenant, so it is refused until a command names its tenant (or
        # Connect-OER or Disconnect-OER runs). A command that names tenant A is answered from tenant A's
        # cache, and the command after it, naming no tenant again, too.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                    ClientId = ''; Environment = 'Global'; Access = 'Read'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                    ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-tenant-A' -AsPlainText -Force
                    ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    ArmResourceUrl = 'https://management.azure.com/'
                    ArmTokenTenantId = '44444444-4444-4444-4444-444444444444'
                }
            } $Own
            function global:Get-MgContext {
                [pscustomobject]@{
                    AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                    ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                    Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
                }
            }
            $global:OERLatchTokenCalls = 0
            $global:OERLatchGraphCalls = 0
            # Module-scope stubs, removed again below. Hang guards: exit past five calls.
            & (Get-Module Omnicit.EntraRBAC) {
                # BL-150: the subscription home tenant check answers Home, so the role assignment entry takes the
                # path this scenario is about. It replaces the module's own function in this runspace's copy of
                # the module, which ends with the runspace.
                function script:Get-OERSubscriptionHomeTenant {
                    [pscustomobject]@{ Scope = $null; SubscriptionId = $null; DisplayName = $null; Verdict = 'Home'; HomeTenantId = $null; SessionTenantId = $null; Reason = $null; ErrorRecord = $null }
                }
                function script:Get-AzToken {
                    $global:OERLatchTokenCalls++
                    if ($global:OERLatchTokenCalls -gt 5) { exit }
                    throw [System.Exception]::new('AADSTS50076: interaction required.')
                }
            }
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-a19-probe-{0}.json' -f [guid]::NewGuid().ToString('N'))
            Set-Content -Path $Doc -Encoding utf8 -Value (
                '{ "version": "1.0", "groups": [ { "displayName": "oer-a19-probe-group" } ], ' +
                '"roleAssignments": [ { "scope": "/subscriptions/88888888-8888-8888-8888-888888888888", ' +
                '"role": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "principal": "99999999-9999-9999-9999-999999999999" } ] }')
            # The refused command first, exactly as in H1.
            $Refused = @(Invoke-OERStructure -TenantId '77777777-7777-7777-7777-777777777777' -Path $Doc -WhatIf)
            Remove-Item -Path $Doc
            $RefusedIds = (@($Error) | ForEach-Object { [string]$_.FullyQualifiedErrorId }) -join ' | '
            # From here on every Graph request is answered: an empty list of groups.
            & (Get-Module Omnicit.EntraRBAC) {
                function script:Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Body)
                    $global:OERLatchGraphCalls++
                    if ($global:OERLatchGraphCalls -gt 5) { exit }
                    @{ value = @() }
                }
            }
            $TableExists = & (Get-Module Omnicit.EntraRBAC) { $null -ne $script:_OERSignInLatch }
            # A new command, with no -TenantId: refused for the uncertain session, and it carries on past
            # the refusal, latched, so its request is refused by the transport too.
            $Error.Clear()
            $Unnamed = @(Get-OERGroup -All)
            $UnnamedGraphCalls = $global:OERLatchGraphCalls
            $UnnamedRecords = @($Error)
            [array]::Reverse($UnnamedRecords)
            # A command that names tenant A: answered from tenant A's cache, which makes the session
            # certain again.
            $Error.Clear()
            $Named = @(Get-OERGroup -All -TenantId '44444444-4444-4444-4444-444444444444')
            $NamedGraphCalls = $global:OERLatchGraphCalls
            $NamedRecords = @($Error)
            # A new command with no -TenantId again: answered.
            $Error.Clear()
            $Again = @(Get-OERGroup -All)
            $AgainGraphCalls = $global:OERLatchGraphCalls
            $AgainRecords = @($Error)
            & (Get-Module Omnicit.EntraRBAC) {
                Remove-Item -Path function:Invoke-MgGraphRequest
                Remove-Item -Path function:Get-AzToken
            }
            $Restored = foreach ($Name in 'Invoke-MgGraphRequest', 'Get-AzToken') {
                $Resolved = & (Get-Module Omnicit.EntraRBAC) { param($N) Get-Command -Name $N -CommandType Function -ErrorAction Ignore } $Name
                [bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE')
            }
            'TRIPWIRE RESTORED: {0}' -f (@($Restored) -notcontains $false)
            'REFUSED ROWS: {0}' -f $Refused.Count
            'REFUSED IDS: {0}' -f $RefusedIds
            'LATCH TABLE EXISTS: {0}' -f $TableExists
            'UNNAMED GRAPH CALLS: {0}' -f $UnnamedGraphCalls
            foreach ($Record in $UnnamedRecords) {
                'UNNAMED ERROR: {0} | {1} | {2}' -f [string]$Record.FullyQualifiedErrorId, [string]$Record.TargetObject, [string]$Record.Exception.Message
            }
            'NAMED GRAPH CALLS: {0}' -f $NamedGraphCalls
            foreach ($Record in $NamedRecords) { 'NAMED ERROR: {0} | {1}' -f [string]$Record.FullyQualifiedErrorId, [string]$Record.Exception.Message }
            'AGAIN GRAPH CALLS: {0}' -f $AgainGraphCalls
            foreach ($Record in $AgainRecords) { 'AGAIN ERROR: {0} | {1}' -f [string]$Record.FullyQualifiedErrorId, [string]$Record.Exception.Message }
            'TOKEN CALLS: {0}' -f $global:OERLatchTokenCalls
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        # Not vacuous: the first command was refused, and the latch table exists when the others run.
        @($R.Output | Where-Object { "$_" -like 'REFUSED IDS: *' })[0] | Should -Match 'SignInRefused'
        $R.Output | Should -Contain 'LATCH TABLE EXISTS: True'
        # The command that names no tenant sent nothing: its sign-in was refused for the uncertain
        # session, naming it, before any token call, and its request was refused by the transport.
        $R.Output | Should -Contain 'UNNAMED GRAPH CALLS: 0'
        $Unnamed = @($R.Output | Where-Object { "$_".StartsWith('UNNAMED ERROR: ') })
        $Unnamed.Count | Should -BeGreaterThan 0
        @($Unnamed | Where-Object { $_ -notlike 'UNNAMED ERROR: SignInRefused,*' }) | Should -BeNullOrEmpty
        @($Unnamed | Where-Object { $_ -like 'UNNAMED ERROR: SignInRefused,Initialize-OERAuth | Get-OERGroup | An earlier sign-in *' }).Count | Should -Be 1
        # The command that names tenant A was answered from tenant A's cache, and so was the command
        # after it, which names no tenant: still the one token call, the refused sign-in's.
        $R.Output | Should -Contain 'NAMED GRAPH CALLS: 1'
        # The stub's empty list is reported as GroupNotFound, the one error each answered command wrote:
        # none is a refusal.
        @($R.Output | Where-Object { "$_".StartsWith('NAMED ERROR: ') }) | Should -Be @(
            'NAMED ERROR: GroupNotFound,Get-OERGroup | No group found for ''every group in the tenant''.')
        $R.Output | Should -Contain 'AGAIN GRAPH CALLS: 2'
        @($R.Output | Where-Object { "$_".StartsWith('AGAIN ERROR: ') }) | Should -Be @(
            'AGAIN ERROR: GroupNotFound,Get-OERGroup | No group found for ''every group in the tenant''.')
        $R.Output | Should -Contain 'TOKEN CALLS: 1'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'the refused commands send nothing, and the commands after them are answered by the stub'
    }

    It 'H3: a cmdlet that Invoke-OERStructure calls after its own sign-in failed makes no token call and no connection near the cached token''s expiry (BL-74)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            # H1's state, but its Microsoft Graph token expires within five minutes: a nested sign-in
            # that got past the BL-74 check would renew it, with a token call and a connection.
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                    ClientId = ''; Environment = 'Global'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddMinutes(2)
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                    ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-tenant-A' -AsPlainText -Force
                    ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    ArmResourceUrl = 'https://management.azure.com/'
                    ArmTokenTenantId = '44444444-4444-4444-4444-444444444444'
                }
            } $Own
            # As in H1: the process still holds the module's own session.
            function global:Get-MgContext {
                [pscustomobject]@{
                    AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                    ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                    Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
                }
            }
            $global:OERLatchTokenCalls = 0
            $global:OERLatchConnectCalls = 0
            # MODULE-scope stubs, removed again below, before the runspace check reads the module scope.
            # The FIRST token call -- Invoke-OERStructure's sign-in for the other tenant -- fails, so
            # that command is latched. Every later one answers a token for the tenant it names, never a
            # real one, so a nested sign-in that got past the check would renew tenant A's session and
            # connect. Connect-MgGraph only counts. Hang guards: exit past five calls.
            & (Get-Module Omnicit.EntraRBAC) {
                # BL-150: the subscription home tenant check answers Home, so the role assignment entry takes the
                # path this scenario is about. It replaces the module's own function in this runspace's copy of
                # the module, which ends with the runspace.
                function script:Get-OERSubscriptionHomeTenant {
                    [pscustomobject]@{ Scope = $null; SubscriptionId = $null; DisplayName = $null; Verdict = 'Home'; HomeTenantId = $null; SessionTenantId = $null; Reason = $null; ErrorRecord = $null }
                }
                function script:Get-AzToken {
                    [CmdletBinding()]
                    param([string]$Tenant, [string]$Resource, [string[]]$Scope, [string]$ClientId, [string]$Claim,
                        [switch]$Interactive, [switch]$DeviceCode, [switch]$ManagedIdentity, [switch]$Force)
                    $global:OERLatchTokenCalls++
                    if ($global:OERLatchTokenCalls -gt 5) { exit }
                    if ($global:OERLatchTokenCalls -eq 1) { throw [System.Exception]::new('AADSTS50076: interaction required.') }
                    [pscustomobject]@{
                        Token     = 'NOT-A-REAL-TOKEN-h3'
                        ExpiresOn = [System.DateTimeOffset]::UtcNow.AddHours(1)
                        Identity  = 'oer-a19-probe'
                        TenantId  = $Tenant
                    }
                }
                function script:Connect-MgGraph {
                    [CmdletBinding()]
                    param($AccessToken, [switch]$NoWelcome, $Environment)
                    $global:OERLatchConnectCalls++
                    if ($global:OERLatchConnectCalls -gt 5) { exit }
                }
            }
            # H1's document: the role assignment is read by a nested Get-OERRoleAssignment, which signs
            # in without -TenantId.
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl74-h3-{0}.json' -f [guid]::NewGuid().ToString('N'))
            Set-Content -Path $Doc -Encoding utf8 -Value (
                '{ "version": "1.0", "groups": [ { "displayName": "oer-a19-probe-group" } ], ' +
                '"roleAssignments": [ { "scope": "/subscriptions/88888888-8888-8888-8888-888888888888", ' +
                '"role": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "principal": "99999999-9999-9999-9999-999999999999" } ] }')
            # A plain call, as at a prompt: no try anywhere up the stack.
            $Rows = @(Invoke-OERStructure -TenantId '77777777-7777-7777-7777-777777777777' -Path $Doc -WhatIf)
            Remove-Item -Path $Doc
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) {
                Remove-Item -Path function:Get-AzToken
                Remove-Item -Path function:Connect-MgGraph
            }
            $Restored = foreach ($Name in 'Get-AzToken', 'Connect-MgGraph') {
                $Resolved = & (Get-Module Omnicit.EntraRBAC) { param($N) Get-Command -Name $N -CommandType Function -ErrorAction Ignore } $Name
                [bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE')
            }
            'TRIPWIRE RESTORED: {0}' -f (@($Restored) -notcontains $false)
            'TOKEN CALLS: {0}' -f $global:OERLatchTokenCalls
            'CONNECT CALLS: {0}' -f $global:OERLatchConnectCalls
            foreach ($Row in $Rows) { 'ROW: {0} | {1} | {2}' -f $Row.Section, $Row.Action, $Row.Detail }
            'ERROR IDS: {0}' -f ((@($Error) | ForEach-Object { [string]$_.FullyQualifiedErrorId }) -join ' | ')
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        # One token call, Invoke-OERStructure's refused one, and no connection: the nested sign-in was
        # refused before its token call.
        $R.Output | Should -Contain 'TOKEN CALLS: 1'
        $R.Output | Should -Contain 'CONNECT CALLS: 0'
        $Ids = @($R.Output | Where-Object { "$_" -like 'ERROR IDS: *' })[0]
        $Ids | Should -Match 'GraphTokenAcquisitionFailed'
        $Ids | Should -Match 'SignInRefused'
        $Rows = @($R.Output | Where-Object { "$_" -like 'ROW: *' })
        # The role assignment section answered with the nested sign-in's refusal, and nothing was planned.
        @($Rows | Where-Object { $_ -like 'ROW: roleAssignments | *' -and $_ -match 'sign-in for this command was refused' }).Count | Should -BeGreaterThan 0
        @($Rows | Where-Object { $_ -match '^ROW: [^|]+ \| (Created|Updated|Removed) \|' }) | Should -BeNullOrEmpty
        @($Rows | Where-Object { $_ -match 'would create' }) | Should -BeNullOrEmpty
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no Graph or ARM request may leave for a command whose sign-in failed, nor for a cmdlet it calls'
    }

    It 'H4: the second of two documents piped to Invoke-OERStructure -TenantId signs in again and is planned after the first document''s sign-in failed (BL-74, Review Focus 5), unchanged under A10, and a command after it that names no tenant sends' {
        # Also H9 of A10 (BL-89): the first document's failed sign-in leaves the session uncertain, and the
        # second document's sign-in, which names its tenant, is attempted all the same and clears it, so
        # a command after the pipeline that names no tenant is answered from that session.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $global:OERLatchTokenCalls = [System.Collections.Generic.List[string]]::new()
            $global:OERLatchConnectCalls = 0
            $global:OERLatchContextCalls = 0
            $global:OERLatchGraphTenant = $null
            $global:OERLatchContext = $null
            $global:OERLatchGraphRequests = [System.Collections.Generic.List[string]]::new()
            # MODULE-scope stubs, as in the A20 harness, removed again below before the runspace check
            # reads the module scope. Get-AzToken records 'graph <tenant>' or 'arm <tenant>'; its FIRST
            # call -- the first document's sign-in -- fails, so Invoke-OERStructure is latched, and every
            # later one answers a token for the tenant it names, never a real one. Connect-MgGraph
            # records a session for the tenant of the last Microsoft Graph token, and Get-MgContext
            # returns it. Invoke-MgGraphRequest records the request's URI only and answers an empty
            # list. Hang guards: exit past a bound no step reaches.
            & (Get-Module Omnicit.EntraRBAC) {
                function script:Get-AzToken {
                    [CmdletBinding()]
                    param([string]$Tenant, [string]$Resource, [string[]]$Scope, [string]$ClientId, [string]$Claim,
                        [switch]$Interactive, [switch]$DeviceCode, [switch]$ManagedIdentity, [switch]$Force)
                    if ($global:OERLatchTokenCalls.Count -ge 5) { exit }
                    $Kind = if ($Resource -like '*graph*') { 'graph' } else { 'arm' }
                    $global:OERLatchTokenCalls.Add(('{0} {1}' -f $Kind, $Tenant))
                    if ($global:OERLatchTokenCalls.Count -eq 1) { throw [System.Exception]::new('AADSTS50076: interaction required.') }
                    if ($Kind -eq 'graph') { $global:OERLatchGraphTenant = $Tenant }
                    [pscustomobject]@{
                        Token     = 'NOT-A-REAL-TOKEN-' + $Kind
                        ExpiresOn = [System.DateTimeOffset]::UtcNow.AddHours(1)
                        Identity  = 'oer-a19-probe'
                        TenantId  = $Tenant
                    }
                }
                function script:Connect-MgGraph {
                    [CmdletBinding()]
                    param($AccessToken, [switch]$NoWelcome, $Environment)
                    $global:OERLatchConnectCalls++
                    if ($global:OERLatchConnectCalls -gt 5) { exit }
                    $global:OERLatchContext = [pscustomobject]@{
                        AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                        ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = $global:OERLatchGraphTenant
                        Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
                    }
                }
                function script:Get-MgContext {
                    $global:OERLatchContextCalls++
                    if ($global:OERLatchContextCalls -gt 100) { exit }
                    $global:OERLatchContext
                }
                function script:Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Body)
                    if ($global:OERLatchGraphRequests.Count -ge 5) { exit }
                    $global:OERLatchGraphRequests.Add([string]$Uri)
                    @{ value = @() }
                }
            }
            $Doc1 = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl74-h4a-{0}.json' -f [guid]::NewGuid().ToString('N'))
            $Doc2 = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl74-h4b-{0}.json' -f [guid]::NewGuid().ToString('N'))
            Set-Content -LiteralPath $Doc1 -Encoding utf8 -Value '{ "version": "1.0", "groups": [ { "displayName": "oer-bl74-probe-1" } ] }'
            Set-Content -LiteralPath $Doc2 -Encoding utf8 -Value '{ "version": "1.0", "groups": [ { "displayName": "oer-bl74-probe-2" } ] }'
            # A plain call, as at a prompt: no try anywhere up the stack.
            $Rows = @($Doc1, $Doc2 | Invoke-OERStructure -TenantId '77777777-7777-7777-7777-777777777777' -WhatIf)
            Remove-Item -LiteralPath $Doc1, $Doc2
            'DOCUMENTS REMOVED: {0}' -f (-not (Test-Path -LiteralPath $Doc1) -and -not (Test-Path -LiteralPath $Doc2))
            # A10: a later command that names no tenant, after the pipeline.
            $PipelineGraphRequests = $global:OERLatchGraphRequests.Count
            $ErrorsBeforeLater = @($Error).Count
            $null = @(Get-OERGroup -All)
            $LaterGraphRequests = @($global:OERLatchGraphRequests | Select-Object -Skip $PipelineGraphRequests)
            $LaterErrors = @(@($Error) | Select-Object -First (@($Error).Count - $ErrorsBeforeLater))
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) {
                Remove-Item -Path function:Get-AzToken
                Remove-Item -Path function:Connect-MgGraph
                Remove-Item -Path function:Get-MgContext
                Remove-Item -Path function:Invoke-MgGraphRequest
            }
            $Restored = foreach ($Name in 'Get-AzToken', 'Connect-MgGraph', 'Invoke-MgGraphRequest') {
                $Resolved = & (Get-Module Omnicit.EntraRBAC) { param($N) Get-Command -Name $N -CommandType Function -ErrorAction Ignore } $Name
                [bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE')
            }
            'TRIPWIRE RESTORED: {0}' -f (@($Restored) -notcontains $false)
            'CONTEXT STUB REMOVED: {0}' -f ($null -eq (& (Get-Module Omnicit.EntraRBAC) { Get-Command -Name Get-MgContext -CommandType Function -ErrorAction Ignore }))
            foreach ($Call in $global:OERLatchTokenCalls) { 'TOKEN: {0}' -f $Call }
            'CONNECT CALLS: {0}' -f $global:OERLatchConnectCalls
            foreach ($Uri in @($global:OERLatchGraphRequests | Select-Object -First $PipelineGraphRequests)) { 'GRAPH: {0}' -f $Uri }
            foreach ($Uri in $LaterGraphRequests) { 'LATER GRAPH: {0}' -f $Uri }
            'LATER ERRORS: {0}' -f $LaterErrors.Count
            foreach ($Record in $LaterErrors) { 'LATER ERROR: {0} | {1}' -f [string]$Record.FullyQualifiedErrorId, [string]$Record.Exception.Message }
            foreach ($Row in $Rows) { 'ROW: {0} | {1} | {2} | {3}' -f $Row.Section, $Row.Item, $Row.Action, $Row.Detail }
            'ERROR IDS: {0}' -f ((@($Error) | ForEach-Object { [string]$_.FullyQualifiedErrorId }) -join ' | ')
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        $R.Output | Should -Contain 'DOCUMENTS REMOVED: True'
        # The first document's sign-in, which failed, and the second document's own sign-in, which was
        # attempted: Invoke-OERStructure's own latched frame is not a frame outside its caller.
        @($R.Output | Where-Object { "$_".StartsWith('TOKEN: ') }) | Should -Be @(
            'TOKEN: graph 77777777-7777-7777-7777-777777777777', 'TOKEN: graph 77777777-7777-7777-7777-777777777777')
        $R.Output | Should -Contain 'CONNECT CALLS: 1'
        # Only the second document's group read went out; the first document's was refused.
        @($R.Output | Where-Object { "$_".StartsWith('GRAPH: ') }) | Should -Be @(
            'GRAPH: v1.0/groups?$filter=displayName eq ''oer-bl74-probe-2''&$select=id,displayName')
        $Rows = @($R.Output | Where-Object { "$_".StartsWith('ROW: ') })
        @($Rows | Where-Object { $_ -like 'ROW: groups | oer-bl74-probe-1 | *' -and $_ -match 'sign-in for this command was refused' }).Count | Should -Be 1
        @($Rows | Where-Object { $_ -like 'ROW: groups | oer-bl74-probe-1 | *' -and $_ -match 'would create' }) | Should -BeNullOrEmpty
        $Rows | Should -Contain 'ROW: groups | oer-bl74-probe-2 | Skipped | would create group oer-bl74-probe-2'
        $Ids = @($R.Output | Where-Object { "$_" -like 'ERROR IDS: *' })[0]
        $Ids | Should -Match 'GraphTokenAcquisitionFailed'
        $Ids | Should -Match 'SignInRefused'
        # A10: the command after the pipeline, which names no tenant, sent its request and, by the token
        # list above, made no token call: the second document's sign-in cleared the marker. The stub's empty
        # list is reported as GroupNotFound, the one error it wrote: none is a refusal.
        $Later = @($R.Output | Where-Object { "$_".StartsWith('LATER GRAPH: ') })
        $Later.Count | Should -Be 1
        $Later[0] | Should -BeLike 'LATER GRAPH: v1.0/groups*'
        $R.Output | Should -Contain 'LATER ERRORS: 1'
        $R.Output | Should -Contain ('LATER ERROR: GroupNotFound,Get-OERGroup | No group found for ''every group in the tenant''.')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'every request the second document makes is answered by a stub, and the first document sends nothing'
    }

    It 'H5: a cmdlet run inside a refused Invoke-OERStructure''s output, with no try anywhere, makes no token call and no connection near the cached token''s expiry (BL-74)' {
        # In H3 the nested sign-in's refusal is caught by the apply handler's own try. Here nothing
        # catches it: Get-OERGroup signs in in its begin block, outside any try, inside a ForEach-Object
        # script block that runs inside Invoke-OERStructure's output -- emitted outside any try too --
        # while Invoke-OERStructure's latched frame is on the call stack.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            # H3's state: its Microsoft Graph token expires within five minutes, so a sign-in that got
            # past the BL-74 check would renew it, with a token call and a connection.
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                    ClientId = ''; Environment = 'Global'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddMinutes(2)
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                    ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-tenant-A' -AsPlainText -Force
                    ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    ArmResourceUrl = 'https://management.azure.com/'
                    ArmTokenTenantId = '44444444-4444-4444-4444-444444444444'
                }
            } $Own
            # As in H1: the process still holds the module's own session.
            function global:Get-MgContext {
                [pscustomobject]@{
                    AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                    ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                    Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
                }
            }
            $global:OERLatchTokenCalls = 0
            $global:OERLatchConnectCalls = 0
            # H3's MODULE-scope stubs, removed again below, before the runspace check reads the module
            # scope: the FIRST token call -- Invoke-OERStructure's sign-in for the other tenant -- fails,
            # and every later one answers a token for the tenant it names, never a real one.
            # Connect-MgGraph only counts. Hang guards: exit past five calls.
            & (Get-Module Omnicit.EntraRBAC) {
                function script:Get-AzToken {
                    [CmdletBinding()]
                    param([string]$Tenant, [string]$Resource, [string[]]$Scope, [string]$ClientId, [string]$Claim,
                        [switch]$Interactive, [switch]$DeviceCode, [switch]$ManagedIdentity, [switch]$Force)
                    $global:OERLatchTokenCalls++
                    if ($global:OERLatchTokenCalls -gt 5) { exit }
                    if ($global:OERLatchTokenCalls -eq 1) { throw [System.Exception]::new('AADSTS50076: interaction required.') }
                    [pscustomobject]@{
                        Token     = 'NOT-A-REAL-TOKEN-h5'
                        ExpiresOn = [System.DateTimeOffset]::UtcNow.AddHours(1)
                        Identity  = 'oer-a19-probe'
                        TenantId  = $Tenant
                    }
                }
                function script:Connect-MgGraph {
                    [CmdletBinding()]
                    param($AccessToken, [switch]$NoWelcome, $Environment)
                    $global:OERLatchConnectCalls++
                    if ($global:OERLatchConnectCalls -gt 5) { exit }
                }
            }
            # Groups only, so Invoke-OERStructure needs no ARM token, and its group handler reads through
            # Graph itself and calls no cmdlet that signs in: Get-OERGroup's sign-in below is the only
            # nested one.
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl74-h5-{0}.json' -f [guid]::NewGuid().ToString('N'))
            Set-Content -Path $Doc -Encoding utf8 -Value '{ "version": "1.0", "groups": [ { "displayName": "oer-bl74-h5-group" } ] }'
            # A plain pipeline, as at a prompt: no try anywhere up the stack.
            $Rows = @(Invoke-OERStructure -TenantId '77777777-7777-7777-7777-777777777777' -Path $Doc -WhatIf |
                    ForEach-Object { Get-OERGroup -Filter "displayName eq 'oer-bl74-h5-lookup'"; $_ })
            Remove-Item -Path $Doc
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) {
                Remove-Item -Path function:Get-AzToken
                Remove-Item -Path function:Connect-MgGraph
            }
            $Restored = foreach ($Name in 'Get-AzToken', 'Connect-MgGraph') {
                $Resolved = & (Get-Module Omnicit.EntraRBAC) { param($N) Get-Command -Name $N -CommandType Function -ErrorAction Ignore } $Name
                [bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE')
            }
            'TRIPWIRE RESTORED: {0}' -f (@($Restored) -notcontains $false)
            'TOKEN CALLS: {0}' -f $global:OERLatchTokenCalls
            'CONNECT CALLS: {0}' -f $global:OERLatchConnectCalls
            foreach ($Row in $Rows) { 'ROW: {0} | {1} | {2}' -f $Row.Section, $Row.Action, $Row.Detail }
            foreach ($Record in @($Error)) { 'ERROR: {0} | {1}' -f $Record.FullyQualifiedErrorId, $Record.TargetObject }
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        # One token call, Invoke-OERStructure's refused one, and no connection: Get-OERGroup's sign-in
        # was refused before its token call.
        $R.Output | Should -Contain 'TOKEN CALLS: 1'
        $R.Output | Should -Contain 'CONNECT CALLS: 0'
        # The refusal of Get-OERGroup's sign-in, raised by Initialize-OERAuth and naming the latched
        # outer command: the positive proof that the nested sign-in was reached.
        $R.Output | Should -Contain 'ERROR: SignInRefused,Initialize-OERAuth | Invoke-OERStructure'
        # Get-OERGroup carried on past that refusal, as nothing caught it, and its request reached the
        # transport, whose latch gate refused it: the path to a Graph request was reached, not skipped.
        $R.Output | Should -Contain 'ERROR: SignInRefused,Get-OERGroup | Invoke-OERStructure'
        $Errors = @($R.Output | Where-Object { "$_".StartsWith('ERROR: ') })
        @($Errors | Where-Object { $_ -like 'ERROR: GraphTokenAcquisitionFailed*' }).Count | Should -BeGreaterThan 0
        # The group row passed through the ForEach-Object block, so Get-OERGroup ran before it; it
        # answered with Invoke-OERStructure's own refusal, and nothing was planned.
        $Rows = @($R.Output | Where-Object { "$_".StartsWith('ROW: ') })
        @($Rows | Where-Object { $_ -like 'ROW: groups | *' -and $_ -match 'sign-in for this command was refused' }).Count | Should -Be 1
        @($Rows | Where-Object { $_ -match '^ROW: [^|]+ \| (Created|Updated|Removed) \|' }) | Should -BeNullOrEmpty
        @($Rows | Where-Object { $_ -match 'would create' }) | Should -BeNullOrEmpty
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no Graph request may leave for a command whose sign-in failed, nor for a cmdlet run inside its output'
    }

    It 'H6: Invoke-OERStructure with a tenant named by domain that does not resolve, outside any try, requests no token and sends no Graph or ARM request (BL-12)' {
        # H1's shape, refused one step earlier: the domain does not resolve, so Initialize-OERAuth raises
        # TenantResolutionFailed before any token call. Outside any try Invoke-OERStructure carries on,
        # latched, and its handlers' requests and nested sign-ins are refused.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            # Tenant A's interactive session, with a cached ARM token for tenant A, as in H1: every public
            # cmdlet that signs in without -TenantId finds it in the cache.
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                    ClientId = ''; Environment = 'Global'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                    ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-tenant-A' -AsPlainText -Force
                    ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    ArmResourceUrl = 'https://management.azure.com/'
                    ArmTokenTenantId = '44444444-4444-4444-4444-444444444444'
                }
            } $Own
            # As in H1: the process still holds the module's own session, so the A18 session gate passes.
            function global:Get-MgContext {
                [pscustomobject]@{
                    AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                    ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                    Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
                }
            }
            $global:OERLatchTokenCalls = 0
            $global:OERLookupCalls = 0
            # MODULE-scope stubs. Get-AzToken only counts: no token call may be made at all; it is removed
            # again below, before the runspace check reads the module scope. Resolve-OERTenantDomain throws
            # as the real one does for a domain the authority does not know; it replaces the module's own
            # function in this runspace's copy of the module, which ends with the runspace, and it stands
            # between the module and Invoke-RestMethod, so no lookup is sent. Hang guards: exit past five calls.
            & (Get-Module Omnicit.EntraRBAC) {
                # BL-150: the subscription home tenant check answers Home, so the role assignment entry takes the
                # path this scenario is about. It replaces the module's own function in this runspace's copy of
                # the module, which ends with the runspace.
                function script:Get-OERSubscriptionHomeTenant {
                    [pscustomobject]@{ Scope = $null; SubscriptionId = $null; DisplayName = $null; Verdict = 'Home'; HomeTenantId = $null; SessionTenantId = $null; Reason = $null; ErrorRecord = $null }
                }
                function script:Get-AzToken {
                    $global:OERLatchTokenCalls++
                    if ($global:OERLatchTokenCalls -gt 5) { exit }
                    throw [System.Exception]::new('AADSTS50076: interaction required.')
                }
                function script:Resolve-OERTenantDomain {
                    [CmdletBinding()]
                    param([string]$Domain, [string]$Environment)
                    $global:OERLookupCalls++
                    if ($global:OERLookupCalls -gt 5) { exit }
                    throw [System.InvalidOperationException]::new(
                        "The Microsoft Entra ID authority did not resolve '$Domain' to a tenant: (invalid_tenant, AADSTS90002)")
                }
            }
            # H1's document: one group, read by the handler itself through Graph, and one role assignment,
            # read by a nested Get-OERRoleAssignment through ARM, whose own sign-in is refused (BL-74).
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl12-h6-{0}.json' -f [guid]::NewGuid().ToString('N'))
            Set-Content -Path $Doc -Encoding utf8 -Value (
                '{ "version": "1.0", "groups": [ { "displayName": "oer-a19-probe-group" } ], ' +
                '"roleAssignments": [ { "scope": "/subscriptions/88888888-8888-8888-8888-888888888888", ' +
                '"role": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "principal": "99999999-9999-9999-9999-999999999999" } ] }')
            # A plain call, as at a prompt: no try anywhere up the stack.
            $Rows = @(Invoke-OERStructure -TenantId 'contoso.onmicrosoft.com' -Path $Doc -WhatIf)
            Remove-Item -Path $Doc
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) { Remove-Item -Path function:Get-AzToken }
            $Resolved = & (Get-Module Omnicit.EntraRBAC) { Get-Command -Name Get-AzToken -CommandType Function -ErrorAction Ignore }
            'TRIPWIRE RESTORED: {0}' -f ([bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE'))
            'TOKEN CALLS: {0}' -f $global:OERLatchTokenCalls
            'LOOKUP CALLS: {0}' -f $global:OERLookupCalls
            foreach ($Row in $Rows) { 'ROW: {0} | {1} | {2}' -f $Row.Section, $Row.Action, $Row.Detail }
            'ERROR IDS: {0}' -f ((@($Error) | ForEach-Object { [string]$_.FullyQualifiedErrorId }) -join ' | ')
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        # The lookup was reached once, for Invoke-OERStructure's own sign-in, and no token was requested:
        # not by that sign-in, and not by the nested cmdlet's, which was refused before its lookup.
        $R.Output | Should -Contain 'LOOKUP CALLS: 1'
        $R.Output | Should -Contain 'TOKEN CALLS: 0'
        $Text = $R.Errors -join "`n"
        $Text | Should -Match ([regex]::Escape("Could not resolve tenant 'contoso.onmicrosoft.com' to its tenant ID"))
        $Text | Should -Match 'sign-in for this command was refused'
        $Ids = @($R.Output | Where-Object { "$_" -like 'ERROR IDS: *' })[0]
        $Ids | Should -Match 'TenantResolutionFailed'
        $Ids | Should -Match 'SignInRefused'
        $Rows = @($R.Output | Where-Object { "$_" -like 'ROW: *' })
        # Both sections answered, and neither was planned: a refused read is not an absent object.
        @($Rows | Where-Object { $_ -like 'ROW: groups | *' }).Count | Should -BeGreaterThan 0
        @($Rows | Where-Object { $_ -like 'ROW: roleAssignments | *' }).Count | Should -BeGreaterThan 0
        @($Rows | Where-Object { $_ -match '^ROW: [^|]+ \| (Created|Updated|Removed) \|' }) | Should -BeNullOrEmpty
        @($Rows | Where-Object { $_ -match 'would create' }) | Should -BeNullOrEmpty
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no token, lookup, Graph or ARM request, and no Microsoft Graph connection, may leave for a command whose tenant did not resolve'
    }

    It 'H7: Invoke-OERStructure with a tenant named by domain whose token comes back from another tenant, outside any try, connects nothing and sends no Graph or ARM request (BL-12)' {
        # H6's shape, refused one step later: the domain resolves to tenant B, but the token comes back
        # issued by tenant A -- a device code completed by tenant A's account, for example -- so
        # Initialize-OERAuth raises TenantMismatch before Connect-MgGraph. Outside any try
        # Invoke-OERStructure carries on, latched, and its handlers' requests and nested sign-ins are
        # refused. Before the lookup this sign-in was compared with nothing and connected to tenant A
        # under the domain's label.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            # Tenant A's interactive session, with a cached ARM token for tenant A, as in H1: every public
            # cmdlet that signs in without -TenantId finds it in the cache.
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                    ClientId = ''; Environment = 'Global'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                    ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-tenant-A' -AsPlainText -Force
                    ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    ArmResourceUrl = 'https://management.azure.com/'
                    ArmTokenTenantId = '44444444-4444-4444-4444-444444444444'
                }
            } $Own
            # As in H1: the process still holds the module's own session, so the A18 session gate passes.
            function global:Get-MgContext {
                [pscustomobject]@{
                    AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                    ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                    Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
                }
            }
            $global:OERLatchTokenCalls = 0
            $global:OERLatchConnectCalls = 0
            $global:OERLookupCalls = 0
            # MODULE-scope stubs. Get-AzToken answers every request with a token issued by tenant A, never
            # a real one; Connect-MgGraph only counts. Both are removed again below, before the runspace
            # check reads the module scope. Resolve-OERTenantDomain answers that the domain names tenant
            # B; it replaces the module's own function in this runspace's copy of the module, which ends
            # with the runspace, and it stands between the module and Invoke-RestMethod, so no lookup is
            # sent. Hang guards: exit past five calls.
            & (Get-Module Omnicit.EntraRBAC) {
                # BL-150: the subscription home tenant check answers Home, so the role assignment entry takes the
                # path this scenario is about. It replaces the module's own function in this runspace's copy of
                # the module, which ends with the runspace.
                function script:Get-OERSubscriptionHomeTenant {
                    [pscustomobject]@{ Scope = $null; SubscriptionId = $null; DisplayName = $null; Verdict = 'Home'; HomeTenantId = $null; SessionTenantId = $null; Reason = $null; ErrorRecord = $null }
                }
                function script:Get-AzToken {
                    [CmdletBinding()]
                    param([string]$Tenant, [string]$Resource, [string[]]$Scope, [string]$ClientId, [string]$Claim,
                        [switch]$Interactive, [switch]$DeviceCode, [switch]$ManagedIdentity, [switch]$Force)
                    $global:OERLatchTokenCalls++
                    if ($global:OERLatchTokenCalls -gt 5) { exit }
                    [pscustomobject]@{
                        Token     = 'NOT-A-REAL-TOKEN-h7'
                        ExpiresOn = [System.DateTimeOffset]::UtcNow.AddHours(1)
                        Identity  = 'oer-bl12-probe'
                        TenantId  = '44444444-4444-4444-4444-444444444444'
                    }
                }
                function script:Connect-MgGraph {
                    [CmdletBinding()]
                    param($AccessToken, [switch]$NoWelcome, $Environment)
                    $global:OERLatchConnectCalls++
                    if ($global:OERLatchConnectCalls -gt 5) { exit }
                }
                function script:Resolve-OERTenantDomain {
                    [CmdletBinding()]
                    param([string]$Domain, [string]$Environment)
                    $global:OERLookupCalls++
                    if ($global:OERLookupCalls -gt 5) { exit }
                    '77777777-7777-7777-7777-777777777777'
                }
            }
            # H1's document: one group, read by the handler itself through Graph, and one role assignment,
            # read by a nested Get-OERRoleAssignment through ARM, whose own sign-in is refused (BL-74).
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl12-h7-{0}.json' -f [guid]::NewGuid().ToString('N'))
            Set-Content -Path $Doc -Encoding utf8 -Value (
                '{ "version": "1.0", "groups": [ { "displayName": "oer-a19-probe-group" } ], ' +
                '"roleAssignments": [ { "scope": "/subscriptions/88888888-8888-8888-8888-888888888888", ' +
                '"role": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "principal": "99999999-9999-9999-9999-999999999999" } ] }')
            # A plain call, as at a prompt: no try anywhere up the stack.
            $Rows = @(Invoke-OERStructure -TenantId 'contoso.onmicrosoft.com' -Path $Doc -WhatIf)
            Remove-Item -Path $Doc
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) {
                Remove-Item -Path function:Get-AzToken
                Remove-Item -Path function:Connect-MgGraph
            }
            $Restored = foreach ($Name in 'Get-AzToken', 'Connect-MgGraph') {
                $Resolved = & (Get-Module Omnicit.EntraRBAC) { param($N) Get-Command -Name $N -CommandType Function -ErrorAction Ignore } $Name
                [bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE')
            }
            'TRIPWIRE RESTORED: {0}' -f (@($Restored) -notcontains $false)
            'TOKEN CALLS: {0}' -f $global:OERLatchTokenCalls
            'CONNECT CALLS: {0}' -f $global:OERLatchConnectCalls
            'LOOKUP CALLS: {0}' -f $global:OERLookupCalls
            foreach ($Row in $Rows) { 'ROW: {0} | {1} | {2}' -f $Row.Section, $Row.Action, $Row.Detail }
            'ERROR IDS: {0}' -f ((@($Error) | ForEach-Object { [string]$_.FullyQualifiedErrorId }) -join ' | ')
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        # One lookup and one token call, both Invoke-OERStructure's own sign-in's, and no connection: the
        # token was refused before Connect-MgGraph, and the nested sign-in was refused before its lookup.
        $R.Output | Should -Contain 'LOOKUP CALLS: 1'
        $R.Output | Should -Contain 'TOKEN CALLS: 1'
        $R.Output | Should -Contain 'CONNECT CALLS: 0'
        $Text = $R.Errors -join "`n"
        $Text | Should -Match ([regex]::Escape(
            "The Microsoft Graph token was issued for tenant '44444444-4444-4444-4444-444444444444', not for the requested tenant 'contoso.onmicrosoft.com' (tenant ID '77777777-7777-7777-7777-777777777777')"))
        $Text | Should -Match 'sign-in for this command was refused'
        $Ids = @($R.Output | Where-Object { "$_" -like 'ERROR IDS: *' })[0]
        $Ids | Should -Match 'TenantMismatch'
        $Ids | Should -Match 'SignInRefused'
        $Rows = @($R.Output | Where-Object { "$_" -like 'ROW: *' })
        # Both sections answered, and neither was planned: a refused read is not an absent object.
        @($Rows | Where-Object { $_ -like 'ROW: groups | *' }).Count | Should -BeGreaterThan 0
        @($Rows | Where-Object { $_ -like 'ROW: roleAssignments | *' }).Count | Should -BeGreaterThan 0
        @($Rows | Where-Object { $_ -match '^ROW: [^|]+ \| (Created|Updated|Removed) \|' }) | Should -BeNullOrEmpty
        @($Rows | Where-Object { $_ -match 'would create' }) | Should -BeNullOrEmpty
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'no Graph or ARM request, and no Microsoft Graph connection, may leave for a command whose token was issued for another tenant than its domain names'
    }

    It 'H8: after a refused Connect-OER, Invoke-OERStructure without -TenantId, outside any try, requests no token and sends no Graph or ARM request; after Disconnect-OER the module sends again (A10, BL-89)' {
        # The finding behind A10: in
        # foreach ($T in $Profiles) { Connect-OER -TenantAlias $T; Invoke-OERStructure -Path "$T.json" -Prune }
        # a refused Connect-OER does not end a script without try, so the next Invoke-OERStructure, which
        # names no tenant, applied X's document, prune included, in the previous tenant. Here the
        # Connect-OER for tenant X names it by a domain that does not resolve, after tenant A's session;
        # nothing up the stack catches anything.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            # Tenant A's interactive session, with a cached ARM token for tenant A, as in H1: a command
            # that signs in without -TenantId would find it in the cache.
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'
                    ClientId = ''; Environment = 'Global'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                    ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-tenant-A' -AsPlainText -Force
                    ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    ArmResourceUrl = 'https://management.azure.com/'
                    ArmTokenTenantId = '44444444-4444-4444-4444-444444444444'
                }
            } $Own
            # As in H1: the process holds the module's own session throughout, so the A18 session gate
            # passes, and the connection below records that same session again.
            function global:Get-MgContext {
                [pscustomobject]@{
                    AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                    ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                    Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
                }
            }
            $global:OERA10TokenCalls = 0
            $global:OERA10ConnectCalls = 0
            $global:OERA10DisconnectCalls = 0
            $global:OERA10LookupCalls = 0
            $global:OERA10GraphRequests = [System.Collections.Generic.List[string]]::new()
            $global:OERA10ArmRequests = [System.Collections.Generic.List[string]]::new()
            # MODULE-scope stubs for every transport the scenario reaches, removed again below,
            # unqualified from the module scope, before the runspace check reads it. Get-AzToken answers a
            # token for the tenant it was asked for, never a real one. Disconnect-MgGraph, which
            # Disconnect-OER calls, only counts. Invoke-MgGraphRequest and Invoke-WebRequest record the
            # request's URI only and answer an empty list. Resolve-OERTenantDomain throws as the real one
            # does for a domain the authority does not know; it replaces the module's own function in this
            # runspace's copy of the module, which ends with the runspace, and it stands between the module
            # and Invoke-RestMethod, so no lookup is sent. Hang guards: exit past a bound no step reaches.
            & (Get-Module Omnicit.EntraRBAC) {
                # BL-150: the subscription home tenant check answers Home, so the role assignment entry takes the
                # path this scenario is about. It replaces the module's own function in this runspace's copy of
                # the module, which ends with the runspace.
                function script:Get-OERSubscriptionHomeTenant {
                    [pscustomobject]@{ Scope = $null; SubscriptionId = $null; DisplayName = $null; Verdict = 'Home'; HomeTenantId = $null; SessionTenantId = $null; Reason = $null; ErrorRecord = $null }
                }
                function script:Get-AzToken {
                    [CmdletBinding()]
                    param([string]$Tenant, [string]$Resource, [string[]]$Scope, [string]$ClientId, [string]$Claim,
                        [switch]$Interactive, [switch]$DeviceCode, [switch]$ManagedIdentity, [switch]$Force,
                        [string]$ClientCertificatePath)
                    $global:OERA10TokenCalls++
                    if ($global:OERA10TokenCalls -gt 5) { exit }
                    [pscustomobject]@{
                        Token     = 'NOT-A-REAL-TOKEN-h8'
                        ExpiresOn = [System.DateTimeOffset]::UtcNow.AddHours(1)
                        Identity  = 'oer-a10-probe'
                        TenantId  = $Tenant
                    }
                }
                function script:Connect-MgGraph {
                    [CmdletBinding()]
                    param($AccessToken, [switch]$NoWelcome, $Environment)
                    $global:OERA10ConnectCalls++
                    if ($global:OERA10ConnectCalls -gt 5) { exit }
                }
                function script:Disconnect-MgGraph {
                    [CmdletBinding()]
                    param()
                    $global:OERA10DisconnectCalls++
                    if ($global:OERA10DisconnectCalls -gt 5) { exit }
                }
                function script:Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Body)
                    if ($global:OERA10GraphRequests.Count -ge 10) { exit }
                    $global:OERA10GraphRequests.Add([string]$Uri)
                    @{ value = @() }
                }
                function script:Invoke-WebRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Headers, [switch]$SkipHttpErrorCheck, $Body, $ContentType, $MaximumRedirection)
                    if ($global:OERA10ArmRequests.Count -ge 10) { exit }
                    $global:OERA10ArmRequests.Add([string]$Uri)
                    [pscustomobject]@{ StatusCode = 200; Content = '{"value":[]}'; Headers = @{} }
                }
                function script:Resolve-OERTenantDomain {
                    [CmdletBinding()]
                    param([string]$Domain, [string]$Environment)
                    $global:OERA10LookupCalls++
                    if ($global:OERA10LookupCalls -gt 5) { exit }
                    throw [System.InvalidOperationException]::new(
                        "The Microsoft Entra ID authority did not resolve '$Domain' to a tenant: (invalid_tenant, AADSTS90002)")
                }
            }
            # H1's document: one group, read by the handler itself through Graph, and one role assignment,
            # read by a nested Get-OERRoleAssignment through ARM.
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-a10-h8-{0}.json' -f [guid]::NewGuid().ToString('N'))
            Set-Content -Path $Doc -Encoding utf8 -Value (
                '{ "version": "1.0", "groups": [ { "displayName": "oer-a19-probe-group" } ], ' +
                '"roleAssignments": [ { "scope": "/subscriptions/88888888-8888-8888-8888-888888888888", ' +
                '"role": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "principal": "99999999-9999-9999-9999-999999999999" } ] }')
            # One turn of the loop, as at a prompt: no try anywhere up the stack. Tenant X's sign-in is
            # refused at its lookup, and the script carries on with the next statement.
            Connect-OER -TenantId 'contoso.onmicrosoft.com' -ClientId '33333333-3333-3333-3333-333333333333' -CertificatePath 'oer-a10-h8-not-a-file.pfx'
            $ConnectIds = (@($Error) | ForEach-Object { [string]$_.FullyQualifiedErrorId }) -join ' | '
            $Error.Clear()
            $Rows = @(Invoke-OERStructure -Path $Doc -WhatIf)
            $RefusedTokenCalls = $global:OERA10TokenCalls
            $RefusedConnectCalls = $global:OERA10ConnectCalls
            $RefusedGraphRequests = $global:OERA10GraphRequests.Count
            $RefusedArmRequests = $global:OERA10ArmRequests.Count
            $RefusedRecords = @($Error)
            [array]::Reverse($RefusedRecords)
            # The way out: Disconnect-OER, after which there is no session to be uncertain about, so a
            # command that names no tenant signs in afresh and sends ('organizations': the stub's token
            # names no tenant, so none is compared).
            Disconnect-OER
            $Error.Clear()
            $GraphBeforeFresh = $global:OERA10GraphRequests.Count
            $null = @(Get-OERGroup -All)
            $FreshGraphRequests = $global:OERA10GraphRequests.Count - $GraphBeforeFresh
            $FreshRecords = @($Error)
            # Then a Connect-OER that succeeds, for tenant A by its GUID, and the loop's next statement.
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444'
            $AfterRows = @(Invoke-OERStructure -Path $Doc -WhatIf)
            Remove-Item -Path $Doc
            'DOCUMENT REMOVED: {0}' -f (-not (Test-Path -LiteralPath $Doc))
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) {
                Remove-Item -Path function:Get-AzToken
                Remove-Item -Path function:Connect-MgGraph
                Remove-Item -Path function:Disconnect-MgGraph
                Remove-Item -Path function:Invoke-MgGraphRequest
                Remove-Item -Path function:Invoke-WebRequest
            }
            $Restored = foreach ($Name in 'Get-AzToken', 'Connect-MgGraph', 'Disconnect-MgGraph', 'Invoke-MgGraphRequest', 'Invoke-WebRequest') {
                $Resolved = & (Get-Module Omnicit.EntraRBAC) { param($N) Get-Command -Name $N -CommandType Function -ErrorAction Ignore } $Name
                [bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE')
            }
            'TRIPWIRE RESTORED: {0}' -f (@($Restored) -notcontains $false)
            'CONNECT IDS: {0}' -f $ConnectIds
            'LOOKUP CALLS: {0}' -f $global:OERA10LookupCalls
            'REFUSED TOKEN CALLS: {0}' -f $RefusedTokenCalls
            'REFUSED CONNECT CALLS: {0}' -f $RefusedConnectCalls
            'REFUSED GRAPH CALLS: {0}' -f $RefusedGraphRequests
            'REFUSED ARM CALLS: {0}' -f $RefusedArmRequests
            foreach ($Record in $RefusedRecords) {
                'REFUSED ERROR: {0} | {1} | {2}' -f [string]$Record.FullyQualifiedErrorId, [string]$Record.TargetObject, [string]$Record.Exception.Message
            }
            foreach ($Row in $Rows) { 'ROW: {0} | {1} | {2}' -f $Row.Section, $Row.Action, $Row.Detail }
            'DISCONNECT CALLS: {0}' -f $global:OERA10DisconnectCalls
            'FRESH GRAPH CALLS: {0}' -f $FreshGraphRequests
            foreach ($Record in $FreshRecords) { 'FRESH ERROR: {0} | {1}' -f [string]$Record.FullyQualifiedErrorId, [string]$Record.Exception.Message }
            'TOKEN CALLS: {0}' -f $global:OERA10TokenCalls
            'CONNECT CALLS: {0}' -f $global:OERA10ConnectCalls
            foreach ($Uri in $global:OERA10GraphRequests) { 'GRAPH: {0}' -f $Uri }
            'ARM CALLS: {0}' -f $global:OERA10ArmRequests.Count
            foreach ($Row in $AfterRows) { 'AFTER ROW: {0} | {1} | {2}' -f $Row.Section, $Row.Action, $Row.Detail }
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'DOCUMENT REMOVED: True'
        # Tenant X's sign-in was refused at its lookup, before any token request.
        @($R.Output | Where-Object { "$_" -like 'CONNECT IDS: *' })[0] | Should -Match 'TenantResolutionFailed'
        # The next statement, Invoke-OERStructure naming no tenant, made no token request, no lookup and
        # no connection, and sent no Graph and no ARM request.
        $R.Output | Should -Contain 'LOOKUP CALLS: 1'
        $R.Output | Should -Contain 'REFUSED TOKEN CALLS: 0'
        $R.Output | Should -Contain 'REFUSED CONNECT CALLS: 0'
        $R.Output | Should -Contain 'REFUSED GRAPH CALLS: 0'
        $R.Output | Should -Contain 'REFUSED ARM CALLS: 0'
        # Its own sign-in was refused for the uncertain session, naming it.
        @($R.Output | Where-Object { $_ -like 'REFUSED ERROR: SignInRefused,Initialize-OERAuth | Invoke-OERStructure | An earlier sign-in *' }).Count |
            Should -Be 1
        $Rows = @($R.Output | Where-Object { "$_" -like 'ROW: *' })
        # Both sections answered, and neither was planned: a refused read is not an absent object.
        @($Rows | Where-Object { $_ -like 'ROW: groups | *' }).Count | Should -BeGreaterThan 0
        @($Rows | Where-Object { $_ -like 'ROW: roleAssignments | *' }).Count | Should -BeGreaterThan 0
        @($Rows | Where-Object { $_ -match '^ROW: [^|]+ \| (Created|Updated|Removed) \|' }) | Should -BeNullOrEmpty
        @($Rows | Where-Object { $_ -match 'would create' }) | Should -BeNullOrEmpty
        # After Disconnect-OER a command that names no tenant signed in afresh and sent its request: the
        # stub's empty list is reported as GroupNotFound, the one error it wrote, and none is a refusal.
        $R.Output | Should -Contain 'DISCONNECT CALLS: 1'
        $R.Output | Should -Contain 'FRESH GRAPH CALLS: 1'
        @($R.Output | Where-Object { "$_".StartsWith('FRESH ERROR: ') }) | Should -Be @(
            'FRESH ERROR: GroupNotFound,Get-OERGroup | No group found for ''every group in the tenant''.')
        # After a Connect-OER that succeeded, the loop's statement signed in and sent its group read. The
        # tokens: the fresh sign-in's Microsoft Graph token, the connection's, then the document's ARM token.
        $R.Output | Should -Contain 'CONNECT CALLS: 2'
        $R.Output | Should -Contain 'TOKEN CALLS: 3'
        @($R.Output | Where-Object { "$_".StartsWith('GRAPH: ') -and "$_" -match 'oer-a19-probe-group' }).Count | Should -BeGreaterOrEqual 1
        @($R.Output | Where-Object { "$_" -like 'AFTER ROW: groups | *' -and "$_" -match 'would create' }).Count | Should -Be 1
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'every request is answered by a module-scope stub, and the refused command sends nothing'
    }

    It 'H10: after a Connect-OER whose -TenantAlias is bound but empty, Invoke-OERStructure without -TenantId, outside any try, requests no token and sends no Graph or ARM request (A10, BL-89, final review I1)' {
        # The loop of H8 over rows whose alias may be blank -- a profile list or a CSV with an empty cell.
        # A bound empty alias used to skip Connect-OER's alias block, so Connect-OER named no tenant:
        # it signed in to the current session's tenant (here a cached return of tenant A's app-only
        # session, the same app the loop uses for every row), and as Connect-OER's sign-in it cleared the
        # session-uncertain marker. The Invoke-OERStructure after it then planned the row's document in
        # tenant A. Nothing up the stack catches anything.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            # Tenant A's app-only certificate session for the loop's application, with a cached ARM token
            # for tenant A, as the previous row's successful Connect-OER left it. No sign-in was refused
            # before, so the marker is clear.
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'ClientCertificate'
                    ClientId = '33333333-3333-3333-3333-333333333333'; Environment = 'Global'; Access = 'Read'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    TokenTenantId = '44444444-4444-4444-4444-444444444444'
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                    ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-tenant-A' -AsPlainText -Force
                    ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    ArmResourceUrl = 'https://management.azure.com/'
                    ArmTokenTenantId = '44444444-4444-4444-4444-444444444444'
                }
            } $Own
            # As in H8: the process holds the module's own session throughout, so the A18 session gate
            # passes.
            function global:Get-MgContext {
                [pscustomobject]@{
                    AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                    ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                    Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
                }
            }
            $global:OERF1TokenCalls = 0
            $global:OERF1ConnectCalls = 0
            $global:OERF1LookupCalls = 0
            $global:OERF1GraphRequests = [System.Collections.Generic.List[string]]::new()
            $global:OERF1ArmRequests = [System.Collections.Generic.List[string]]::new()
            # MODULE-scope stubs for every transport the scenario could reach, as in H8, removed again
            # below, unqualified from the module scope. No step is expected to request a token, connect or
            # look a tenant up -- tenant A's session answers from the cache -- so each of those stubs only
            # counts. Resolve-OERTenantDomain stands between the module and Invoke-RestMethod, so no lookup
            # is sent. Hang guards: exit past a bound no step reaches.
            & (Get-Module Omnicit.EntraRBAC) {
                # BL-150: the subscription home tenant check answers Home, so the role assignment entry takes the
                # path this scenario is about. It replaces the module's own function in this runspace's copy of
                # the module, which ends with the runspace.
                function script:Get-OERSubscriptionHomeTenant {
                    [pscustomobject]@{ Scope = $null; SubscriptionId = $null; DisplayName = $null; Verdict = 'Home'; HomeTenantId = $null; SessionTenantId = $null; Reason = $null; ErrorRecord = $null }
                }
                function script:Get-AzToken {
                    [CmdletBinding()]
                    param([string]$Tenant, [string]$Resource, [string[]]$Scope, [string]$ClientId, [string]$Claim,
                        [switch]$Interactive, [switch]$DeviceCode, [switch]$ManagedIdentity, [switch]$Force,
                        [string]$ClientCertificatePath)
                    $global:OERF1TokenCalls++
                    if ($global:OERF1TokenCalls -gt 5) { exit }
                    [pscustomobject]@{
                        Token     = 'NOT-A-REAL-TOKEN-h10'
                        ExpiresOn = [System.DateTimeOffset]::UtcNow.AddHours(1)
                        Identity  = 'oer-f1-probe'
                        TenantId  = $Tenant
                    }
                }
                function script:Connect-MgGraph {
                    [CmdletBinding()]
                    param($AccessToken, [switch]$NoWelcome, $Environment)
                    $global:OERF1ConnectCalls++
                    if ($global:OERF1ConnectCalls -gt 5) { exit }
                }
                function script:Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Body)
                    if ($global:OERF1GraphRequests.Count -ge 10) { exit }
                    $global:OERF1GraphRequests.Add([string]$Uri)
                    @{ value = @() }
                }
                function script:Invoke-WebRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Headers, [switch]$SkipHttpErrorCheck, $Body, $ContentType, $MaximumRedirection)
                    if ($global:OERF1ArmRequests.Count -ge 10) { exit }
                    $global:OERF1ArmRequests.Add([string]$Uri)
                    [pscustomobject]@{ StatusCode = 200; Content = '{"value":[]}'; Headers = @{} }
                }
                function script:Resolve-OERTenantDomain {
                    [CmdletBinding()]
                    param([string]$Domain, [string]$Environment)
                    $global:OERF1LookupCalls++
                    if ($global:OERF1LookupCalls -gt 5) { exit }
                    throw [System.InvalidOperationException]::new('oer-f1-probe: no lookup is expected in this scenario.')
                }
            }
            # H1's document: one group, read by the handler itself through Graph, and one role assignment,
            # read by a nested Get-OERRoleAssignment through ARM.
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-f1-h10-{0}.json' -f [guid]::NewGuid().ToString('N'))
            Set-Content -Path $Doc -Encoding utf8 -Value (
                '{ "version": "1.0", "groups": [ { "displayName": "oer-a19-probe-group" } ], ' +
                '"roleAssignments": [ { "scope": "/subscriptions/88888888-8888-8888-8888-888888888888", ' +
                '"role": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "principal": "99999999-9999-9999-9999-999999999999" } ] }')
            # One turn of the loop with a blank alias, as at a prompt: no try anywhere up the stack.
            $Error.Clear()
            Connect-OER -TenantAlias '' -ClientId '33333333-3333-3333-3333-333333333333' -CertificatePath 'oer-f1-h10-not-a-file.pfx'
            $ConnectRecords = @($Error)
            $Error.Clear()
            $Rows = @(Invoke-OERStructure -Path $Doc -WhatIf)
            $RefusedTokenCalls = $global:OERF1TokenCalls
            $RefusedConnectCalls = $global:OERF1ConnectCalls
            $RefusedGraphRequests = $global:OERF1GraphRequests.Count
            $RefusedArmRequests = $global:OERF1ArmRequests.Count
            $RefusedRecords = @($Error)
            [array]::Reverse($RefusedRecords)
            # The control: the loop's next row names tenant A by its GUID with the same application, a
            # cached return that clears the marker, and the same document is then planned in tenant A --
            # so the stubs above do answer, and the zeros before are the refusal's.
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444' -ClientId '33333333-3333-3333-3333-333333333333' -CertificatePath 'oer-f1-h10-not-a-file.pfx'
            $AfterRows = @(Invoke-OERStructure -Path $Doc -WhatIf)
            Remove-Item -Path $Doc
            'DOCUMENT REMOVED: {0}' -f (-not (Test-Path -LiteralPath $Doc))
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) {
                Remove-Item -Path function:Get-AzToken
                Remove-Item -Path function:Connect-MgGraph
                Remove-Item -Path function:Invoke-MgGraphRequest
                Remove-Item -Path function:Invoke-WebRequest
            }
            $Restored = foreach ($Name in 'Get-AzToken', 'Connect-MgGraph', 'Invoke-MgGraphRequest', 'Invoke-WebRequest') {
                $Resolved = & (Get-Module Omnicit.EntraRBAC) { param($N) Get-Command -Name $N -CommandType Function -ErrorAction Ignore } $Name
                [bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE')
            }
            'TRIPWIRE RESTORED: {0}' -f (@($Restored) -notcontains $false)
            foreach ($Record in $ConnectRecords) {
                'CONNECT ERROR: {0} | {1}' -f [string]$Record.FullyQualifiedErrorId, [string]$Record.CategoryInfo.Category
            }
            'REFUSED TOKEN CALLS: {0}' -f $RefusedTokenCalls
            'REFUSED CONNECT CALLS: {0}' -f $RefusedConnectCalls
            'REFUSED GRAPH CALLS: {0}' -f $RefusedGraphRequests
            'REFUSED ARM CALLS: {0}' -f $RefusedArmRequests
            foreach ($Record in $RefusedRecords) {
                'REFUSED ERROR: {0} | {1} | {2}' -f [string]$Record.FullyQualifiedErrorId, [string]$Record.TargetObject, [string]$Record.Exception.Message
            }
            foreach ($Row in $Rows) { 'ROW: {0} | {1} | {2}' -f $Row.Section, $Row.Action, $Row.Detail }
            'LOOKUP CALLS: {0}' -f $global:OERF1LookupCalls
            'TOKEN CALLS: {0}' -f $global:OERF1TokenCalls
            'CONNECT CALLS: {0}' -f $global:OERF1ConnectCalls
            'GRAPH CALLS: {0}' -f $global:OERF1GraphRequests.Count
            'ARM CALLS: {0}' -f $global:OERF1ArmRequests.Count
            foreach ($Row in $AfterRows) { 'AFTER ROW: {0} | {1} | {2}' -f $Row.Section, $Row.Action, $Row.Detail }
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'DOCUMENT REMOVED: True'
        # The blank alias was refused by Connect-OER itself, before any sign-in.
        @($R.Output | Where-Object { "$_".StartsWith('CONNECT ERROR: ') }) | Should -Be @('CONNECT ERROR: InvalidTenantAlias,Connect-OER | InvalidArgument')
        # The next statement, Invoke-OERStructure naming no tenant, made no token request and no
        # connection, and sent no Graph and no ARM request.
        $R.Output | Should -Contain 'REFUSED TOKEN CALLS: 0'
        $R.Output | Should -Contain 'REFUSED CONNECT CALLS: 0'
        $R.Output | Should -Contain 'REFUSED GRAPH CALLS: 0'
        $R.Output | Should -Contain 'REFUSED ARM CALLS: 0'
        # Its own sign-in was refused for the uncertain session, naming it.
        @($R.Output | Where-Object { $_ -like 'REFUSED ERROR: SignInRefused,Initialize-OERAuth | Invoke-OERStructure | An earlier sign-in *' }).Count |
            Should -Be 1
        $Rows = @($R.Output | Where-Object { "$_" -like 'ROW: *' })
        # Both sections answered, and neither was planned: a refused read is not an absent object.
        @($Rows | Where-Object { $_ -like 'ROW: groups | *' }).Count | Should -BeGreaterThan 0
        @($Rows | Where-Object { $_ -like 'ROW: roleAssignments | *' }).Count | Should -BeGreaterThan 0
        @($Rows | Where-Object { $_ -match '^ROW: [^|]+ \| (Created|Updated|Removed) \|' }) | Should -BeNullOrEmpty
        @($Rows | Where-Object { $_ -match 'would create' }) | Should -BeNullOrEmpty
        # The control: no lookup and no token anywhere, and after the row naming tenant A the document's
        # group read and role assignment read went out and the group was planned.
        $R.Output | Should -Contain 'LOOKUP CALLS: 0'
        $R.Output | Should -Contain 'TOKEN CALLS: 0'
        $R.Output | Should -Contain 'CONNECT CALLS: 0'
        @($R.Output | Where-Object { "$_" -like 'GRAPH CALLS: *' })[0] | Should -Not -Be 'GRAPH CALLS: 0'
        @($R.Output | Where-Object { "$_" -like 'ARM CALLS: *' })[0] | Should -Not -Be 'ARM CALLS: 0'
        @($R.Output | Where-Object { "$_" -like 'AFTER ROW: groups | *' -and "$_" -match 'would create' }).Count | Should -Be 1
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'every request is answered by a module-scope stub, and the refused command sends nothing'
    }

    It 'H11: a loop row whose -TenantId is empty, outside any try, signs in nowhere and sends no Graph or ARM request, through Connect-OER and through Invoke-OERStructure -TenantId (A12, BL-94)' {
        # H10's loop over rows whose TENANT ID may be blank -- a CSV with an empty cell. A bound empty
        # -TenantId used to name no tenant: Connect-OER signed in to the current session's tenant (here a
        # cached return of tenant A's app-only session, the same app the loop uses for every row) and, as
        # Connect-OER's sign-in, cleared the session-uncertain marker, so the Invoke-OERStructure after it
        # planned the row's document in tenant A; and Invoke-OERStructure -TenantId '' itself signed in to
        # tenant A and planned it there. Connect-OER now refuses the value in its process block, after it
        # marks the session uncertain (InvalidTenantId), and every other public cmdlet refuses it at
        # parameter binding. Nothing up the stack catches anything.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            # H10's state: tenant A's app-only certificate session for the loop's application, with a
            # cached ARM token for tenant A, and the marker clear.
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'ClientCertificate'
                    ClientId = '33333333-3333-3333-3333-333333333333'; Environment = 'Global'; Access = 'Read'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    TokenTenantId = '44444444-4444-4444-4444-444444444444'
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                    ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-tenant-A' -AsPlainText -Force
                    ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    ArmResourceUrl = 'https://management.azure.com/'
                    ArmTokenTenantId = '44444444-4444-4444-4444-444444444444'
                }
            } $Own
            function global:Get-MgContext {
                [pscustomobject]@{
                    AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                    ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                    Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
                }
            }
            $global:OERA12TokenCalls = 0
            $global:OERA12ConnectCalls = 0
            $global:OERA12LookupCalls = 0
            $global:OERA12GraphRequests = [System.Collections.Generic.List[string]]::new()
            $global:OERA12ArmRequests = [System.Collections.Generic.List[string]]::new()
            # H10's module-scope stubs, removed again below, unqualified from the module scope. No step is
            # expected to request a token, connect or look a tenant up -- tenant A's session answers from
            # the cache -- so each of those stubs only counts. Hang guards: exit past a bound no step reaches.
            & (Get-Module Omnicit.EntraRBAC) {
                # BL-150: the subscription home tenant check answers Home, so the role assignment entry takes the
                # path this scenario is about. It replaces the module's own function in this runspace's copy of
                # the module, which ends with the runspace.
                function script:Get-OERSubscriptionHomeTenant {
                    [pscustomobject]@{ Scope = $null; SubscriptionId = $null; DisplayName = $null; Verdict = 'Home'; HomeTenantId = $null; SessionTenantId = $null; Reason = $null; ErrorRecord = $null }
                }
                function script:Get-AzToken {
                    [CmdletBinding()]
                    param([string]$Tenant, [string]$Resource, [string[]]$Scope, [string]$ClientId, [string]$Claim,
                        [switch]$Interactive, [switch]$DeviceCode, [switch]$ManagedIdentity, [switch]$Force,
                        [string]$ClientCertificatePath)
                    $global:OERA12TokenCalls++
                    if ($global:OERA12TokenCalls -gt 5) { exit }
                    [pscustomobject]@{
                        Token     = 'NOT-A-REAL-TOKEN-h11'
                        ExpiresOn = [System.DateTimeOffset]::UtcNow.AddHours(1)
                        Identity  = 'oer-a12-probe'
                        TenantId  = $Tenant
                    }
                }
                function script:Connect-MgGraph {
                    [CmdletBinding()]
                    param($AccessToken, [switch]$NoWelcome, $Environment)
                    $global:OERA12ConnectCalls++
                    if ($global:OERA12ConnectCalls -gt 5) { exit }
                }
                function script:Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Body)
                    if ($global:OERA12GraphRequests.Count -ge 10) { exit }
                    $global:OERA12GraphRequests.Add([string]$Uri)
                    @{ value = @() }
                }
                function script:Invoke-WebRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Headers, [switch]$SkipHttpErrorCheck, $Body, $ContentType, $MaximumRedirection)
                    if ($global:OERA12ArmRequests.Count -ge 10) { exit }
                    $global:OERA12ArmRequests.Add([string]$Uri)
                    [pscustomobject]@{ StatusCode = 200; Content = '{"value":[]}'; Headers = @{} }
                }
                function script:Resolve-OERTenantDomain {
                    [CmdletBinding()]
                    param([string]$Domain, [string]$Environment)
                    $global:OERA12LookupCalls++
                    if ($global:OERA12LookupCalls -gt 5) { exit }
                    throw [System.InvalidOperationException]::new('oer-a12-probe: no lookup is expected in this scenario.')
                }
            }
            # H1's document: one group, read by the handler itself through Graph, and one role assignment,
            # read by a nested Get-OERRoleAssignment through ARM.
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-a12-h11-{0}.json' -f [guid]::NewGuid().ToString('N'))
            Set-Content -Path $Doc -Encoding utf8 -Value (
                '{ "version": "1.0", "groups": [ { "displayName": "oer-a19-probe-group" } ], ' +
                '"roleAssignments": [ { "scope": "/subscriptions/88888888-8888-8888-8888-888888888888", ' +
                '"role": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "principal": "99999999-9999-9999-9999-999999999999" } ] }')
            $CsvRow = [pscustomobject]@{ TenantId = '' }
            # One turn of the loop with a blank tenant ID, as at a prompt: no try anywhere up the stack.
            $Error.Clear()
            Connect-OER -TenantId $CsvRow.TenantId -ClientId '33333333-3333-3333-3333-333333333333' -CertificatePath 'oer-a12-h11-not-a-file.pfx'
            $ConnectRecords = @($Error)
            $Error.Clear()
            $Rows = @(Invoke-OERStructure -Path $Doc -WhatIf)
            $RefusedRecords = @($Error)
            [array]::Reverse($RefusedRecords)
            # The loop's other shape: the tenant ID handed to the apply itself. Refused at binding, so the
            # command never runs, and the script carries on with its next statement.
            $Error.Clear()
            $BoundRows = @(Invoke-OERStructure -TenantId $CsvRow.TenantId -Path $Doc -WhatIf)
            $BindingRecords = @($Error)
            $BeforeControlTokenCalls = $global:OERA12TokenCalls
            $BeforeControlConnectCalls = $global:OERA12ConnectCalls
            $BeforeControlGraphRequests = $global:OERA12GraphRequests.Count
            $BeforeControlArmRequests = $global:OERA12ArmRequests.Count
            # The control: the loop's next row names tenant A by its GUID with the same application, a
            # cached return that clears the marker, and the same document is then planned in tenant A --
            # so the stubs above do answer, and the zeros before are the refusals'.
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444' -ClientId '33333333-3333-3333-3333-333333333333' -CertificatePath 'oer-a12-h11-not-a-file.pfx'
            $AfterRows = @(Invoke-OERStructure -Path $Doc -WhatIf)
            Remove-Item -Path $Doc
            'DOCUMENT REMOVED: {0}' -f (-not (Test-Path -LiteralPath $Doc))
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) {
                Remove-Item -Path function:Get-AzToken
                Remove-Item -Path function:Connect-MgGraph
                Remove-Item -Path function:Invoke-MgGraphRequest
                Remove-Item -Path function:Invoke-WebRequest
            }
            $Restored = foreach ($Name in 'Get-AzToken', 'Connect-MgGraph', 'Invoke-MgGraphRequest', 'Invoke-WebRequest') {
                $Resolved = & (Get-Module Omnicit.EntraRBAC) { param($N) Get-Command -Name $N -CommandType Function -ErrorAction Ignore } $Name
                [bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE')
            }
            'TRIPWIRE RESTORED: {0}' -f (@($Restored) -notcontains $false)
            foreach ($Record in $ConnectRecords) {
                'CONNECT ERROR: {0} | {1}' -f [string]$Record.FullyQualifiedErrorId, [string]$Record.CategoryInfo.Category
            }
            foreach ($Record in $RefusedRecords) {
                'REFUSED ERROR: {0} | {1} | {2}' -f [string]$Record.FullyQualifiedErrorId, [string]$Record.TargetObject, [string]$Record.Exception.Message
            }
            foreach ($Row in $Rows) { 'ROW: {0} | {1} | {2}' -f $Row.Section, $Row.Action, $Row.Detail }
            foreach ($Record in $BindingRecords) { 'BINDING ERROR: {0}' -f [string]$Record.FullyQualifiedErrorId }
            'BOUND ROWS: {0}' -f $BoundRows.Count
            'BEFORE CONTROL TOKEN CALLS: {0}' -f $BeforeControlTokenCalls
            'BEFORE CONTROL CONNECT CALLS: {0}' -f $BeforeControlConnectCalls
            'BEFORE CONTROL GRAPH CALLS: {0}' -f $BeforeControlGraphRequests
            'BEFORE CONTROL ARM CALLS: {0}' -f $BeforeControlArmRequests
            'LOOKUP CALLS: {0}' -f $global:OERA12LookupCalls
            'TOKEN CALLS: {0}' -f $global:OERA12TokenCalls
            'CONNECT CALLS: {0}' -f $global:OERA12ConnectCalls
            'GRAPH CALLS: {0}' -f $global:OERA12GraphRequests.Count
            'ARM CALLS: {0}' -f $global:OERA12ArmRequests.Count
            foreach ($Row in $AfterRows) { 'AFTER ROW: {0} | {1} | {2}' -f $Row.Section, $Row.Action, $Row.Detail }
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'DOCUMENT REMOVED: True'
        # The blank tenant ID was refused by Connect-OER itself, before any sign-in.
        @($R.Output | Where-Object { "$_".StartsWith('CONNECT ERROR: ') }) | Should -Be @('CONNECT ERROR: InvalidTenantId,Connect-OER | InvalidArgument')
        # The next statement, Invoke-OERStructure naming no tenant, was refused for the uncertain session.
        @($R.Output | Where-Object { $_ -like 'REFUSED ERROR: SignInRefused,Initialize-OERAuth | Invoke-OERStructure | An earlier sign-in *' }).Count |
            Should -Be 1
        $Rows = @($R.Output | Where-Object { "$_" -like 'ROW: *' })
        @($Rows | Where-Object { $_ -match '^ROW: [^|]+ \| (Created|Updated|Removed) \|' }) | Should -BeNullOrEmpty
        @($Rows | Where-Object { $_ -match 'would create' }) | Should -BeNullOrEmpty
        # Invoke-OERStructure -TenantId '' never ran: refused at parameter binding, with no row.
        @($R.Output | Where-Object { "$_".StartsWith('BINDING ERROR: ') }) | Should -Be @('BINDING ERROR: ParameterArgumentValidationError,Invoke-OERStructure')
        $R.Output | Should -Contain 'BOUND ROWS: 0'
        # Neither shape requested a token, connected or sent a Graph or ARM request.
        $R.Output | Should -Contain 'BEFORE CONTROL TOKEN CALLS: 0'
        $R.Output | Should -Contain 'BEFORE CONTROL CONNECT CALLS: 0'
        $R.Output | Should -Contain 'BEFORE CONTROL GRAPH CALLS: 0'
        $R.Output | Should -Contain 'BEFORE CONTROL ARM CALLS: 0'
        # The control: no lookup and no token anywhere, and after the row naming tenant A the document's
        # group read and role assignment read went out and the group was planned.
        $R.Output | Should -Contain 'LOOKUP CALLS: 0'
        $R.Output | Should -Contain 'TOKEN CALLS: 0'
        $R.Output | Should -Contain 'CONNECT CALLS: 0'
        @($R.Output | Where-Object { "$_" -like 'GRAPH CALLS: *' })[0] | Should -Not -Be 'GRAPH CALLS: 0'
        @($R.Output | Where-Object { "$_" -like 'ARM CALLS: *' })[0] | Should -Not -Be 'ARM CALLS: 0'
        @($R.Output | Where-Object { "$_" -like 'AFTER ROW: groups | *' -and "$_" -match 'would create' }).Count | Should -Be 1
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'every request is answered by a module-scope stub, and the refused commands send nothing'
    }

    It 'H12: after a Microsoft Graph renewal answered from another tenant, an Azure cmdlet without -TenantId, outside any try, sends no ARM request with the first tenant''s token (A13, BL-95)' {
        # BL-95: an organizations session -- an interactive sign-in that named no tenant -- holds tenant A's
        # Microsoft Graph and ARM tokens. The Graph token nears its expiry, and the next cmdlet's renewal
        # prompt is answered by an account of tenant B. The renewal used to carry tenant A's ARM token into
        # the rebuilt state, since the tenant label ('organizations'), the method, the client and the cloud
        # were unchanged, so the next Azure cmdlet found it cached and sent its request with tenant A's token
        # while every Microsoft Graph call went to tenant B -- for an Invoke-OERStructure -Prune, Azure role
        # assignments removed in tenant A. The ARM token is now carried only for the renewed Graph token's
        # tenant, so the Azure cmdlet acquires a new one, which is compared with the Graph token (F3): here
        # its prompt is answered by tenant A's account again, so it is refused with TenantMismatch, and the
        # cmdlet carries on, latched, and sends nothing. Nothing up the stack catches anything.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $Own = [pscustomobject]@{
                AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
            }
            # Tenant A's organizations session: its Graph token expires in a minute, its ARM token in an hour.
            & (Get-Module Omnicit.EntraRBAC) {
                param($C)
                $script:_OERAuthState = @{
                    TenantId = 'organizations'; AuthMethod = 'Interactive'
                    ClientId = ''; Environment = 'Global'
                    GraphTokenExpiry = [DateTime]::UtcNow.AddMinutes(1)
                    TokenTenantId = '44444444-4444-4444-4444-444444444444'
                    GraphSessionFingerprint = Get-OERGraphSessionFingerprint -Context $C
                    ArmToken = ConvertTo-SecureString 'NOT-A-REAL-TOKEN-tenant-A-arm' -AsPlainText -Force
                    ArmTokenExpiry = [DateTime]::UtcNow.AddHours(1)
                    ArmResourceUrl = 'https://management.azure.com/'
                    ArmTokenTenantId = '44444444-4444-4444-4444-444444444444'
                }
            } $Own
            # The process holds the module's own session throughout, so the A18 session gate passes, and
            # the renewal's connection records that same session again.
            function global:Get-MgContext {
                [pscustomobject]@{
                    AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                    ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = '44444444-4444-4444-4444-444444444444'
                    Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
                }
            }
            $global:OERA13GraphTokenCalls = 0
            $global:OERA13ArmTokenCalls = 0
            $global:OERA13ConnectCalls = 0
            $global:OERA13GraphRequests = [System.Collections.Generic.List[string]]::new()
            $global:OERA13ArmRequests = [System.Collections.Generic.List[string]]::new()
            # MODULE-scope stubs, removed again below, unqualified from the module scope. Get-AzToken answers
            # a Microsoft Graph request with a token issued by tenant B and an ARM request with one issued by
            # tenant A, never a real one. Invoke-WebRequest records which bearer it was handed -- a
            # NOT-A-REAL-TOKEN stand-in -- as a tenant label only. Hang guards: exit past a bound no step
            # reaches.
            & (Get-Module Omnicit.EntraRBAC) {
                function script:Get-AzToken {
                    [CmdletBinding()]
                    param([string]$Tenant, [string]$Resource, [string[]]$Scope, [string]$ClientId, [string]$Claim,
                        [switch]$Interactive, [switch]$DeviceCode, [switch]$ManagedIdentity, [switch]$Force)
                    if ($Resource -match 'management') {
                        $global:OERA13ArmTokenCalls++
                        if ($global:OERA13ArmTokenCalls -gt 5) { exit }
                        return [pscustomobject]@{
                            Token     = 'NOT-A-REAL-TOKEN-tenant-A-arm-new'
                            ExpiresOn = [System.DateTimeOffset]::UtcNow.AddHours(1)
                            Identity  = 'oer-a13-probe-a'
                            TenantId  = '44444444-4444-4444-4444-444444444444'
                        }
                    }
                    $global:OERA13GraphTokenCalls++
                    if ($global:OERA13GraphTokenCalls -gt 5) { exit }
                    [pscustomobject]@{
                        Token     = 'NOT-A-REAL-TOKEN-tenant-B-graph'
                        ExpiresOn = [System.DateTimeOffset]::UtcNow.AddHours(1)
                        Identity  = 'oer-a13-probe-b'
                        TenantId  = '55555555-5555-5555-5555-555555555555'
                    }
                }
                function script:Connect-MgGraph {
                    [CmdletBinding()]
                    param($AccessToken, [switch]$NoWelcome, $Environment)
                    $global:OERA13ConnectCalls++
                    if ($global:OERA13ConnectCalls -gt 5) { exit }
                }
                function script:Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Body)
                    if ($global:OERA13GraphRequests.Count -ge 10) { exit }
                    $global:OERA13GraphRequests.Add([string]$Uri)
                    @{ value = @() }
                }
                function script:Invoke-WebRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Headers, [switch]$SkipHttpErrorCheck, $Body, $ContentType, $MaximumRedirection)
                    if ($global:OERA13ArmRequests.Count -ge 10) { exit }
                    [string]$Bearer = [string]$Headers['Authorization']
                    [string]$Label = if ($Bearer -match 'tenant-A') { 'tenant A' } elseif ($Bearer -match 'tenant-B') { 'tenant B' } else { 'other' }
                    $global:OERA13ArmRequests.Add(('{0} | {1}' -f $Label, [string]$Uri))
                    [pscustomobject]@{ StatusCode = 200; Content = '{"value":[]}'; Headers = @{} }
                }
            }
            # The first cmdlet calls only Microsoft Graph and names no tenant: its sign-in renews the Graph
            # token, and the prompt is answered from tenant B.
            $Error.Clear()
            $null = @(Get-OERGroup -All)
            $RenewalRecords = @($Error)
            $RenewalGraphRequests = $global:OERA13GraphRequests.Count
            $ArmHeldAfterRenewal = & (Get-Module Omnicit.EntraRBAC) { [bool]$script:_OERAuthState.ArmToken }
            # The next cmdlet calls Azure Resource Manager and names no tenant. A plain call, as at a prompt.
            $Error.Clear()
            $Subscriptions = @(Get-OERSubscription)
            $AzureRecords = @($Error)
            [array]::Reverse($AzureRecords)
            $ArmHeldAfterAzure = & (Get-Module Omnicit.EntraRBAC) { [bool]$script:_OERAuthState.ArmToken }
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) {
                Remove-Item -Path function:Get-AzToken
                Remove-Item -Path function:Connect-MgGraph
                Remove-Item -Path function:Invoke-MgGraphRequest
                Remove-Item -Path function:Invoke-WebRequest
            }
            $Restored = foreach ($Name in 'Get-AzToken', 'Connect-MgGraph', 'Invoke-MgGraphRequest', 'Invoke-WebRequest') {
                $Resolved = & (Get-Module Omnicit.EntraRBAC) { param($N) Get-Command -Name $N -CommandType Function -ErrorAction Ignore } $Name
                [bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE')
            }
            'TRIPWIRE RESTORED: {0}' -f (@($Restored) -notcontains $false)
            foreach ($Record in $RenewalRecords) { 'RENEWAL ERROR: {0}' -f [string]$Record.FullyQualifiedErrorId }
            'RENEWAL GRAPH CALLS: {0}' -f $RenewalGraphRequests
            'ARM TOKEN HELD AFTER RENEWAL: {0}' -f $ArmHeldAfterRenewal
            foreach ($Record in $AzureRecords) { 'AZURE ERROR: {0} | {1}' -f [string]$Record.FullyQualifiedErrorId, [string]$Record.Exception.Message }
            'SUBSCRIPTIONS: {0}' -f $Subscriptions.Count
            'ARM TOKEN HELD AFTER AZURE: {0}' -f $ArmHeldAfterAzure
            'GRAPH TOKEN CALLS: {0}' -f $global:OERA13GraphTokenCalls
            'ARM TOKEN CALLS: {0}' -f $global:OERA13ArmTokenCalls
            'CONNECT CALLS: {0}' -f $global:OERA13ConnectCalls
            'ARM CALLS: {0}' -f $global:OERA13ArmRequests.Count
            foreach ($Request in $global:OERA13ArmRequests) { 'ARM: {0}' -f $Request }
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        # The renewal went out to tenant B: one Graph token, one connection and the group read, which the
        # stub's empty list reports as GroupNotFound. It dropped tenant A's ARM token.
        $R.Output | Should -Contain 'RENEWAL GRAPH CALLS: 1'
        @($R.Output | Where-Object { "$_".StartsWith('RENEWAL ERROR: ') }) | Should -Be @('RENEWAL ERROR: GroupNotFound,Get-OERGroup')
        $R.Output | Should -Contain 'ARM TOKEN HELD AFTER RENEWAL: False'
        # The Azure cmdlet acquired a new ARM token, which was issued by tenant A and refused against the
        # renewed Graph token, and then its request was refused: no ARM request left, with either token.
        $Text = $R.Errors -join "`n"
        $Text | Should -Match ([regex]::Escape(
            "The Azure Resource Manager token was issued for tenant '44444444-4444-4444-4444-444444444444', but the Microsoft Graph token of the same session was issued for tenant '55555555-5555-5555-5555-555555555555'"))
        $Azure = @($R.Output | Where-Object { "$_".StartsWith('AZURE ERROR: ') })
        @($Azure | Where-Object { $_ -like 'AZURE ERROR: TenantMismatch,Initialize-OERAuth | *' }).Count | Should -Be 1
        @($Azure | Where-Object { $_ -like 'AZURE ERROR: SignInRefused,*' }).Count | Should -BeGreaterOrEqual 1
        $R.Output | Should -Contain 'SUBSCRIPTIONS: 0'
        $R.Output | Should -Contain 'ARM TOKEN HELD AFTER AZURE: False'
        $R.Output | Should -Contain 'GRAPH TOKEN CALLS: 1'
        $R.Output | Should -Contain 'ARM TOKEN CALLS: 1'
        $R.Output | Should -Contain 'CONNECT CALLS: 1'
        $R.Output | Should -Contain 'ARM CALLS: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'every request is answered by a module-scope stub, and the refused command sends nothing'
    }

    It 'H13: two documents piped to Invoke-OERStructure without -TenantId, outside any try: after the first document''s sign-in fails, the second document is refused before any token call and the batch sends nothing (R14, A10)' {
        # Sprint 9 step 3, Ruling R14: without -TenantId, every document after one whose sign-in was
        # refused is refused too, and the batch sends nothing more. The process holds no session. The
        # first document's sign-in names no tenant and fails at its token call, which latches
        # Invoke-OERStructure and marks the session uncertain (A10). The second document's sign-in names
        # no tenant either, so it is refused for the uncertain session before any token call, and its
        # group read is refused by the latch. H4 is the control: the same pipeline WITH -TenantId, whose
        # second document signs in again and is planned. The token stub fails ONLY its first call and
        # answers every later one, so a second document that got past the refusal would sign in, connect
        # and send its group read. Nothing up the stack catches anything.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-OERWithConfirmAnswer -Answer '&No' -Script {
            Import-Module Omnicit.EntraRBAC
            $global:OERLatchTokenCalls = [System.Collections.Generic.List[string]]::new()
            $global:OERLatchConnectCalls = 0
            $global:OERLatchContextCalls = 0
            $global:OERLatchGraphTenant = $null
            $global:OERLatchContext = $null
            $global:OERLatchGraphRequests = [System.Collections.Generic.List[string]]::new()
            # MODULE-scope stubs, as in H4, removed again below before the runspace check reads the module
            # scope. Get-AzToken records 'graph <tenant>' or 'arm <tenant>', the tenant as Initialize-OERAuth
            # passes it; its FIRST call -- the first document's sign-in -- fails, and every later one answers
            # a token for the tenant it names, never a real one. Connect-MgGraph records a session for the
            # tenant of the last Microsoft Graph token, and Get-MgContext returns it. Invoke-MgGraphRequest
            # records the request's URI only and answers an empty list. Hang guards: exit past a bound no
            # step reaches.
            & (Get-Module Omnicit.EntraRBAC) {
                function script:Get-AzToken {
                    [CmdletBinding()]
                    param([string]$Tenant, [string]$Resource, [string[]]$Scope, [string]$ClientId, [string]$Claim,
                        [switch]$Interactive, [switch]$DeviceCode, [switch]$ManagedIdentity, [switch]$Force)
                    if ($global:OERLatchTokenCalls.Count -ge 5) { exit }
                    $Kind = if ($Resource -like '*graph*') { 'graph' } else { 'arm' }
                    $global:OERLatchTokenCalls.Add(('{0} {1}' -f $Kind, $Tenant))
                    if ($global:OERLatchTokenCalls.Count -eq 1) { throw [System.Exception]::new('AADSTS50076: interaction required.') }
                    if ($Kind -eq 'graph') { $global:OERLatchGraphTenant = $Tenant }
                    [pscustomobject]@{
                        Token     = 'NOT-A-REAL-TOKEN-' + $Kind
                        ExpiresOn = [System.DateTimeOffset]::UtcNow.AddHours(1)
                        Identity  = 'oer-r14-probe'
                        TenantId  = $Tenant
                    }
                }
                function script:Connect-MgGraph {
                    [CmdletBinding()]
                    param($AccessToken, [switch]$NoWelcome, $Environment)
                    $global:OERLatchConnectCalls++
                    if ($global:OERLatchConnectCalls -gt 5) { exit }
                    $global:OERLatchContext = [pscustomobject]@{
                        AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
                        ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = $global:OERLatchGraphTenant
                        Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
                    }
                }
                function script:Get-MgContext {
                    $global:OERLatchContextCalls++
                    if ($global:OERLatchContextCalls -gt 100) { exit }
                    $global:OERLatchContext
                }
                function script:Invoke-MgGraphRequest {
                    [CmdletBinding()]
                    param($Method, $Uri, $Body)
                    if ($global:OERLatchGraphRequests.Count -ge 5) { exit }
                    $global:OERLatchGraphRequests.Add([string]$Uri)
                    @{ value = @() }
                }
            }
            $Doc1 = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-r14-h13a-{0}.json' -f [guid]::NewGuid().ToString('N'))
            $Doc2 = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-r14-h13b-{0}.json' -f [guid]::NewGuid().ToString('N'))
            Set-Content -LiteralPath $Doc1 -Encoding utf8 -Value '{ "version": "1.0", "groups": [ { "displayName": "oer-r14-probe-1" } ] }'
            Set-Content -LiteralPath $Doc2 -Encoding utf8 -Value '{ "version": "1.0", "groups": [ { "displayName": "oer-r14-probe-2" } ] }'
            # A plain call, as at a prompt: no try anywhere up the stack, and no -TenantId.
            $Rows = @($Doc1, $Doc2 | Invoke-OERStructure -WhatIf)
            Remove-Item -LiteralPath $Doc1, $Doc2
            'DOCUMENTS REMOVED: {0}' -f (-not (Test-Path -LiteralPath $Doc1) -and -not (Test-Path -LiteralPath $Doc2))
            # Oldest first: $Error holds the newest record first.
            $Records = @($Error)
            [array]::Reverse($Records)
            # Unqualified, from the module scope: removes the nearest definition, which is the stub.
            & (Get-Module Omnicit.EntraRBAC) {
                Remove-Item -Path function:Get-AzToken
                Remove-Item -Path function:Connect-MgGraph
                Remove-Item -Path function:Get-MgContext
                Remove-Item -Path function:Invoke-MgGraphRequest
            }
            $Restored = foreach ($Name in 'Get-AzToken', 'Connect-MgGraph', 'Invoke-MgGraphRequest') {
                $Resolved = & (Get-Module Omnicit.EntraRBAC) { param($N) Get-Command -Name $N -CommandType Function -ErrorAction Ignore } $Name
                [bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE')
            }
            'TRIPWIRE RESTORED: {0}' -f (@($Restored) -notcontains $false)
            'CONTEXT STUB REMOVED: {0}' -f ($null -eq (& (Get-Module Omnicit.EntraRBAC) { Get-Command -Name Get-MgContext -CommandType Function -ErrorAction Ignore }))
            foreach ($Call in $global:OERLatchTokenCalls) { 'TOKEN: {0}' -f $Call }
            'CONNECT CALLS: {0}' -f $global:OERLatchConnectCalls
            foreach ($Uri in $global:OERLatchGraphRequests) { 'GRAPH: {0}' -f $Uri }
            foreach ($Row in $Rows) { 'ROW: {0} | {1} | {2} | {3}' -f $Row.Section, $Row.Item, $Row.Action, $Row.Detail }
            foreach ($Record in $Records) {
                'ERROR: {0} | {1} | {2}' -f [string]$Record.FullyQualifiedErrorId, [string]$Record.TargetObject, [string]$Record.Exception.Message
            }
            'ERROR IDS: {0}' -f ((@($Records) | ForEach-Object { [string]$_.FullyQualifiedErrorId }) -join ' | ')
            'END OF SCRIPT REACHED'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        $R.Output | Should -Contain 'DOCUMENTS REMOVED: True'
        # The two fixed texts of New-OERSignInRefusedError: the latch's, and the session-uncertain one.
        $Refused = 'The module''s sign-in for this command was refused, so Omnicit.EntraRBAC sends nothing for this command: this request was not sent. Run Connect-OER, or run a new command whose sign-in succeeds, to send requests again.'
        $Uncertain = 'An earlier sign-in in this PowerShell session failed or was refused, so the module''s session may not be the one that sign-in asked for, and Omnicit.EntraRBAC sends nothing for a command that names no tenant: this request was not sent. Name the tenant with -TenantId, or run Connect-OER or Disconnect-OER, to send requests again.'
        # One token call, the first document's. A sign-in that names no tenant ('organizations') passes
        # Get-AzToken no -Tenant at all, so the stub records an empty tenant. The second document's
        # sign-in was refused before its token call, and nothing connected.
        @($R.Output | Where-Object { "$_".StartsWith('TOKEN: ') }) | Should -Be @('TOKEN: graph ')
        $R.Output | Should -Contain 'CONNECT CALLS: 0'
        @($R.Output | Where-Object { "$_".StartsWith('GRAPH: ') }) | Should -BeNullOrEmpty
        # Both documents answered, each with its refused group read, and neither planned a creation.
        @($R.Output | Where-Object { "$_".StartsWith('ROW: ') }) | Should -Be @(
            ('ROW: groups | oer-r14-probe-1 | Failed | handler error: ' + $Refused)
            ('ROW: groups | oer-r14-probe-2 | Failed | handler error: ' + $Refused))
        # Oldest first: the first document's failed sign-in, which names no tenant ('organizations' is
        # its target), and its refused group read; then the second document's sign-in, refused for the
        # uncertain session and naming Invoke-OERStructure, and its refused group read.
        @($R.Output | Where-Object { "$_".StartsWith('ERROR: ') }) | Should -Be @(
            'ERROR: GraphTokenAcquisitionFailed,Initialize-OERAuth | organizations | Failed to acquire a Microsoft Graph token: AADSTS50076: interaction required.'
            ('ERROR: SignInRefused,Invoke-OERStructure | Invoke-OERStructure | ' + $Refused)
            ('ERROR: SignInRefused,Initialize-OERAuth | Invoke-OERStructure | ' + $Uncertain)
            ('ERROR: SignInRefused,Invoke-OERStructure | Invoke-OERStructure | ' + $Refused))
        $Ids = @($R.Output | Where-Object { "$_" -like 'ERROR IDS: *' })[0]
        $Ids | Should -Match 'GraphTokenAcquisitionFailed'
        $Ids | Should -Match 'SignInRefused'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0 -Because 'the first document sends nothing, and the second is refused before any token call'
    }
}

Describe 'A command whose sign-in a later command in the pipeline replaced sends nothing (A20, F-E)' {
    # Step 4b round 1's finding F-E: in a pipeline every begin block runs first, and almost every
    # public cmdlet signs in in its begin block, so New-OERGroup -TenantId A ... |
    # Add-OERGroupMember -TenantId B created the group in B: both sign-ins succeed, so neither the
    # latch nor the session gate sees it. These tests run the REAL Initialize-OERAuth, end to end, in a
    # runspace with no try anywhere, so a refused request is only stopped by the gate itself.
    #
    # Measured (2026-10-05, plain PowerShell): a downstream command's process block, and a command
    # inside a ForEach-Object script block, runs INSIDE the upstream command's output call, with the
    # upstream command's frame -- its own invocation -- still on the call stack; separate statements
    # do not have it. By the rule that any frame on the call stack whose memory differs refuses the
    # request, a downstream command that runs inside the output of a superseded command is refused
    # too: its requests are made while the upstream command runs, and the record names the innermost
    # frame whose memory differs -- the upstream command.
    #
    # The stand-ins handle a refused request the way the public cmdlets do (Get-OERGroup, for one):
    # each request in a try of its own, the record scrubbed and written as a non-terminating error, so
    # the command carries on to its next request. Measured: the gate's throw is a plain throw, and
    # caught nowhere it ends the whole script it runs in -- with stand-ins that did not catch, the
    # first refusal ended the runspace's script. Nothing else wraps the pipeline, the sign-ins or the
    # stand-ins.
    BeforeAll {
        # Runs one scenario in a runspace with no try, against the real Initialize-OERAuth. Every
        # transport it and the two wrappers reach is a MODULE-scope stub, so no call reaches the
        # tripwire's global functions; each has a hang guard (exit past a bound no scenario reaches)
        # and each is removed again below, unqualified from the module scope, before the runspace
        # check reads the module scope.
        #   Get-AzToken answers a token for exactly the tenant it was asked for (-Tenant, as
        #     Initialize-OERAuth passes it), so neither TenantMismatch check refuses it, for Microsoft
        #     Graph or Azure Resource Manager by the resource named, and records 'graph <tenant>' or
        #     'arm <tenant>'. A tenant the scenario maps in $global:OERA20GrantedTenants is answered
        #     with the token of the tenant it maps to instead, as a tenant named by domain is. Never a
        #     real token. Each token lasts the minutes the scenario queued in
        #     $global:OERA20TokenMinutes, in the order of the token calls, and an hour once the queue
        #     is empty.
        #   Connect-MgGraph records a session naming the tenant of the last Graph token, and
        #     Get-MgContext returns it, so after each sign-in the A18 session gate finds the module's
        #     own session: only the supersession gate can refuse.
        #   Invoke-MgGraphRequest and Invoke-WebRequest record the request's URI only (never a header)
        #     and answer an empty list -- except that the first $global:OERA20GraphRejections Graph
        #     requests are answered as a rejected token (InvalidAuthenticationToken) and the first
        #     $global:OERA20ArmRejections ARM requests with a 401, which a scenario sets before its
        #     pipeline. Both start at 0.
        # -Scenario runs in the module scope, in the same block that defines the stand-ins, so they
        # can call private functions; with -AtTopLevel it runs at the top of the script instead, as a
        # prompt would run it. The stand-ins have the shape of almost every public cmdlet:
        # Initialize-OERAuth called directly in the command's own begin block, the requests in its
        # process block, each caught and written as an error. Invoke-FirstProbe also forwards
        # -AuthMethod and -ClientId when they are given, as Connect-OER does. The tenants are
        # invented: A is 4444..., B is 7777....
        function script:Invoke-SupersessionPipelineProbe {
            param(
                [Parameter(Mandatory)][scriptblock]$Scenario,
                [switch]$AtTopLevel
            )
            $Text = @'
Import-Module Omnicit.EntraRBAC
$global:OERA20Context = $null
$global:OERA20GraphTenant = $null
$global:OERA20ConnectCalls = 0
$global:OERA20ContextCalls = 0
$global:OERA20TokenCalls = [System.Collections.Generic.List[string]]::new()
$global:OERA20GraphRequests = [System.Collections.Generic.List[string]]::new()
$global:OERA20ArmRequests = [System.Collections.Generic.List[string]]::new()
$global:OERA20TokenMinutes = [System.Collections.Generic.Queue[int]]::new()
$global:OERA20GrantedTenants = @{}
$global:OERA20GraphRejections = 0
$global:OERA20ArmRejections = 0
& (Get-Module Omnicit.EntraRBAC) {
    function script:Get-AzToken {
        [CmdletBinding()]
        param([string]$Tenant, [string]$Resource, [string[]]$Scope, [string]$ClientId, [string]$Claim,
            [switch]$Interactive, [switch]$DeviceCode, [switch]$ManagedIdentity, [switch]$Force)
        if ($global:OERA20TokenCalls.Count -ge 10) { exit }
        $Kind = if ($Resource -like '*graph*') { 'graph' } else { 'arm' }
        $global:OERA20TokenCalls.Add(('{0} {1}' -f $Kind, $Tenant))
        $Granted = if ($global:OERA20GrantedTenants.ContainsKey([string]$Tenant)) { $global:OERA20GrantedTenants[[string]$Tenant] } else { $Tenant }
        if ($Kind -eq 'graph') { $global:OERA20GraphTenant = $Granted }
        $Minutes = if ($global:OERA20TokenMinutes.Count -gt 0) { $global:OERA20TokenMinutes.Dequeue() } else { 60 }
        [pscustomobject]@{
            # BL-163: the Graph token carries one account's oid (a JWT payload of oid 8888...), since a
            # cached ARM token is carried over a Graph rebuild only for a known, unchanged account.
            # Built at run time, as New-TestToken in Initialize-OERAuth.Tests.ps1 does.
            Token     = if ($Kind -eq 'graph') {
                $Enc = { param([string]$Json) [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Json)).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
                '{0}.{1}.NOT-A-REAL-TOKEN-graph' -f (& $Enc '{"alg":"none","typ":"JWT"}'), (& $Enc '{"oid":"88888888-8888-8888-8888-888888888888"}')
            } else { 'NOT-A-REAL-TOKEN-arm' }
            ExpiresOn = [System.DateTimeOffset]::UtcNow.AddMinutes($Minutes)
            Identity  = 'oer-a20-probe'
            TenantId  = $Granted
        }
    }
    function script:Connect-MgGraph {
        [CmdletBinding()]
        param($AccessToken, [switch]$NoWelcome, $Environment)
        $global:OERA20ConnectCalls++
        if ($global:OERA20ConnectCalls -gt 10) { exit }
        $global:OERA20Context = [pscustomobject]@{
            AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
            ClientId = '33333333-3333-3333-3333-333333333333'; TenantId = $global:OERA20GraphTenant
            Account = $null; AppName = 'oer-test-app'; Environment = 'Global'; Scopes = @('Group.ReadWrite.All')
        }
    }
    function script:Get-MgContext {
        $global:OERA20ContextCalls++
        if ($global:OERA20ContextCalls -gt 100) { exit }
        $global:OERA20Context
    }
    function script:Invoke-MgGraphRequest {
        [CmdletBinding()]
        param($Method, $Uri, $Body)
        if ($global:OERA20GraphRequests.Count -ge 10) { exit }
        $global:OERA20GraphRequests.Add([string]$Uri)
        if ($global:OERA20GraphRejections -gt 0) {
            $global:OERA20GraphRejections--
            throw [System.Exception]::new('InvalidAuthenticationToken: token is expired')
        }
        @{ value = @() }
    }
    function script:Invoke-WebRequest {
        [CmdletBinding()]
        param($Method, $Uri, $Headers, [switch]$SkipHttpErrorCheck, $Body, $ContentType, $MaximumRedirection)
        if ($global:OERA20ArmRequests.Count -ge 10) { exit }
        $global:OERA20ArmRequests.Add([string]$Uri)
        if ($global:OERA20ArmRejections -gt 0) {
            $global:OERA20ArmRejections--
            return [pscustomobject]@{ StatusCode = 401; Content = ''; Headers = @{} }
        }
        [pscustomobject]@{ StatusCode = 200; Content = '{"value":[]}'; Headers = @{} }
    }
}
$Error.Clear()
$Output = @(& (Get-Module Omnicit.EntraRBAC) {
    function Invoke-FirstProbe {
        [CmdletBinding()]
        param([Parameter(ValueFromPipeline)]$InputObject, [string]$TenantId, [string]$AuthMethod, [string]$ClientId)
        begin {
            $AuthParams = @{ TenantId = $TenantId; IncludeARM = $true }
            if ($AuthMethod) { $AuthParams.AuthMethod = $AuthMethod }
            if ($ClientId) { $AuthParams.ClientId = $ClientId }
            Initialize-OERAuth @AuthParams
        }
        process {
            try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups?probe=Invoke-FirstProbe' } catch { Remove-OERErrorRecord -Record $PSItem; $PSCmdlet.WriteError($PSItem) }
            try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01&probe=Invoke-FirstProbe' } catch { Remove-OERErrorRecord -Record $PSItem; $PSCmdlet.WriteError($PSItem) }
            $InputObject
        }
    }
    function Invoke-SecondProbe {
        [CmdletBinding()]
        param([Parameter(ValueFromPipeline)]$InputObject, [string]$TenantId)
        begin { Initialize-OERAuth -TenantId $TenantId -IncludeARM }
        process {
            try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups?probe=Invoke-SecondProbe' } catch { Remove-OERErrorRecord -Record $PSItem; $PSCmdlet.WriteError($PSItem) }
            try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01&probe=Invoke-SecondProbe' } catch { Remove-OERErrorRecord -Record $PSItem; $PSCmdlet.WriteError($PSItem) }
            $InputObject
        }
    }
    function Invoke-OuterProbe {
        [CmdletBinding()]
        param([Parameter(ValueFromPipeline)]$InputObject, [string]$TenantId)
        begin { Initialize-OERAuth -TenantId $TenantId -IncludeARM }
        process {
            # A real public cmdlet without -TenantId: it signs in again in its own begin block, from
            # whatever state the module holds by then, and remembers it.
            $null = Get-OERGroup -Group 'oer-a20-probe'
            try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01&probe=Invoke-OuterProbe' } catch { Remove-OERErrorRecord -Record $PSItem; $PSCmdlet.WriteError($PSItem) }
            $InputObject
        }
    }
    function Invoke-UpProbe {
        [CmdletBinding()]
        param([Parameter(ValueFromPipeline)]$InputObject, [string]$TenantId)
        begin { Initialize-OERAuth -TenantId $TenantId }
        process {
            try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups?probe=Invoke-UpProbe-before' } catch { Remove-OERErrorRecord -Record $PSItem; $PSCmdlet.WriteError($PSItem) }
            $InputObject
            try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups?probe=Invoke-UpProbe-after' } catch { Remove-OERErrorRecord -Record $PSItem; $PSCmdlet.WriteError($PSItem) }
        }
    }
    function Invoke-DownProbe {
        [CmdletBinding()]
        param([string]$TenantId)
        begin { Initialize-OERAuth -TenantId $TenantId -IncludeARM }
        process {
            try { $null = Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups?probe=Invoke-DownProbe' } catch { Remove-OERErrorRecord -Record $PSItem; $PSCmdlet.WriteError($PSItem) }
            try { $null = Invoke-OERArmRequest -Path '/subscriptions?api-version=2022-12-01&probe=Invoke-DownProbe' } catch { Remove-OERErrorRecord -Record $PSItem; $PSCmdlet.WriteError($PSItem) }
        }
    }
__MODULE_SCENARIO__
})
$Output += @(
__TOP_SCENARIO__
)
# Oldest first: $Error holds the newest record first.
$Records = @($Error)
[array]::Reverse($Records)
$RecordLines = foreach ($Record in $Records) {
    'ERROR: {0} | {1} | {2}' -f [string]$Record.FullyQualifiedErrorId, [string]$Record.TargetObject, [string]$Record.Exception.Message
}
# Unqualified, from the module scope: removes the nearest definition, which is the stub.
& (Get-Module Omnicit.EntraRBAC) {
    Remove-Item -Path function:Get-AzToken
    Remove-Item -Path function:Connect-MgGraph
    Remove-Item -Path function:Get-MgContext
    Remove-Item -Path function:Invoke-MgGraphRequest
    Remove-Item -Path function:Invoke-WebRequest
}
$Restored = foreach ($Name in 'Get-AzToken', 'Connect-MgGraph', 'Invoke-MgGraphRequest', 'Invoke-WebRequest') {
    $Resolved = & (Get-Module Omnicit.EntraRBAC) { param($N) Get-Command -Name $N -CommandType Function -ErrorAction Ignore } $Name
    [bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE')
}
'TRIPWIRE RESTORED: {0}' -f (@($Restored) -notcontains $false)
'CONTEXT STUB REMOVED: {0}' -f ($null -eq (& (Get-Module Omnicit.EntraRBAC) { Get-Command -Name Get-MgContext -CommandType Function -ErrorAction Ignore }))
'OUTPUT COUNT: {0}' -f $Output.Count
foreach ($Call in $global:OERA20TokenCalls) { 'TOKEN: {0}' -f $Call }
foreach ($Uri in $global:OERA20GraphRequests) { 'GRAPH: {0}' -f $Uri }
foreach ($Uri in $global:OERA20ArmRequests) { 'ARM: {0}' -f $Uri }
$RecordLines
'END OF SCRIPT REACHED'
'@
            $ModuleScenario = if ($AtTopLevel) { '' } else { $Scenario.ToString() }
            $TopScenario = if ($AtTopLevel) { $Scenario.ToString() } else { '' }
            $Text = $Text.Replace('__MODULE_SCENARIO__', $ModuleScenario).Replace('__TOP_SCENARIO__', $TopScenario)
            Invoke-OERWithConfirmAnswer -Answer '&No' -Script ([scriptblock]::Create($Text))
        }

        # The text after a probe line's prefix, for every line that carries it.
        function script:Get-PipelineProbeLine {
            param([Parameter(Mandatory)]$Probe, [Parameter(Mandatory)][string]$Prefix)
            @($Probe.Output | Where-Object { "$_".StartsWith($Prefix) } | ForEach-Object { "$_".Substring($Prefix.Length) })
        }

        # The 'id | target' of every SignInSuperseded record a probe found in $Error, oldest first. The
        # id is the FullyQualifiedErrorId, so it ends in the name of the command that wrote the record
        # -- the command whose request was refused -- while the target is the command the gate named.
        function script:Get-PipelineProbeSuperseded {
            param([Parameter(Mandatory)]$Probe)
            @(Get-PipelineProbeLine -Probe $Probe -Prefix 'ERROR: ' | Where-Object { $_ -like 'SignInSuperseded*' } |
                    ForEach-Object { ($_ -split ' \| ')[0..1] -join ' | ' })
        }
    }

    It 'P1: two commands in one pipeline naming different tenants send nothing while the first one runs' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            'item' | Invoke-FirstProbe -TenantId '44444444-4444-4444-4444-444444444444' | Invoke-SecondProbe -TenantId '77777777-7777-7777-7777-777777777777'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # Both sign-ins succeeded, each with its own token for each resource: the second switched the
        # state to B before the first command's process block ran.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'arm 44444444-4444-4444-4444-444444444444'
            'graph 77777777-7777-7777-7777-777777777777', 'arm 77777777-7777-7777-7777-777777777777')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        # The first command's two requests, then the second command's two: the second runs inside the
        # first command's output, with the first command's frame on the call stack, so its requests
        # are made while the first command runs and every record names the first command.
        Get-PipelineProbeSuperseded -Probe $R | Should -Be @(
            'SignInSuperseded,Invoke-FirstProbe | Invoke-FirstProbe', 'SignInSuperseded,Invoke-FirstProbe | Invoke-FirstProbe'
            'SignInSuperseded,Invoke-SecondProbe | Invoke-FirstProbe', 'SignInSuperseded,Invoke-SecondProbe | Invoke-FirstProbe')
        # Each command carried on past its refusals, which it wrote as errors.
        $R.Output | Should -Contain 'OUTPUT COUNT: 1'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P1b: New-OERGroup -TenantId A piped to Add-OERGroupMember -TenantId B creates nothing' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -AtTopLevel -Scenario {
            New-OERGroup -TenantId '44444444-4444-4444-4444-444444444444' -DisplayName 'oer-a20-probe-group' |
                Add-OERGroupMember -TenantId '77777777-7777-7777-7777-777777777777' -PrincipalId '99999999-9999-9999-9999-999999999999'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # Both sign-ins succeeded: Add-OERGroupMember's begin block switched the state to B before
        # New-OERGroup's process block ran.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'graph 77777777-7777-7777-7777-777777777777')
        # Nothing was sent: the first request New-OERGroup attempts, its name lookup, is refused, and no
        # group reaches Add-OERGroupMember.
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -BeNullOrEmpty
        $R.Output | Should -Contain 'OUTPUT COUNT: 0'
        # New-OERGroup catches the refused lookup and reports it as GroupResolveFailed, carrying the
        # refusal's message; its catch scrubs the SignInSuperseded record itself from $Error, so the
        # record left is New-OERGroup's own, with the group name as its target.
        $Records = @(Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ')
        $Records.Count | Should -Be 1
        $Records[0] | Should -BeLike 'GroupResolveFailed,New-OERGroup | oer-a20-probe-group | *Run the commands as separate statements*'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P2: an outer command, its nested cmdlet and the command downstream of it send nothing while the outer command runs' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            'item' | Invoke-OuterProbe -TenantId '44444444-4444-4444-4444-444444444444' | Invoke-SecondProbe -TenantId '77777777-7777-7777-7777-777777777777'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # No third pair of token calls: the nested Get-OERGroup's sign-in is refused before the cache
        # answers (BL-91), and its read is refused by the transport.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'arm 44444444-4444-4444-4444-444444444444'
            'graph 77777777-7777-7777-7777-777777777777', 'arm 77777777-7777-7777-7777-777777777777')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        # The nested cmdlet's sign-in (BL-91: refused by Initialize-OERAuth, naming the outer command,
        # before any token request), its read, the outer command's ARM call, then the downstream
        # command's two, which run inside the outer command's output: all made while the outer command
        # runs, so each record names the outer command (the nested sign-in is refused at sign-in, and
        # remembers nothing).
        Get-PipelineProbeSuperseded -Probe $R | Should -Be @(
            'SignInSuperseded,Initialize-OERAuth | Invoke-OuterProbe'
            'SignInSuperseded,Get-OERGroup | Invoke-OuterProbe', 'SignInSuperseded,Invoke-OuterProbe | Invoke-OuterProbe'
            'SignInSuperseded,Invoke-SecondProbe | Invoke-OuterProbe', 'SignInSuperseded,Invoke-SecondProbe | Invoke-OuterProbe')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P3: the same pipeline naming the same tenant twice sends every request' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            'item' | Invoke-FirstProbe -TenantId '44444444-4444-4444-4444-444444444444' | Invoke-SecondProbe -TenantId '44444444-4444-4444-4444-444444444444'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # The second command's sign-in is a cached return of the first one's.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'arm 44444444-4444-4444-4444-444444444444')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @('v1.0/groups?probe=Invoke-FirstProbe', 'v1.0/groups?probe=Invoke-SecondProbe')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -Be @(
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-FirstProbe'
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-SecondProbe')
        Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | Should -BeNullOrEmpty
        $R.Output | Should -Contain 'OUTPUT COUNT: 1'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P4: two separate statements naming different tenants each send their requests' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            'item' | Invoke-FirstProbe -TenantId '44444444-4444-4444-4444-444444444444'
            'item' | Invoke-SecondProbe -TenantId '77777777-7777-7777-7777-777777777777'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'arm 44444444-4444-4444-4444-444444444444'
            'graph 77777777-7777-7777-7777-777777777777', 'arm 77777777-7777-7777-7777-777777777777')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @('v1.0/groups?probe=Invoke-FirstProbe', 'v1.0/groups?probe=Invoke-SecondProbe')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -Be @(
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-FirstProbe'
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-SecondProbe')
        Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | Should -BeNullOrEmpty
        $R.Output | Should -Contain 'OUTPUT COUNT: 2'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P5: a command that signs in to another tenant inside ForEach-Object over an upstream command''s output sends nothing while the upstream command runs' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            'item' | Invoke-UpProbe -TenantId '44444444-4444-4444-4444-444444444444' | ForEach-Object { Invoke-DownProbe -TenantId '77777777-7777-7777-7777-777777777777' }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # Down signs in to B inside Up's output call, after Up's first request went out under A.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444'
            'graph 77777777-7777-7777-7777-777777777777', 'arm 77777777-7777-7777-7777-777777777777')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @('v1.0/groups?probe=Invoke-UpProbe-before')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        # Down's Graph and ARM requests, then Up's second request, all made while Up runs: each record
        # names Up, the innermost frame whose memory differs (Down's own memory equals the state).
        Get-PipelineProbeSuperseded -Probe $R | Should -Be @(
            'SignInSuperseded,Invoke-DownProbe | Invoke-UpProbe', 'SignInSuperseded,Invoke-DownProbe | Invoke-UpProbe'
            'SignInSuperseded,Invoke-UpProbe | Invoke-UpProbe')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P6: a command whose sign-in was a cached return is refused the same way' {
        # The shape after Connect-OER: the first command names no tenant and signs in from the cache.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            'item' | Invoke-FirstProbe -TenantId '44444444-4444-4444-4444-444444444444'
            'item' | Invoke-FirstProbe | Invoke-SecondProbe -TenantId '77777777-7777-7777-7777-777777777777'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # No token call for the second statement's first command: a cached return.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'arm 44444444-4444-4444-4444-444444444444'
            'graph 77777777-7777-7777-7777-777777777777', 'arm 77777777-7777-7777-7777-777777777777')
        # Only the first statement's two requests went out.
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @('v1.0/groups?probe=Invoke-FirstProbe')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -Be @('https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-FirstProbe')
        Get-PipelineProbeSuperseded -Probe $R | Should -Be @(
            'SignInSuperseded,Invoke-FirstProbe | Invoke-FirstProbe', 'SignInSuperseded,Invoke-FirstProbe | Invoke-FirstProbe'
            'SignInSuperseded,Invoke-SecondProbe | Invoke-FirstProbe', 'SignInSuperseded,Invoke-SecondProbe | Invoke-FirstProbe')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    # P7-P9 are the positive controls for a sign-in that is NEW but keeps the identity: the forced
    # refresh of a rejected token, in each transport, and a token close to expiry. Each signs in again
    # while a remembering command runs, so the gate compares, and the request goes out. The session is
    # a user-assigned managed identity: an interactive-class session, whose refresh the wrappers
    # allow, and one whose identity carries a client, which a refresh keeps only by forwarding it.
    It 'P7: a Graph request rejected inside a one-tenant pipeline is retried after the forced refresh signs in again as the same identity' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            $global:OERA20GraphRejections = 1
            'item' | Invoke-FirstProbe -TenantId '44444444-4444-4444-4444-444444444444' -AuthMethod ManagedIdentity -ClientId 'cccccccc-cccc-cccc-cccc-cccccccccccc' |
                Invoke-SecondProbe -TenantId '44444444-4444-4444-4444-444444444444'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # The second command's sign-in was a cached return; the third Graph token is the forced
        # refresh's, a new connection made while Invoke-FirstProbe runs.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'arm 44444444-4444-4444-4444-444444444444'
            'graph 44444444-4444-4444-4444-444444444444')
        # The rejected request, its retry, then the second command's: the retry went out.
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @(
            'v1.0/groups?probe=Invoke-FirstProbe', 'v1.0/groups?probe=Invoke-FirstProbe', 'v1.0/groups?probe=Invoke-SecondProbe')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -Be @(
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-FirstProbe'
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-SecondProbe')
        Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | Should -BeNullOrEmpty
        $R.Output | Should -Contain 'OUTPUT COUNT: 1'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P8: an ARM request rejected with a 401 inside a one-tenant pipeline is retried after the forced refresh signs in again as the same identity' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            $global:OERA20ArmRejections = 1
            'item' | Invoke-FirstProbe -TenantId '44444444-4444-4444-4444-444444444444' -AuthMethod ManagedIdentity -ClientId 'cccccccc-cccc-cccc-cccc-cccccccccccc' |
                Invoke-SecondProbe -TenantId '44444444-4444-4444-4444-444444444444'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # The ARM refresh signs in for both resources again: a new connection made while
        # Invoke-FirstProbe runs.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'arm 44444444-4444-4444-4444-444444444444'
            'graph 44444444-4444-4444-4444-444444444444', 'arm 44444444-4444-4444-4444-444444444444')
        # The rejected request, its retry, then the second command's: the retry went out.
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -Be @(
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-FirstProbe'
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-FirstProbe'
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-SecondProbe')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @('v1.0/groups?probe=Invoke-FirstProbe', 'v1.0/groups?probe=Invoke-SecondProbe')
        Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | Should -BeNullOrEmpty
        $R.Output | Should -Contain 'OUTPUT COUNT: 1'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P9: a command that signs in while the first command''s tokens are within five minutes of expiry connects again as the same identity, and the first command sends' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            # The first command's Graph and ARM tokens last three minutes, inside the five-minute
            # margin of Initialize-OERAuth's cache.
            $global:OERA20TokenMinutes.Enqueue(3)
            $global:OERA20TokenMinutes.Enqueue(3)
            'item' | Invoke-FirstProbe -TenantId '44444444-4444-4444-4444-444444444444' -AuthMethod ManagedIdentity -ClientId 'cccccccc-cccc-cccc-cccc-cccccccccccc' |
                Invoke-SecondProbe -TenantId '44444444-4444-4444-4444-444444444444'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # Not a cached return: the second command's begin block connected again, for both resources,
        # before the first command's process block ran.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'arm 44444444-4444-4444-4444-444444444444'
            'graph 44444444-4444-4444-4444-444444444444', 'arm 44444444-4444-4444-4444-444444444444')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @('v1.0/groups?probe=Invoke-FirstProbe', 'v1.0/groups?probe=Invoke-SecondProbe')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -Be @(
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-FirstProbe'
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-SecondProbe')
        Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | Should -BeNullOrEmpty
        $R.Output | Should -Contain 'OUTPUT COUNT: 1'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    # P10-P13 are BL-76's end-to-end proofs. Invoke-OERStructure signs in in its PROCESS block, not
    # its begin block, so a command downstream of it -- here Connect-OER in a ForEach-Object -Begin,
    # which runs after Invoke-OERStructure's begin block and before its process block -- switches the
    # module's sign-in before the document is processed. Without -TenantId, Invoke-OERStructure's own
    # sign-in would inherit that session and remember it, so the supersession gate above could not see
    # it: the document must be refused before anything is signed in to or sent for it. Each scenario
    # writes its documents to temporary files and removes them again. The harness counts the
    # scenario's output but does not print it, so each scenario reports, as warnings (the answering
    # runspace returns them in $R.Warnings), whether its documents were removed and one 'ROW:' line per
    # StructureResult the run returned. Every Graph GET is answered with an empty list, so a document's
    # one group is read by name, not found, and reported Skipped under -WhatIf.
    It 'P10: Invoke-OERStructure without -TenantId sends nothing for its document when a command downstream of it signed in to another tenant before the document was processed (BL-76)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444'
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl76-p10-' + [System.IO.Path]::GetRandomFileName() + '.json')
            Set-Content -LiteralPath $Doc -Value '{ "version": "1.0", "groups": [ { "displayName": "oer-bl76-probe" } ] }' -Encoding utf8
            $Rows = @(Invoke-OERStructure -Path $Doc -WhatIf | ForEach-Object -Begin { Connect-OER -TenantId '77777777-7777-7777-7777-777777777777' } -Process { $_ })
            Remove-Item -LiteralPath $Doc
            Write-Warning ('DOCUMENT REMOVED: {0}' -f (-not (Test-Path -LiteralPath $Doc)))
            foreach ($Row in $Rows) { Write-Warning ('ROW: {0} | {1} | {2} | {3}' -f $Row.Section, $Row.Item, $Row.Action, $Row.Detail) }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        $R.Warnings | Should -Contain 'DOCUMENT REMOVED: True'
        # The two Connect-OER sign-ins, and no token for the document: it was refused before its own
        # sign-in.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'graph 77777777-7777-7777-7777-777777777777')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        # One record, written by Invoke-OERStructure and naming it, and no other record.
        Get-PipelineProbeSuperseded -Probe $R | Should -Be @('SignInSuperseded,Invoke-OERStructure | Invoke-OERStructure')
        $Records = @(Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ')
        $Records.Count | Should -Be 1
        $Records[0] | Should -BeLike '*after Invoke-OERStructure began, so Invoke-OERStructure did not apply this document and Omnicit.EntraRBAC sent nothing for it.*'
        @($R.Warnings | Where-Object { "$_".StartsWith('ROW: ') }) | Should -BeNullOrEmpty
        $R.Output | Should -Contain 'OUTPUT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P11: Invoke-OERStructure without -TenantId applies its document when the command downstream of it signs in again as the same identity (BL-76 control)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444'
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl76-p11-' + [System.IO.Path]::GetRandomFileName() + '.json')
            Set-Content -LiteralPath $Doc -Value '{ "version": "1.0", "groups": [ { "displayName": "oer-bl76-probe" } ] }' -Encoding utf8
            $Rows = @(Invoke-OERStructure -Path $Doc -WhatIf | ForEach-Object -Begin { Connect-OER -TenantId '44444444-4444-4444-4444-444444444444' } -Process { $_ })
            Remove-Item -LiteralPath $Doc
            Write-Warning ('DOCUMENT REMOVED: {0}' -f (-not (Test-Path -LiteralPath $Doc)))
            foreach ($Row in $Rows) { Write-Warning ('ROW: {0} | {1} | {2} | {3}' -f $Row.Section, $Row.Item, $Row.Action, $Row.Detail) }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        $R.Warnings | Should -Contain 'DOCUMENT REMOVED: True'
        # The downstream Connect-OER and the document's own sign-in were both cached returns of the
        # first sign-in.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @('graph 44444444-4444-4444-4444-444444444444')
        # The document's group read went out, and the run planned the group's creation.
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @('v1.0/groups?$filter=displayName eq ''oer-bl76-probe''&$select=id,displayName')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | Should -BeNullOrEmpty
        @($R.Warnings | Where-Object { "$_".StartsWith('ROW: ') }) | Should -Be @('ROW: groups | oer-bl76-probe | Skipped | would create group oer-bl76-probe')
        $R.Output | Should -Contain 'OUTPUT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P12: Invoke-OERStructure -TenantId signs in to the tenant it names again and applies there, as before, when a command downstream of it signed in to another tenant' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444'
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl76-p12-' + [System.IO.Path]::GetRandomFileName() + '.json')
            Set-Content -LiteralPath $Doc -Value '{ "version": "1.0", "groups": [ { "displayName": "oer-bl76-probe" } ] }' -Encoding utf8
            $Rows = @(Invoke-OERStructure -Path $Doc -TenantId '44444444-4444-4444-4444-444444444444' -WhatIf |
                    ForEach-Object -Begin { Connect-OER -TenantId '77777777-7777-7777-7777-777777777777' } -Process { $_ })
            Remove-Item -LiteralPath $Doc
            Write-Warning ('DOCUMENT REMOVED: {0}' -f (-not (Test-Path -LiteralPath $Doc)))
            foreach ($Row in $Rows) { Write-Warning ('ROW: {0} | {1} | {2} | {3}' -f $Row.Section, $Row.Item, $Row.Action, $Row.Detail) }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        $R.Warnings | Should -Contain 'DOCUMENT REMOVED: True'
        # The document's own sign-in named A while the state held B: a new token for A, as before.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'graph 77777777-7777-7777-7777-777777777777'
            'graph 44444444-4444-4444-4444-444444444444')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @('v1.0/groups?$filter=displayName eq ''oer-bl76-probe''&$select=id,displayName')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        # No record at all: Invoke-OERStructure did not compare, and its sign-in remembered A, the
        # identity the state then carried.
        Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | Should -BeNullOrEmpty
        @($R.Warnings | Where-Object { "$_".StartsWith('ROW: ') }) | Should -Be @('ROW: groups | oer-bl76-probe | Skipped | would create group oer-bl76-probe')
        $R.Output | Should -Contain 'OUTPUT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P13: two documents piped to Invoke-OERStructure from a process that holds no session are both applied: the first sign-in is the session the second document is compared with (BL-76)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            $Doc1 = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl76-p13a-' + [System.IO.Path]::GetRandomFileName() + '.json')
            $Doc2 = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl76-p13b-' + [System.IO.Path]::GetRandomFileName() + '.json')
            Set-Content -LiteralPath $Doc1 -Value '{ "version": "1.0", "groups": [ { "displayName": "oer-bl76-probe-1" } ] }' -Encoding utf8
            Set-Content -LiteralPath $Doc2 -Value '{ "version": "1.0", "groups": [ { "displayName": "oer-bl76-probe-2" } ] }' -Encoding utf8
            $Rows = @($Doc1, $Doc2 | Invoke-OERStructure -WhatIf)
            Remove-Item -LiteralPath $Doc1, $Doc2
            Write-Warning ('DOCUMENT REMOVED: {0}' -f (-not (Test-Path -LiteralPath $Doc1) -and -not (Test-Path -LiteralPath $Doc2)))
            foreach ($Row in $Rows) { Write-Warning ('ROW: {0} | {1} | {2} | {3}' -f $Row.Section, $Row.Item, $Row.Action, $Row.Detail) }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        $R.Warnings | Should -Contain 'DOCUMENT REMOVED: True'
        # One sign-in, by the first document, to no named tenant ('organizations' sends no -Tenant);
        # the second document's sign-in was a cached return of it.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @('graph ')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @(
            'v1.0/groups?$filter=displayName eq ''oer-bl76-probe-1''&$select=id,displayName'
            'v1.0/groups?$filter=displayName eq ''oer-bl76-probe-2''&$select=id,displayName')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | Should -BeNullOrEmpty
        @($R.Warnings | Where-Object { "$_".StartsWith('ROW: ') }) | Should -Be @(
            'ROW: groups | oer-bl76-probe-1 | Skipped | would create group oer-bl76-probe-1'
            'ROW: groups | oer-bl76-probe-2 | Skipped | would create group oer-bl76-probe-2')
        $R.Output | Should -Contain 'OUTPUT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    # P14-P17 are BL-81's end-to-end proofs. The three builders that look a name up --
    # New-OERAccessPackageApprovalStage, New-OERAccessPackageRequestorScope and
    # New-OERAccessReviewStage -- sign in only in their PROCESS block, through that lookup, so a
    # command downstream of one -- Connect-OER in a ForEach-Object -Begin, as in P10 -- switches the
    # module's sign-in before the name is looked up. Without -TenantId the lookup's sign-in would
    # inherit that session and remember it, so the supersession gate above could not see it: the
    # builder must refuse before it looks anything up. Each builder names one user, which it looks up
    # by user principal name. The builder's output is the scenario's output, so OUTPUT COUNT counts
    # what it built. Every Graph GET is answered with an empty list, so a user that IS looked up is
    # not found.
    It 'P14: New-OERAccessPackageApprovalStage without -TenantId looks nothing up when a command downstream of it signed in to another tenant before the lookup (BL-81)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444'
            New-OERAccessPackageApprovalStage -DurationDays 7 -User 'person1@example.com' |
                ForEach-Object -Begin { Connect-OER -TenantId '77777777-7777-7777-7777-777777777777' } -Process { $_ }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # The two Connect-OER sign-ins, and no token for the lookup: it was refused before its sign-in.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'graph 77777777-7777-7777-7777-777777777777')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        # One record, written by the builder and naming it, and no other record.
        Get-PipelineProbeSuperseded -Probe $R | Should -Be @('SignInSuperseded,New-OERAccessPackageApprovalStage | New-OERAccessPackageApprovalStage')
        $Records = @(Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ')
        $Records.Count | Should -Be 1
        $Records[0] | Should -BeLike '*after New-OERAccessPackageApprovalStage began, so Omnicit.EntraRBAC sends nothing*'
        $R.Output | Should -Contain 'OUTPUT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P15: New-OERAccessPackageRequestorScope without -TenantId looks nothing up when a command downstream of it signed in to another tenant before the lookup (BL-81)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444'
            New-OERAccessPackageRequestorScope -Scope SpecificDirectoryUsers -User 'person1@example.com' |
                ForEach-Object -Begin { Connect-OER -TenantId '77777777-7777-7777-7777-777777777777' } -Process { $_ }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'graph 77777777-7777-7777-7777-777777777777')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        Get-PipelineProbeSuperseded -Probe $R | Should -Be @('SignInSuperseded,New-OERAccessPackageRequestorScope | New-OERAccessPackageRequestorScope')
        $Records = @(Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ')
        $Records.Count | Should -Be 1
        $Records[0] | Should -BeLike '*after New-OERAccessPackageRequestorScope began, so Omnicit.EntraRBAC sends nothing*'
        $R.Output | Should -Contain 'OUTPUT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P16: New-OERAccessReviewStage without -TenantId looks nothing up when a command downstream of it signed in to another tenant before the lookup (BL-81)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444'
            New-OERAccessReviewStage -DurationInDays 7 -Reviewer 'person1@example.com' |
                ForEach-Object -Begin { Connect-OER -TenantId '77777777-7777-7777-7777-777777777777' } -Process { $_ }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'graph 77777777-7777-7777-7777-777777777777')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        Get-PipelineProbeSuperseded -Probe $R | Should -Be @('SignInSuperseded,New-OERAccessReviewStage | New-OERAccessReviewStage')
        $Records = @(Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ')
        $Records.Count | Should -Be 1
        $Records[0] | Should -BeLike '*after New-OERAccessReviewStage began, so Omnicit.EntraRBAC sends nothing*'
        $R.Output | Should -Contain 'OUTPUT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P17: New-OERAccessReviewStage without -TenantId looks its reviewer up when the command downstream of it signs in again as the same identity (BL-81 control)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444'
            New-OERAccessReviewStage -DurationInDays 7 -Reviewer 'person1@example.com' |
                ForEach-Object -Begin { Connect-OER -TenantId '44444444-4444-4444-4444-444444444444' } -Process { $_ }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # The downstream Connect-OER and the lookup's own sign-in were both cached returns of the first
        # sign-in.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @('graph 44444444-4444-4444-4444-444444444444')
        # The reviewer's lookup went out.
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @('v1.0/users?$filter=userPrincipalName eq ''person1%40example.com''&$select=id,userPrincipalName')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        # Nothing was superseded: the one record is the builder's own not-found for the empty answer.
        Get-PipelineProbeSuperseded -Probe $R | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | Should -Be @(
            'UserNotFound,New-OERAccessReviewStage | person1@example.com | User ''person1@example.com'' not found.')
        $R.Output | Should -Contain 'OUTPUT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    # P18 is BL-77's end-to-end proof. The identity a sign-in remembers takes its tenant term from the
    # tenant the Microsoft Graph token was issued for, so one tenant named by its tenant ID on the
    # first command of a pipeline and by its domain on the second is one identity: the second
    # command's sign-in does not supersede the first's. Before BL-77 the two names were two identities
    # and the first command's requests were refused with SignInSuperseded. The domain is resolved by a
    # MODULE-scope stub of Resolve-OERTenantDomain, defined in the scenario, that stands between the
    # module and Invoke-RestMethod, so no lookup is sent; it replaces the module's own function in this
    # runspace's copy of the module, which ends with the runspace, and it exits past five calls.
    It 'P18: two commands in one pipeline naming one tenant, the first by its tenant ID and the second by its domain, both send (BL-77)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            $global:OERA20ResolveCalls = 0
            function script:Resolve-OERTenantDomain {
                [CmdletBinding()]
                param([string]$Domain, [string]$Environment)
                $global:OERA20ResolveCalls++
                if ($global:OERA20ResolveCalls -gt 5) { exit }
                '44444444-4444-4444-4444-444444444444'
            }
            # The tokens requested for the domain are issued for the tenant it resolves to.
            $global:OERA20GrantedTenants['contoso.onmicrosoft.com'] = '44444444-4444-4444-4444-444444444444'
            'item' | Invoke-FirstProbe -TenantId '44444444-4444-4444-4444-444444444444' | Invoke-SecondProbe -TenantId 'contoso.onmicrosoft.com'
            Write-Warning ('RESOLVER CALLS: {0}' -f $global:OERA20ResolveCalls)
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # The positive proof that the domain was looked up and signed in: one lookup, and a new pair of
        # tokens requested for the domain as named, each answered for tenant A.
        $R.Warnings | Should -Contain 'RESOLVER CALLS: 1'
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'arm 44444444-4444-4444-4444-444444444444'
            'graph contoso.onmicrosoft.com', 'arm contoso.onmicrosoft.com')
        # The second sign-in switched the state's TenantId to the domain before the first command's
        # process block ran, and both tokens were issued for tenant A: every request goes out.
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @('v1.0/groups?probe=Invoke-FirstProbe', 'v1.0/groups?probe=Invoke-SecondProbe')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -Be @(
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-FirstProbe'
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-SecondProbe')
        Get-PipelineProbeSuperseded -Probe $R | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | Should -BeNullOrEmpty
        $R.Output | Should -Contain 'OUTPUT COUNT: 1'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P18b: the same pipeline whose token for the domain comes back from another tenant is refused with TenantMismatch, and nothing is replaced silently (BL-77 control)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            $global:OERA20ResolveCalls = 0
            function script:Resolve-OERTenantDomain {
                [CmdletBinding()]
                param([string]$Domain, [string]$Environment)
                $global:OERA20ResolveCalls++
                if ($global:OERA20ResolveCalls -gt 5) { exit }
                '44444444-4444-4444-4444-444444444444'
            }
            # The domain resolves to tenant A, but the token requested for it is issued by tenant B.
            $global:OERA20GrantedTenants['contoso.onmicrosoft.com'] = '77777777-7777-7777-7777-777777777777'
            'item' | Invoke-FirstProbe -TenantId '44444444-4444-4444-4444-444444444444' | Invoke-SecondProbe -TenantId 'contoso.onmicrosoft.com'
            Write-Warning ('RESOLVER CALLS: {0}' -f $global:OERA20ResolveCalls)
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # The positive proof that the second sign-in got as far as the Graph token: one lookup, and a
        # Graph token requested for the domain, which was refused before any ARM token was requested.
        $R.Warnings | Should -Contain 'RESOLVER CALLS: 1'
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'arm 44444444-4444-4444-4444-444444444444'
            'graph contoso.onmicrosoft.com')
        # The refused sign-in left the first command's session as it was: only the first command's
        # requests went out, and the second command's were refused as the refused command's.
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @('v1.0/groups?probe=Invoke-FirstProbe')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -Be @('https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-FirstProbe')
        Get-PipelineProbeSuperseded -Probe $R | Should -BeNullOrEmpty
        $Ids = @(Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | ForEach-Object { ($_ -split ',')[0] })
        $Ids | Should -Be @('TenantMismatch', 'SignInRefused', 'SignInRefused')
        (Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ')[0] | Should -BeLike '*issued for tenant ''77777777-7777-7777-7777-777777777777'', not for the requested tenant ''contoso.onmicrosoft.com'' (tenant ID ''44444444-4444-4444-4444-444444444444'')*'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    # P18c and P18d are BL-77's end-to-end proofs for a sign-in that names no tenant. Invoke-FirstProbe
    # without -TenantId calls Initialize-OERAuth with an empty -TenantId, which names no tenant: the
    # state's tenant is 'organizations', and the token requests carry no -Tenant at all, so the stub
    # records an empty tenant and $global:OERA20GrantedTenants[''] says which tenant answers them. The
    # identity's tenant term is the tenant the Microsoft Graph token was issued for when that is a GUID,
    # so a first command that names no tenant and a second that names, by tenant ID, the tenant the
    # first one's token came from are one identity, and both send. Before BL-77 the term was the NAME,
    # so 'organizations' and a tenant ID were two identities and every request in P18c was refused with
    # SignInSuperseded, as P18d's are. P18d shows the gate still refuses when the tenants really
    # differ. The session cache is still keyed on the tenant as named, so the second command signs in
    # again in both.
    It 'P18c: two commands in one pipeline, the first naming no tenant and the second naming the tenant its token was issued for by tenant ID, both send (BL-77)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            # The tokens requested with no tenant are issued for tenant A.
            $global:OERA20GrantedTenants[''] = '44444444-4444-4444-4444-444444444444'
            'item' | Invoke-FirstProbe | Invoke-SecondProbe -TenantId '44444444-4444-4444-4444-444444444444'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # The first sign-in's pair, requested with no tenant, then the second's, requested for tenant A
        # by tenant ID: the second sign-in is not a cached return of the first.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph ', 'arm '
            'graph 44444444-4444-4444-4444-444444444444', 'arm 44444444-4444-4444-4444-444444444444')
        # The second sign-in switched the state's TenantId from 'organizations' to tenant A's ID before
        # the first command's process block ran, and both Graph tokens were issued for tenant A: every
        # request goes out.
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @('v1.0/groups?probe=Invoke-FirstProbe', 'v1.0/groups?probe=Invoke-SecondProbe')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -Be @(
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-FirstProbe'
            'https://management.azure.com/subscriptions?api-version=2022-12-01&probe=Invoke-SecondProbe')
        Get-PipelineProbeSuperseded -Probe $R | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | Should -BeNullOrEmpty
        $R.Output | Should -Contain 'OUTPUT COUNT: 1'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P18d: the same pipeline whose no-tenant sign-in is answered by another tenant is refused with SignInSuperseded (BL-77 control)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            # The tokens requested with no tenant are issued for tenant B, and the second command names A.
            $global:OERA20GrantedTenants[''] = '77777777-7777-7777-7777-777777777777'
            'item' | Invoke-FirstProbe | Invoke-SecondProbe -TenantId '44444444-4444-4444-4444-444444444444'
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        # Both sign-ins succeeded, as in P18c.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph ', 'arm '
            'graph 44444444-4444-4444-4444-444444444444', 'arm 44444444-4444-4444-4444-444444444444')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        # The first command remembers tenant B, the state now carries tenant A: its two requests are
        # refused, and so are the second command's two, made inside the first command's output with the
        # first command's frame on the call stack, so every record names the first command, as in P1.
        Get-PipelineProbeSuperseded -Probe $R | Should -Be @(
            'SignInSuperseded,Invoke-FirstProbe | Invoke-FirstProbe', 'SignInSuperseded,Invoke-FirstProbe | Invoke-FirstProbe'
            'SignInSuperseded,Invoke-SecondProbe | Invoke-FirstProbe', 'SignInSuperseded,Invoke-SecondProbe | Invoke-FirstProbe')
        # No other record, and all four carry the one text naming the first command.
        @(Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ').Count | Should -Be 4
        @(Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | ForEach-Object { ($_ -split ' \| ', 3)[2] } | Select-Object -Unique) | Should -Be @(
            'Another OER command in the same pipeline signed in to a different tenant or identity after Invoke-FirstProbe began, so Omnicit.EntraRBAC sends nothing while Invoke-FirstProbe runs: this request was not sent. Run the commands as separate statements, so that each one signs in and finishes before the next one starts.')
        $R.Output | Should -Contain 'OUTPUT COUNT: 1'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    # P19-P19d are BL-88's end-to-end proofs (A14). Invoke-OERStructure WITHOUT -TenantId called inside
    # a ForEach-Object script block begins only when that block runs, after every begin block of the
    # outer pipeline -- here after Connect-OER in a ForEach-Object -Begin downstream of it has signed in
    # to B. Its BL-76 snapshot is therefore taken under B, compares B with B, and its own sign-in is a
    # cached return of B that remembers B, so neither that check nor the supersession gate sees the
    # switch (the OPEN known limit under "A command sends nothing under a sign-in a later command
    # replaced" in docs/development/rationale.md). A document that names its tenant (tenantId, which
    # Get-OERInventory writes) still names A, so the comparison after the sign-in refuses it with
    # DocumentTenantMismatch before anything is read or written for it. No try anywhere: the refusal is
    # a non-terminating error and a return, and nothing else stops the document. Each scenario writes
    # its document to a temporary file and removes it again, and reports each StructureResult as a
    # 'ROW:' warning, as P10 does. Every Graph GET is answered with an empty list, so a document's one
    # group is read by name, not found, and reported Skipped under -WhatIf.
    It 'P19: Invoke-OERStructure without -TenantId inside a ForEach-Object script block sends nothing for a document whose tenantId names the tenant a command downstream of it switched away from (BL-88)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444'
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl88-p19-' + [System.IO.Path]::GetRandomFileName() + '.json')
            Set-Content -LiteralPath $Doc -Value '{ "version": "1.0", "tenantId": "44444444-4444-4444-4444-444444444444", "groups": [ { "displayName": "oer-bl88-probe" } ] }' -Encoding utf8
            $Rows = @(@(1) | ForEach-Object { Invoke-OERStructure -Path $Doc -WhatIf } | ForEach-Object -Begin { Connect-OER -TenantId '77777777-7777-7777-7777-777777777777' } -Process { $_ })
            Remove-Item -LiteralPath $Doc
            Write-Warning ('DOCUMENT REMOVED: {0}' -f (-not (Test-Path -LiteralPath $Doc)))
            foreach ($Row in $Rows) { Write-Warning ('ROW: {0} | {1} | {2} | {3}' -f $Row.Section, $Row.Item, $Row.Action, $Row.Detail) }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        $R.Warnings | Should -Contain 'DOCUMENT REMOVED: True'
        # The two Connect-OER sign-ins only: Invoke-OERStructure's own sign-in, naming no tenant, was a
        # cached return of B.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'graph 77777777-7777-7777-7777-777777777777')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        # One record, written by Invoke-OERStructure with the document's path as its target, and no
        # other record: neither BL-76's check nor the supersession gate refused anything.
        Get-PipelineProbeSuperseded -Probe $R | Should -BeNullOrEmpty
        $Records = @(Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ')
        $Records.Count | Should -Be 1
        $Records[0] | Should -BeLike 'DocumentTenantMismatch,Invoke-OERStructure | *oer-bl88-p19-*.json | *'
        $Records[0] | Should -BeLike '*names tenant ''44444444-4444-4444-4444-444444444444'', but the session''s Microsoft Graph token was issued for tenant ''77777777-7777-7777-7777-777777777777''. *'
        @($R.Warnings | Where-Object { "$_".StartsWith('ROW: ') }) | Should -BeNullOrEmpty
        $R.Output | Should -Contain 'OUTPUT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P19b: the same pipeline applies a document WITHOUT tenantId under the tenant the downstream command switched to (BL-88 control: the open form)' {
        # The known limit that stays open for a document that does not name its tenant: nothing the
        # command can see differs, so the document is applied under B. The texts tell the operator to
        # name -TenantId on Invoke-OERStructure in such a pipeline, or to run it as a statement of its
        # own. This control shows that P19's refusal comes from the document's tenantId alone.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444'
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl88-p19b-' + [System.IO.Path]::GetRandomFileName() + '.json')
            Set-Content -LiteralPath $Doc -Value '{ "version": "1.0", "groups": [ { "displayName": "oer-bl88-probe" } ] }' -Encoding utf8
            $Rows = @(@(1) | ForEach-Object { Invoke-OERStructure -Path $Doc -WhatIf } | ForEach-Object -Begin { Connect-OER -TenantId '77777777-7777-7777-7777-777777777777' } -Process { $_ })
            Remove-Item -LiteralPath $Doc
            Write-Warning ('DOCUMENT REMOVED: {0}' -f (-not (Test-Path -LiteralPath $Doc)))
            foreach ($Row in $Rows) { Write-Warning ('ROW: {0} | {1} | {2} | {3}' -f $Row.Section, $Row.Item, $Row.Action, $Row.Detail) }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        $R.Warnings | Should -Contain 'DOCUMENT REMOVED: True'
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'graph 77777777-7777-7777-7777-777777777777')
        # The document's group read went out, under B, and the run planned the group's creation.
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @('v1.0/groups?$filter=displayName eq ''oer-bl88-probe''&$select=id,displayName')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | Should -BeNullOrEmpty
        @($R.Warnings | Where-Object { "$_".StartsWith('ROW: ') }) | Should -Be @('ROW: groups | oer-bl88-probe | Skipped | would create group oer-bl88-probe')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P19c: the same pipeline applies a document whose tenantId names the tenant the downstream command switched to (BL-88 control)' {
        # The check refuses only another tenant than the session's: a document naming B, applied under
        # B, goes through.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444'
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl88-p19c-' + [System.IO.Path]::GetRandomFileName() + '.json')
            Set-Content -LiteralPath $Doc -Value '{ "version": "1.0", "tenantId": "77777777-7777-7777-7777-777777777777", "groups": [ { "displayName": "oer-bl88-probe" } ] }' -Encoding utf8
            $Rows = @(@(1) | ForEach-Object { Invoke-OERStructure -Path $Doc -WhatIf } | ForEach-Object -Begin { Connect-OER -TenantId '77777777-7777-7777-7777-777777777777' } -Process { $_ })
            Remove-Item -LiteralPath $Doc
            Write-Warning ('DOCUMENT REMOVED: {0}' -f (-not (Test-Path -LiteralPath $Doc)))
            foreach ($Row in $Rows) { Write-Warning ('ROW: {0} | {1} | {2} | {3}' -f $Row.Section, $Row.Item, $Row.Action, $Row.Detail) }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        $R.Warnings | Should -Contain 'DOCUMENT REMOVED: True'
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'graph 77777777-7777-7777-7777-777777777777')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -Be @('v1.0/groups?$filter=displayName eq ''oer-bl88-probe''&$select=id,displayName')
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ' | Should -BeNullOrEmpty
        @($R.Warnings | Where-Object { "$_".StartsWith('ROW: ') }) | Should -Be @('ROW: groups | oer-bl88-probe | Skipped | would create group oer-bl88-probe')
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P19d: with -IncludeARM the same pipeline sends nothing, through either transport, for a document whose tenantId names the tenant the downstream command switched away from (BL-88)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444'
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl88-p19d-' + [System.IO.Path]::GetRandomFileName() + '.json')
            Set-Content -LiteralPath $Doc -Value '{ "version": "1.0", "tenantId": "44444444-4444-4444-4444-444444444444", "groups": [ { "displayName": "oer-bl88-probe" } ] }' -Encoding utf8
            $Rows = @(@(1) | ForEach-Object { Invoke-OERStructure -Path $Doc -IncludeARM -WhatIf } | ForEach-Object -Begin { Connect-OER -TenantId '77777777-7777-7777-7777-777777777777' } -Process { $_ })
            Remove-Item -LiteralPath $Doc
            Write-Warning ('DOCUMENT REMOVED: {0}' -f (-not (Test-Path -LiteralPath $Doc)))
            foreach ($Row in $Rows) { Write-Warning ('ROW: {0} | {1} | {2} | {3}' -f $Row.Section, $Row.Item, $Row.Action, $Row.Detail) }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        $R.Warnings | Should -Contain 'DOCUMENT REMOVED: True'
        # Observed: the two Connect-OER sign-ins, then one ARM token for B. Invoke-OERStructure's own
        # sign-in names no tenant, so it inherits B; its Graph half is a cached return of B, and since
        # neither Connect-OER asked for ARM, -IncludeARM acquires the ARM token for B, the tenant the
        # state then holds. That sign-in succeeds; the comparison after it refuses the document.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @(
            'graph 44444444-4444-4444-4444-444444444444', 'graph 77777777-7777-7777-7777-777777777777'
            'arm 77777777-7777-7777-7777-777777777777')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        # The stub issues the ARM token for the tenant asked, B, so the session's two tokens agree; the
        # Graph token is compared first and names the refusal. A refusal on the ARM token alone is unit
        # test 9 of Invoke-OERStructure.Tests.ps1.
        Get-PipelineProbeSuperseded -Probe $R | Should -BeNullOrEmpty
        $Records = @(Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ')
        $Records.Count | Should -Be 1
        $Records[0] | Should -BeLike 'DocumentTenantMismatch,Invoke-OERStructure | *oer-bl88-p19d-*.json | *'
        $Records[0] | Should -BeLike '*names tenant ''44444444-4444-4444-4444-444444444444'', but the session''s Microsoft Graph token was issued for tenant ''77777777-7777-7777-7777-777777777777''. *'
        @($R.Warnings | Where-Object { "$_".StartsWith('ROW: ') }) | Should -BeNullOrEmpty
        $R.Output | Should -Contain 'OUTPUT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'P19e: Invoke-OERStructure -TenantId naming another tenant ID than its document requests no token and sends nothing (BL-88, the check before the sign-in)' {
        # The check before the sign-in, in a runspace with no try: the refusal is a non-terminating
        # error and a return, so only that return keeps the command from signing in to the tenant
        # -TenantId names. A plain statement, no pipeline, so the pipeline session rule has nothing to
        # refuse here. The comparison after the sign-in would refuse this document too, but only after a
        # token request for B; what only the check before the sign-in gives is that no such request is
        # made, which the single TOKEN line below proves.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-SupersessionPipelineProbe -Scenario {
            Connect-OER -TenantId '44444444-4444-4444-4444-444444444444'
            $Doc = Join-Path ([System.IO.Path]::GetTempPath()) ('oer-bl88-p19e-' + [System.IO.Path]::GetRandomFileName() + '.json')
            Set-Content -LiteralPath $Doc -Value '{ "version": "1.0", "tenantId": "44444444-4444-4444-4444-444444444444", "groups": [ { "displayName": "oer-bl88-probe" } ] }' -Encoding utf8
            $Rows = @(Invoke-OERStructure -Path $Doc -TenantId '77777777-7777-7777-7777-777777777777' -WhatIf)
            Remove-Item -LiteralPath $Doc
            Write-Warning ('DOCUMENT REMOVED: {0}' -f (-not (Test-Path -LiteralPath $Doc)))
            foreach ($Row in $Rows) { Write-Warning ('ROW: {0} | {1} | {2} | {3}' -f $Row.Section, $Row.Item, $Row.Action, $Row.Detail) }
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        $R.Output | Should -Contain 'CONTEXT STUB REMOVED: True'
        $R.Warnings | Should -Contain 'DOCUMENT REMOVED: True'
        # The Connect-OER sign-in only: no token was requested for B, the tenant -TenantId names.
        Get-PipelineProbeLine -Probe $R -Prefix 'TOKEN: ' | Should -Be @('graph 44444444-4444-4444-4444-444444444444')
        Get-PipelineProbeLine -Probe $R -Prefix 'GRAPH: ' | Should -BeNullOrEmpty
        Get-PipelineProbeLine -Probe $R -Prefix 'ARM: ' | Should -BeNullOrEmpty
        $Records = @(Get-PipelineProbeLine -Probe $R -Prefix 'ERROR: ')
        $Records.Count | Should -Be 1
        $Records[0] | Should -BeLike 'DocumentTenantMismatch,Invoke-OERStructure | *oer-bl88-p19e-*.json | *'
        $Records[0] | Should -BeLike '*names tenant ''44444444-4444-4444-4444-444444444444'', but -TenantId names tenant ''77777777-7777-7777-7777-777777777777''. *'
        $Records[0] | Should -BeLike '*nothing was signed in to, read or written for this document*'
        @($R.Warnings | Where-Object { "$_".StartsWith('ROW: ') }) | Should -BeNullOrEmpty
        $R.Output | Should -Contain 'OUTPUT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }
}

Describe 'Invoke-OERGraphRequest stops at each of its own throws, outside any try (F3)' {
    # Under -ErrorAction SilentlyContinue or Ignore, with no try up the call stack, a function carries
    # on past its own throw to its next statement, and a throw inside a CATCH block resumes after the
    # whole try statement. Pester's It is a try, so each test runs the wrapper in a runspace with no
    # try and observes what the statement after the throw would do: send a second request, sign in,
    # hand back $null or a partial collection as the answer, or raise a second record for the failure.
    #
    # The throws inside Invoke-GraphSingle are probed on the single-request path only: under -All the
    # paging loop calls Invoke-GraphSingle inside a try, so each of them propagates to the paging
    # catch, which has its own flag. GraphExpectedCodeOnLaterPage is raised after that try, under -All.
    BeforeAll {
        # Runs one probe in a runspace with no try. The state is one Initialize-OERAuth did not build
        # (no session fingerprint, and the fresh import holds no latch table), so neither gate refuses
        # anything and only the throw under test can stop the wrapper.
        #   -Respond is pasted into a MODULE-scope Invoke-MgGraphRequest stub, after its counter
        #     ($global:OERStopGraphCalls) and its hang guard (exit past five calls), so Set-Variable
        #     -Scope 1 writes into Invoke-GraphAttempt's scope exactly as the SDK's -StatusCodeVariable
        #     does. The stub is removed again, unqualified from the module scope, before the runspace
        #     check reads the module scope.
        #   -Call runs in the module scope inside @(), so an explicit $null on the success channel
        #     counts as one item and nothing counts as none.
        # Initialize-OERAuth is replaced in the module scope by a counter that succeeds without signing
        # anything in (hang guard: exit past five calls): the retry after it would be sent. It is not a
        # transport name, so the runspace check does not read it, and the runspace is discarded with it.
        # The error ids are read from $Error, cleared just before the call: SilentlyContinue keeps a
        # suppressed throw off the error stream, not out of $Error.
        function script:Invoke-GraphStopProbe {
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
        TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = $Method
        ClientId = '33333333-3333-3333-3333-333333333333'; Environment = 'Global'
        GraphTokenExpiry = [DateTime]::UtcNow.AddHours(1)
    }
} '__AUTHMETHOD__'
$global:OERStopGraphCalls = 0
$global:OERStopInitCalls = 0
& (Get-Module Omnicit.EntraRBAC) {
    function script:Invoke-MgGraphRequest {
        [CmdletBinding()]
        param([string]$Method, [string]$Uri, $Body, [switch]$SkipHttpErrorCheck,
            [string]$StatusCodeVariable, [string]$ResponseHeadersVariable)
        $global:OERStopGraphCalls++
        if ($global:OERStopGraphCalls -gt 5) { exit }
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
& (Get-Module Omnicit.EntraRBAC) { Remove-Item -Path function:Invoke-MgGraphRequest }
$Resolved = & (Get-Module Omnicit.EntraRBAC) { Get-Command -Name Invoke-MgGraphRequest -CommandType Function -ErrorAction Ignore }
'TRIPWIRE RESTORED: {0}' -f ([bool]$Resolved -and $Resolved.ScriptBlock.ToString().Contains('OER-TRANSPORT-TRIPWIRE'))
'RESULT COUNT: {0}' -f $Result.Count
'GRAPH CALLS: {0}' -f $global:OERStopGraphCalls
'INIT CALLS: {0}' -f $global:OERStopInitCalls
foreach ($Id in $Ids) { 'ERROR ID: {0}' -f $Id }
# Optional: printed only when the -Call block set it (the ids its -ErrorVariable collected).
if (Test-Path -Path variable:global:OERStopEvIds) { 'EV IDS: {0}' -f $global:OERStopEvIds }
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

    It 'S1: an app-only claims challenge ends the call: one request, no step-up, nothing returned' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod ClientCertificate -Respond {
            if ($global:OERStopGraphCalls -eq 1) { throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"') }
            @{ value = @('after-step-up') }
        } -Call {
            Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        # Reached: the refusal is the one record the call leaves.
        Get-StopProbeErrorId -Probe $R | Should -Be @('AppOnlyClaimsChallengeUnsatisfiable')
        $R.Output | Should -Contain 'INIT CALLS: 0'
        $R.Output | Should -Contain 'GRAPH CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S2: a claims-challenge retry that raises ends the call without handing back $null' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopGraphCalls -eq 1) { throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"') }
            if ($global:OERStopGraphCalls -eq 2) { throw [System.Exception]::new('{"error":{"code":"StepUpRetryDenied","message":"still denied"}}') }
            @{ value = @('third-request') }
        } -Call {
            Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        # Reached: the retry's own failure, converted in the claims-retry catch.
        Get-StopProbeErrorId -Probe $R | Should -Be @('StepUpRetryDenied')
        $R.Output | Should -Contain 'INIT CALLS: 1'
        $R.Output | Should -Contain 'GRAPH CALLS: 2'
        # Not $null as though the step-up had answered: nothing at all.
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S3: a claims-challenge retry answered as data with a failure ends the call before the token-rejected path' {
        # -ExpectedErrorCode: each answer arrives as data. The first is a 401 carrying a claims challenge
        # in its body, so the step-up runs; the retry answers 403. Carrying on past that throw falls
        # into the token-rejected path, which reads the FIRST answer's 401 and signs in again.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopGraphCalls -eq 1) {
                Set-Variable -Name $StatusCodeVariable -Value 401 -Scope 1
                return ('{"error":{"code":"InvalidAuthenticationToken","message":"Continuous access evaluation: claims=eyJhY2Nlc3MiOnt9fQ"}}' | ConvertFrom-Json -AsHashtable)
            }
            if ($global:OERStopGraphCalls -eq 2) {
                Set-Variable -Name $StatusCodeVariable -Value 403 -Scope 1
                return ('{"error":{"code":"Authorization_RequestDenied","message":"Insufficient privileges."}}' | ConvertFrom-Json -AsHashtable)
            }
            Set-Variable -Name $StatusCodeVariable -Value 200 -Scope 1
            @{ value = @('third-request') }
        } -Call {
            Invoke-OERGraphRequest -Method GET -Uri 'beta/x' -ExpectedErrorCode 'ResourceTypeNotSupported' -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        # Reached: the retry's 403 is the one record the call leaves.
        Get-StopProbeErrorId -Probe $R | Should -Be @('Authorization_RequestDenied')
        # The step-up only: no forced refresh after it, and no third request.
        $R.Output | Should -Contain 'INIT CALLS: 1'
        $R.Output | Should -Contain 'GRAPH CALLS: 2'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S4: an app-only rejected token ends the call: one request, no refresh, nothing returned' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod ClientCertificate -Respond {
            if ($global:OERStopGraphCalls -eq 1) { throw [System.Exception]::new('InvalidAuthenticationToken: token is expired') }
            @{ value = @('after-refresh') }
        } -Call {
            Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('AppOnlyTokenRefreshUnsatisfiable')
        $R.Output | Should -Contain 'INIT CALLS: 0'
        $R.Output | Should -Contain 'GRAPH CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S5: a token-rejected retry that raises ends the call without handing back $null' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopGraphCalls -eq 1) { throw [System.Exception]::new('InvalidAuthenticationToken: token is expired') }
            if ($global:OERStopGraphCalls -eq 2) { throw [System.Exception]::new('{"error":{"code":"RefreshRetryDenied","message":"still denied"}}') }
            @{ value = @('third-request') }
        } -Call {
            Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        # Reached: the retry's own failure, converted in the refresh-retry catch.
        Get-StopProbeErrorId -Probe $R | Should -Be @('RefreshRetryDenied')
        $R.Output | Should -Contain 'INIT CALLS: 1'
        $R.Output | Should -Contain 'GRAPH CALLS: 2'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S6: a token-rejected retry answered as data with a failure leaves that failure as the only record' {
        # -ExpectedErrorCode again: a 401 without a claims challenge, then a 403 from the retry. Carrying
        # on past the retry's throw reaches the final throw, which converts the FIRST answer's 401 and
        # raises it as a second record for the same call.
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopGraphCalls -eq 1) {
                Set-Variable -Name $StatusCodeVariable -Value 401 -Scope 1
                return ('{"error":{"code":"InvalidAuthenticationToken","message":"Lifetime validation failed, the token is expired."}}' | ConvertFrom-Json -AsHashtable)
            }
            if ($global:OERStopGraphCalls -eq 2) {
                Set-Variable -Name $StatusCodeVariable -Value 403 -Scope 1
                return ('{"error":{"code":"Authorization_RequestDenied","message":"Insufficient privileges."}}' | ConvertFrom-Json -AsHashtable)
            }
            Set-Variable -Name $StatusCodeVariable -Value 200 -Scope 1
            @{ value = @('third-request') }
        } -Call {
            Invoke-OERGraphRequest -Method GET -Uri 'beta/x' -ExpectedErrorCode 'ResourceTypeNotSupported' -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        # The retry's 403, and not the first answer's 401 raised after it.
        Get-StopProbeErrorId -Probe $R | Should -Be @('Authorization_RequestDenied')
        $R.Output | Should -Contain 'INIT CALLS: 1'
        $R.Output | Should -Contain 'GRAPH CALLS: 2'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S7: a declared code on a later page ends the paged read without the partial collection' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopGraphCalls -eq 1) {
                Set-Variable -Name $StatusCodeVariable -Value 200 -Scope 1
                return @{ value = @('a', 'b', 'c'); '@odata.nextLink' = 'https://graph.microsoft.com/beta/x?$skiptoken=p2' }
            }
            Set-Variable -Name $StatusCodeVariable -Value 400 -Scope 1
            ('{"error":{"code":"ResourceTypeNotSupported","message":"nope"}}' | ConvertFrom-Json -AsHashtable)
        } -Call {
            Invoke-OERGraphRequest -Uri 'beta/x' -All -ExpectedErrorCode 'ResourceTypeNotSupported' -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('GraphExpectedCodeOnLaterPage')
        $R.Output | Should -Contain 'GRAPH CALLS: 2'
        # Nothing on the success channel: three items must never read as the whole collection.
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S8: a null page after the first ends the paged read without the partial collection' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopGraphCalls -eq 1) {
                return @{ value = @('a', 'b'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=p2' }
            }
            return $null
        } -Call {
            Invoke-OERGraphRequest -Uri 'v1.0/groups' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('GraphPagingIncomplete')
        # No third request, and nothing on the success channel.
        $R.Output | Should -Contain 'GRAPH CALLS: 2'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S9: a later page without a value member ends the paged read without the partial collection' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopGraphCalls -eq 1) {
                return @{ value = @('a', 'b'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=p2' }
            }
            return @{ '@odata.context' = 'https://graph.microsoft.com/v1.0/$metadata#groups' }
        } -Call {
            Invoke-OERGraphRequest -Uri 'v1.0/groups' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('GraphPagingIncomplete')
        $R.Output | Should -Contain 'GRAPH CALLS: 2'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S10: a repeated next link ends the paged read before the repeated page is requested' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod Interactive -Respond {
            # Every page names the same next link, so the second page's link repeats the first's.
            return @{ value = @("item$($global:OERStopGraphCalls)"); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=p2' }
        } -Call {
            Invoke-OERGraphRequest -Uri 'v1.0/groups' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('GraphPagingIncomplete')
        # Page 1 and page 2 (the first time its link is named); the repeat is never requested.
        $R.Output | Should -Contain 'GRAPH CALLS: 2'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S11: a walk past the page limit ends the paged read before the page after it is requested' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod Interactive -Respond {
            return @{ value = @("item$($global:OERStopGraphCalls)"); '@odata.nextLink' = "https://graph.microsoft.com/v1.0/groups?`$skiptoken=p$($global:OERStopGraphCalls + 1)" }
        } -Call {
            # A module-scope stand-in for the single owner of the limit: this call is the first in the
            # module's script scope, so the wrapper reads 2 instead of 100000.
            function script:Get-OERPageWalkLimit { 2 }
            Invoke-OERGraphRequest -Uri 'v1.0/groups' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('GraphPagingIncomplete')
        # Pages 1 and 2 only; page 3 is refused before it is requested.
        $R.Output | Should -Contain 'GRAPH CALLS: 2'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S12: a claims challenge with no sign-in state ends the call: one request, no step-up, the Graph error is the one record (BL-124 O1)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopGraphCalls -eq 1) { throw [System.Exception]::new('{"error":{"code":"StepUpDenied","message":"Continuous access evaluation: claims=eyJhY2Nlc3MiOnt9fQ"}}') }
            @{ value = @('after-step-up') }
        } -Call {
            # The module holds no sign-in state: nothing to build a step-up from. Carrying on past
            # the skipped step-up must not call Initialize-OERAuth or send a second request.
            $script:_OERAuthState = $null
            Invoke-OERGraphRequest -Method GET -Uri 'v1.0/groups' -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('StepUpDenied')
        $R.Output | Should -Contain 'INIT CALLS: 0'
        $R.Output | Should -Contain 'GRAPH CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S13: a failed FIRST page of a -All walk leaves the Graph error as the only record, and nothing returned (BL-63)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod Interactive -Respond {
            throw [System.Exception]::new('{"error":{"code":"InternalServerError","message":"boom"}}')
        } -Call {
            # The caller asked for silence: no collection at all, never @{ value = @() }, which would
            # read as an empty tenant. The record is in the error stream (and $Error) for whoever asks.
            Invoke-OERGraphRequest -Uri 'v1.0/groups' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('InternalServerError')
        $R.Output | Should -Contain 'GRAPH CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S20: a next link on another host ends the walk: one request, only GraphPagingIncomplete, nothing returned (BL-179)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod Interactive -Respond {
            return @{ value = @("item$($global:OERStopGraphCalls)"); '@odata.nextLink' = 'https://graph.microsoft.com.contoso.invalid/v1.0/groups?$skiptoken=X' }
        } -Call {
            Invoke-OERGraphRequest -Uri 'v1.0/groups' -All -ErrorAction SilentlyContinue -ErrorVariable OerEv
            $global:OERStopEvIds = (@($OerEv | ForEach-Object { [string]$_.FullyQualifiedErrorId }) -join ',')
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @('GraphPagingIncomplete')
        # The -ErrorVariable holds the same one record.
        $R.Output | Should -Contain 'EV IDS: GraphPagingIncomplete'
        # Page 1 only: the foreign link is never requested, and no page comes back on the success channel.
        $R.Output | Should -Contain 'GRAPH CALLS: 1'
        $R.Output | Should -Contain 'RESULT COUNT: 0'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }

    It 'S21: a next link on the session host is followed (positive control for S20)' {
        $HitsBefore = @($global:OERTransportTripwireHits).Count
        $R = Invoke-GraphStopProbe -AuthMethod Interactive -Respond {
            if ($global:OERStopGraphCalls -eq 1) {
                return @{ value = @('item1'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=X' }
            }
            return @{ value = @('item2') }
        } -Call {
            Invoke-OERGraphRequest -Uri 'v1.0/groups' -All -ErrorAction SilentlyContinue
        }
        $R.Output | Should -Contain 'END OF SCRIPT REACHED'
        $R.Output | Should -Contain 'TRIPWIRE RESTORED: True'
        Get-StopProbeErrorId -Probe $R | Should -Be @()
        $R.Output | Should -Contain 'GRAPH CALLS: 2'
        $R.Output | Should -Contain 'RESULT COUNT: 1'
        (@($global:OERTransportTripwireHits).Count - $HitsBefore) | Should -Be 0
    }
}

Describe 'Invoke-OERGraphRequest refreshes a device code session with Force (A17, BL-112)' {
    # Every device code token request carries Force (A17): a device code credential AzAuth stored and
    # reused for a later request never returns, and Force makes AzAuth build a new one, which prints a
    # new code. The two refreshes this wrapper makes -- the claims step-up and the token-rejected retry --
    # run through the real Initialize-OERAuth here, end to end: Get-AzToken, Connect-MgGraph,
    # Get-MgContext and the sender, Invoke-MgGraphRequest, are mocked in the module scope, and nothing
    # else is. The session is a device code sign-in for an invented GUID tenant, so no domain lookup
    # runs, and the list of token requests is emptied after it, so only the refresh's requests count.
    BeforeEach {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            $script:_OERSessionUncertain = $null
            $script:_OERLastAuthorityHost = $null
            $script:_OERLastTokenRequest = $null
        }
        $script:A17Tenant = '33333333-3333-3333-3333-333333333333'
        $script:A17Calls = [System.Collections.Generic.List[object]]::new()
        $script:A17GraphRequests = 0
        # One stable Graph SDK session, which is the module's own once it has connected.
        $script:A17Context = [pscustomobject]@{
            AuthType = 'UserProvidedAccessToken'; TokenCredentialType = 'UserProvidedAccessToken'
            ClientId = '11111111-1111-1111-1111-111111111111'; TenantId = '33333333-3333-3333-3333-333333333333'
            Account = 'admin@contoso.com'; AppName = 'oer-test-app'; Environment = 'Global'
            Scopes = @('Group.ReadWrite.All')
        }
        Mock -ModuleName $script:moduleName Get-MgContext { $script:A17Context }
        Mock -ModuleName $script:moduleName Connect-MgGraph { }
        # Every parameter the module passes, since a mock body without a param() block sees an empty
        # $PSBoundParameters. Each request is recorded as its resource and the parameter names it bound,
        # and answered with a token issued for the tenant it named.
        Mock -ModuleName $script:moduleName Get-AzToken {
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
        InModuleScope $script:moduleName -Parameters @{ T = $script:A17Tenant } {
            param($T)
            Initialize-OERAuth -TenantId $T -AuthMethod 'DeviceCode'
        }
        # The session's own sign-in made one Microsoft Graph token request; only the refresh counts below.
        $script:A17Calls.Count | Should -Be 1
        $script:A17Calls.Clear()
    }

    It 'E1: a claims challenge steps up with Force and the claims on the Microsoft Graph token request, and sends the retry once' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:A17GraphRequests++
            if ($script:A17GraphRequests -eq 1) {
                throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"')
            }
            @{ value = @('after-stepup') }
        }

        $Result = InModuleScope $script:moduleName { Invoke-OERGraphRequest -Uri 'v1.0/groups' }

        $Result.value | Should -Be 'after-stepup'
        # The challenged request and one retry.
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 2 -Exactly
        $script:A17Calls.Count | Should -Be 1 -Because 'the step-up requests one Microsoft Graph token and nothing else'
        [string]$script:A17Calls[0].Resource | Should -BeLike '*graph*'
        ($script:A17Calls[0].Keys -contains 'DeviceCode') | Should -BeTrue -Because 'the step-up keeps the device code sign-in'
        ($script:A17Calls[0].Keys -contains 'Claim') | Should -BeTrue -Because 'the step-up carries the claims'
        ($script:A17Calls[0].Keys -contains 'Force') | Should -BeTrue -Because 'the step-up''s device code token request builds a new credential'
    }

    It 'E2: a rejected token refreshes with Force on the Microsoft Graph token request, and sends the retry once' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:A17GraphRequests++
            if ($script:A17GraphRequests -eq 1) {
                throw [System.Exception]::new('InvalidAuthenticationToken: token is expired')
            }
            @{ value = @('after-refresh') }
        }

        $Result = InModuleScope $script:moduleName { Invoke-OERGraphRequest -Uri 'v1.0/groups' }

        $Result.value | Should -Be 'after-refresh'
        # The rejected request and one retry.
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 2 -Exactly
        $script:A17Calls.Count | Should -Be 1 -Because 'the refresh requests one Microsoft Graph token and nothing else'
        [string]$script:A17Calls[0].Resource | Should -BeLike '*graph*'
        ($script:A17Calls[0].Keys -contains 'DeviceCode') | Should -BeTrue -Because 'the refresh keeps the device code sign-in'
        ($script:A17Calls[0].Keys -contains 'Claim') | Should -BeFalse -Because 'a rejected token carries no claims challenge'
        ($script:A17Calls[0].Keys -contains 'Force') | Should -BeTrue -Because 'the refresh''s device code token request builds a new credential'
    }
}

Describe 'Invoke-OERGraphRequest follows a redirect only without the token (Sprint 15 step 1, A3)' {
    # Measured 2026-11-10 against loopback listeners with Microsoft.Graph.Authentication 2.40.0
    # (docs/development/rationale.md, #arm-transport, "Sprint 15 step 1"): after Connect-MgGraph
    # -AccessToken the SDK attaches the token only to a host on its allowed-hosts list, and its redirect
    # handler drops it when a redirect changes the port or the host. These tests pin the parameter set
    # the module's own sends bind. The measurement covered that set, except that every measured request
    # also bound -StatusCodeVariable and none bound -ResponseHeadersVariable (output-variable
    # parameters; that they do not change what is sent was not measured). A parameter added to a send
    # (-Headers, a request session) turns these tests red until it has been measured too.
    BeforeEach {
        $global:OERRedirectGraphSends = [System.Collections.Generic.List[object]]::new()
    }

    AfterEach {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            Remove-Variable -Scope Script -Name RedirectPage -ErrorAction Ignore
        }
        Remove-Variable -Scope Global -Name OERRedirectGraphSends -ErrorAction Ignore
    }

    It 'sends <Name> with exactly the pinned parameters' -ForEach @(
        @{ Name = 'a read'; Method = 'GET'; WithBody = $false; Expected = $null; Names = @('ErrorAction', 'Method', 'Uri', 'Verbose') }
        @{ Name = 'a write'; Method = 'POST'; WithBody = $true; Expected = $null; Names = @('Body', 'ErrorAction', 'Method', 'Uri', 'Verbose') }
        @{ Name = 'a read that expects an error'; Method = 'GET'; WithBody = $false; Expected = 'Request_ResourceNotFound'; Names = @('ErrorAction', 'Method', 'ResponseHeadersVariable', 'SkipHttpErrorCheck', 'StatusCodeVariable', 'Uri', 'Verbose') }
    ) {
        InModuleScope $script:moduleName -Parameters @{ Method = $Method; WithBody = $WithBody; Expected = $Expected } {
            param($Method, $WithBody, $Expected)
            $script:_OERAuthState = @{ Access = 'ReadWrite' }
            Mock Invoke-MgGraphRequest {
                $global:OERRedirectGraphSends.Add(@($PesterBoundParameters.Keys | Sort-Object))
                @{ value = @() }
            }
            $Call = @{ Method = $Method; Uri = 'v1.0/groups' }
            if ($WithBody) { $Call.Body = @{ displayName = 'x' } }
            if ($Expected) { $Call.ExpectedErrorCode = $Expected }
            $null = Invoke-OERGraphRequest @Call
        }

        $global:OERRedirectGraphSends.Count | Should -Be 1
        $global:OERRedirectGraphSends[0] | Should -Be $Names
    }

    It 'sends every page of an -All walk with exactly the pinned parameters' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            $script:RedirectPage = 0
            Mock Invoke-MgGraphRequest {
                $global:OERRedirectGraphSends.Add(@($PesterBoundParameters.Keys | Sort-Object))
                $script:RedirectPage++
                if ($script:RedirectPage -eq 1) { return @{ value = @('p1'); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=X' } }
                @{ value = @('p2') }
            }
            $null = Invoke-OERGraphRequest -Uri 'v1.0/groups' -All
        }

        $global:OERRedirectGraphSends.Count | Should -Be 2
        foreach ($Send in $global:OERRedirectGraphSends) {
            $Send | Should -Be @('ErrorAction', 'Method', 'Uri', 'Verbose')
        }
    }

    It 'sends the claims-challenge retry with exactly the pinned parameters' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth {}
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $global:OERRedirectGraphSends.Add(@($PesterBoundParameters.Keys | Sort-Object))
            if ($global:OERRedirectGraphSends.Count -eq 1) {
                throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"')
            }
            @{ value = @('after-stepup') }
        }
        InModuleScope $script:moduleName {
            $null = Invoke-OERGraphRequest -Uri 'v1.0/groups'
        }

        $global:OERRedirectGraphSends.Count | Should -Be 2
        foreach ($Send in $global:OERRedirectGraphSends) {
            $Send | Should -Be @('ErrorAction', 'Method', 'Uri', 'Verbose')
        }
    }

    It 'sends the token-rejected 401 retry with exactly the pinned parameters' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth {}
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $global:OERRedirectGraphSends.Add(@($PesterBoundParameters.Keys | Sort-Object))
            if ($global:OERRedirectGraphSends.Count -eq 1) {
                throw [System.Exception]::new('InvalidAuthenticationToken: token is expired')
            }
            @{ value = @('after-refresh') }
        }
        InModuleScope $script:moduleName {
            $null = Invoke-OERGraphRequest -Uri 'v1.0/groups'
        }

        $global:OERRedirectGraphSends.Count | Should -Be 2
        foreach ($Send in $global:OERRedirectGraphSends) {
            $Send | Should -Be @('ErrorAction', 'Method', 'Uri', 'Verbose')
        }
    }

    It 'binds no parameter that decides what a request or its redirect carries' {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            Mock Invoke-MgGraphRequest {
                $global:OERRedirectGraphSends.Add(@($PesterBoundParameters.Keys | Sort-Object))
                @{ value = @() }
            }
            $null = Invoke-OERGraphRequest -Uri 'v1.0/groups'
        }

        $global:OERRedirectGraphSends.Count | Should -Be 1
        foreach ($Name in @('Headers', 'GraphRequestSession', 'SessionVariable', 'UserAgent')) {
            $global:OERRedirectGraphSends[0] | Should -Not -Contain $Name
        }
    }
}

Describe 'Invoke-OERGraphRequest access gate (read-only session)' {
    BeforeEach {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            Remove-Variable -Scope Script -Name _OERSignInIdentity -ErrorAction Ignore
        }
    }

    AfterEach {
        InModuleScope $script:moduleName {
            $script:_OERAuthState = $null
            Remove-Variable -Scope Script -Name _OERSignInIdentity -ErrorAction Ignore
        }
    }

    It 'refuses a <Method> write on a session whose Access is <Label>, sending nothing, with ReadOnlySession' -ForEach @(
        @{ Label = 'Read'; Method = 'POST'; State = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null; Access = 'Read' } }
        @{ Label = 'Read'; Method = 'PATCH'; State = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null; Access = 'Read' } }
        @{ Label = 'Read'; Method = 'PUT'; State = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null; Access = 'Read' } }
        @{ Label = 'Read'; Method = 'DELETE'; State = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null; Access = 'Read' } }
        @{ Label = 'absent (a state without Access)'; Method = 'POST'; State = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null } }
        @{ Label = 'readwrite in another letter case'; Method = 'POST'; State = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null; Access = 'readwrite' } }
        @{ Label = 'empty'; Method = 'POST'; State = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null; Access = '' } }
        @{ Label = 'null (no state at all)'; Method = 'POST'; State = $null }
    ) {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }
        $Caught = InModuleScope $script:moduleName -Parameters @{ S = $State; M = $Method } {
            param($S, $M)
            $script:_OERAuthState = $S
            $Caught = $null
            try { $null = Invoke-OERGraphRequest -Method $M -Uri 'v1.0/groups' -Body @{ displayName = 'x' } } catch { $Caught = $PSItem }
            $Caught
        }
        $Caught | Should -Not -BeNullOrEmpty
        $Caught.FullyQualifiedErrorId | Should -BeLike 'ReadOnlySession*'
        $Caught.CategoryInfo.Category | Should -Be 'PermissionDenied'
        $Caught.Exception.Message | Should -Match 'Connect-OER -ReadWrite'
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 0
    }

    It 'sends a write on a session whose Access is ReadWrite' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ id = 'new' } }
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null; Access = 'ReadWrite' }
            (Invoke-OERGraphRequest -Method POST -Uri 'v1.0/groups' -Body @{ displayName = 'x' }).id | Should -Be 'new'
        }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'sends a GET on a read-only session, and on a state without Access' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @('ok') } }
        InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null; Access = 'Read' }
            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'ok'
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null }
            (Invoke-OERGraphRequest -Uri 'v1.0/groups').value | Should -Be 'ok'
        }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 2 -Exactly
    }

    It 'sends the read POST <Uri> on a read-only session' -ForEach @(
        @{ Uri = 'v1.0/directoryObjects/getByIds' }
        @{ Uri = 'v1.0/directoryObjects/00000000-0000-0000-0000-000000000001/getMemberGroups' }
    ) {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @('ok') } }
        InModuleScope $script:moduleName -Parameters @{ U = $Uri } {
            param($U)
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null; Access = 'Read' }
            (Invoke-OERGraphRequest -Method POST -Uri $U -Body @{ ids = @('x') }).value | Should -Be 'ok'
        }
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'refuses a POST to a segment that only contains getByIds' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }
        $Caught = InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null; Access = 'Read' }
            $Caught = $null
            try { $null = Invoke-OERGraphRequest -Method POST -Uri 'v1.0/x/getByIdsFoo' -Body @{} } catch { $Caught = $PSItem }
            $Caught
        }
        $Caught.FullyQualifiedErrorId | Should -BeLike 'ReadOnlySession*'
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 0
    }

    It 'stands after the supersession gate: a write on a read-only session that is also superseded is refused as SignInSuperseded' {
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest { @{ value = @() } }
        $Caught = InModuleScope $script:moduleName {
            function Invoke-SupersededWriter {
                [CmdletBinding()]
                param()
                $script:_OERAuthState = @{ TenantId = '44444444-4444-4444-4444-444444444444'; AuthMethod = 'Interactive'; ClientId = ''; Environment = 'Global'; Access = 'Read' }
                Register-OERSignInIdentity -Invocation $MyInvocation
                $script:_OERAuthState.TenantId = '77777777-7777-7777-7777-777777777777'
                $Caught = $null
                try { $null = Invoke-OERGraphRequest -Method PATCH -Uri 'v1.0/groups/x' -Body @{ displayName = 'x' } } catch { $Caught = $PSItem }
                $Caught
            }
            Invoke-SupersededWriter
        }
        $Caught.FullyQualifiedErrorId | Should -BeLike 'SignInSuperseded*'
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 0
    }

    It 'refuses the retry of a write when the refresh left a session that is no longer read-write' {
        $script:AccessAttempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:AccessAttempt++
            if ($script:AccessAttempt -eq 1) { throw [System.Exception]::new('InvalidAuthenticationToken: token is expired') }
            @{ id = 'retried' }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth { & (Get-Module Omnicit.EntraRBAC) { $script:_OERAuthState.Access = 'Read' } }
        $Caught = InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null; Access = 'ReadWrite' }
            $Caught = $null
            try { $null = Invoke-OERGraphRequest -Method POST -Uri 'v1.0/groups' -Body @{ displayName = 'x' } } catch { $Caught = $PSItem }
            $Caught
        }
        $Caught.FullyQualifiedErrorId | Should -BeLike 'ReadOnlySession*'
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }

    It 'refuses the retry of a write after a claims challenge step-up that left a session that is no longer read-write' {
        $script:AccessClaimsAttempt = 0
        Mock -ModuleName $script:moduleName Invoke-MgGraphRequest {
            $script:AccessClaimsAttempt++
            if ($script:AccessClaimsAttempt -eq 1) { throw [System.Exception]::new('WWW-Authenticate: Bearer claims="eyJhY2Nlc3MiOnt9fQ"') }
            @{ id = 'retried' }
        }
        Mock -ModuleName $script:moduleName Initialize-OERAuth { & (Get-Module Omnicit.EntraRBAC) { $script:_OERAuthState.Access = 'Read' } }
        $Caught = InModuleScope $script:moduleName {
            $script:_OERAuthState = @{ TenantId = 'contoso'; AuthMethod = 'Interactive'; ClientId = $null; Access = 'ReadWrite' }
            $Caught = $null
            try { $null = Invoke-OERGraphRequest -Method PATCH -Uri 'v1.0/groups/x' -Body @{ displayName = 'x' } } catch { $Caught = $PSItem }
            $Caught
        }
        $Caught.FullyQualifiedErrorId | Should -BeLike 'ReadOnlySession*'
        Should -Invoke -ModuleName $script:moduleName Invoke-MgGraphRequest -Times 1 -Exactly
    }
}
