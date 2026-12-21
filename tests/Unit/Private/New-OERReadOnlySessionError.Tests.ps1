BeforeAll {
    Import-Module Omnicit.EntraRBAC -Force
    . "$PSScriptRoot/../TestHelpers/OERTransportTripwire.ps1"
    Install-OERTransportTripwire
}

AfterAll {
    try { Assert-OERTransportTripwire } finally { Uninstall-OERTransportTripwire }
}

Describe 'New-OERReadOnlySessionError' {
    It 'builds a typed PermissionDenied record with the id ReadOnlySession' {
        $Record = InModuleScope Omnicit.EntraRBAC { New-OERReadOnlySessionError -Method 'PATCH' }
        $Record | Should -BeOfType ([System.Management.Automation.ErrorRecord])
        $Record.FullyQualifiedErrorId | Should -Be 'ReadOnlySession'
        $Record.CategoryInfo.Category | Should -Be ([System.Management.Automation.ErrorCategory]::PermissionDenied)
    }

    It 'names the method in upper case and the way to sign in with write permissions' {
        $Record = InModuleScope Omnicit.EntraRBAC { New-OERReadOnlySessionError -Method 'delete' }
        $Record.Exception.Message | Should -Be (
            'The session was signed in read-only, so the module does not send this DELETE request. ' +
            'Run Connect-OER -ReadWrite to sign in with write permissions.')
        $Record.TargetObject | Should -Be 'DELETE'
    }

    It 'writes a method holding format characters exactly as given' {
        $Record = InModuleScope Omnicit.EntraRBAC { New-OERReadOnlySessionError -Method '{0}%s' }
        $Record.Exception.Message | Should -BeLike '*this {0}%S request.*'
    }

    It 'names an unknown method for an empty one' {
        $Record = InModuleScope Omnicit.EntraRBAC { New-OERReadOnlySessionError -Method '' }
        $Record.Exception.Message | Should -BeLike '*this unknown request.*'
    }

    It 'carries no address, token or body: the method is the only value' {
        $Record = InModuleScope Omnicit.EntraRBAC { New-OERReadOnlySessionError -Method 'POST' }
        $Record.Exception.Message | Should -Not -Match 'https?:|Bearer|\?'
        $Record.Exception.InnerException | Should -BeNullOrEmpty
    }
}
