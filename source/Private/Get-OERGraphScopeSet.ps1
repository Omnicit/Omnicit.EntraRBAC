function Get-OERGraphScopeSet {
    <#
    .SYNOPSIS
    Returns the delegated Microsoft Graph permission scopes a sign-in requests for an access mode.

    .DESCRIPTION
    The single owner of both delegated scope lists. 'Read' returns the read-only set, one for one with
    the 'ReadWrite' set; 'ReadWrite' returns the read and write set the module has always requested.
    Initialize-OERAuth reads the list for the effective access mode of a delegated sign-in
    (Interactive or DeviceCode), with the built-in Microsoft Graph Command Line Tools application and
    with a caller's own application alike. App-only sign-ins request the resource default and never
    read this list. Never spell a scope list anywhere else.

    The 'Read' set asks only for read permissions at first consent. It does not make the token
    read-only: Microsoft Entra ID can return write permissions consented earlier, so the guarantee that
    a read-only session writes nothing is the transports' access gate, not the token.

    .PARAMETER Access
    The access mode: 'Read' or 'ReadWrite'.

    .EXAMPLE
    Get-OERGraphScopeSet -Access Read
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Read', 'ReadWrite')]
        [string]$Access
    )

    if ($Access -eq 'ReadWrite') {
        return [string[]]@(
            'Group.ReadWrite.All'
            'RoleManagement.ReadWrite.Directory'
            'PrivilegedEligibilitySchedule.ReadWrite.AzureADGroup'
            'PrivilegedAssignmentSchedule.ReadWrite.AzureADGroup'
            'RoleManagementPolicy.ReadWrite.AzureADGroup'
            'AdministrativeUnit.ReadWrite.All'
            'EntitlementManagement.ReadWrite.All'
            'AccessReview.ReadWrite.All'
            'Directory.Read.All'
            'User.Read'
        )
    }

    [string[]]@(
        'Group.Read.All'
        'RoleManagement.Read.Directory'
        'PrivilegedEligibilitySchedule.Read.AzureADGroup'
        'PrivilegedAssignmentSchedule.Read.AzureADGroup'
        'RoleManagementPolicy.Read.AzureADGroup'
        'AdministrativeUnit.Read.All'
        'EntitlementManagement.Read.All'
        'AccessReview.Read.All'
        'Directory.Read.All'
        'User.Read'
    )
}
