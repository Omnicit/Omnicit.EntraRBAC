BeforeAll {
    Import-Module Omnicit.EntraRBAC -Force
    . "$PSScriptRoot/../TestHelpers/OERTransportTripwire.ps1"
    Install-OERTransportTripwire
}

AfterAll {
    try { Assert-OERTransportTripwire } finally { Uninstall-OERTransportTripwire }
}

Describe 'Test-OERWriteRequest' {
    Context 'Graph' {
        It 'a <Method> request to <Uri> is not a write' -ForEach @(
            @{ Method = 'GET'; Uri = 'v1.0/groups' }
            @{ Method = 'get'; Uri = 'v1.0/groups?$top=5' }
            @{ Method = 'GET'; Uri = 'https://graph.microsoft.com/v1.0/groups?$skiptoken=abc' }
            @{ Method = 'POST'; Uri = 'v1.0/directoryObjects/getByIds' }
            @{ Method = 'POST'; Uri = 'v1.0/directoryObjects/getByIds?$select=id' }
            @{ Method = 'post'; Uri = 'v1.0/directoryObjects/GETBYIDS' }
            @{ Method = 'POST'; Uri = 'v1.0/directoryObjects/00000000-0000-0000-0000-000000000001/getMemberGroups' }
            @{ Method = 'Post'; Uri = 'v1.0/users/00000000-0000-0000-0000-000000000001/getmembergroups?x=1' }
        ) {
            InModuleScope Omnicit.EntraRBAC -Parameters @{ M = $Method; U = $Uri } {
                param($M, $U)
                Test-OERWriteRequest -Method $M -Uri $U -Transport Graph | Should -BeFalse
            }
        }

        It 'a <Method> request to <Uri> is a write' -ForEach @(
            @{ Method = 'POST'; Uri = 'v1.0/groups' }
            @{ Method = 'POST'; Uri = 'v1.0/directoryRoles' }
            @{ Method = 'POST'; Uri = 'v1.0/x/getByIdsFoo' }
            @{ Method = 'POST'; Uri = 'v1.0/x/FoogetByIds' }
            @{ Method = 'POST'; Uri = 'v1.0/getByIds/x' }
            @{ Method = 'POST'; Uri = 'v1.0/x/getByIds/' }
            @{ Method = 'POST'; Uri = 'v1.0/groups?x=/getByIds' }
            @{ Method = 'POST'; Uri = '' }
            @{ Method = 'PATCH'; Uri = 'v1.0/groups/00000000-0000-0000-0000-000000000001' }
            @{ Method = 'PATCH'; Uri = 'v1.0/directoryObjects/getByIds' }
            @{ Method = 'PUT'; Uri = 'v1.0/identityGovernance/entitlementManagement/assignmentPolicies/x' }
            @{ Method = 'DELETE'; Uri = 'v1.0/groups/00000000-0000-0000-0000-000000000001' }
            @{ Method = 'delete'; Uri = 'v1.0/groups/00000000-0000-0000-0000-000000000001' }
            @{ Method = 'FROBNICATE'; Uri = 'v1.0/groups' }
            @{ Method = ''; Uri = 'v1.0/groups' }
        ) {
            InModuleScope Omnicit.EntraRBAC -Parameters @{ M = $Method; U = $Uri } {
                param($M, $U)
                Test-OERWriteRequest -Method $M -Uri $U -Transport Graph | Should -BeTrue
            }
        }

        It 'does not take the ARM getEntities path for a Graph read' {
            InModuleScope Omnicit.EntraRBAC {
                Test-OERWriteRequest -Method POST -Uri '/providers/Microsoft.Management/getEntities' -Transport Graph | Should -BeTrue
            }
        }
    }

    Context 'Arm' {
        It 'a <Method> request to <Uri> is not a write' -ForEach @(
            @{ Method = 'GET'; Uri = '/subscriptions?api-version=2022-12-01' }
            @{ Method = 'POST'; Uri = '/providers/Microsoft.Management/getEntities?api-version=2020-05-01&$view=GroupsOnly' }
            @{ Method = 'post'; Uri = '/providers/microsoft.management/GETENTITIES' }
        ) {
            InModuleScope Omnicit.EntraRBAC -Parameters @{ M = $Method; U = $Uri } {
                param($M, $U)
                Test-OERWriteRequest -Method $M -Uri $U -Transport Arm | Should -BeFalse
            }
        }

        It 'a <Method> request to <Uri> is a write' -ForEach @(
            @{ Method = 'PUT'; Uri = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg?api-version=2025-04-01' }
            @{ Method = 'PATCH'; Uri = '/providers/Microsoft.Authorization/roleManagementPolicies/x?api-version=2020-10-01' }
            @{ Method = 'DELETE'; Uri = '/subscriptions/00000000-0000-0000-0000-000000000001?api-version=2022-04-01' }
            @{ Method = 'POST'; Uri = '/providers/Microsoft.Management/getEntitiesFoo' }
            @{ Method = 'POST'; Uri = '/x/providers/Microsoft.Management/getEntities' }
            @{ Method = 'POST'; Uri = '/subscriptions/x/providers/Microsoft.Authorization/roleAssignments' }
            @{ Method = 'POST'; Uri = '/providers/Microsoft.Management/getByIds' }
            @{ Method = 'TRACE'; Uri = '/subscriptions' }
        ) {
            InModuleScope Omnicit.EntraRBAC -Parameters @{ M = $Method; U = $Uri } {
                param($M, $U)
                Test-OERWriteRequest -Method $M -Uri $U -Transport Arm | Should -BeTrue
            }
        }

        It 'does not take the Graph getByIds segment for an ARM read' {
            InModuleScope Omnicit.EntraRBAC {
                Test-OERWriteRequest -Method POST -Uri 'v1.0/directoryObjects/getByIds' -Transport Arm | Should -BeTrue
            }
        }
    }

    It 'refuses a Transport outside Graph and Arm' {
        InModuleScope Omnicit.EntraRBAC {
            { Test-OERWriteRequest -Method GET -Uri 'x' -Transport Soap } | Should -Throw
        }
    }
}
