BeforeAll {
    Import-Module Omnicit.EntraRBAC -Force
    . "$PSScriptRoot/../TestHelpers/OERTransportTripwire.ps1"
    Install-OERTransportTripwire
}

AfterAll {
    try { Assert-OERTransportTripwire } finally { Uninstall-OERTransportTripwire }
}

Describe 'Get-OERGraphScopeSet' {
    It 'returns exactly the read set, in order, for Read' {
        InModuleScope Omnicit.EntraRBAC {
            (Get-OERGraphScopeSet -Access Read) -join '|' | Should -BeExactly (@(
                'Group.Read.All'
                'RoleManagement.Read.Directory'
                'PrivilegedEligibilitySchedule.Read.AzureADGroup'
                'PrivilegedAssignmentSchedule.Read.AzureADGroup'
                'RoleManagementPolicy.Read.AzureADGroup'
                'AdministrativeUnit.Read.All'
                'EntitlementManagement.Read.All'
                'AccessReview.Read.All'
                'Directory.Read.All'
                'User.Read') -join '|')
        }
    }

    It 'returns exactly the read and write set, in order, for ReadWrite' {
        InModuleScope Omnicit.EntraRBAC {
            (Get-OERGraphScopeSet -Access ReadWrite) -join '|' | Should -BeExactly (@(
                'Group.ReadWrite.All'
                'RoleManagement.ReadWrite.Directory'
                'PrivilegedEligibilitySchedule.ReadWrite.AzureADGroup'
                'PrivilegedAssignmentSchedule.ReadWrite.AzureADGroup'
                'RoleManagementPolicy.ReadWrite.AzureADGroup'
                'AdministrativeUnit.ReadWrite.All'
                'EntitlementManagement.ReadWrite.All'
                'AccessReview.ReadWrite.All'
                'Directory.Read.All'
                'User.Read') -join '|')
        }
    }

    It 'holds no ReadWrite scope in the Read set' {
        InModuleScope Omnicit.EntraRBAC {
            @(Get-OERGraphScopeSet -Access Read | Where-Object { $_ -match 'ReadWrite|\.Write\.' }) | Should -BeNullOrEmpty
        }
    }

    It 'asks for the same permissions in both sets, one for one' {
        InModuleScope Omnicit.EntraRBAC {
            $Read = @(Get-OERGraphScopeSet -Access Read)
            $Write = @(Get-OERGraphScopeSet -Access ReadWrite)
            $Read.Count | Should -Be $Write.Count
            for ($i = 0; $i -lt $Read.Count; $i++) {
                $Write[$i] | Should -BeExactly ($Read[$i] -replace '\.Read\.', '.ReadWrite.' -replace '^(Directory|User)\.ReadWrite', '$1.Read')
            }
        }
    }

    It 'returns a string array and refuses an unknown mode' {
        InModuleScope Omnicit.EntraRBAC {
            (Get-OERGraphScopeSet -Access Read) | Should -BeOfType ([string])
            { Get-OERGraphScopeSet -Access 'Admin' } | Should -Throw
        }
    }
}