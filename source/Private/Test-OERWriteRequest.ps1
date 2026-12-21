function Test-OERWriteRequest {
    <#
    .SYNOPSIS
    Tells whether a request the module is about to send changes something, so a read-only session must
    not send it.

    .DESCRIPTION
    The single owner of which Microsoft Graph and Azure Resource Manager requests are writes. Both
    transports ask it directly before they send (the access gate, after the latch and supersession
    gates) and refuse a write on a session whose access mode is not exactly 'ReadWrite' with
    ReadOnlySession (New-OERReadOnlySessionError).

    The rule fails closed. A GET is never a write. A POST is not a write only when it is one of the
    three READ actions the module sends as a POST because the service takes a request body for them:
    on Graph a path whose last segment is getByIds or getMemberGroups (Resolve-OERPrincipalName,
    Get-OERMemberGroupId), on Azure Resource Manager the path /providers/Microsoft.Management/getEntities
    (Get-OERManagementGroupParent). The path is judged before any query string or fragment, the
    segment whole and without regard to letter case, so a segment that only contains the name
    (getByIdsFoo) and a path that names it earlier (getByIds/x) are writes. Every other method (PATCH,
    PUT, DELETE, a POST to any other path, an unknown or empty method) is a write.

    A new read that the service wants as a POST joins the list here, in this one function, and nowhere
    else; never decide it at a call site.

    .PARAMETER Method
    The HTTP method of the request, in any letter case. An empty value counts as a write.

    .PARAMETER Uri
    The request's address as the wrapper holds it: a Graph path or address, or an Azure Resource Manager
    path, with or without a query string. Only the path before any '?' or '#' is read; the function
    never returns or writes it.

    .PARAMETER Transport
    Which transport the request goes through: Graph or Arm. It selects the read POST actions that apply.

    .EXAMPLE
    Test-OERWriteRequest -Method POST -Uri 'v1.0/directoryObjects/getByIds' -Transport Graph

    Returns $false: getByIds reads directory objects and only takes a request body.

    .EXAMPLE
    Test-OERWriteRequest -Method PATCH -Uri 'v1.0/groups/00000000-0000-0000-0000-000000000001' -Transport Graph

    Returns $true.
    #>
    [OutputType([bool])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Method,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Uri,

        [Parameter(Mandatory)]
        [ValidateSet('Graph', 'Arm')]
        [string]$Transport
    )

    if ([string]::Equals($Method.Trim(), 'GET', [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    if (-not [string]::Equals($Method.Trim(), 'POST', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }

    # The path only: the text before the first '?' or '#'.
    [string]$Path = [string]$Uri
    $Cut = $Path.IndexOfAny([char[]]@('?', '#'))
    if ($Cut -ge 0) { $Path = $Path.Substring(0, $Cut) }

    if ($Transport -eq 'Arm') {
        return (-not [string]::Equals($Path, '/providers/Microsoft.Management/getEntities', [System.StringComparison]::OrdinalIgnoreCase))
    }

    $Last = $Path.Substring($Path.LastIndexOf('/') + 1)
    foreach ($ReadAction in 'getByIds', 'getMemberGroups') {
        if ([string]::Equals($Last, $ReadAction, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    return $true
}
