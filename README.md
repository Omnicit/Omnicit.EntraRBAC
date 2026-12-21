# Omnicit.EntraRBAC

[![Build and test](https://github.com/Omnicit/Omnicit.EntraRBAC/actions/workflows/build-and-test.yml/badge.svg?branch=main)](https://github.com/Omnicit/Omnicit.EntraRBAC/actions/workflows/build-and-test.yml)
[![PowerShell Gallery (with prereleases)](https://img.shields.io/powershellgallery/v/Omnicit.EntraRBAC?label=Omnicit.EntraRBAC%20Preview&include_prereleases)](https://www.powershellgallery.com/packages/Omnicit.EntraRBAC/)
[![PowerShell Gallery](https://img.shields.io/powershellgallery/v/Omnicit.EntraRBAC?label=Omnicit.EntraRBAC)](https://www.powershellgallery.com/packages/Omnicit.EntraRBAC/)
![PowerShell Gallery](https://img.shields.io/powershellgallery/p/Omnicit.EntraRBAC)

![Omnicit.EntraRBAC](assets/icon.png)

`Omnicit.EntraRBAC` is a PowerShell 7.6+ (Core-only) module for managing RBAC building blocks
across many Entra ID and Azure tenants. It covers Entra ID groups and PIM, Administrative Units,
Entitlement Management (Catalogs, Access Packages, Resources), Access Reviews, Azure resources and
RBAC, Azure PIM, plus a JSON inventory and a declarative apply engine. It is built and maintained by
Omnicit AB, is MIT licensed, and is published on the public PowerShell Gallery for anyone to use.

All 98 cmdlets carry the `OER` command prefix. Every cmdlet has full comment-based help, so
`Get-Help <cmdlet> -Full` and `Get-Help about_Omnicit.EntraRBAC` are authoritative for details this
README summarises. `Get-OERRequiredScope` is authoritative for permissions -- see
[Permissions](#permissions).

---

## Requirements

- **PowerShell 7.6 or later** (Core only; Windows PowerShell 5.x is not supported)
- **AzAuth** >= 2.11.0 (`Get-AzToken` -- token acquisition for all credential types)
- **Microsoft.Graph.Authentication** >= 2.36.0 (`Connect-MgGraph`)

No Az PowerShell module is required. Azure Resource Manager calls are made directly with a token
from AzAuth, so `-IncludeARM` needs nothing beyond the two modules above. An Az PowerShell session
you started yourself is left alone: this module never establishes an Az context, and
`Disconnect-OER` does not sign one out.

---

## Install / Import

### From the PowerShell Gallery

This is the normal way to install the module.

```powershell
Install-PSResource -Name Omnicit.EntraRBAC              # PSResourceGet
Install-Module -Name Omnicit.EntraRBAC -Scope CurrentUser   # PowerShellGet 2.x
```

Releases come in two kinds, and the commands above install the stable ones only:

- **Stable releases** (`1.0.0`, `1.1.0`, ...) are cut deliberately by tagging a release.
- **Previews** (`1.0.1-preview0001` and so on) are published automatically from every merge to
  `main`, so the newest work is always installable. Ask for one explicitly:

  ```powershell
  Install-PSResource -Name Omnicit.EntraRBAC -Prerelease
  Install-Module -Name Omnicit.EntraRBAC -AllowPrerelease -Scope CurrentUser   # PowerShellGet 2.x
  ```

  A preview has passed the same full test suite on Linux, Windows and macOS as a stable release --
  that is the gate it has to clear to be published at all -- but it is a snapshot of `main` between
  releases rather than a version anyone has decided to stand behind.

### From a build artifact (.nupkg)

The CI Build stage produces a versioned `.nupkg`. To install one that was handed to you, register
the folder holding it as a local repository and install from there. This is useful for testing a
build that has not been published.

```powershell
# 1. Register the folder that contains the .nupkg as a repository
Register-PSResourceRepository -Name OmnicitLocal -Uri '/path/to/the/downloaded/artifact' -Trusted

# 2. Install from it
Install-PSResource -Name Omnicit.EntraRBAC -Repository OmnicitLocal

Import-Module Omnicit.EntraRBAC
```

A `.nupkg` is also a zip file: renaming it to `.zip`, expanding it into a folder named
`Omnicit.EntraRBAC` on `$env:PSModulePath`, and deleting the NuGet metadata files works as a
manual fallback where registering a repository is not possible.

### For contributors -- build from source

```powershell
# 1. Bootstrap build dependencies (first time only)
./build.ps1 -ResolveDependency -Tasks noop

# If the bootstrap fails with "Requested value 'V2' was not found" (a PSResourceGet
# compatibility error), add -UseModuleFast:
./build.ps1 -ResolveDependency -Tasks noop -UseModuleFast

# 2. Build the module
./build.ps1 -Tasks build

# 3. Import the built module (replace <ver> with the actual version, e.g. 1.0.0)
Import-Module ./output/module/Omnicit.EntraRBAC/<ver>/Omnicit.EntraRBAC.psd1
```

### For contributors -- import from source

```powershell
# Ensure AzAuth and Microsoft.Graph.Authentication are on $env:PSModulePath
# (tip: prepend output/RequiredModules after a bootstrap build)
$env:PSModulePath = (Resolve-Path ./output/RequiredModules).Path + [IO.Path]::PathSeparator + $env:PSModulePath

Import-Module ./source/Omnicit.EntraRBAC.psd1 -Force
```

Run the authoritative test gate (Pester, PSScriptAnalyzer and the code-coverage threshold) with
`./build.ps1 -Tasks test`. Build before testing: coverage is measured against the built output.

---

## Quick Start

### Connect

```powershell
# Interactive browser sign-in (default)
Connect-OER -TenantId 'contoso.onmicrosoft.com'

# Device code (headless / SSH)
Connect-OER -TenantId 'contoso.onmicrosoft.com' -DeviceCode

# Client secret -- a SecureString on the way in, but AzAuth receives it as plain text for each
# token, so prefer a certificate or a managed identity (see the Connect-OER help)
$Secret = Read-Host 'Client secret' -AsSecureString
Connect-OER -TenantId 'contoso.onmicrosoft.com' -ClientId '<appId>' -ClientSecret $Secret

# Client certificate from a PFX file
Connect-OER -TenantId 'contoso.onmicrosoft.com' -ClientId '<appId>' -CertificatePath './certs/app.pfx'

# Client certificate (in-memory X509Certificate2 object, Windows only -- Cert: is a Windows-only PS drive)
$Cert = Get-Item Cert:\CurrentUser\My\<thumbprint>
Connect-OER -TenantId 'contoso.onmicrosoft.com' -ClientId '<appId>' -Certificate $Cert

# Client certificate (in-memory X509Certificate2 object, cross-platform)
# X509Certificate2 is a .NET API: it resolves a relative path against the process working
# directory, not PowerShell's $PWD. Resolve through PowerShell first so this still works after
# Set-Location changes $PWD away from the process working directory.
$Password = Read-Host 'PFX password' -AsSecureString
$Cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
    (Resolve-Path './certs/app.pfx').Path, $Password)
Connect-OER -TenantId 'contoso.onmicrosoft.com' -ClientId '<appId>' -Certificate $Cert

# Managed identity (system-assigned)
Connect-OER -ManagedIdentity

# Managed identity (user-assigned)
Connect-OER -ManagedIdentity -ClientId '<managedIdentityClientId>'

# Also connect to Azure (required for every Azure/ARM cmdlet)
Connect-OER -TenantId 'contoso.onmicrosoft.com' -IncludeARM

# Connect using a stored Tenant Profile alias
Connect-OER -TenantAlias contoso
```

Calling `Connect-OER` explicitly is optional -- all OER cmdlets call `Initialize-OERAuth`
automatically on first use.

#### Read-only by default

A session is **read-only** unless you ask for more. `Connect-OER` without `-ReadWrite` signs in
read-only: a delegated sign-in (interactive or device code) asks Microsoft Entra only for read
permissions (for example `Group.Read.All`, `RoleManagement.Read.Directory`, `Directory.Read.All`),
and the module sends no write request on the session. A cmdlet that writes is refused with
`ReadOnlySession`, before anything is sent. A cmdlet's own first sign-in (no `Connect-OER`) is
read-only too. `Connect-OER -ReadWrite` (alias `-Write`) signs in with write permissions, and every
OER cmdlet on that session writes as before.

**Existing scripts that write must add `-ReadWrite` to `Connect-OER`.** A script that signed in
with `Connect-OER` (or with no `Connect-OER` at all) and then created, changed or removed anything
now needs `Connect-OER -ReadWrite`.

```powershell
# Read-only (default): inventory, Get-* cmdlets, Test-OERStructure, Invoke-OERStructure -WhatIf
Connect-OER -TenantId 'contoso.onmicrosoft.com'

# Ask for write permissions: built-in Microsoft Graph Command Line Tools client
Connect-OER -TenantId 'contoso.onmicrosoft.com' -ReadWrite

# The same with your own app registration
Connect-OER -TenantId 'contoso.onmicrosoft.com' -ClientId '<appId>' -Interactive -ReadWrite

# App-only automation that writes (certificate)
Connect-OER -TenantId 'contoso.onmicrosoft.com' -ClientId '<appId>' -CertificatePath './certs/app.pfx' -ReadWrite
```

`Invoke-OERStructure -WhatIf` plans on a read-only session as it always has, since its reads are
GET requests; a real run on a read-only session has each write refused with `ReadOnlySession` and
writes nothing. Running `Connect-OER -ReadWrite` on a read-only session signs in again and requests
the write permissions; `Connect-OER` without it on a read-write session returns to read-only.
`Get-OERRequiredScope` still reports the least-privilege permission per cmdlet; a cmdlet that
writes needs a session connected with `-ReadWrite` as well.

What read-only does and does not guarantee: the module sends no write request on a read-only
session. For app-only sign-ins (client secret, certificate, managed identity) and for Azure Resource
Manager, the token carries whatever the application or identity has been granted and cannot be
narrowed per request, so read-only is enforced by the module alone. A delegated token can also carry
write permissions consented earlier (the Microsoft identity platform returns previously consented
permissions), so do not read a read-only session as a read-only token. What a read-only delegated
sign-in does guarantee is that a first consent asks only for read permissions. To limit what a
token can do at all, grant the application only read permissions.

A PowerShell started with `pwsh -NonInteractive` declares that nobody can answer a prompt, so the
module does not start an interactive (browser) sign-in there: it refuses it with
`InteractiveSignInUnavailable`, before any
tenant lookup or token request, and so it refuses the silent renewal of an interactive session
(see [Long runs](#long-runs)); a session already held and still valid is answered from the cache.
Use a certificate, a client secret, a managed identity or `-DeviceCode` there. The module detects
only the console host started with `-NonInteractive`: another host (an editor's console, say), or a
service or scheduled task that runs `pwsh` without `-NonInteractive`, is not detected, and an
interactive sign-in there is the caller's to avoid.

### Disconnect

```powershell
Disconnect-OER
```

Clears this module's cached tokens and session state and disconnects the Microsoft Graph session the
module connected. An Az PowerShell session you started yourself is left connected -- run
`Disconnect-AzAccount` yourself if you want to end that one too.

`Connect-OER` sets up a Microsoft Graph PowerShell SDK session in the current process: it calls
`Connect-MgGraph` with the module's token, and so does the automatic sign-in of any other OER
cmdlet. `Disconnect-OER` closes only the session the module connected. A session it did not
connect, or has no record of connecting -- one another `Connect-MgGraph` started, say -- is left
connected, with a warning written before the confirmation, so `-WhatIf` shows it. Run
`Disconnect-MgGraph` to end that one; the next OER cmdlet signs in again, and its own
`Connect-MgGraph` replaces it, as any `Connect-MgGraph` does.

If another `Connect-MgGraph` -- yours, or another tool's -- replaces the module's session in the
same process, the next OER cmdlet sends nothing: it refuses its Microsoft Graph calls with
`GraphSessionChanged` instead of sending them under that session, and its Azure Resource Manager
calls with `SignInRefused`. An error can be reported more than once for one cmdlet. The module never
switches the session back by itself. Run `Connect-OER` with the same
sign-in the session used -- for an app-only session, its certificate or client secret, since a bare
`Connect-OER` signs in interactively -- to connect the module again, which takes the session back,
or use a new PowerShell process. If the session is closed with `Disconnect-MgGraph` instead of
`Disconnect-OER`, the next OER cmdlet signs in again by itself, except on an app-only session
(client secret or certificate), which reports `AppOnlySessionCredentialUnavailable` until you run
`Connect-OER` with the secret or certificate.

Runspaces in one process -- `ForEach-Object -Parallel` and `Start-ThreadJob` -- share one Graph SDK
session. A runspace that connects as the same identity to the same tenant as another is not
refused, since each reads the other's connection as its own session; a parallel fan-out across
tenants or identities in one process gets `GraphSessionChanged`. Run each tenant in its own process
instead, with `Start-Job` or a separate PowerShell process. An `Invoke-OERStructure` run in such a job
that would prompt is refused with `ConfirmationUnavailable` before it signs in (see `Invoke-OERStructure`
below); pass `-Confirm:$false` or `-WhatIf` in the job.

A sign-in that fails or is refused usually leaves the module's session as it was -- the previous
tenant's, or none -- and a script carries on past the error. From then on the module sends nothing
for a command that names no tenant: such a command (no `-TenantId`, or `-TenantId organizations`) is
refused with `SignInRefused` before it requests a token, and so are its requests and the sign-ins of
the cmdlets it calls. A command that names its tenant signs in as usual. A successful sign-in by a
command that names its tenant, a successful `Connect-OER` with or without a tenant, or
`Disconnect-OER` makes the module send again. Before this release, when a `Connect-OER` in this loop
failed, the `Invoke-OERStructure` after it applied that alias's document, `-Prune` included, in the
previous tenant; now it sends nothing:

```powershell
foreach ($Alias in $Aliases) {
    Connect-OER -TenantAlias $Alias -ClientId $AppId -CertificatePath $Pfx
    Invoke-OERStructure -Path "$Alias.json" -Prune
}
```

`Invoke-OERStructure` without `-TenantId` likewise refuses every document piped to it after one whose
sign-in was refused. `Export-OERInventory` ends instead of carrying on: when its own sign-in is
refused, or the Azure Resource Manager token it asked for cannot be acquired, it reads nothing,
writes no bundle folder and returns no object, under every error preference. The sign-in's own
error reaches the caller, as a terminating error when the sign-in terminated, so a `try` around the
export catches it and, outside a `try`, only that statement ends. `Get-OERInventory` carries on
after its own refused sign-in, but its document then names no tenant (no `tenantId`): a session an
earlier command left is not the tenant it was read in. A `Connect-OER` whose parameters
PowerShell cannot bind never runs, so it leaves nothing behind for the module to see. An empty
`-TenantAlias`, typed or piped, is refused with `InvalidTenantAlias`, and an empty, whitespace or
`$null` `-TenantId` with `InvalidTenantId`; both count as a refused sign-in. Every other cmdlet refuses an empty or `$null` `-TenantId` while
PowerShell binds its parameters, so that command never runs and sends nothing: an empty cell in a
loop over tenants no longer stands for the current session's tenant. `New-OERConfiguration` and
`Set-OERConfiguration` store the tenant instead of signing in to it, so they also refuse a
`-TenantId` of white space and invisible formatting characters only (such as U+200B or U+FEFF)
while PowerShell binds their parameters: a blank tenant can no longer be entered into a profile
through them. A profile already on disk with one is still read as
it is, and keeps it through an update that does not name `-TenantId`. On any other cmdlet, a
`-TenantId` of spaces is looked up like any value that is not a tenant ID, and refused with
`TenantResolutionFailed` when it names no tenant.

One OER pipeline works in one tenant with one identity. If commands in the same pipeline sign in to
different tenants or identities, a command whose sign-in another one replaced sends nothing more:
every request made while it runs is refused with `SignInSuperseded`, including the requests of a
command that handles its output, a `ForEach-Object` script block among them. A sign-in made while
such a command runs -- by a cmdlet it calls, or by a command that handles its output -- is refused
too, with the same error naming that command and before any token request, so it opens no browser.
Most OER cmdlets sign
in before any command in the pipeline processes input, so that is usually the first command. A
cmdlet that reports a failed lookup under an error of its own carries the refusal's message in that
error instead -- `New-OERGroup`'s `GroupResolveFailed`, for one, which names the refusal
(`SignInRefused` or `SignInSuperseded`) and the command it names, and carries the refusal's record
as its inner exception. A tenant counts by the tenant its
token was issued for, so naming one tenant by its GUID on one command and by its domain on another,
or not naming it at all, is not refused for that alone. But a command that names the tenant
differently from the session inherits nothing from it and signs in again -- interactively, when it
names no credential, which on an app-only session means a browser prompt and another identity, and
the pipeline is then refused as above. So name it the same way on every command, as
**Name the tenant explicitly and consistently** under [Sovereign Clouds](#sovereign-clouds) says.
`Invoke-OERStructure` signs in when it processes its document, not before, but it acts only under
the session it began with: when another command in the same pipeline has signed in to a different
tenant or identity by then -- any sign-in counts if the module held no session when it began -- it
refuses that document with `SignInSuperseded` and sends nothing for it. Naming `-TenantId` does not
change that when the session is for that tenant: such a command inherits the session, so a
different application, method, cloud or account in that tenant still refuses it. A `-TenantId` that
names another tenant than the session is for makes the command sign in itself, as the identity it
asks for, and it is not refused. `New-OERAccessPackageApprovalStage`,
`New-OERAccessPackageRequestorScope` and `New-OERAccessReviewStage` do the same before they resolve
the approvers, targets or reviewers they are given. Called inside a script block or a function
in a pipeline, such as `ForEach-Object { Invoke-OERStructure ... }`, each of these commands begins
only when that block runs, after every other command in the pipeline has begun and so after most of
their sign-ins, and it takes the session they left for its own. A document exported by `Get-OERInventory` or
`Export-OERInventory` names its tenant (`tenantId`, when it carries one), and `Invoke-OERStructure`
refuses it in any other tenant with `DocumentTenantMismatch`, reading and writing nothing for it,
whichever session it began with. A document without `tenantId`, and the three cmdlets above, still
take that session for their own, so name `-TenantId` there. Run the commands as separate statements; to move objects
between tenants, collect them in a variable first:

```powershell
# Read in one tenant, then write in another, as two statements
$Filter = "startswith(displayName,'role_sec_')"
$Groups = @(Get-OERGroup -TenantId $TenantA -Filter $Filter)
foreach ($Group in $Groups) {
    New-OERGroup -TenantId $TenantB -DisplayName $Group.DisplayName
}

# Copy a structure the same way: read it, then apply it
$Inventory = Get-OERInventory -TenantId $TenantA -Include Groups
$Inventory.PSObject.Properties.Remove('tenantId')   # the export names tenant A; apply it to B as a template
Invoke-OERStructure -InputObject $Inventory -TenantId $TenantB -WhatIf

# Not as one pipeline: New-OERGroup would run inside Get-OERGroup's
# output and send nothing, and so would Invoke-OERStructure inside
# Get-OERInventory's
# Get-OERGroup -TenantId $TenantA ... |
#     ForEach-Object { New-OERGroup -TenantId $TenantB ... }
# Get-OERInventory -TenantId $TenantA ... |
#     Invoke-OERStructure -TenantId $TenantB ...
```

The second statement switches tenant in the same PowerShell process, so whether it reaches the
tenant it names depends on the sign-in type, as [Switching tenants](#switching-tenants) below
describes.

`Invoke-OERStructure` applies a document that names its tenant only in that tenant. Given a
`-TenantId` that is another tenant ID, it refuses the document with `DocumentTenantMismatch` before
it signs in, with no token request; otherwise, once it has signed in, it compares the document with
the tenant the session's tokens were issued for. To apply an export in another tenant -- as a
template, like the copy above -- change its `tenantId` to that tenant's ID or remove the key first.

### Long runs

An access token lasts about an hour: Microsoft Entra ID gives one a default lifetime of 60 to 90
minutes, so a run longer than that outlives the token it started with. Where the sign-in type
allows it, the module renews a token in two places: when a command starts within five minutes of
the token's expiry, and in the middle of a command when Microsoft Graph or Azure Resource Manager
rejects the token with 401, after which the rejected request is sent once more. What a renewal costs
depends on the sign-in type:

| Sign-in type | Renewal of the token |
|---|---|
| Interactive | When a command starts near the token's expiry, first tries to renew without a prompt, from the interactive credential AzAuth already holds (see below); when that is not possible, and always for the renewal after a 401, the browser opens to sign in again, so a long run can still ask you to sign in. The account picker lets you choose another account of the same tenant: choose the account the session signed in with, since a renewal answered by another account is refused (see below) |
| Device code | Every renewal prints a new code to enter, about once an hour, as every device code sign-in does: see the known limitation under [Switching tenants](#switching-tenants) |
| Managed identity | Renews with no prompt |
| Client secret and certificate | Not renewed, since the module never keeps the secret or certificate: once the token has expired a request is refused with `AppOnlyTokenRefreshUnsatisfiable`, and a command that starts within five minutes of its expiry, or later, fails to sign in with `AppOnlySessionCredentialUnavailable`, until you run `Connect-OER` with the secret or certificate again |

**A renewal never continues as another account.** The module compares the object id of the account
a renewed Microsoft Graph token belongs to with the account of the session it renews. The same
holds for a sign-in that continues the session under another label of its tenant: the session's own
application, sign-in method and cloud, and a token issued for the tenant the session's token was,
however the command named it (a tenant ID against a domain, or a tenant named after a sign-in that
named none: a bare `Connect-OER`, or any command run without `-TenantId`, labels the session
`organizations` when no session is held). A command that names the tenant by another label is
also compared when the session and the command's own sign-in are both a user sign-in -- interactive
or device code, with the default application or your own `-ClientId` -- in the same cloud (such a
command signs in to the global cloud, so after a sign-in in another cloud it is not compared): after
a device code sign-in, for example, a command that names the tenant by its domain opens the browser,
and another account picked there is refused. After an app-only sign-in (a client secret, a
certificate or a managed identity), or in another cloud, it is not compared, so name the tenant the
same way on every command. When the two accounts differ -- you picked another account in the
picker -- the command that asked is refused with `SignInSuperseded` and the token is not used. The session stays the account it was, so
the commands above do not run as the account you picked by mistake: a command that names its tenant
with `-TenantId` the same way uses the session's own token or renews again, and the picker opens
again until you choose the account the session signed in with, while a command that names no
tenant is refused with `SignInRefused` until `Connect-OER`, or a command that names its tenant,
signs in. To sign in as the other account on purpose, run `Connect-OER -Force`, which always opens
the account picker and takes the session as the account you choose (a bare `Connect-OER` signs in
again unless the session's token is still valid, so only `-Force` is sure to open the picker). A
renewed Azure Resource Manager token for another account is refused the same way, for the command
that asked for it, and is not kept. The module also holds Microsoft Graph and Azure Resource Manager
to one account: an Azure Resource Manager token issued to another account than the session's
Microsoft Graph token is never cached. A renewal's, or that of a command compared as above, is
refused with `SignInSuperseded`, any other sign-in's, the first sign-in and `Connect-OER` included,
with `ArmAccountMismatch`, and the Graph sign-in stands; sign in again and choose the same account for both, for example with
`Connect-OER -IncludeARM -Force`. A sign-in as another account, `Connect-OER -Force` included, drops
the previous account's cached Azure Resource Manager token, so the next Azure command gets one for
the new account. Two limits: a token that carries no object id is never compared, and the Azure
Resource Manager token of a session whose account is unknown is not carried over a new Graph token.
A token whose tenant is not a tenant ID is not compared when the tenant is named by another label,
and a sign-in for another tenant or cloud, an app-only sign-in with another application or method, or
one that switches between an app-only identity and a user, is not a continuation of the session, so
its Microsoft Graph token is not compared.

**The silent renewal of an interactive session.** From AzAuth 2.11.0 the module asks `Get-AzToken` to
renew an interactive session without `-Interactive`, so AzAuth answers from the interactive
credential it already holds. It does so only for the tenant, client and cloud the session signed in
with, and accepts the token only when it belongs to the account and tenant the session already has;
any other outcome is discarded and the browser opens once, as before. It is not used for
`Connect-OER` itself, for the renewal after a request was rejected with 401 (which always signs in
interactively), for a claims challenge, for a cloud switch or for any sign-in type but interactive.
Two limits. AzAuth holds one interactive credential, the one the last interactive request built. A
renewal is silent only for the resource whose interactive request came last, and `-IncludeARM`
sign-ins request Azure Resource Manager last, so a session that uses both resources alternates that
credential between the two and still prompts for each renewal; the silent renewal helps a session
that uses only Microsoft Graph (every sign-in requests Graph first). This is read from the sources of AzAuth 2.11.0 and Azure.Identity
1.21.0 and was measured on 2026-11-04 for a Microsoft Graph renewal in the global cloud, which
answered without a browser (the Azure Resource Manager renewal is not measured yet). If the refresh inside the stored credential fails because
it needs the user, Azure.Identity opens the browser from that non-interactive request, with no
timeout the module can bound, and the module then signs in interactively, which can be a second
browser. So a long interactive run still needs someone at the keyboard, though it may be asked to
sign in less often. In a console started with `pwsh -NonInteractive` the renewal is refused with
`InteractiveSignInUnavailable`, as every interactive sign-in is (see [Connect](#connect)).

Before a long run, run `Connect-OER -Force` with the session's own sign-in -- the same `-TenantId`,
credential and `-IncludeARM` as the first `Connect-OER` -- so the run starts with a new token. A
plain `Connect-OER` with the same sign-in returns the session it has while its token has more than
five minutes left, and a bare `Connect-OER -Force` signs in interactively, as a bare `Connect-OER`
always does. Stay at the keyboard during an interactive or device code run: a managed identity is the
only sign-in that renews unattended.

An app-only run renews only between commands. Run `Connect-OER -Force` with the secret or certificate
before each command, and keep each command shorter than a token's lifetime. Without `-Force`,
`Connect-OER` with the same credential returns at once while the token has more than five minutes
left and signs in again when it has less.

A renewal nobody completes -- a browser sign-in or a device code left unanswered -- fails like any
other sign-in: the request it was for is not sent, and the session is left uncertain, so a later
command that names no tenant sends nothing, as [Disconnect](#disconnect) describes.

This same information is also available offline via `Get-Help about_Omnicit.EntraRBAC` (LONG RUNS).

### Switching tenants

One PowerShell session works in one tenant at a time. Whether a later `Connect-OER` call naming a
different tenant actually switches depends on the sign-in type:

| Sign-in type | A later call naming another tenant |
|---|---|
| Client secret | Reuses the credential built for the earlier tenant, so the switching sign-in fails by default -- or, with `AZURE_IDENTITY_DISABLE_MULTITENANTAUTH` set, requests its token from the earlier tenant, and the module refuses that token (`TenantMismatch`) -- until you run `Connect-OER ... -Force` |
| Device code | Does not send the tenant you name; its token may come from the signed-in account's own tenant when that account cannot obtain one in the tenant you name, and the module then refuses it (`TenantMismatch`) -- and every device code sign-in asks for a new code: see the known limitation below |
| Managed identity | Does not send the tenant you name; its token normally comes from the identity's own tenant, and the module refuses it when that is not the tenant you name (`TenantMismatch`) |
| Interactive | Signs in to the tenant you name |
| Certificate | Signs in to the tenant you name |

**Known limitation -- every device code sign-in asks for a new code.** The module makes AzAuth build
a new credential for every device code sign-in, Microsoft Graph and Azure Resource Manager alike, so
each one prints a new code to enter -- two with `-IncludeARM`, one for each token. That covers the
first sign-in in a process, one naming another tenant, a new `Connect-OER` after `Disconnect-OER`,
and every renewal of the token: a command that starts within five minutes of its expiry, a request
whose token Microsoft Graph or Azure Resource Manager rejects, and a claims challenge. Before this
release such a sign-in could reuse the credential AzAuth keeps for the PowerShell process and never
return, with no code printed and no error; `Connect-OER -Force` is no longer needed to avoid that. A
command that needs only tokens the session already holds, each with more than five minutes left,
asks for no code. Each code has to be entered, so a long device code run needs someone at the
keyboard.

The module checks each token against the tenant you name, whether you named it by its tenant ID or
by a domain, and refuses a token issued for another tenant with `TenantMismatch` before it is used.
For a domain it first looks the tenant ID up at the cloud's Microsoft Entra ID authority: one
unauthenticated request per domain and cloud, remembered for as long as the module stays imported,
and asked again at the next sign-in if it fails. A domain the authority does not resolve to a tenant
is refused with `TenantResolutionFailed`, and no token is requested. A tenant is a GUID or a verified
domain: any other value is looked up the same way and refused when it names no tenant, `common` among
them. `organizations`, which the module uses when no tenant is named and there is no session, names
no tenant and is not checked against one. When a sign-in under it acquires an Azure Resource Manager
token, that token must come from the same tenant as the session's Microsoft Graph token, or it is
refused with `TenantMismatch`. When only the Microsoft Graph token is renewed, the session keeps its
Azure Resource Manager token only if the renewed Microsoft Graph token comes from the same tenant and
the same account; otherwise it drops it and, as soon as a command needs Azure Resource Manager, acquires a new one,
checked the same way.

The module also warns before a client secret sign-in for the same application when the tenant you
name differs from the one the credential AzAuth is currently holding for that application was built
for, and no Force is on the call: you did not pass `-Force`, and the module did not add Force itself
for a sovereign-cloud switch. AzAuth only rebuilds that credential for `-Force`, for a different
application, or for a different kind of sign-in -- a plain retry of the same switch, with none of
those, reuses the same credential and keeps warning every time, whether the earlier attempt's token
came from the old tenant or was refused outright. This is the
module's own view: a `Get-AzToken` call made outside the module does not update it, and it resets
only when Omnicit.EntraRBAC itself is re-imported.

The warning does not stop the sign-in, but under `-WarningAction Stop` (or a
global `$WarningPreference = 'Stop'`) it does, before any token is requested -- the same safe
direction as the module's existing ambient `AZURE_AUTHORITY_HOST` warning.

`Disconnect-OER` clears this module's own session state and closes the Graph SDK session the module
connected; it does not clear the credential AzAuth keeps for the process. `Connect-OER -Force` is
the supported way, inside the same PowerShell process, to move a client secret sign-in to a new
tenant.

Name a tenant by its tenant ID (a GUID) or by a verified domain -- a Tenant Profile's `TenantId`
included. Both are checked, and a token issued for another tenant is refused either way; a GUID
saves the lookup.

```powershell
# Move a client secret sign-in for the same application to another tenant
Connect-OER -TenantId '00000000-0000-0000-0000-000000000000' -ClientId $AppId -ClientSecret $Secret -Force
```

This same information is also available offline via `Get-Help about_Omnicit.EntraRBAC`
(SWITCHING TENANTS).

---

## Tenant Profiles

Tenant Profiles store per-tenant configuration (TenantId, naming templates, default values) in
PSD1 files under `<home>/.config/Omnicit.EntraRBAC/Profiles/<alias>.psd1`, where `<home>` is the
current user's profile folder as .NET reports it (falling back to `$HOME`) -- the same directory as
`$env:USERPROFILE` on Windows, and the user's home directory on Linux and macOS.

A profile may also carry an optional `Environment` key naming the sovereign cloud that tenant lives
in -- `Global`, `USGov`, `USGovDoD` or `China`. `Connect-OER -TenantAlias` reads it automatically, so
the cloud does not have to be repeated on every call; see [Sovereign Clouds](#sovereign-clouds). Only
`TenantId` is required; every other key is optional. A key, a list item or a value that carries an
apostrophe, straight or curly, is written to the profile file escaped, so it reads back unchanged.

```powershell
# Create a new profile
New-OERConfiguration -TenantAlias contoso -TenantId '00000000-0000-0000-0000-000000000000'

# Create a profile for a tenant in a sovereign cloud
New-OERConfiguration -TenantAlias contoso-govhigh `
    -TenantId '22222222-2222-2222-2222-222222222222' -Environment USGov

# Create with naming templates and defaults
New-OERConfiguration -TenantAlias fabrikam `
    -TenantId '11111111-1111-1111-1111-111111111111' `
    -Naming @{ Group = 'role_sec_{area}_{tier}'; Catalog = 'CAT-{org}-{scope}' } `
    -Defaults @{ ActivationMaxHours = 8; Catalog = 'CAT-IT-PRG-Core' }

# Read profiles
Get-OERConfiguration                        # all profiles
Get-OERConfiguration -TenantAlias contoso   # one profile

# Update an existing profile (preserves sections not specified)
Set-OERConfiguration -TenantAlias contoso -Defaults @{ ActivationMaxHours = 4 }

# Remove a profile (prompts for confirmation)
Remove-OERConfiguration -TenantAlias contoso

# Connect using a stored profile
Connect-OER -TenantAlias contoso
```

---

## Sovereign Clouds

`Connect-OER -Environment` and `Initialize-OERAuth -Environment` select the sovereign cloud a
session signs in to and calls. Four values are supported:

| `-Environment` | Cloud | Graph endpoint | Azure Resource Manager endpoint |
|---|---|---|---|
| `Global` (default) | Worldwide commercial cloud | `graph.microsoft.com` | `management.azure.com` |
| `USGov` | GCC High | `graph.microsoft.us` | `management.usgovcloudapi.net` |
| `USGovDoD` | DoD | `dod-graph.microsoft.us` | `management.usgovcloudapi.net` |
| `China` | 21Vianet | `microsoftgraph.chinacloudapi.cn` | `management.chinacloudapi.cn` |

**Microsoft 365 GCC uses the commercial (`Global`) endpoints and needs no `-Environment` at all.**
Only GCC High, DoD and a 21Vianet tenant are separate cloud boundaries; GCC itself is not.

The chosen cloud becomes part of the session: every later cmdlet calls the cloud the session was
established in, and switching clouds re-authenticates instead of reusing a token minted at the
previous cloud's authority.

```powershell
# Sign in to a GCC High tenant and also acquire an Azure Resource Manager token
Connect-OER -TenantId 'contoso.onmicrosoft.us' -Environment USGov -IncludeARM
```

A Tenant Profile's optional `Environment` key (see [Tenant Profiles](#tenant-profiles)) stores the
cloud for that tenant, so `Connect-OER -TenantAlias` picks it up automatically without repeating
`-Environment` on every call; an explicit `-Environment` on the command line still overrides it.

```powershell
New-OERConfiguration -TenantAlias contoso-govhigh -TenantId '<guid>' -Environment USGov
Connect-OER -TenantAlias contoso-govhigh -IncludeARM   # signs in to USGov automatically
```

**Name the tenant explicitly and consistently.** The session is keyed on the tenant exactly as you
spell it, so a later call naming a tenant the session was not established for inherits nothing from
it -- including the same tenant written as a GUID one time and as a domain the next, and a
`Connect-OER -Environment USGov` with no `-TenantId` at all while the module holds no session, which
records the tenant as `organizations` rather than as your tenant. The cloud then resets to `Global`
and that call signs in at the commercial authority. (With a session, such a `Connect-OER` takes that
session's tenant instead.) Its token and its endpoints stay consistent with each other, so nothing
crosses a cloud boundary, but the sign-in fails at the authority with an error that names the tenant
and never the cloud, which makes it easy to misread. (A tenant named by domain is looked up at that
same authority first, and may be refused there instead, with `TenantResolutionFailed`, whose message
does mention `-Environment`.) Pass the same `-TenantId` spelling on every call, or use a Tenant
Profile whose `Environment` key carries the cloud for you. A `-TenantId` binds the tenant, not the
identity: a command that names the tenant the session is for inherits the session's application,
method, cloud and account, so in a pipeline another command's sign-in in that tenant still refuses
it (see [Disconnect](#disconnect)).

**Known limitation:** PIM-for-Groups is pinned to the Microsoft Graph `beta` endpoint (see
[Permissions](#permissions) and `docs/development/rationale.md`), and beta endpoint availability in
US Government and China clouds is not established. A sovereign tenant that needs PIM-for-Groups may
find that pinned beta path behaves differently, or not at all, from the commercial cloud this module
is built and tested against.

---

## WhatIf and Confirm Support

All state-changing cmdlets support `-WhatIf` and `-Confirm`. Destructive operations on
high-value objects (e.g. removing groups, access packages) use `ConfirmImpact = High` and emit
a warning before proceeding.

```powershell
New-OERConfiguration -TenantAlias contoso -TenantId '<guid>' -WhatIf
Remove-OERConfiguration -TenantAlias contoso -Confirm
```

---

## Available Cmdlets

All 98 exported cmdlets, grouped by the area they manage. The groups below are for orientation
only -- **they are not permission boundaries**, so this section makes no claim about scopes. Ask
`Get-OERRequiredScope` instead; see [Permissions](#permissions).

### Authentication (2)

- `Connect-OER`, `Disconnect-OER`

### Tenant Profiles (4)

- `New-OERConfiguration`, `Get-OERConfiguration`, `Set-OERConfiguration`,
  `Remove-OERConfiguration`

### Groups and PIM for Groups (12)

- `New-OERGroup`, `Get-OERGroup`, `Set-OERGroup`, `Remove-OERGroup`
- `Add-OERGroupMember`, `Get-OERGroupMember`, `Remove-OERGroupMember`
- `Add-OERGroupEligibility`, `Get-OERGroupEligibility`, `Remove-OERGroupEligibility`
- `Get-OERGroupPimPolicy`, `Set-OERGroupPimPolicy`

### Administrative Units (9)

- `New-OERAdministrativeUnit`, `Get-OERAdministrativeUnit`, `Set-OERAdministrativeUnit`,
  `Remove-OERAdministrativeUnit`
- `Add-OERAdministrativeUnitMember`, `Remove-OERAdministrativeUnitMember`
- `Add-OERAdministrativeUnitScopedRole`, `Get-OERAdministrativeUnitScopedRole`,
  `Remove-OERAdministrativeUnitScopedRole`
- `New-OERGroup` accepts `-AdministrativeUnit` to place a new group into an AU at creation time.

### Entitlement Management (24)

Covers the full catalog -> resource -> access package -> policy -> assignment chain.

**Catalogs**

- `New-OERCatalog`, `Get-OERCatalog`, `Set-OERCatalog`, `Remove-OERCatalog`

**Catalog resources** -- add groups, applications, or SharePoint sites to a catalog so they can
be included in access packages:

- `Add-OERCatalogResource`, `Get-OERCatalogResource`, `Remove-OERCatalogResource`

**Access packages**

- `New-OERAccessPackage`, `Get-OERAccessPackage`, `Set-OERAccessPackage`,
  `Remove-OERAccessPackage`
- `Add-OERAccessPackageResourceRole`, `Get-OERAccessPackageResourceRole`,
  `Remove-OERAccessPackageResourceRole` -- bind, list or unbind a catalog resource role
  (e.g. group Member) on an access package

**Assignment policy builders** -- compose the nested settings, then pass them to a policy cmdlet:

- `New-OERAccessPackageApprovalStage` -- compose an approval stage (duration, approvers,
  justification requirement, escalation)
- `New-OERAccessPackageRequestorScope` -- compose the requestor scope (`AllMemberUsers`,
  `AllDirectoryUsers`, `AllExternalUsers`, `AllConfiguredConnectedOrganizationUsers`,
  `AllDirectoryServicePrincipals`, `AllDirectoryAgentIdentities`, a specific user/group list, or
  `NotSpecified` / `-AdminAssignmentOnly` for administrator assignment only)
- `New-OERAccessPackageRequestorSettings` -- compose the granular requestor settings
  (self-request, manager request and manager level, custom schedule, self-extend)

**Assignment policies**

- `New-OERAccessPackageAssignmentPolicy`, `Get-OERAccessPackageAssignmentPolicy`,
  `Set-OERAccessPackageAssignmentPolicy`, `Remove-OERAccessPackageAssignmentPolicy`

**Assignments** -- admin-driven grant and revoke:

- `New-OERAccessPackageAssignment`, `Get-OERAccessPackageAssignment`,
  `Remove-OERAccessPackageAssignment`

**Naming an access package within its catalog** -- an access package name is unique only within its
catalog, not in the tenant. The access package cmdlets that look a package up by name take `-Catalog`
(a name or an id), optional on eight and required on `Add-OERAccessPackageResourceRole` and
`New-OERAccessPackage`: the name is then looked up in that catalog only, and an access package id of
another catalog is refused with `AccessPackageNotInCatalog` before anything is written. An access
package piped from `Get-OERAccessPackage` is resolved by its own id, and with `-Catalog` checked against
that catalog.
Without `-Catalog` the name is looked up in the whole tenant as before, and a name two catalogs share
is refused as ambiguous. `Get-OERAccessPackageAssignment` refuses `-Catalog` without `-AccessPackage`
(`CatalogWithoutAccessPackage`). `New-OERAccessPackage` no longer stops at a package of that name in
another catalog.

> **SharePoint note:** to onboard SharePoint sites as catalog resources the service principal
> must also hold `Sites.FullControl.All` (application permission on SharePoint, not Graph).
> This permission is separate from the Graph `EntitlementManagement.ReadWrite.All` scope and
> must be granted manually in the tenant.

### Access Reviews (10)

Access review definitions and instances for access packages, for the members of a group and for the assignments of a directory role.

- `New-OERAccessReviewDefinition`, `Get-OERAccessReviewDefinition`,
  `Set-OERAccessReviewDefinition`, `Remove-OERAccessReviewDefinition`
- `New-OERAccessReviewStage` -- compose a multi-stage review stage before creating the definition
- `Get-OERAccessReviewInstance`, `Get-OERAccessReviewInstanceDecision`
- `Stop-OERAccessReviewInstance`, `Invoke-OERAccessReviewInstanceDecision`,
  `Send-OERAccessReviewReminder`

### Directory roles (8)

- `Get-OERDirectoryRoleManagementPolicy`, `Set-OERDirectoryRoleManagementPolicy` -- read and update
  the PIM settings (role management policy) of a Microsoft Entra directory role
- `New-OEREligibleDirectoryRoleAssignment`, `Get-OEREligibleDirectoryRoleAssignment`,
  `Remove-OEREligibleDirectoryRoleAssignment` -- eligible (PIM) assignments of a directory role at
  tenant scope
- `New-OERActiveDirectoryRoleAssignment`, `Get-OERActiveDirectoryRoleAssignment`,
  `Remove-OERActiveDirectoryRoleAssignment` -- active assignments; `Get` also lists activations

### Azure inventory and RBAC (7)

Requires an ARM token: connect with `Connect-OER -IncludeARM`, or let the cmdlet acquire one.

- `Get-OERManagementGroup` -- list management groups with the parent of each, or read one by
  `-Name`, with its children through `-Expand`/`-Recurse` (both need `-Name`)
- `Get-OERSubscription`
- `Get-OERRoleDefinition` -- read built-in and custom role definitions
- `Get-OERRoleAssignment`, `New-OERRoleAssignment`, `Set-OERRoleAssignment`,
  `Remove-OERRoleAssignment` -- `Set-OERRoleAssignment` edits description, condition and
  conditionVersion in place

### Azure resource groups and resources (5)

- `New-OERResourceGroup`, `Get-OERResourceGroup`, `Set-OERResourceGroup`,
  `Remove-OERResourceGroup`
- `Get-OERResource` -- list resources in a subscription or resource group, optionally with their
  role-assignment delegations (`-IncludeRoleAssignments`, `-ResolveNames`)

### Azure PIM -- assignment lifecycle (8)

- `New-OEREligibleRoleAssignment`, `Get-OEREligibleRoleAssignment`,
  `Remove-OEREligibleRoleAssignment`
- `New-OERActiveRoleAssignment`, `Get-OERActiveRoleAssignment`,
  `Remove-OERActiveRoleAssignment`
- `Enable-OEREligibleRoleAssignment`, `Disable-OEREligibleRoleAssignment` -- activate and
  deactivate an existing eligibility

### Azure PIM -- policy engine (3)

- `Get-OERRoleManagementPolicy`, `Set-OERRoleManagementPolicy` -- read and update the activation,
  approval, MFA, notification and permanent-eligibility rules that govern a role at a scope
- `New-OERPolicyNotificationRule` -- compose a notification rule to pass to
  `Set-OERRoleManagementPolicy -NotificationRule`

### Inventory and JSON orchestration (4)

- `Get-OERInventory` -- read tenant state into the round-trippable inventory shape
- `Export-OERInventory` -- write that shape to a bundle folder (JSON, schema, LLM prompt, README)
- `Test-OERStructure` -- validate a structure document offline, with no tenant call
- `Invoke-OERStructure` -- apply a structure document idempotently in dependency order, with
  `-WhatIf` plan mode and opt-in child-scope `-Prune`

### Permissions (1)

- `Get-OERRequiredScope` -- report the Graph permissions and Azure roles one or more cmdlets need

### Conditional Access (1)

- `Get-OERAuthenticationContext` -- list the tenant's Conditional Access authentication contexts,
  optionally only the published ones (`-Available`) that a PIM policy can actually require

---

## Permissions

Ask the module, rather than reading a table that has to be kept in step by hand:

```powershell
# What does one cmdlet need?
Get-OERRequiredScope -Cmdlet New-OERGroup, Add-OERAdministrativeUnitScopedRole

# The consent list for a whole workflow, deduplicated
Get-OERRequiredScope -Cmdlet New-OERGroup, Add-OERGroupMember, Add-OERGroupEligibility -Unique

# Everything, to hand to whoever grants admin consent in a new tenant
Get-OERRequiredScope -Unique
```

It needs no tenant and no sign-in, so it answers before `Connect-OER` and against no tenant at all.

Three things worth knowing about the answers:

- **The area a cmdlet belongs to is not its permission boundary.** Microsoft Graph grants
  permissions by the resource a call touches, so a single scope line covering a whole functional
  area is wrong by construction. The three `*AdministrativeUnitScopedRole` cmdlets write directory
  role memberships, not unit memberships, and need `RoleManagement.ReadWrite.Directory`;
  `Get`/`Set-OERGroupPimPolicy` hit `roleManagementPolicies` and need
  `RoleManagementPolicy.*.AzureADGroup`, not the `PrivilegedEligibilitySchedule.*` permissions the
  eligibility cmdlets in the same area use.
- **Each answer is transitive.** It covers the cmdlet's own calls plus every call its internal
  helpers make, including the directory reads behind friendly-name parameters such as `-User`,
  `-Group` and `-ServicePrincipal`. Consenting to what is listed is enough for every parameter form;
  `Note` says so where a permission is needed for only one of them.
- **`Transport` disambiguates an empty list.** `Graph`, `Arm`, `GraphAndArm`, or `None` for the
  cmdlets that touch no tenant at all -- Tenant Profile file operations, the in-memory builders, and
  `Test-OERStructure`. An empty `GraphScope` on an ARM-only cmdlet means "none needed", never
  "unknown".

Where an entry lists `User.ReadBasic.All`, `Group.Read.All` and `Application.Read.All`, a single
`Directory.Read.All` covers all three; the narrower ones are listed because the module prefers least
privilege. Where an entry lists `Directory.Read.All` instead, that cmdlet reads
`directoryObjects`, which accepts nothing narrower -- so the covered permissions are deliberately
*not* also listed, and `Note` says which parameter makes the call. Azure cmdlets additionally need
an ARM token -- connect with `Connect-OER -IncludeARM`, or let the cmdlet acquire one.

The values are taken from Microsoft Learn's published permission tables, and
`tests/QA/requiredscope.tests.ps1` gates the table against the module's own call graph, so a cmdlet
that starts calling a new endpoint fails the build until its entry is updated. What no static check
can prove is that Microsoft's documented permission is the one the service actually enforces; that
is confirmed by granting consent in a test tenant.

---

## Walkthroughs

### Entitlement Management, end to end

```powershell
# 1. Create a catalog
$Cat = New-OERCatalog -DisplayName 'CAT-IT-Core' -Description 'Core IT access'

# 2. Resolve the group to publish, then add it to the catalog as a resource
$SalesGroupId = (Get-OERGroup -Group 'sec_sales').Id
Add-OERCatalogResource -Catalog $Cat.DisplayName -GroupId $SalesGroupId

# 3. Create an access package inside the catalog
New-OERAccessPackage -DisplayName 'AP-Sales' -Catalog 'CAT-IT-Core'

# 4. Bind the group Member role to the access package
Add-OERAccessPackageResourceRole -AccessPackage 'AP-Sales' -Catalog 'CAT-IT-Core' `
    -ResourceOriginId $SalesGroupId -Role 'Member'

# 5. Compose an assignment policy
$Scope = New-OERAccessPackageRequestorScope -Scope AllMemberUsers
$Stage = New-OERAccessPackageApprovalStage -DurationDays 7 `
    -Manager -RequireJustification
$Pol = New-OERAccessPackageAssignmentPolicy -AccessPackage 'AP-Sales' `
    -DisplayName 'Default' -RequestorScope $Scope -ApprovalStage $Stage -DurationInDays 30

# 6. Grant access to a user. This returns an assignment REQUEST, not the assignment itself.
New-OERAccessPackageAssignment -AccessPackage 'AP-Sales' -Policy $Pol.Id -User 'alice@contoso.com'

# 7. Once the request is delivered, list the package's assignments and revoke one by its own id
Get-OERAccessPackageAssignment -AccessPackage 'AP-Sales' | Format-Table Id, TargetDisplayName, State
Remove-OERAccessPackageAssignment -AssignmentId '<id from the list above>'
```

### Inventory to apply document, end to end

Read the tenant, hand the bundle to an LLM (or edit the JSON by hand), validate offline, preview,
then apply. `Test-OERStructure` never touches the tenant, and `Invoke-OERStructure -WhatIf` only
reads. The exported `inventory.json` names the tenant it was read from (`tenantId`, when it carries
one), and `Invoke-OERStructure` applies it, or a proposal that keeps the key, only in that tenant.

```powershell
# 1. Export the current posture into a timestamped bundle (JSON + schema + LLM prompt + README)
$Bundle = Export-OERInventory -OutputPath ./exports `
    -Include Groups, AdministrativeUnits, Catalogs, AccessPackages, DirectoryRoleManagementPolicies, DirectoryRoleAssignments, RoleAssignments

# 2. Edit the inventory.json in that bundle, or feed the bundle to an LLM and take its proposal.
#    Then validate the result offline -- no tenant call, no authentication.
Test-OERStructure -Path ./exports/<bundle>/inventory.json

# 3. Preview every change the apply engine would make
Invoke-OERStructure -Path ./exports/<bundle>/inventory.json -WhatIf

# 4. Apply it. Add -Prune to also remove undeclared child objects (members, role assignments)
#    inside the scopes the document declares; top-level objects are never deleted.
Invoke-OERStructure -Path ./exports/<bundle>/inventory.json

# A read-only round trip needs no file at all
Get-OERInventory -Include Groups, Catalogs | Test-OERStructure
```

`-Prune` never removes a service principal from a group, as a member or as an owner: one the
document does not list is reported `Extra`, or `Skipped` with `-Prune`, and left in place. Remove
one by hand with `Remove-OERGroupMember -ServicePrincipal` (add `-AccessType owner` for an owner).

`Invoke-OERStructure` writes nothing to a group synchronized from on-premises Active Directory
(`OnPremisesSyncEnabled` is true on `Get-OERGroup`): every change to its properties, members, owners,
eligibility or `pimPolicy` is reported `Skipped`, with one warning per group, and `-Prune` removes
nothing from it. It decides on the group as read live. The export marks such a group
`onPremisesSynced` in `groupsRoster.json`, and `Export-OERInventory -IncludeSyncedGroups` also keeps
the synchronized security groups in full detail in `inventory.json`, where the key is information
only.

A PIM for Groups activation is never written, or applied, as a standing membership.
`Get-OERInventory` and `Export-OERInventory` write a group's standing members and owners only: one
whose access PIM for Groups holds (an activation, or another active assignment that is not standing,
such as a time-bound one) is left out, and the bundle's `README.md` counts them per group, by group
name, under "Members and owners left out as PIM for Groups access". Where the group's PIM
assignments cannot be read, the members and owners eligible for the same access are left out
instead and `groups/<name>/pimAssignments` is named in `InventoryPartial`; where its eligibility
cannot be read either, a `members` collection that holds entries is `null` and an `owners`
collection that holds entries is left out. `Invoke-OERStructure` adds no standing member or owner for
a principal PIM for Groups holds or makes eligible for the same access (`Skipped`, with a warning,
also under `-WhatIf`), and `-Prune` removes none (`Skipped` with `-Prune`, `Extra` without). So an
activation that a document exported by an earlier version lists under `members` is not added while
PIM for Groups still holds that principal or makes it eligible. While either of a group's PIM for
Groups reads (its assignments or its eligibility) fails for a group that already existed, nothing is
added to or removed from its members and owners; a group the same run creates is not read, so no
member or owner declared for it is held back for PIM for Groups. The read needs the permission
`PrivilegedAssignmentSchedule.Read.AzureADGroup`, which `Get-OERRequiredScope` lists.

A dynamic group's `members` is written `null`, not as the list its rule happened to derive, and is
not an unread collection: its membership rule owns the membership, so a failed read of those members
names nothing in `InventoryPartial`. The `null` is the document's "leave it untouched", and
`Invoke-OERStructure` plans no member row for such a group, with or without `-Prune`, which never
touched a dynamic group's members. A dynamic group the export reads in full, and whose members it
can read, still has its `memberCount` in `groupsRoster.json`. A group's `members`, `owners` and
`eligibility` and an administrative unit's `members` are written in one fixed order, so two reads of
an unchanged tenant write the same lists whatever order Microsoft Graph answered in.

A role assignment at the Azure root scope `/`, above every management group and subscription in the
tenant, is elevated access, which the export and the apply engine leave alone. `Get-OERInventory`
leaves it out of `roleAssignments`, and `Export-OERInventory` out of `inventory.json` and
`roleAssignments.json`, each with a warning that names it by role and principal. The export writes
one such warning for the whole walk, and its `README.md` lists the assignments under "Role
assignments at the root scope (elevated access)", as a finding to review. `Test-OERStructure`
reports a `roleAssignments` entry at the root scope as a `Warning` finding, which does not make the
document invalid. `Invoke-OERStructure` reports such an entry `Skipped`, with a warning, before it
looks up, reads or writes anything for it, also under `-WhatIf`, and never prunes the root scope,
also with `-Prune`.

An Azure role assignment can name a principal that Microsoft Entra ID does not return.
`Get-OERInventory` and `Export-OERInventory` keep such an assignment in `roleAssignments`, written by
the principal's object id with `principalStatus`: `Deleted` when the principal is among the
directory's deleted items, `Unresolved` when it is found neither there nor in the directory (deleted
beyond the retention period, a principal of another tenant, or not readable) or when its deleted
items could not be read. Each warns once with the count, and the export's `README.md` lists them
under "Role assignments whose principal the directory did not return", as a finding to review. A
principal whose lookup failed is written by its object id without `principalStatus`;
`Get-OERInventory` names it in its `InventoryPartial` error, and `Export-OERInventory` in
`IncompleteReads` and its own `InventoryPartial`, as each does a failed read of the deleted items. The
read of the deleted items needs no permission beyond `Directory.Read.All`, which the inventory already
needs. `Test-OERStructure` refuses a `principalStatus` that is neither `Deleted` nor `Unresolved` in
any letter case (another letter case is a `Warning`, and `Invoke-OERStructure` reads it in the
canonical case), and one beside a principal that is not an object id. `Invoke-OERStructure` looks no
principal up for such an entry and never creates the assignment: where it would, the entry is
reported `Skipped`, also under `-WhatIf`. A live assignment is matched and kept like any other, and a
document without the entry lets `-Prune` remove it like any undeclared assignment at a scope the
document declares. This covers the `roleAssignments` section only.

A role assignment at a scope whose spelling the validator refuses (see the scope spelling rule
below), as the name of a resource of a few types can make it, cannot be declared, so
`Get-OERInventory` and `Export-OERInventory` leave it out of `roleAssignments`, each with one warning
that counts them, and the export's `README.md` lists them under "Role assignments at a scope no
document can declare", with the rules each scope breaks. `Invoke-OERStructure` never creates or
removes a role assignment at such a scope, since it prunes only at a scope a document declares.

In `administrativeUnits[].scopedRoles`, `Get-OERInventory` and `Export-OERInventory` write
`principalType` (`User`, `Group` or `ServicePrincipal`) on a row whose principal is an object id
that the directory returns as one of those types, looked up together through
`directoryObjects/getByIds`. A lookup that fails leaves those rows without it and names the unit in
`InventoryPartial` as `administrativeUnits/<name>/scopedRoles/principalType`; the unit's
`scopedRoles` is still written. `Test-OERStructure` refuses any other value (another letter case is a
`Warning`), and `Invoke-OERStructure` does not use the key to match or write a scoped role, which it
matches by role and principal.

Microsoft Learn states that Privileged Identity Management does not support a group in a restricted
management administrative unit. With `Groups` and `AdministrativeUnits` included,
`Export-OERInventory` warns once with the count of the groups `inventory.json` writes with PIM
eligibility or a `pimPolicy` that a restricted unit lists among its members, and its `README.md` names
each such group and its units under "Groups using PIM for Groups in a restricted management unit", as
a finding; nothing is left out. `Test-OERStructure` warns, and never refuses, when a document places a
group that declares PIM eligibility or a `pimPolicy` in a restricted unit it declares.
`Invoke-OERStructure` still sends such a group's PIM settings and eligibility; what Microsoft Graph
answers to them has not been measured.

An existing access review is matched by display name, and display names are not unique in a tenant.
`Invoke-OERStructure` updates the review it finds only when that review reviews the access package
and assignment policy the entry declares (a GUID compared as written, a name resolved as
`New-OERAccessReviewDefinition` resolves it). An entry declares either `group` (a name or an id) for a review
of all members of a group, `directoryRole` (a role name or id) for a review of the users assigned to one Microsoft Entra directory role
(with `directoryRoleAssignmentType` `Eligible` or `Active`, of only the eligible or only the active assignments;
omitted, the review of the users assigned to the role, as before),
or `accessPackage` with `assignmentPolicy`, never
two of them; the export writes all three forms and skips a guest-only, direct-member or other group review, and
a role review in another form (guest users only, or another query), counting them, so it
is never widened; the export writes `directoryRoleAssignmentType` for an eligible-only or active-only review. A review of a role's service principals created elsewhere reads back in the same form and is
exported and matched as `directoryRole`. A review of another group, another role or another form of the same role (the scope cannot change, so create a new review), another access
package or another policy is reported `Failed` with `AccessReviewScopeMismatch`, and nothing is written to it,
the same in a `-WhatIf` plan; a name that matches nothing is reported `Failed` with
`AccessPackageNotFound` or `AssignmentPolicyNotFound`. An access package name is not unique in the
tenant, nor an assignment policy name in its access package: when such a name is shared, the entry
is reported `Failed` with `AmbiguousName` until it gives the package or the policy by id. The export
writes either by id whenever that lookup would not find that package or policy alone. Give a new
review a display name no other review in the tenant uses.

A group, an administrative unit, a catalog, an access package (within its catalog), an assignment
policy (within its access package) and an access review are renamed in place through the document:
declare the new name as `displayName` and the current name, or the object id, as
`previousDisplayName`. Every run looks up both names before it reads or writes anything else for
the object. The object found only under `previousDisplayName` is renamed in the same update as any
other changed property. When both names find different objects the entry fails with
`GroupRenameConflict`, `AdministrativeUnitRenameConflict`, `CatalogRenameConflict`,
`AccessPackageRenameConflict`, `AssignmentPolicyRenameConflict` or `AccessReviewRenameConflict` and
nothing is changed; when neither finds one it fails with the matching `GroupRenameNotFound`,
`AdministrativeUnitRenameNotFound`, `CatalogRenameNotFound`, `AccessPackageRenameNotFound`,
`AssignmentPolicyRenameNotFound` or `AccessReviewRenameNotFound` and nothing is created. When the
rename itself fails, the object's children (members, scoped roles, resources, resource roles,
assignment policies) are not reconciled, and under `-WhatIf` the plan says `would rename` and plans
them against the object found under its previous name.

An access review is created only when the read of its display name answered that none exists; a read
that failed is reported `Failed` as itself (a first page that came back without a value list is a failed
read, `GraphPagingIncomplete`), and a read that gave no answer at all is reported `Failed` with
`AccessReviewAbsenceUnproven`, in a `-WhatIf` plan too, and nothing is created.

An assignment policy's object id matches only a policy of its own access package, and a policy that
declares `previousDisplayName` in a package the same run creates fails with
`AssignmentPolicyRenameNotFound`. An access review's two names are looked up in the whole tenant (an
object id is read by id), and the review found under either name is updated or renamed only when it
reviews the access package and assignment policy the entry declares; otherwise the entry fails with
`AccessReviewScopeMismatch` and nothing is written. After a rename, the review read back must carry
the new name exactly, letter case included, or the entry is `Failed`. A previous name that several
policies of the package, or several reviews, carry fails the entry with `AmbiguousName`: declare
the object id then.

Microsoft Graph's name lookup can follow a rename with a delay: keep `previousDisplayName` in the
document until the new name resolves. In the same run, a group that is created into a renamed unit,
an access package declared in a renamed catalog and an access review that names a renamed access
package or assignment policy find the renamed object by its object id, so name the object by its
new name in those references. When the rename is refused, or the run cannot decide it (one of its
names could not be looked up, the access package's entry stopped before it decided, or `-Include`
leaves out the `AdministrativeUnits`, `Catalogs` or `AccessPackages` section that holds the entry),
the group that would be created, every package of the catalog and every access review that names
the package or the policy by its new name are `Failed` and nothing is created or written for them,
instead of being looked up by name; a group that already exists is not affected, an access review
that already exists is. A review that names the access package by its object id and a renamed
policy by its new name reaches the policy, or is refused, the same way once the package's entry
knows that package's id. Until then the review looks the policy up by name, as before: so it does
when the entry stopped before it knew any package id (its catalog refused, a failed read of the
catalog's packages, or a package rename that found neither name), when the entry stopped at a
display name several packages of its catalog carry and the review names the package that carries
the entry's previous name (only the packages that carry the display name are marked; the previous
name is not looked up by then), or when `-Include` leaves out the `AccessPackages` section. While
`-Include` leaves the section out and the entry still declares `previousDisplayName`, every
reference by the new name is refused -- for a catalog every package declared in it, for a package
or a policy every review that names it by that name (one that names the package by object id looks
a policy up by name, as above) -- existing ones included, even when the rename was done in an
earlier run: include the section, or remove `previousDisplayName` once the new name resolves. A
refusal because `-Include` leaves the section out writes a non-terminating error record of its own
with the id `StructureReferenceUnidentified`, beside the `Failed` row, so `-ErrorAction Stop`,
`-ErrorVariable` and `$?` see it; a refused rename's record carries that rename's own error id.

An access review that names, by its display name, an access package the same document declares
reaches the package that `accessPackages` entry found in its catalog or created there, by its object
id, whether or not the entry renames: its name is never looked up in the whole tenant, where a package
of that name in another catalog would be found. Until the entry has that id, the review is `Failed`
and nothing is read or written for it, under `-WhatIf` too: when the entry stopped first, when a
`-WhatIf` plan would create the package (a real run creates the package, then the review) or a
declined confirmation skipped its create, and when `-Include` leaves out the `AccessPackages`
section. Such a refusal writes an error record of its own, `StructureReferenceUnidentified`, beside
the `Failed` row, except the package the run would create: the `-WhatIf` plan, or a declined
confirmation of its create, reports the review `Failed` with no error record, since the only reason
is that the package does not exist yet and the real run creates it first. Include `AccessPackages`, or name the package by its object id. A review that
names a package the document does not declare is resolved as before.

`Test-OERStructure` warns on a reference that still names a renamed object by its previous name, an
access review's `assignmentPolicy` included. It refuses, as an `Error`, an access review whose
`accessPackage` gives by name a package that two or more `accessPackages` entries declare, as
`displayName` or `previousDisplayName`, whether or not one of them is renamed: the run keys a package
by its name alone, so it cannot tell which package the review means. Name the package by its object
id.

`Test-OERStructure` and `Invoke-OERStructure` read a document as written: a string that holds an
ISO 8601 date and time with seconds, such as an assignment policy's `expirationDateTime` of
`2027-01-01T00:00:00Z`, stays the text written, as does a date alone, such as `2026-07-01`, or a
time without seconds, such as `2026-07-01T10:00`. An export writes a fixed expiration as an ISO 8601
UTC round-trip string, such as `2026-12-31T00:00:00.0000000Z`. A `displayName` that is not a string is an `Error`,
and so is a group `template` that cannot be turned into a name with its `tokens`, which used to be
that group's `Failed` row and now refuses the whole document before anything is read or written. A
token's value is inserted as text, so a `$` in it stays as written.

`Invoke-OERStructure` writes nothing for a policy whose live read fails or returns nothing: a
`roleManagementPolicies` entry, or a group's `pimPolicy` for that access type, is `Failed` with the
read's error (`PolicyNotFound` or `PimPolicyNotFound` for an empty answer), also under `-WhatIf`. A
group's `pimPolicy` access type that declares one half of an expiration pair alone
(`allowPermanentEligibility` or `eligibleDurationDays`, `allowPermanentActive` or `activeDurationDays`)
is `Failed` the same way, with `PimRuleValueUnknown`, when the live policy gives no value for the other
half, or a duration that is not a positive whole number of days, and the declared half does not already
match; declare both halves. A group's `pimPolicy` access type that declares `authenticationContextId`,
`activationEnablement` or `activeEnablement` over a rule the read did not return is `Failed` the same
way, with `PimRuleValueUnknown`, and nothing is sent. A PIM policy change that empties an approver side
while no other approver remains is `Failed` with `ApproverRequired` in a `-WhatIf` plan, as in a run,
and so, for a directory role or a group policy, is `requireApproval` true over a live approval stage
that names nobody. `-Prune` never removes a group's last remaining owner, nor its last remaining user
owner, which Microsoft Graph refuses to remove even while a service principal is an owner (measured);
the row is `Skipped`. An owner the same run adds counts as one standing, and as a user owner when the
document names it by user principal name, so replacing a user owner with one named that way completes in
one run. An owner that PIM for Groups holds, or makes eligible, does not count as standing. A section
set to `null` is not declared and gives no row. In a runspace with no host of its own, such as a thread
job started without `-StreamingHost`, in a background job (`Start-Job`), in `pwsh` started with
`-NonInteractive`, and in `pwsh` whose standard input is redirected (a pipe, a file, or a child process
whose input is not a console), a run without `-WhatIf` or `-Confirm:$false` (or a `$ConfirmPreference` of `None`) is refused with
`ConfirmationUnavailable` before it signs in, also one that would change nothing; run it with
`-Confirm:$false` or `-WhatIf`. In another host that cannot show the prompt, an entry stopped by it is
`Failed`, with a row that says the host cannot show the confirmation prompt and that nothing was
written. A console nobody sees (`Start-Process -WindowStyle Hidden`) is not refused: the run signs
in and waits at the first change's prompt, which nobody can answer. A remote session (`Enter-PSSession`,
`Invoke-Command`) is not refused either: its prompt goes to the client's host; nor is
`Invoke-Command -AsJob`, whose prompt goes to the host running `Receive-Job`. Either host answers it from
its input when that is piped (not measured). A scheduled task or a service was not measured and may
wait the same way. Run it in any of them with `-Confirm:$false` or `-WhatIf`. A run within about 30
seconds of a write can send the same update again, since Microsoft Graph can still answer a read with
the value from before the write; the update changes nothing more, but its row reads `Updated` again.

`Test-OERStructure -NamingStandard` checks the names in a document, or in an exported
`inventory.json`, against a naming standard file. A name gets one `Warning` for each rule it breaks, a
segment rule (values, pattern or case) once for each segment that breaks it, with `Section`, `Item`,
`Path` and a message that says which rule the name breaks and what was expected. `Valid` does not
change, and `Invoke-OERStructure`, which takes no naming standard, applies
the document as before. The warnings are the list a rename map is written from. The check covers the
groups `inventory.json` holds: by default the RBAC-relevant security groups (a role-assignable group,
one with PIM eligibility, one with a `pimPolicy`). `Export-OERInventory -AllGroupsDetailed` keeps every
group `inventory.json` covers in full detail and `-IncludeSyncedGroups` keeps the synchronized ones; a
Microsoft 365 group whose `securityEnabled` is false is in `groupsRoster.json` only. The standard's
`includeSyncedGroups` therefore matters for an export only when the export was made with
`Export-OERInventory -IncludeSyncedGroups` (or `-AllGroupsDetailed`), a different switch with a similar
name.

```powershell
# The names that break the standard, each with the rule it breaks (a group that was not checked, a
# synchronized one or a template whose name cannot be computed, is listed too, with the reason)
(Test-OERStructure -Path ./exports/<bundle>/inventory.json -NamingStandard ./naming-standard.json).Errors |
    Where-Object { $_.Message -like '*naming standard*' } |
    Select-Object Section, Path, Message
```

The standard is a JSON file: a `version` (`"1.0"`), a `separator`, the ordered `segments` of a name
(each has a `name` and may have a closed list of `values` or a `pattern`, a letter `case` and
`optional`), an optional
`maxLength`, `exceptions` (patterns for names that keep their names) and the `sections` to check
(`groups`, `administrativeUnits`, `catalogs`, `accessPackages`, `assignmentPolicies` and
`accessReviews`). `docs/examples/naming-standard.json` is a neutral example and
`docs/examples/naming-standard.schema.json` is its JSON Schema; neither ships inside the installed
module. A warning names one of six rules: `maxLength`, `separator`, `segmentCount`, `values`,
`pattern` and `case`.

- **A pattern matches the whole text.** A segment `pattern` and an `exceptions` entry are anchored at
  both ends and are case-sensitive unless they carry `(?i)`: `Fin` does not match the segment
  `Finance`, and the exception `All Users` does not exempt `All Users Copy`. A `values` entry is
  compared exactly, letter case included, and is never read as a pattern, so `C++` means `C++`.
- **Letter case.** `PascalCase` is an uppercase letter first and then only letters and digits,
  `camelCase` the same with a lowercase letter first, `UPPERCASE` holds no lowercase letter and
  `lowercase` no uppercase letter. Letters are Unicode letters.
- **Optional segments.** An optional segment is present when the number of parts in the name needs
  it, and otherwise when the part fits the segment. A name with an empty segment, no separator where
  one is needed, or too few or too many segments is reported for that and not checked segment by
  segment.
- **The name checked.** The name an object carries after the step: its `displayName`, or for a group
  declared with `template` and `tokens` the name they give. A group whose template cannot be turned
  into a name gets one warning saying it was not checked. A `previousDisplayName` is never checked.
  The assignment policies of an access package are checked when `assignmentPolicies` is listed.
- **Synchronized groups.** A group with `onPremisesSynced` true is not checked unless the file sets
  `includeSyncedGroups` to true; its one warning says so. When it is checked, each warning says that
  its name can only change in the on-premises directory.

A file that cannot be used (a path that is not a file, a file that exists but cannot be read, malformed
JSON, a key or value the standard does not allow, a pattern that does not compile) is refused once with
the error `InvalidNamingStandard`, which says what is wrong, and nothing is validated. A known limit:
the JSON parser reads a string that holds an ISO 8601 date and time, such as `2024-01-01T10:00:00`, as
a date (a date alone, such as `2024-01-01`, stays a string), so such a value in the file is refused as
not a string.

A group's mail alias does not follow a rename: declare `mailNickname` for the new name, and the
validator warns when a renamed group keeps the alias derived from its old name or declares none. A
`mailNickname` that is empty, longer than 64 characters or holds one of `@ ( ) \ [ ] " ; : < > ,`, a
space or a tab is an `Error`, since Microsoft Graph was measured to refuse each of them; the
validator refuses any other white space or control character too, which was not measured.
`New-OERGroup` refuses to derive an alias that would be empty or longer than 64 characters
(`DerivedMailNicknameInvalid`), and `Invoke-OERStructure` refuses the same group in the plan and
the run alike when the entry declares no `mailNickname`.

A scope written as a path is an `Error` too when it holds a `.` or `..` segment, a `%`, a `\`, a `?`
or a `#`, white space at the start or end of the scope or of a segment, white space other than a
space, or a control character (the `mg:`, `sub:` and `subscription:` forms are not checked for
these). One or more spaces between other characters of a segment are accepted, since an Azure
resource name can hold them, so an export that holds a role assignment at such a resource applies. A
resource whose name holds one of the refused characters, which a few resource types allow, cannot be
declared: the export leaves a role assignment there out (see above), and a hand-written entry for one
is to be removed.

`Set-OERAccessPackageAssignmentPolicy`, and `Invoke-OERStructure` through it, keeps a policy's
custom extension stages, which Microsoft Graph removes on an update that does not send them, and,
while no `-RequestorScope` is passed, an automatic assignment policy's settings, without which
Microsoft Graph refuses the update. `Set-OERAccessPackageAssignmentPolicy` refuses a stage whose
custom extension id cannot be read with `InvalidPolicyInput`, also under its own `-WhatIf`, and sends
no update. It refuses, with `UnknownAllowedTargetScope` and also under its own `-WhatIf`, an update
without `-RequestorScope` of a policy whose `allowedTargetScope` reads as `unknownFutureValue`:
Microsoft Graph names a scope this module cannot read that way, and an update that sent the
placeholder back was measured to store it as the policy's scope. Pass `-RequestorScope` to set the
scope; `Invoke-OERStructure` reports such a policy `Failed` whatever its entry declares, a
`requestorScope` included, since the engine has no such escape. It refuses, with `AssignmentPolicyValueUnknown` and also under
its own `-WhatIf`, an update of a policy whose read succeeds but has no `expiration`, `requestApprovalSettings`,
`requestorSettings` or `notificationSettings` unless the call names every value that block holds (an
expiration parameter; `-ApprovalStage`, `-RequireRequestorJustification` and
`-RequireApprovalForUpdate`; `-RequestorSettings`; `-DisableAssignmentNotifications`), since the
full update would otherwise write a default in its place; nothing is sent. Given `-DisplayName` and no other
property to update, it renames the policy when the name differs from the live one, carrying
everything else forward, and reports `NothingToUpdate` after one read when it is the live name,
compared ignoring case. A `-WhatIf` plan reports an access package declared in a catalog the same
document creates as `would create access package` instead of `Failed`.

`Export-OERInventory` stays fast in a large tenant by deciding which security groups are
RBAC-relevant before it reads any group in full: role-assignable groups, groups with PIM
eligibility, groups found to use PIM for Groups and, with `-IncludeSyncedGroups`, synchronized
groups. Each group costs one request for its PIM eligibility, and one more for its PIM-for-Groups
policies when that does not decide it; a group found not relevant costs only those two, and its
members, owners and policies are never read. A group whose relevance could not be read is read in
full and what could not be read is named in `IncompleteReads`, so nothing is dropped on a guess;
such a group is kept in `inventory.json` only on the same evidence as any other group, never because
its relevance was unknown. The export shows progress while it reads the groups, and `-AllGroupsDetailed` reads every security
group in full as before. In `groupsRoster.json`, a group the export did not read in full has
`memberCount` `null`: not known, which is not zero. `-GroupFilter` narrows the groups `inventory.json`
is read from and never widens them: it is sent as `securityEnabled eq true and (your filter)`, a
group the read does not show as security-enabled is left out with one warning, and
`groupsRoster.json` still lists every group. To widen the document beyond security-enabled groups,
read it with `Get-OERInventory -GroupFilter` instead.

Each `groupsRoster.json` row also carries the group's `id`, its type (`securityEnabled`,
`mailEnabled` and `groupTypes`), `visibility` and `createdDateTime`, so two groups that share a name
can be told apart. Display names are not unique in Microsoft Entra ID, and `Invoke-OERStructure`
refuses a name more than one live object answers to, so `Get-OERInventory` and `Export-OERInventory`
leave out every object whose name another object of its kind shares, letter case aside. A group's
name is counted over every group in the tenant, Microsoft 365 and distribution groups included; an
access package's among the packages of its catalog; an assignment policy's among the policies of its
own access package; and the name of an administrative unit, a catalog or an access review among the
ones read (with `Get-OERInventory -Catalog`, only the catalogs it reads; an access review among every
review definition the read returned, the ones the export skips included). A group whose display name
has the form of an object id is written by its object id wherever the document references it (an
access package's catalog reference included), and its own `groups` entry is left out and named as
unread, as is the own `catalogs` entry of a catalog and the own `accessPackages` entry of an access
package with such a name, since `Invoke-OERStructure`
reads such a name as an object id. `Test-OERStructure` warns on a hand-written `groups`, `catalogs`
or `accessPackages` `displayName` of that form, and on an `administrativeUnits` `displayName`, or a group's
`administrativeUnit`, in the form of an object id (`New-OERGroup` reads such a reference as an object id). The export warns once, and its `README.md` lists each
name, with how many objects carry it, under "Names two or more objects share". An access package's `catalog`, an access review's `accessPackage` or `assignmentPolicy`, and
a group named as the principal of a role assignment or a directory role assignment (with
`principalType` `Group`) are written by object id when their name is shared, and an access review's
`accessPackage` or `assignmentPolicy` also when its name has the form of an object id. `Test-OERStructure`
refuses two assignment policies of one name in one access package.

With `RoleManagementPolicies` in `-Include`, `Export-OERInventory` keeps a role's Azure PIM policy at
a scope only when the role has an active role assignment or a PIM eligibility exactly at that scope,
or the policy has been changed (it carries a modification date or names who modified it): Azure
lists a policy for roles nobody uses there too. Deciding that costs one more paged role assignment
list per scope; the policies are still read with one list per scope and nothing per policy. A
policy the export cannot judge, because a read it needs failed or the list gives nothing to judge
by, is kept, and its scope is named in `IncompleteReads` as
`roleManagementPolicies/role selection at <scope>` and in `InventoryPartial`. `-AllRolePolicies`
exports every policy at every scope, as earlier versions did. It has nothing to act on without
`RoleManagementPolicies` in `-Include` (the default `-Include` does not name it), and neither has
`-AllDirectoryRolePolicies` without `DirectoryRoleManagementPolicies`: the export warns once, at the
start, for each.
`Invoke-OERStructure` reads and writes only the policies a document declares, so a policy the export
left out stays as it is.

Azure Lighthouse lets another tenant, a service provider for example, manage subscriptions or
resource groups of this one, and the role assignments of this tenant do not list the access it
gives. With `RoleAssignments` or `RoleManagementPolicies` in `-Include`, `Export-OERInventory` also
writes `lighthouseDelegations.json`: the delegations at the subscriptions its Azure walk visits and
at their resource groups, each with the managing tenant, the offer, and the roles its principals
hold, permanently or as eligible (just-in-time) authorizations. The file is read-only context like
`azurePimEligibility.json`: written exactly when that file is, always a JSON array (`[]` when none
was read), and never part of the apply document, so `Invoke-OERStructure` never creates or removes
a delegation. The export warns once with the count, and its `README.md` lists each delegation under
"Azure Lighthouse delegations (access from another tenant)", as a finding to review. The walk reads
only this tenant's own subscriptions, and Azure Lighthouse refuses a delegation whose managing tenant
is the subscription's own tenant, so every row is access another tenant holds here. A subscription
whose delegations could not be read has no row in the file and is named in `IncompleteReads`
(`lighthouseDelegations at <scope>`) and in `InventoryPartial`, and so is a role whose name could
not be read (`lighthouseDelegations role <id>`, its `roleName` written `null`). The read costs two
paged lists per subscription and one read per distinct role, plus a listing of the subscription's
resource groups and one read per group only when a delegation may sit at one; `Reader` covers it.
When the Azure PIM eligibility read, this Lighthouse read or the role policy selection stops as a
whole, the export still writes the bundle and ends with `InventoryPartial`, with one warning that
names the cause: the eligibility read names every scope in `SkippedEligibilityScopes` and writes
`azurePimEligibility.json` as `[]`, the Lighthouse read is named
`lighthouseDelegations at <all Azure scopes: the read stopped>` in `IncompleteReads` and writes
`lighthouseDelegations.json` as `[]`, and the selection keeps every policy it read and names the
scope of each as not judged.

`Export-OERInventory -IncludeServicePrincipalAccess` also writes `servicePrincipalAccess.json`:
read-only context on the app roles and delegated permission grants of the tenant's service
principals and on the owners of its service principals and app registrations, which the apply
document does not model. A service principal's Microsoft Entra directory roles and Azure roles are
not in it but in `directoryRoleAssignments.json` and `roleAssignments.json`, each within its own
coverage, so a service principal this file does not name is not shown to be without privilege. Its
four parts are `applicationPermissions` (one row per app role a service principal holds on a
resource, application permissions among them, with the role's value, `null` for a role the resource
does not declare or declares without a value, and for a resource the service principal list did not
return, whose `resourceDisplayName` is then the assignment's own, else `null`),
`delegatedPermissionGrants` (one row per delegated permission grant: the client, the resource, the
consent type, the scopes and, for a grant to one user, its `principalDisplayName` and
`principalUserPrincipalName`), `applicationOwners` and `servicePrincipalOwners` (one row per owner
of an app registration or a service principal, with the owner's type and names). Every row carries
ids and display names. The file is never part of the apply document: `inventory.json` and
`schema.json` do not carry it, and `Invoke-OERStructure` never grants, revokes or changes any of it.
The read costs one request per page of each of three lists (the service principals with their app
role assignments, the service principals with their owners, and the app registrations with their
owners) and of the grants, one `directoryObjects/getByIds` per 1,000 users named in grants, and one
more paged read per object with 20 or more expanded entries or with an expanded entry that lacks the
id its row needs: 29 requests for a test tenant of 1,129 service principals and 67 app
registrations. A part is read whole or not at all: one that could not be read is written `null`,
never `[]`, and is named in `IncompleteReads` as `servicePrincipalAccess/<part>` and in
`InventoryPartial`, and the grants are not read when the service principal list they are named
through was not. The bundle's `README.md` gives each part's row count under "Service principal
access (read-only)". `Directory.Read.All`, which the export already requires, covers every read.
Without the switch none of it is read or written.

`Export-OERInventory`'s Azure walk reads only the session tenant's own subscriptions, judged by the
`tenantId` Azure Resource Manager returns for each: a subscription of another tenant (one delegated
to this tenant through Azure Lighthouse, say) is not read, and one warning and the bundle's
`README.md` name it under "Subscriptions delegated from another tenant (not read)", while one whose
home tenant could not be read is named in `IncompleteReads` (`subscriptionHomeTenant at <scope>`)
and makes the bundle partial. `Invoke-OERStructure` refuses a role assignment or a role management
policy at a scope in another tenant's subscription (`SubscriptionTenantMismatch`): it reads no role
assignment or policy there and writes nothing for it.

`Get-OERInventory` checks the same way before its `RoleAssignments` or `RoleManagementPolicies`
section reads a `-Scope` or a `-Subscription`, once per call, with one read of the subscription (and
of the subscription list for one named by display name). A subscription of another tenant is not
read: each of those sections it includes is written empty, with one `SubscriptionTenantMismatch`
error. One whose home tenant cannot be told (its read failed or gave no `tenantId` that is a GUID,
the session holds no Graph token whose tenant ID is a GUID, or the scope cannot be resolved or is
spelled in a way no document can declare) is not read either, and those sections are named in
`InventoryPartial`. A `-ManagementGroup`, and a `-Scope` at a management group or the root scope, lie
in no subscription and are not checked. Whenever `RoleAssignments`, or `RoleManagementPolicies` with
exactly one of `-Role`, `-CommonRoles` and `-AllRolesAtScope` (without which it reads nothing), is
included with a `-Scope` or a `-Subscription`, the call asks for the Azure Resource Manager token in
its own sign-in, as `-IncludeARM` does, so when that sign-in fails it sends nothing, its Entra ID
sections included. Inside `Export-OERInventory` the walk's answers are reused, so the check sends no
request. A `-Subscription` is read by the ID the check found, never by the name as given. A
`RoleAssignments` or `RoleManagementPolicies` read that fails is named in `InventoryPartial` too, by
the section's own name, with the reader's message as its cause, and the section is written empty,
which does not mean the scope has none; only `-CommonRoles` differs, since it skips a role missing at
the scope with a warning and carries on (a role whose read fails makes the whole section unread, named in
`InventoryPartial` like any other failed read). A `-Scope`, `-Subscription` or `-ManagementGroup` of white space
only is refused while PowerShell binds the parameters of `Get-OERInventory`, as are the `-Scope`,
`-ManagementGroup` and `-GroupFilter` of `Export-OERInventory`.

---

## Documentation

Everything below lives in this repository. It is not installed with the module, so clone the
repository (or browse it on GitHub) to read it.

- [docs/inventory-to-llm/README.md](docs/inventory-to-llm/README.md) -- the export -> LLM ->
  validate -> apply loop in full, including the `schema.json` / `Test-Json` escape hatch.
- [docs/examples/example-structure.json](docs/examples/example-structure.json) -- a worked apply
  document showing every section the engine understands.
- [docs/examples/naming-standard.json](docs/examples/naming-standard.json) -- a neutral example
  naming standard for `Test-OERStructure -NamingStandard`, with its JSON Schema in
  [docs/examples/naming-standard.schema.json](docs/examples/naming-standard.schema.json).
- `Get-Help about_Omnicit.EntraRBAC` -- the in-box overview: command cohorts, Azure scope forms,
  the Tenant Profile schema, access package policy settings and the duration vocabulary. This one
  ships inside the module.
- [CHANGELOG.md](CHANGELOG.md) -- what changed in each version.
- [docs/development/rationale.md](docs/development/rationale.md) -- for contributors: the history
  behind the house rules in `CLAUDE.md`, from the bearer-token scrub to the ARM transport design.

---

## A note on issue and pull request numbers

Source comments, tests and documents throughout this repository cite issue and pull request numbers
such as `#71` or `see #64`. **These refer to the module's development history before 1.0.0, which
took place in a private repository, and cannot be looked up here.** They are kept deliberately:
they are the anchors the rationale and the house rules are written against, and rewriting roughly
580 references across the tree immediately before a release would have been a large, risky change
for no reader benefit. Read them as provenance markers, not as links.

The reasoning they point at is not lost. Where a rule exists because something failed, the
explanation lives in [docs/development/rationale.md](docs/development/rationale.md), and
[CHANGELOG.md](CHANGELOG.md) records what each version delivered. Issue numbers opened from 1.0.0
onwards refer to this repository and resolve normally.

---

## License

MIT -- see [LICENSE](LICENSE). (c) 2026 Omnicit AB.
