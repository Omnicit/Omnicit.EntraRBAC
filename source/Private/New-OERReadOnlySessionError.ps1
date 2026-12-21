function New-OERReadOnlySessionError {
    <#
    .SYNOPSIS
    Builds the ReadOnlySession error record.

    .DESCRIPTION
    The single owner of the ReadOnlySession id and message. Both transports raise it, terminating, when
    a request that Test-OERWriteRequest calls a write is about to be sent on a session whose access mode
    is not exactly 'ReadWrite' (a session connected without Connect-OER -ReadWrite, a state without an
    access mode, or no state at all), so nothing is sent and no token is read.

    The record names the method and tells the operator how to get a session that may write. It carries
    no token, no body, no address and no query string: the method is the only value in the text, and
    the record's target.

    .PARAMETER Method
    The HTTP method of the refused request (for example PATCH). It is written in upper case into the
    message and becomes the record's target object.

    .EXAMPLE
    throw (New-OERReadOnlySessionError -Method 'PATCH')

    Refuses a PATCH request on a read-only session.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Pure in-memory error-record builder; returns an ErrorRecord and performs no state change, so ShouldProcess does not apply.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Method
    )
    # The method is an argument of -f, never part of the format string, so it is written as passed.
    [string]$Shown = ([string]$Method).Trim().ToUpperInvariant()
    if ([string]::IsNullOrEmpty($Shown)) { $Shown = 'unknown' }
    [string]$Message = ('The session was signed in read-only, so the module does not send this {0} request. ' +
        'Run Connect-OER -ReadWrite to sign in with write permissions.') -f $Shown
    [System.Management.Automation.ErrorRecord]::new(
        [System.Exception]::new($Message),
        'ReadOnlySession',
        [System.Management.Automation.ErrorCategory]::PermissionDenied,
        $Shown)
}
