BeforeAll {
    $script:projectPath = (Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..\..')).Path
    $script:hygieneRoots = @(
        (Join-Path -Path $script:projectPath -ChildPath 'source')
        (Join-Path -Path $script:projectPath -ChildPath 'tests')
    )

    # '*.txt' is deliberately NOT in the include list. The only authored .txt under either root is
    # source/en-US/about_Omnicit.EntraRBAC.help.txt, and tests/QA/about.tests.ps1 already gates it on
    # its raw bytes -- 'Should be UTF-8 without a BOM' and 'Should contain only ASCII characters'.
    # Adding it here would duplicate a gate that exists rather than close a hole, and CLAUDE.md's
    # ASCII rule names .ps1 files specifically. If that about-topic coverage is ever removed, add
    # '*.txt' here instead of leaving the file ungated.
    #
    # Single pass over the authored tree. The Bearer-token hygiene Describe reuses this collection --
    # do not enumerate twice. tests/QA/module.tests.ps1 re-parses per function 816 times; that
    # pattern is deliberately not copied here.
    $script:hygieneFiles = @(
        Get-ChildItem -Path $script:hygieneRoots -Recurse -File -Include '*.ps1', '*.psd1', '*.psm1', '*.ps1xml' |
            ForEach-Object {
                $Bytes = [System.IO.File]::ReadAllBytes($_.FullName)
                [PSCustomObject]@{
                    Path         = $_.FullName
                    Extension    = $_.Extension
                    RelativePath = $_.FullName.Substring($script:projectPath.Length).TrimStart([char]'\', [char]'/')
                    Bytes        = $Bytes
                    Text         = [System.Text.Encoding]::UTF8.GetString($Bytes)
                }
            }
    )

    # Named positive controls are looked up here. A threshold erodes as a tree grows; a named file
    # does not.
    $script:hygieneFilePaths = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]@($script:hygieneFiles | ForEach-Object { $_.RelativePath -replace '/', '\' }),
        [System.StringComparer]::OrdinalIgnoreCase)

    # =====================================================================================
    # Bearer-scrub gate: one AST pass over source/, reusing the files already read above.
    #
    # 'Transport' is anything that can put a credential on the wire, because that is what decides
    # whether an ErrorRecord reaching a catch can carry bearer material. The three
    # credential-acquisition commands are in the set for exactly that reason: a failed Get-AzToken,
    # Connect-MgGraph or Connect-AzAccount record is as sensitive as a failed Graph call, and
    # source/Private/Initialize-OERAuth.ps1 -- the module's token-handling file -- reaches nothing
    # else. Invoke-RestMethod joined the set with the tenant lookup (Resolve-OERTenantDomain): it
    # carries no credential, but it is the module's one network call outside the two transports, and
    # a record from a failed request can carry the request message, so its catch scrubs like any other.
    # =====================================================================================
    $script:transportCommands = @(
        'Invoke-OERGraphRequest', 'Invoke-OERArmRequest', 'Invoke-MgGraphRequest', 'Invoke-WebRequest',
        'Invoke-RestMethod', 'Get-AzToken', 'Connect-MgGraph', 'Connect-AzAccount'
    )

    # ONE resolver of what a call really names, for this gate (Pass 1 below) and for the transport gate
    # hygiene scans (Pass 9) alike, so the two can never disagree about what a transport call is (BL-93):
    # a call written `irm` or `Microsoft.PowerShell.Utility\Invoke-RestMethod` reaches the wire exactly
    # as `Invoke-RestMethod` does. A module-qualified name is the same command, and so is one of the
    # Invoke-WebRequest aliases (iwr, curl, wget) or irm, the Invoke-RestMethod alias. Nothing else is
    # resolved: any other alias, and a name built at run time, stay what GetCommandName() returns. The
    # map is a default hashtable, so its keys match in any letter case, as PowerShell resolves them.
    $script:transportCommandAliases = @{ iwr = 'Invoke-WebRequest'; curl = 'Invoke-WebRequest'; wget = 'Invoke-WebRequest'; irm = 'Invoke-RestMethod' }

    # The bare, alias-resolved name of a command, or $null for none.
    function Resolve-OERTransportCommandName {
        param([string]$Name)

        if ([string]::IsNullOrEmpty($Name)) { return $null }
        $Bare = $Name -replace '^.*\\', ''
        if ($script:transportCommandAliases.ContainsKey($Bare)) { return $script:transportCommandAliases[$Bare] }
        return $Bare
    }

    # Pass 1's direct-transport classification of one file, held in ONE function so that the gate's
    # known-answer It (in Bearer-token hygiene) runs the very test Pass 1 runs: true when any of the
    # command names the file calls (GetCommandName() of each CommandAst) resolves, through
    # Resolve-OERTransportCommandName, into $script:transportCommands. Every call is counted, and Pass 1
    # records how many it made, so a Pass 1 that classifies a file without this function is seen too.
    $script:transportClassificationCount = 0
    function Test-OERCallsTransportDirectly {
        param([string[]]$CommandNames)

        $script:transportClassificationCount++
        foreach ($Name in $CommandNames) {
            if ($script:transportCommands -contains (Resolve-OERTransportCommandName -Name $Name)) { return $true }
        }
        return $false
    }

    # Catch clauses that legitimately do NOT scrub. Keyed by file, but a file entry alone is NOT
    # enough to exempt: the catch's own try body must ALSO satisfy Test-OERResolveNameOnlyTry below,
    # and that structural shape IS the written justification. Keying on the file alone would silently
    # unguard every OTHER catch in these four files -- 15 of them, several wrapping a direct
    # Invoke-OERGraphRequest call -- which is exactly the structurally-inert-guard failure this file
    # exists to prevent. Line numbers are deliberately not used as the anchor: they drift on every
    # unrelated edit.
    $script:scrubExemptions = @{
        'source\Public\New-OERGroup.ps1'              = 'try body is a single Resolve-OERName call -- a pure local string-template helper that issues no HTTP request, so no bearer-carrying record can reach the catch'
        'source\Public\New-OERCatalog.ps1'            = 'try body is a single Resolve-OERName call -- a pure local string-template helper that issues no HTTP request, so no bearer-carrying record can reach the catch'
        'source\Public\New-OERAccessPackage.ps1'      = 'try body is a single Resolve-OERName call -- a pure local string-template helper that issues no HTTP request, so no bearer-carrying record can reach the catch'
        'source\Public\New-OERAdministrativeUnit.ps1' = 'try body is a single Resolve-OERName call -- a pure local string-template helper that issues no HTTP request, so no bearer-carrying record can reach the catch'
    }

    <#
        The exemption predicate, expressed against the AST rather than against the extent TEXT of the
        first statement. Two failure modes a text match has, both verified:

        1. TOO NARROW. The natural refactor `$Name = Resolve-OERName -Template $T -Tokens $K` does not
           match a '^Resolve-OERName\b' pattern, so the gate would go red on correct code -- and the
           obvious "fix" would be to broaden the pattern, which undoes the exemption's whole point.
           Backtick line-continuation breaks a text match the same way.

        2. TOO LOOSE. Testing only the FIRST statement exempts a try that opens with Resolve-OERName
           and calls Invoke-OERGraphRequest on the next line. The single-statement check below is what
           makes the code enforce what the comment claims.
    #>
    function Test-OERResolveNameOnlyTry {
        param($Catch)

        # CatchClauseAst.Parent is the TryStatementAst, so .Parent.Body is the try block.
        $TryStatements = @($Catch.Parent.Body.Statements)
        if ($TryStatements.Count -ne 1) { return $false }

        $Statement = $TryStatements[0]
        if ($Statement -is [System.Management.Automation.Language.AssignmentStatementAst]) {
            $Statement = $Statement.Right
        }
        if ($Statement -isnot [System.Management.Automation.Language.PipelineAst]) { return $false }

        $Element = @($Statement.PipelineElements)[0]
        if ($Element -isnot [System.Management.Automation.Language.CommandAst]) { return $false }

        return ($Element.GetCommandName() -eq 'Resolve-OERName')
    }

    # --- Pass 1: parse every PowerShell-syntax source file exactly once. ---
    #
    # .ps1xml is excluded because it is XML: Parser::ParseInput reports 10 errors on
    # source/Formats/Omnicit.EntraRBAC.Format.ps1xml, which would make the parse gate below red
    # against a perfectly valid format file. .psd1 parses cleanly as a hashtable literal.
    $script:sourceUnits = [System.Collections.Generic.List[object]]::new()
    $script:parseFailures = @()

    <#
        Duration-encoder-ownership gate (Task 8d). ConvertTo-OERDuration is the sole int-to-ISO
        encoder (CLAUDE.md), so no OTHER file may build an ISO 8601 duration string by hand via the
        -f format operator (the exact shape New-OERPimRuleSet.ps1 used to carry:
        ("PT{0}H" -f $ActivationMaxHours)). Detected on the SAME AST walk as Pass 1 below --
        BinaryExpressionAst is added to that walk's FindAll predicate rather than re-parsing the tree
        a second time, matching this file's own stated "parse exactly once" design.

        The literal test is deliberately narrow: the LEFT operand of a -f (TokenKind.Format) binary
        expression must be a string constant that is ALL uppercase ISO-duration vocabulary (P, T, and
        the Y/M/W/D/H/S designators) plus at least one {n} placeholder -- e.g. 'PT{0}H' or 'P{0}D'.
        A case-sensitive match (-cmatch) avoids false positives from the many lowercase URL-template
        -f calls in this tree (e.g. "policies/roleManagementPolicies/{0}/rules"). (Fix round 1, M-3:
        an earlier version of this comment claimed NO OTHER -f call in the tree starts with an
        uppercase letter at all -- false. Get-OERRequiredScope.ps1 has one:
        "No exported Omnicit.EntraRBAC cmdlet matches '{0}'." -f $Pattern. The CONCLUSION still
        holds because the anchor is 'P' specifically, not "any uppercase letter" -- that string
        starts with 'N' and cannot match ^P... regardless -- but the premise as stated was wrong.)

        SCOPE, stated honestly rather than implied: this only inspects a -f operator whose LEFT
        operand is a string constant. "PT$($Hours)H" (interpolation, no -f at all), string
        concatenation ('PT' + $Hours + 'H'), and [string]::Format(...) would all bypass it entirely
        -- verified today that none of those three shapes exists anywhere in the tree, but that is a
        property of the current source, not a guarantee this gate enforces.

        $IsDurationEncoder (the per-file exemption for ConvertTo-OERDuration.ps1 itself, so the
        encoder's own body is never flagged against its own pattern) is currently INERT: that file
        contains zero -f calls of any kind -- it builds its output entirely through
        [System.Xml.XmlConvert]::ToString(...) -- so the exemption never actually has anything to
        skip. Left in place because it is the correct exemption IF that ever changes, not because it
        currently does anything.
    #>
    $script:durationFormatEncoderPath = 'source\Private\ConvertTo-OERDuration.ps1'
    $script:durationFormatOperatorCount = 0
    $script:durationFormatViolations = @()

    foreach ($File in $script:hygieneFiles) {
        if ($File.RelativePath -notmatch '^source[\\/]') { continue }
        if ($File.Extension -notin '.ps1', '.psm1', '.psd1') { continue }

        $Tokens = $null
        $Errors = $null
        $FileAst = [System.Management.Automation.Language.Parser]::ParseInput(
            $File.Text, $File.Path, [ref]$Tokens, [ref]$Errors)

        <#
            $Errors was previously captured and thrown away. A file that fails to parse yields ZERO
            CommandAst and ZERO CatchClauseAst, so it drops silently out of BOTH counters -- prefixing
            any file with an unterminated here-string removes it from this gate without failing
            anything. Record the failure instead of continuing over a file the parser never read.
        #>
        if ($Errors.Count -gt 0) {
            $script:parseFailures += '{0} -- {1} parse error(s), first: {2}' -f
                $File.RelativePath, $Errors.Count, $Errors[0].Message
            continue
        }

        <#
            Transport is detected via CommandAst.GetCommandName(), never a text grep:
            source/Private/Remove-OERErrorRecord.ps1 carries the literal 'Invoke-MgGraphRequest
            @InvokeParams' inside its .EXAMPLE help block, so a grep scores it as a transport file and
            then reports its non-scrubbing catch as a violation. The AST never sees comment tokens.
            The names are judged by Test-OERCallsTransportDirectly (above), through
            Resolve-OERTransportCommandName, so an alias the resolver knows (irm, iwr, curl, wget) or a
            module-qualified transport name marks the file too. The call edges of Pass 2 below still
            match a module function's literal name only, so a module-qualified call of a MODULE
            function (Omnicit.EntraRBAC\Resolve-OERGroupId) creates no edge.

            ONE FindAll walk collects all five node kinds into four buckets, filled with a plain
            foreach. Three separate walks cost 2.2s across source/ against 1.0s merged, and a
            `| ForEach-Object | Where-Object` over the ~40k nodes they return costs more again -- the
            predicate scriptblock is invoked once per node either way, so the walk count is what
            matters. Measured in a fresh pwsh: both Describes together run in ~3.8s with this shape
            and ~9s with three separate walks and pipeline bucketing.

            BinaryExpressionAst was added (Task 8d) to feed the duration-format-encoder gate below
            without a second full-tree parse -- see the comment on $script:durationFormatViolations
            above Pass 1 for what it looks for.
        #>
        $Nodes = $FileAst.FindAll({
                $args[0] -is [System.Management.Automation.Language.CommandAst] -or
                $args[0] -is [System.Management.Automation.Language.CatchClauseAst] -or
                $args[0] -is [System.Management.Automation.Language.StringConstantExpressionAst] -or
                $args[0] -is [System.Management.Automation.Language.ExpandableStringExpressionAst] -or
                $args[0] -is [System.Management.Automation.Language.BinaryExpressionAst]
            }, $true)

        $CommandNames = [System.Collections.Generic.List[string]]::new()
        $StringValues = [System.Collections.Generic.List[string]]::new()
        $Catches = [System.Collections.Generic.List[object]]::new()
        # The Initialize-OERAuth call nodes themselves, kept for the Transport gate hygiene Describe's
        # sign-in call-site rule (Pass 9), which needs each call's place in the tree, not only its name.
        $SignInCalls = [System.Collections.Generic.List[object]]::new()
        $IsDurationEncoder = (($File.RelativePath -replace '/', '\') -eq $script:durationFormatEncoderPath)

        foreach ($Node in $Nodes) {
            if ($Node -is [System.Management.Automation.Language.CommandAst]) {
                $CommandName = $Node.GetCommandName()
                if ($CommandName) {
                    $CommandNames.Add($CommandName)
                    if (($CommandName -replace '^.*\\', '') -eq 'Initialize-OERAuth') {
                        $SignInCalls.Add($Node)
                    }
                }
            }
            elseif ($Node -is [System.Management.Automation.Language.CatchClauseAst]) {
                $Catches.Add($Node)
            }
            elseif ($Node -is [System.Management.Automation.Language.BinaryExpressionAst]) {
                if ($Node.Operator -ne [System.Management.Automation.Language.TokenKind]::Format) { continue }
                $script:durationFormatOperatorCount++

                $Left = $Node.Left
                $LeftValue = if ($Left -is [System.Management.Automation.Language.StringConstantExpressionAst] -or
                    $Left -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) { $Left.Value } else { $null }

                if ($IsDurationEncoder) { continue }
                if ($null -eq $LeftValue) { continue }
                if ($LeftValue -cmatch '^P[A-Z0-9{}]*\{[0-9]+\}[A-Z0-9{}]*$') {
                    $script:durationFormatViolations += '{0}:{1} -- builds an ISO-8601-shaped duration via the -f format operator instead of ConvertTo-OERDuration: {2}' -f
                        ($File.RelativePath -replace '/', '\'), $Node.Extent.StartLineNumber, $Node.Extent.Text.Trim()
                }
            }
            else {
                $StringValues.Add($Node.Value)
            }
        }

        # Top-level definition only: a nested helper is part of its parent's body, not its own node.
        # Searching top-level children ($false) is cheap enough to stay its own call.
        $Definition = $FileAst.FindAll({
                $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst]
            }, $false) | Select-Object -First 1

        # The direct-transport test, through the one function the known-answer It runs as well.
        $CallsTransport = Test-OERCallsTransportDirectly -CommandNames $CommandNames

        $script:sourceUnits.Add([PSCustomObject]@{
                RelativePath   = ($File.RelativePath -replace '/', '\')
                FunctionName   = if ($Definition) { $Definition.Name } else { $null }
                IsPrivate      = [bool]($File.RelativePath -match '^source[\\/]Private[\\/]')
                CommandNames   = $CommandNames
                StringValues   = $StringValues
                Catches        = $Catches
                CallsTransport = $CallsTransport
                Edges          = $null
                Definition     = $Definition
                SignInCalls    = $SignInCalls
                # The whole file's tree, for the tenant-forward rule (Pass 9), which reads every call of
                # a command that signs in wherever in the file it stands.
                Ast            = $FileAst
            })
    }
    # How many files Pass 1 classified through Test-OERCallsTransportDirectly: one per source unit.
    $script:pass1TransportClassifications = $script:transportClassificationCount

    <#
        =====================================================================================
        Pass 2: whole-module call-edge closure, so a file counts as transport-reaching when it calls
        a transport command DIRECTLY or calls (transitively) any module function that does.

        A direct-only net is blind by construction. Verified census before this closure existed: of
        338 catch clauses in source/, 80 sat in 26 files with no literal transport CommandAst of
        their own -- and 77 of those 80 already scrubbed correctly, so deleting any one of those 77
        scrub lines was a silent regression across 23% of the tree. The worst case was
        source/Private/Initialize-OERAuth.ps1, whose three catches all scrub and none of which were
        guarded, in the module's token-handling file.

        The approach and its two traps are lifted from tests/QA/requiredscope.tests.ps1, which builds
        the same closure for the permission table:

        1. TRANSITIVE. Add-OERAdministrativeUnitScopedRole reaches Graph only through
           Resolve-OERDirectoryRoleId. A per-file scan of source/Public finds 51 Graph cmdlets; the
           correct answer is 70.

        2. INDIRECT DISPATCH. Invoke-OERStructure calls its handlers as `& $Section.Handler`, where
           Handler is a STRING. A CommandAst-only walk reports it offline. String constants naming a
           module function therefore count as call edges -- but only PRIVATE ones, because
           Get-OERRequiredScopeMap is a data table that NAMES all 89 public cmdlets and must not be
           read as calling them. Nothing in this module dispatches indirectly to a public cmdlet.
           Comment-based help is a COMMENT token and never an AST expression, so a name that appears
           only in a help block correctly creates no edge.
        =====================================================================================
    #>
    # OrdinalIgnoreCase: PowerShell resolves command names case-insensitively, so a call written
    # `resolve-oergroupid` is a real edge that an ordinal HashSet would drop.
    $script:allFunctions = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $script:privateFunctions = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($Unit in $script:sourceUnits) {
        if (-not $Unit.FunctionName) { continue }
        $null = $script:allFunctions.Add($Unit.FunctionName)
        if ($Unit.IsPrivate) { $null = $script:privateFunctions.Add($Unit.FunctionName) }
    }

    $script:callEdges = @{}
    foreach ($Unit in $script:sourceUnits) {
        $Edges = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($CommandName in $Unit.CommandNames) {
            if ($script:allFunctions.Contains($CommandName)) { $null = $Edges.Add($CommandName) }
        }
        foreach ($Value in $Unit.StringValues) {
            if ($script:privateFunctions.Contains($Value)) { $null = $Edges.Add($Value) }
        }

        $Unit.Edges = $Edges
        if ($Unit.FunctionName) { $script:callEdges[$Unit.FunctionName] = $Edges }
    }

    <#
        Reachability is computed by FIXED-POINT ITERATION over a boolean, not by a memoized
        depth-first closure. The DFS this replaced (still present in tests/QA/requiredscope.tests.ps1,
        which builds the same graph for the permission table) cached results that its own re-entry
        guard had TRUNCATED, and pass 3 shares one cache across fresh $Visiting sets, so a single
        poisoned entry persisted for the whole run.

        Demonstrated on a four-node fixture -- D -> A -> B -> C -> A, where only C calls a transport
        command and D holds a non-scrubbing catch. Computing A while B was still in flight hits the
        guard and returns EMPTY, so the DFS stored cache[A] = {B} when the true closure is {A,B,C}.
        D then read that cached {B}, saw nothing calling transport, and dropped out of the scan
        entirely: 0 violations reported where there was 1. Silent under-reach in a bearer-token gate
        is the exact failure this file exists to prevent.

        The module has no call cycles TODAY, so that was latent -- but a cycle is cheap to introduce,
        because the string-literal edge rule above turns a private function's name appearing in a
        sibling's error message into a real edge.

        A boolean fixed point has no truncation state to get wrong. Seed each function with its own
        direct CallsTransport, then propagate along edges until a full pass changes nothing. The
        lattice is monotone (false -> true only) and bounded by the function count, so it always
        terminates, and it reaches the same answer regardless of visit order -- which is what makes a
        cycle a non-event rather than a special case.

        It is also not a cost. Over source/ it settles in 3 passes (two productive, one confirming no
        change), and alternating cold runs put it within noise of the DFS it replaced -- both around
        4s for the whole BeforeAll, which the single AST walk in pass 1 dominates. The census was
        identical either way when that was measured: 117 transport-reaching files, 318 of the 338
        catches in source/. The tree has grown since: 151 transport-reaching files and 408 of the
        438 catches, measured with the fixed point alone in Sprint 10 step 10.
    #>
    $script:transportReach = @{}
    foreach ($Unit in $script:sourceUnits) {
        if ($Unit.FunctionName) { $script:transportReach[$Unit.FunctionName] = $Unit.CallsTransport }
    }

    $Changed = $true
    while ($Changed) {
        $Changed = $false
        foreach ($Unit in $script:sourceUnits) {
            if (-not $Unit.FunctionName) { continue }
            if ($script:transportReach[$Unit.FunctionName]) { continue }
            foreach ($Edge in $Unit.Edges) {
                # A miss returns $null, which is falsy -- an edge to a name with no unit of its own
                # (nothing in the module today) correctly contributes no reachability.
                if ($script:transportReach[$Edge]) {
                    $script:transportReach[$Unit.FunctionName] = $true
                    $Changed = $true
                    break
                }
            }
        }
    }

    # --- Pass 3: the scrub scan itself, over every transport-reaching file. ---
    $script:scrubViolations = @()
    $script:scrubCatchCount = 0
    $script:scrubTransportFileCount = 0
    $script:scrubCatchByFile = @{}

    foreach ($Unit in $script:sourceUnits) {
        # Edges are consulted even for a unit with no function of its own (the psd1 and the psm1
        # loader), which is why this is not just a $script:transportReach lookup by name.
        $ReachesTransport = $Unit.CallsTransport
        if (-not $ReachesTransport) {
            foreach ($Edge in $Unit.Edges) {
                if ($script:transportReach[$Edge]) { $ReachesTransport = $true; break }
            }
        }
        if (-not $ReachesTransport) { continue }

        $script:scrubTransportFileCount++
        $script:scrubCatchByFile[$Unit.RelativePath] = $Unit.Catches.Count

        $IsExemptFile = $script:scrubExemptions.ContainsKey($Unit.RelativePath)

        foreach ($Catch in $Unit.Catches) {
            $script:scrubCatchCount++

            # The @() wrap is load-bearing: an empty catch body returns $null here instead of
            # throwing on an empty ReadOnlyCollection.
            $FirstStatement = @($Catch.Body.Statements)[0]
            $FirstText = if ($FirstStatement) { $FirstStatement.Extent.Text.Trim() } else { '' }
            if ($FirstText -match '^Remove-OERErrorRecord\s+-Record\s+\$PSItem\b') { continue }

            if ($IsExemptFile -and (Test-OERResolveNameOnlyTry -Catch $Catch)) { continue }

            $Diagnostic = if ($FirstText) { ($FirstText -split "`n")[0] } else { '<empty catch body>' }
            $script:scrubViolations += '{0}:{1} -- first statement is: {2}' -f
                $Unit.RelativePath, $Catch.Extent.StartLineNumber, $Diagnostic
        }
    }

    <#
        =====================================================================================
        Pass 4: cmdlet-reference hygiene. Every Verb-OER... token appearing ANYWHERE in a
        source/**/*.ps1 file's raw TEXT -- comment-based help included, not just live code -- must
        resolve to a real Public or Private function basename. This is deliberately a TEXT scan, not
        an AST CommandAst walk like the bearer-scrub gate above: a stale reference sits in PROSE (a
        .DESCRIPTION naming a cmdlet that was renamed or deleted), which is a comment token the parser
        never turns into a CommandAst at all, so an AST-only pass would be structurally blind to the
        one violation this gate was written to catch
        (ConvertTo-OERAccessReviewDecision.ps1 naming the never-existent Get-OERAccessReviewDecision).

        The noun class ([A-Za-z0-9]+) is deliberately narrow: this is a targeted sweep for OER-prefixed
        cmdlet names, not a general "does this identifier exist" checker. Digits are included because
        at least one real, referenced nested helper carries one (ConvertTo-OERPsd1Fragment).
        =====================================================================================
    #>

    <#
        The valid-target set: every Public/Private TOP-LEVEL function basename (filename equals
        function name module-wide -- CLAUDE.md's one-function-per-file rule) PLUS every NESTED helper
        function defined anywhere in source/**/*.ps1 (e.g. Export-OERConfiguration.ps1's own
        ConvertTo-OERPsd1Fragment, Export-OERInventory.ps1's Write-OERBundleJson,
        Read-OERStructureDocument.ps1's Write-OEREnumValue). Widening the verb set in I-3 below
        surfaced these for the first time -- they were invisible to the original 14-verb list because
        none of Convert/ConvertTo/Write were in it -- and a nested helper is a REAL, callable function
        (Pass 1's own comment above notes it is simply "part of its parent's body, not its own node"
        for the UNRELATED call-graph purpose that section serves); it is not a stale reference just
        because it lacks its own file.
    #>
    $script:sourceFunctionBasenames = [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::OrdinalIgnoreCase)
    foreach ($File in $script:hygieneFiles) {
        if ($File.RelativePath -match '^source[\\/](Public|Private)[\\/][^\\/]+\.ps1$') {
            $null = $script:sourceFunctionBasenames.Add(
                [System.IO.Path]::GetFileNameWithoutExtension($File.RelativePath))
        }
    }
    foreach ($File in $script:hygieneFiles) {
        if ($File.RelativePath -notmatch '^source[\\/]' -or $File.Extension -ne '.ps1') { continue }
        foreach ($DefMatch in [System.Text.RegularExpressions.Regex]::Matches(
                $File.Text, 'function\s+([A-Za-z]+-OER[A-Za-z0-9]+)')) {
            $null = $script:sourceFunctionBasenames.Add($DefMatch.Groups[1].Value)
        }
    }

    <#
        Round-1 review finding I-3: the verb alternation is DERIVED from the tree, not hardcoded.
        A hand-maintained 14-verb list silently missed Convert, ConvertFrom, ConvertTo, Initialize,
        Read, Resolve, Sync and Write -- 84 of 204 basenames (41% of the module) -- which are exactly
        the private-helper families CLAUDE.md pins by name (Resolve-OERReviewerScopeQuery,
        ConvertTo-OERODataFilterValue, Sync-OERStructure*, Test-OERDeclaredProperty), so a stale
        reference to one of THOSE was at least as likely as the case this gate was written for. Every
        basename module-wide is Verb-OERNoun (CLAUDE.md's naming convention), so splitting each
        collected basename on its first '-' and de-duplicating is a self-maintaining verb set: it can
        never miss a verb the module actually uses, and it grows automatically when a new verb is
        introduced.
    #>
    $script:cmdletRefVerbs = @(
        $script:sourceFunctionBasenames | ForEach-Object { ($_ -split '-', 2)[0] } | Sort-Object -Unique
    )
    $script:cmdletRefPattern = '\b(' + ($script:cmdletRefVerbs -join '|') + ')-OER[A-Za-z0-9]+'

    $script:cmdletRefFiles = @($script:hygieneFiles | Where-Object {
            $_.RelativePath -match '^source[\\/]' -and $_.Extension -eq '.ps1'
        })
    $script:cmdletRefTokenCount = 0
    $script:cmdletRefViolations = @()
    foreach ($File in $script:cmdletRefFiles) {
        <#
            Round-1 review finding M-4: the gate was unsound in the OTHER direction too. A cmdlet name
            hyphen-wrapped across a line break in prose -- e.g. "Get-OERGroup-\n# Member" -- previously
            fed the scanner "Get-OERGroup", which RESOLVES (it is a real basename), so a genuinely
            broken wrap passed silently whenever its prefix happened to be a real cmdlet name. Fixed by
            NORMALIZING the wrap out of the text before scanning, not by loosening the match pattern
            (a looser pattern would just as easily paper over an actual stale reference).

            The normalizer strips a trailing hyphen, the line break, and an optional per-line '#'
            comment-continuation marker, splicing the wrapped word back into one token: "Get-OERGroup-"
            + newline + "# Member" -> "Get-OERGroupMember". Verified empirically against three real
            wraps in this tree (two of them the exact line M-4 was filed against, already independently
            reflowed by the au-task's own round-1 fix; the third is this file's own comment two lines
            above referencing Resolve-\nOERDirectoryRoleId elsewhere in the module). The '#' group is
            ordered AFTER \r?\n, not before -- a hyphen followed by a bare newline never carries a '#'
            on the SAME line in this codebase's line-comment style; the marker belongs to the
            CONTINUATION line.
        #>
        $NormalizedText = $File.Text -replace '-\s*\r?\n\s*(?:#\s*)?', ''
        $TokenMatches = [System.Text.RegularExpressions.Regex]::Matches($NormalizedText, $script:cmdletRefPattern)
        foreach ($TokenMatch in $TokenMatches) {
            <#
                Widening the verb set in I-3 also surfaced a THIRD pre-existing, deliberate prose
                idiom: "Sync-OERStructure*" and "the uniform Sync-OERStructure* handler signature",
                referring to the whole handler FAMILY, not one literal cmdlet -- CLAUDE.md itself uses
                this exact "Verb-OERNoun*" wildcard shorthand. A token immediately followed by '*' is
                therefore skipped entirely (not counted toward the token total, not checked against the
                basename set) rather than matched-and-then-failed.
            #>
            $NextIndex = $TokenMatch.Index + $TokenMatch.Length
            if ($NextIndex -lt $NormalizedText.Length -and $NormalizedText[$NextIndex] -eq '*') { continue }

            $script:cmdletRefTokenCount++
            $Token = $TokenMatch.Value
            if (-not $script:sourceFunctionBasenames.Contains($Token)) {
                $script:cmdletRefViolations += '{0} -- references {1}, which does not exist under source/Public or source/Private' -f
                    $File.RelativePath, $Token
            }
        }
    }

    <#
        =====================================================================================
        Pass 5: ARM api-version documentation hygiene (Task 8f). docs/development/rationale.md's
        ## arm-transport section is the single documented list of pinned ARM api-versions
        (CLAUDE.md ## ARM Requests delegates there rather than carrying its own copy). A prose-only
        fix re-rots the next time an endpoint is added or bumped, so this asserts every DISTINCT
        api-version literal actually reachable in source/ appears verbatim somewhere in that section.

        Reuses the already-read $script:hygieneFiles text (a TEXT scan, like Pass 4 above, not an AST
        walk -- an ARM path is routinely built as "$Scope?api-version=..." with the version the only
        literal fragment, so a comment-based-help example carries the same literal shape a live call
        site does, and rationale.md's own count of 44 hits -- "41 real request-path sites... plus 3
        more that appear only inside Invoke-OERArmRequest's own comment-based help" -- already prices
        that in).
        =====================================================================================
    #>
    $script:armApiVersionPattern = 'api-version=(\d{4}-\d{2}-\d{2})'
    $script:armApiVersionSiteCount = 0
    $script:armApiVersionDistinct = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)

    foreach ($File in $script:hygieneFiles) {
        if ($File.RelativePath -notmatch '^source[\\/]' -or $File.Extension -ne '.ps1') { continue }
        foreach ($VersionMatch in [System.Text.RegularExpressions.Regex]::Matches($File.Text, $script:armApiVersionPattern)) {
            $script:armApiVersionSiteCount++
            $null = $script:armApiVersionDistinct.Add($VersionMatch.Groups[1].Value)
        }
    }

    # The rationale doc lives outside both scanned roots (docs/, not source/ or tests/), so it is
    # read once here rather than added to $script:hygieneRoots -- that collection also feeds the
    # ASCII/BOM gate above, and widening it would pull the whole docs/ tree into a gate that was
    # never scoped to documentation prose.
    $script:rationalePath = Join-Path -Path $script:projectPath -ChildPath 'docs\development\rationale.md'
    $script:rationaleText = [System.IO.File]::ReadAllText($script:rationalePath)

    # Section = from the '## arm-transport' heading to the next top-level '## ' heading, or EOF.
    # Singleline (.NET 's') lets '.' cross line boundaries inside that span; Multiline ('m') is what
    # anchors '^' to a line start rather than only the string start, which is what lets the lookahead
    # find the NEXT heading instead of matching to the end of the file.
    $script:armTransportSection = if ($script:rationaleText -match '(?sm)^## arm-transport\r?\n(.*?)(?=^## |\z)') {
        $Matches[1]
    } else {
        ''
    }

    $script:armApiVersionUndocumented = @(
        $script:armApiVersionDistinct | Where-Object { $script:armTransportSection -notmatch [regex]::Escape($_) }
    )

    <#
        =====================================================================================
        Pass 6: sovereign-cloud endpoint hygiene (Task 6, issue #81). Get-OERCloudEndpoint.ps1 is the
        single owner of the cloud-to-endpoint table (CLAUDE.md ## Code Style); every other
        source/**/*.ps1 file must read a Graph/ARM/authority host from it instead of hardcoding a
        second copy of one of the hostnames the table resolves -- ten of them today, DERIVED from the
        table rather than retyped (see the derivation block below). Two independent checks, both
        scoped to source/**/*.ps1 the same way Pass 4 and Pass 5 above are (tests/ carries no
        transport of its own and is out of scope, matching every source-hygiene gate in this file).

        1. HARDCODED HOST LITERAL. Every StringConstantExpressionAst / ExpandableStringExpressionAst
           node's VALUE is checked against those hostnames. This is deliberately NOT the
           regex-plus-tokenizer-comment-strip approach
           tests/Unit/Private/Get-OERCloudEndpoint.Tests.ps1's Remove-OERCommentRegion uses: a
           comment is a TOKEN, never an AST node -- the parser has already discarded every comment
           before this walk ever sees the tree. Verified empirically before writing this gate: a
           fixture naming a cloud host inside both a block comment and a line comment produced ZERO
           StringConstantExpressionAst/ExpandableStringExpressionAst matches -- only the same
           fixture's one live-code literal did. An AST value scan is therefore comment-immune by
           construction, with no separate stripping step needed -- a deliberately narrower substitute
           for that helper, chosen because an AST node value can never carry comment text in the
           first place, not a third copy of the same technique.

        2. -TokenCache NEVER REACHES Get-AzToken. Spike condition 6
           (docs/development/rationale.md ## sovereign-clouds): AzAuth.Core contains exactly one
           hardcoded authority, reached only when -TokenCache is passed to Get-AzToken. Detected via
           CommandAst.GetCommandName() -eq 'Get-AzToken' plus a CommandParameterAst named
           'TokenCache' among that call's CommandElements -- never a text grep, the same reason the
           bearer-scrub gate above gives for the same technique: a text match would false-positive on
           a mention inside comment-based help. SCOPE, stated honestly: this finds a literal
           '-TokenCache' argument at the call site; it would not see one added to a hashtable later
           splatted into Get-AzToken (the shape Initialize-OERAuth actually uses for every real
           argument it passes) -- verified today that neither splat this module builds sets that key,
           which is a property of the current source, not a guarantee this gate enforces.

        This is its own parse pass rather than folded into Pass 1's shared walk above, so a mistake
        here cannot perturb the six existing gates' proven reachability closure or catch-clause scan
        -- the cost is one extra parse of ~205 files, not the ~40k-node cost the walk-count comment on
        Pass 1 was written against.
        =====================================================================================
    #>
    <#
        The host list this gate scans for is DERIVED FROM THE TABLE ITSELF, not retyped here. Final
        whole-branch review, Finding 4: a hardcoded copy was a third partial copy of the table
        (source, README/about topic, gate) with nothing asserting the three agree, so a FIFTH cloud
        added to Get-OERCloudEndpoint.ps1 would have fallen silently outside the very gate that
        exists to stop that drift -- the new cloud's hosts would be free to be hardcoded anywhere in
        source/ with no violation reported.

        Derivation is by AST, from the file already read into $script:hygieneFiles, so this gate
        keeps taking its input from disk exactly as the other six do -- it never imports the module
        and never dot-sources anything. Restricted to StringConstantExpressionAst: every URL in the
        table is a single-quoted literal, an expandable string would mean the table had started
        computing a host, and a comment is a TOKEN rather than an AST node, so the .DESCRIPTION
        block's illustrative 'https://graph.microsoft.com//v1.0/...' can never leak in here.

        $script:cloudHostDocumented is kept as a written control, NOT as the working list, and the
        Describe below asserts the derived set and the documented set are identical. That is what
        makes a new cloud a LOUD, deliberate edit: the scan below covers it automatically the moment
        the table names it, and the assertion still fails until a human updates this list, the README
        table and the about topic to match. Proven by mutation, not by inspection: a fifth row with a
        novel hostname added to the table reddens that assertion.
    #>
    $script:cloudEndpointRelativePath = 'source\Private\Get-OERCloudEndpoint.ps1'
    $script:cloudHostDerivationFailure = ''
    $script:cloudHostDerived = @()

    $CloudEndpointFile = @($script:hygieneFiles | Where-Object {
            ($_.RelativePath -replace '/', '\') -eq $script:cloudEndpointRelativePath
        })[0]

    if (-not $CloudEndpointFile) {
        $script:cloudHostDerivationFailure =
        "the cloud-endpoint table owner '$script:cloudEndpointRelativePath' was not found among the scanned files, so no host could be derived from it"
    } else {
        $EndpointTokens = $null
        $EndpointErrors = $null
        $EndpointAst = [System.Management.Automation.Language.Parser]::ParseInput(
            $CloudEndpointFile.Text, $CloudEndpointFile.Path, [ref]$EndpointTokens, [ref]$EndpointErrors)

        if ($EndpointErrors.Count -gt 0) {
            $script:cloudHostDerivationFailure =
            "'$script:cloudEndpointRelativePath' does not parse ($($EndpointErrors.Count) error(s)), so no host could be derived from it"
        } else {
            $DerivedHosts = [System.Collections.Generic.List[string]]::new()
            foreach ($Node in $EndpointAst.FindAll({
                        $args[0] -is [System.Management.Automation.Language.StringConstantExpressionAst]
                    }, $true)) {
                if ($Node.Value -notmatch '^https://') { continue }
                # [uri] rather than a regex: it is the same parser the transport will use, so a
                # malformed entry in the table surfaces here instead of being silently half-matched.
                $DerivedHostName = ([uri]$Node.Value).Host
                if ($DerivedHostName -and -not $DerivedHosts.Contains($DerivedHostName)) {
                    $null = $DerivedHosts.Add($DerivedHostName)
                }
            }
            $script:cloudHostDerived = @($DerivedHosts | Sort-Object)
        }
    }

    $script:cloudHostDocumented = @(
        'graph.microsoft.com', 'management.azure.com', 'graph.microsoft.us', 'dod-graph.microsoft.us',
        'microsoftgraph.chinacloudapi.cn', 'management.usgovcloudapi.net', 'management.chinacloudapi.cn',
        'login.microsoftonline.com', 'login.microsoftonline.us', 'login.chinacloudapi.cn'
    )

    # Falls back to the documented control ONLY when derivation produced nothing at all, so a broken
    # derivation cannot silently turn the literal scan below into a no-op (an empty pattern matches
    # every string, which would make every literal a violation) nor into an everything-passes scan.
    # The fallback keeps the scan meaningful while the derivation assertion reports the real cause.
    $script:cloudHostNames = if ($script:cloudHostDerived.Count -gt 0) {
        $script:cloudHostDerived
    } else {
        $script:cloudHostDocumented
    }
    $script:cloudHostPattern = ($script:cloudHostNames | ForEach-Object { [regex]::Escape($_) }) -join '|'

    <#
        Keyed on the file AND carrying a written reason, matching every other exemption list in this
        file ($script:scrubExemptions above is the model). The two entries are NOT the same shape of
        exemption, and round-2 review proved why that distinction matters:

        - Get-OERCloudEndpoint.ps1 is exempted WHOLE-FILE ($script:cloudHostWholeFileExemptions
          below). It legitimately IS the table, so every literal in it is correct by construction --
          reviewer ruling, Task 6 round 2.
        - Invoke-OERArmRequest.ps1 is exempted ONLY for the exact AST shape
          Test-OERArmBaseUrlElseLiteral verifies below, never for the whole file. A file-level key
          alone silently unguards every OTHER literal that file might ever carry -- round-2 review
          proved it live: adding a second, unrelated
          $MutationProbeOnly = 'https://management.chinacloudapi.cn' anywhere else in that file
          passed the original file-only exemption silently. This is the same "keyed on the file AND
          verified structurally" requirement the bearer-scrub gate's Test-OERResolveNameOnlyTry
          enforces for its own four exemptions -- gate 7 had the key but not yet the structural
          verification.
    #>
    $script:cloudHostExemptions = @{
        'source\Private\Get-OERCloudEndpoint.ps1' = 'the single owner of the cloud-to-endpoint table (CLAUDE.md ## Code Style); every literal in this file IS the table, not a copy of it -- exempted whole-file, no further narrowing needed'
        'source\Private\Invoke-OERArmRequest.ps1' = 'controller ruling, Task 6: keeps ONE documented public-cloud ARM fallback (https://management.azure.com), the ElseClause literal of the $ArmBaseUrl assignment, for the case where there is no auth state yet -- see docs/development/rationale.md#arm-transport. Narrowed to that exact AST shape by Test-OERArmBaseUrlElseLiteral below, NOT exempted whole-file: a second, unrelated literal anywhere else in this file must still trip this gate. Do not delete the fallback itself.'
    }
    $script:cloudHostWholeFileExemptions = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]@('source\Private\Get-OERCloudEndpoint.ps1'), [System.StringComparer]::OrdinalIgnoreCase)

    <#
        The Invoke-OERArmRequest.ps1 exemption predicate, expressed against the AST rather than
        against the file as a whole -- the file-level key above only says the file is ELIGIBLE for
        an exemption, this decides whether a SPECIFIC literal in it qualifies. Matches the literal by
        its position: it must be the sole statement of an IfStatementAst's ElseClause (not an
        if/elseif body), and that IfStatementAst must itself be the right-hand side of an assignment
        to $ArmBaseUrl -- the exact shape of

            $ArmBaseUrl = if (...) { ... } else { 'https://management.azure.com' }

        Verified against the real file before being wired in here: returns $true for the one
        legitimate literal at its current location, and $false for the reviewer's own probe (a
        second, unrelated $MutationProbeOnly = 'https://management.chinacloudapi.cn' literal placed
        elsewhere in the same file) -- see the mutation-proof writeup in task-6-report.md.
        [System.Object]::ReferenceEquals, not -eq: AST nodes are reference types with no equality
        override, and the two StatementBlockAst instances being compared here (the ElseClause found
        by walking the parent chain up from the literal, and the same object read off
        IfStatementAst.ElseClause) must be the SAME object, not merely two objects that render the
        same extent text -- a coincidentally identical else-block elsewhere would otherwise pass.
    #>
    function Test-OERArmBaseUrlElseLiteral {
        param($StringNode)

        $CommandExpr = $StringNode.Parent
        if ($CommandExpr -isnot [System.Management.Automation.Language.CommandExpressionAst]) { return $false }
        $Pipeline = $CommandExpr.Parent
        if ($Pipeline -isnot [System.Management.Automation.Language.PipelineAst]) { return $false }
        $Block = $Pipeline.Parent
        if ($Block -isnot [System.Management.Automation.Language.StatementBlockAst]) { return $false }
        $IfStatement = $Block.Parent
        if ($IfStatement -isnot [System.Management.Automation.Language.IfStatementAst]) { return $false }
        if (-not [System.Object]::ReferenceEquals($IfStatement.ElseClause, $Block)) { return $false }

        $Assignment = $IfStatement.Parent
        if ($Assignment -isnot [System.Management.Automation.Language.AssignmentStatementAst]) { return $false }
        $Left = $Assignment.Left
        if ($Left -isnot [System.Management.Automation.Language.VariableExpressionAst]) { return $false }

        return ($Left.VariablePath.UserPath -eq 'ArmBaseUrl')
    }

    $script:cloudHostSiteCount = 0
    $script:cloudHostViolations = @()
    $script:getAzTokenCallCount = 0
    $script:tokenCacheViolations = @()
    $script:sovereignParseFailures = @()

    foreach ($File in $script:cmdletRefFiles) {
        $RelativePath = ($File.RelativePath -replace '/', '\')

        $FileTokens = $null
        $FileErrors = $null
        $FileAst = [System.Management.Automation.Language.Parser]::ParseInput(
            $File.Text, $File.Path, [ref]$FileTokens, [ref]$FileErrors)

        if ($FileErrors.Count -gt 0) {
            # Already reported by Pass 1's own "parses every scanned source file" assertion; recorded
            # here too so THIS gate's non-vacuity counts are never silently thinned by a file that
            # dropped out for the same reason.
            $script:sovereignParseFailures += $RelativePath
            continue
        }

        $StringNodes = $FileAst.FindAll({
                $args[0] -is [System.Management.Automation.Language.StringConstantExpressionAst] -or
                $args[0] -is [System.Management.Automation.Language.ExpandableStringExpressionAst]
            }, $true)

        foreach ($StringNode in $StringNodes) {
            if ($StringNode.Value -notmatch $script:cloudHostPattern) { continue }
            $script:cloudHostSiteCount++

            if ($script:cloudHostWholeFileExemptions.Contains($RelativePath)) { continue }
            if ($RelativePath -eq 'source\Private\Invoke-OERArmRequest.ps1' -and
                (Test-OERArmBaseUrlElseLiteral -StringNode $StringNode)) { continue }

            $script:cloudHostViolations += '{0}:{1} -- hardcoded cloud endpoint literal outside Get-OERCloudEndpoint.ps1: {2}' -f
                $RelativePath, $StringNode.Extent.StartLineNumber, $StringNode.Extent.Text.Trim()
        }

        $GetAzTokenCalls = $FileAst.FindAll({
                $args[0] -is [System.Management.Automation.Language.CommandAst] -and
                $args[0].GetCommandName() -eq 'Get-AzToken'
            }, $true)

        foreach ($Call in $GetAzTokenCalls) {
            $script:getAzTokenCallCount++
            $TokenCacheParam = $Call.CommandElements | Where-Object {
                $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'TokenCache'
            }
            if ($TokenCacheParam) {
                $script:tokenCacheViolations += '{0}:{1} -- Get-AzToken called with -TokenCache, reaching the one hardcoded public-cloud authority inside AzAuth.Core (spike condition 6): {2}' -f
                    $RelativePath, $Call.Extent.StartLineNumber, $Call.Extent.Text.Trim()
            }
        }
    }

    <#
        =====================================================================================
        Pass 7: apply-document declared-value hygiene (Task 8, issue #70). Test-OERDeclaredProperty
        and Test-OERDeclaredNull are the single owners of the apply engine's "declared" predicate
        (CLAUDE.md ## Code Style; docs/development/rationale.md#declared-property): a property on an
        apply-document node is declared only when it is present AND not null, so a handler that
        instead re-implements ".PSObject.Properties.Name -contains ..." plus a separate null check
        treats an explicit JSON null the same as a declared value -- coerced downstream ([string]$null
        is '', [bool]$null is $false, [int]$null is 0) into silently overwriting live tenant state on
        every apply run. Issue #56 found this shape three times over in the Sync-OERStructure*
        handlers; #67, #68, #69 and #70 each found it rebuilt in a new handler after the previous fix
        landed. This gate is what stops a sixth occurrence from shipping unnoticed.

        Detected via the AST, not a text grep, for the same reason the bearer-scrub gate above gives:
        Test-OERDeclaredProperty.ps1 and Test-OERDeclaredNull.ps1 both write the literal phrase
        "PSObject.Properties.Name" inside their own comment-based help (the .DESCRIPTION explains what
        the predicate replaces), and a grep over that text would flag the predicate's own
        documentation as a violation of the rule it defines. A comment is a TOKEN the parser discards
        before this walk ever sees the tree, so an AST scan is immune to it by construction.

        SCOPE is the NINETEEN files listed below by name -- not a claim about the whole tree, and not
        derived from one glob. They are the nine source/Private/Sync-OERStructure*.ps1 handlers plus
        the ten private helpers that are handed an apply-document node and walk it:

          - source/Private/Read-OERStructureDocument.ps1 -- its nested Write-OEREnumValue helper walks
            the freshly parsed apply document to canonicalize enum casing, so it asks the same
            present-and-not-null question about the same kind of node.
          - the five Resolve-OER*Change helpers whose -Declared parameter IS a document node, each
            handed one straight from the handler that owns that section:
              Resolve-OERGroupEligibilityChange.ps1         <- Sync-OERStructureGroup.ps1 (eligibility[])
              Resolve-OERGroupPimPolicyChange.ps1           <- Sync-OERStructureGroup.ps1 (pimPolicy block)
              Resolve-OERAccessReviewChange.ps1             <- Sync-OERStructureAccessReview.ps1
              Resolve-OERRoleManagementPolicyChange.ps1     <- Sync-OERStructureRoleManagementPolicy.ps1
                                                                and Sync-OERStructureDirectoryRoleManagementPolicy.ps1
              Resolve-OERDirectoryRoleAssignmentChange.ps1  <- Sync-OERStructureDirectoryRoleAssignment.ps1
          - source/Private/Get-OEROmittedPruneCollection.ps1 -- handed the whole parsed apply document
            (-Document) by Invoke-OERStructure and by Test-OERStructureSchema, it walks every groups,
            administrativeUnits, catalogs and accessPackages item and asks whether a collection key is
            declared, explicitly null or omitted -- the declared-value question itself, and the
            answer that decides whether -Prune's warning lists the key. Its parameter is -Document,
            not -Declared, so the tell named under SCOPE MAINTENANCE below would not have found it.
          - source/Private/Resolve-OERDeclaredApprover.ps1 -- handed a document node (-Declared)
            BEFORE the diff by three handlers: one roleManagementPolicies[] entry by
            Sync-OERStructureRoleManagementPolicy.ps1, one directoryRoleManagementPolicies[] entry by
            Sync-OERStructureDirectoryRoleManagementPolicy.ps1, and one pimPolicy block (member, owner
            or the flat form) by Sync-OERStructureGroup.ps1. It walks the approvers.users/approvers.groups
            sub-block and requireApproval to decide what needs resolving to an object id, so it asks
            the same present-and-not-null question about the same kind of node that
            Resolve-OERRoleManagementPolicyChange.ps1 and Resolve-OERGroupPimPolicyChange.ps1 ask of
            it afterward.
            Its name does not end in *Change (it resolves names, it does not diff), which is exactly
            why it is named individually here rather than folded into the Resolve-OER*Change bullet
            above.
          - source/Private/Resolve-OERStructureRoleAssignmentScope.ps1 -- the roleAssignments scope
            pre-pass. Invoke-OERStructure hands it every roleAssignments[] entry (-Item) before the
            first one is dispatched, and it reads each entry's scope, role and principal to resolve
            the scope once and to label the entry. Its parameter is -Item, not -Declared or
            -Document, so the tell named under SCOPE MAINTENANCE below would not have found it either.
          - source/Private/Get-OERAccessReviewTargetMismatch.ps1 -- the access review target check
            (BL-127). Sync-OERStructureAccessReview.ps1 hands it one accessReviews[] entry (-Declared)
            before it updates a review found by display name, and it asks whether the entry declares
            accessPackage and assignmentPolicy -- the declared-value question itself -- before it
            compares them with the live review's package and policy. Its name does not end in *Change
            (it refuses a target, it does not diff), so it is named individually here.

        Resolve-OERAssignmentPolicyChange.ps1 is the ONE Resolve-OER*Change helper deliberately left
        out, and the reason is structural rather than a judgement call: it takes -Desired (a BUILT
        projection, already through Build-OERPolicyParts) and -DeclaredFields (a [string[]] the
        caller already computed), never a raw document node, so the declared-value rule has nothing
        to govern there. Checking a parameter named -Declared holding a [PSCustomObject] is the
        distinguishing test, not the file's name.

        THIS SCOPE PARAGRAPH HAS BEEN WRONG TWICE, and both times the wrongness was a UNIVERSAL
        claim about the tree that a narrower list could not support. Recorded rather than quietly
        corrected, since a scope justification that is false is worse than none:
          1. The first version claimed "only the Sync-OERStructure* handlers walk apply-document
             nodes at all" and enumerated out-of-scope sites without naming
             Resolve-OERGroupEligibilityChange.ps1 or Read-OERStructureDocument.ps1. The
             whole-branch review of this sprint caught it.
          2. The second version opened "SCOPE is every file that walks an APPLY-DOCUMENT node" while
             covering only two of the five such helpers -- and its own next sentence named two of the
             three it had left out. The scoped re-review caught it, and mutation-proved the hole:
             three bare chains planted in Resolve-OERAccessReviewChange.ps1 left this gate at
             25 passed / 0 failed.
        Hence the present wording. This paragraph now states what the LIST is; it makes no claim
        about files not on it.

        The remaining PSObject.Properties.Name call sites module-wide -- schema validation in
        Test-OERStructureSchema.ps1, the inventory projection (the groups section in
        Get-OERInventoryGroup.ps1, the other sections in Get-OERInventory.ps1) and
        Export-OERInventory.ps1, Invoke-OERStructure.ps1's own document-shape checks, and the two
        predicate helpers' own bodies -- inspect a document being READ from Graph or validated
        OFFLINE, neither of which is the "declared vs. explicit null" apply-time question this rule
        governs, so they are correctly out of scope rather than exempted one by one. Measured before
        each widening (Constraint: measure, do not reason). Round 2: the chain predicate found
        exactly two sites across the two files added then, both un-migrated declared-value reads,
        neither a legitimate non-declared-rule use. Round 3: it found ZERO across the three
        Resolve-OER*Change files added then -- the only textual "PSObject.Properties" in any of them
        is a COMMENT in Resolve-OERAccessReviewChange.ps1 saying the live settings are a raw Graph
        dictionary with no PSObject.Properties to enumerate, and a comment is a token the parser
        discards before this walk sees the tree. So neither widening needed an allowlist entry.

        SCOPE MAINTENANCE. A new private helper handed an apply-document node -- a -Declared or
        -Document [PSCustomObject] parameter is the tell -- belongs in
        $script:declaredValueDocumentConsumerNames below AND in the named-file control's $Expected
        list. Both are named-FILE lists, not counts, so a file that disappears from the scan is named
        in the failure rather than merely changing a number. What neither can see is a file that
        should be on the list and never was: that is the hole both earlier versions of this paragraph
        fell into, and the only guard against it is reading this note before adding a helper.

        DETECTION SHAPE (fix round 1, finding S1). The first version of this gate keyed detection on
        the -contains-family OPERATOR: it walked BinaryExpressionAst nodes and checked whether the
        LEFT operand was the chain. That missed the intermediate-variable form entirely --

            $Props = $Item.PSObject.Properties.Name
            ...
            if ($Props -contains 'foo') { ... }

        -- because the chain there feeds an AssignmentStatementAst, never a -contains
        BinaryExpressionAst, so the old walk never visited it. Verified live: injecting that exact
        shape left the gate green. Fixed by flagging the CHAIN ITSELF, independent of what consumes
        it: every MemberExpressionAst in a handler file that Get-OERPropertiesNameChainRoot resolves
        is a candidate violation, whether its parent is a comparison, an assignment, a pipeline
        element, or anything else. Test-OERDeclaredProperty's own help states the rule is about
        READING a node's property names for the declared/absent/null question, not about the
        specific operator later applied to what was read -- so the read itself is what this gate now
        flags. Measured before adopting the broad form (Constraint: measure before committing to it,
        do not adopt by reasoning): the SAME chain predicate already used for the module-wide count
        below, restricted to just the seven handler files, finds exactly the one known site --
        Sync-OERStructureGroup.ps1's $PimResult check -- and nothing else. No legitimate handler use
        of the chain for a different purpose (e.g. enumerating property VALUES rather than testing
        for a NAME) exists in the tree today, so broadening introduces no new legitimate site that
        would need its own allowlist entry.

        ALLOWLIST KEY (fix round 1, finding S2). The first version keyed the allowlist
        '<FileName>:<VariableOrContext>' only. That swallows a FUTURE second, unrelated violation
        that happens to reuse the same variable name in the same file for a genuine apply-document
        read -- e.g. a later '$PimResult.PSObject.Properties.Name -contains ''SomeOtherProperty''' on
        a $PimResult that, in a different code path, legitimately holds a document node. Confirmed
        live. Fixed by keying '<FileName>:<VariableOrContext>:<PropertyLiteral>' instead, where
        PropertyLiteral is extracted structurally (see Get-OERContainsLiteral below) only when the
        chain is the immediate LEFT operand of a -contains-family comparison against a literal
        string on the right -- exactly the shape of the one real exemption. A chain used any other
        way (assigned to a variable, compared to a non-literal, etc.) yields no literal, so it can
        NEVER match an allowlist entry and is always reported -- this is deliberately conservative:
        the intermediate-variable shape that triggered S1 is caught by BOTH fixes at once, since it
        is flagged by the broadened detection and is structurally ineligible for exemption by the
        narrowed key.

        KNOWN RESIDUAL LIMITS, stated honestly rather than left implicit:
        1. INDEX / COMPUTED MEMBER SYNTAX. The chain predicate only recognises literal dotted member
           access ('.PSObject.Properties.Name'). A rewrite as '.PSObject.Properties[''Name'']' (index
           syntax) or through a computed member name builds a different AST node shape entirely and
           evades this gate exactly as it did before this fix round. Verified today that no such
           shape exists anywhere in source/ -- a property of the current source, not a guarantee this
           gate enforces going forward.
        2. NO DATA-FLOW TRACING. The gate flags the CHAIN's own read site (an assignment target, a
           comparison, whatever), but does not trace an intermediate variable forward to find out
           what it is later compared against. A violation naming an assignment therefore shows only
           the read itself, not the downstream test -- which is enough to require a human look (that
           read has no allowlist entry and cannot get one without being rewritten into the direct
           comparison shape), but means the ONE real exemption site would stop matching the allowlist
           and start failing this gate if it were ever refactored to introduce a variable in between,
           even though the check itself would still be legitimate. That failure is the safe direction
           (loud, not silent) and the fix is to keep -- or restore -- the direct chain-into-comparison
           shape at that one site, not to weaken this gate.
        3. THREE FURTHER SPELLINGS OF THE SAME QUESTION (added fix round 2, from the whole-branch
           review's independent probe of this gate's own predicates). The chain predicate keys on the
           exact 'PSObject' -> 'Properties' -> 'Name' member sequence, so these idiomatic PowerShell
           equivalents are NOT detected:
             a. $Item.PSObject.Members.Name -contains 'foo'      (Members, not Properties)
             b. $Item | Get-Member -Name 'foo'                   (a command, not a member chain)
             c. $Item.PSObject.Properties | Where-Object Name -eq 'foo'   (chain stops at Properties)
           Verified during that probe that none exists in source/ today: the only
           PSObject.Properties-without-.Name use in a scanned file enumerates property VALUES
           (Sync-OERStructureGroup.ps1's naming-token walk), and no scanned file calls Get-Member at
           all. Documented rather than closed -- a deliberate call, on the same reasoning as limit 1:
           this block's value is that it stays honest about what the gate does not see, and chasing
           every spelling would trade that honesty for a predicate no one can audit. Anyone adding
           one of these shapes to an apply-document walker is bypassing a rule they had to read this
           comment to bypass.

        CURRENT MEASUREMENTS, re-taken with this gate's own counter on every round rather than
        carried forward (fix round 3 found the previous figure had gone stale in this very block --
        the one that says "measure, do not reason"). Sprint 6 step 2 added
        Resolve-OERDeclaredApprover.ps1 to the scanned set (a seventh document consumer), moving the
        scanned-file count from 13 to 14; it introduces no PSObject.Properties.Name chain of its own
        (it calls Test-OERDeclaredProperty throughout), so the chain-predicate figures below are
        unchanged by its addition. The directory-role policy section then added
        Sync-OERStructureDirectoryRoleManagementPolicy.ps1.
        It is an eighth Sync-OERStructure* handler, selected by the glob, moving the scanned-file
        count from 14 to 15; it too carries no chain (every declared-value question it asks goes
        through Resolve-OERDeclaredApprover and Resolve-OERRoleManagementPolicyChange), so the chain
        figures were unchanged by it either. Sprint 6 step 4 task 6 then added
        Resolve-OERDirectoryRoleAssignmentChange.ps1 -- an eighth document consumer and a fifth
        Resolve-OER*Change helper, moving the scanned-file count from 15 to 16 -- and
        Select-OERManagedDirectoryRoleAssignment.ps1, a private filter that takes -Assignment, not
        -Declared, so it is not a document consumer and does not join the scanned set at all. Neither
        file reads PSObject.Properties.Name (the change helper calls Test-OERDeclaredProperty
        throughout, mirroring Resolve-OERGroupEligibilityChange.ps1; the filter reads plain projection
        properties, never a document node), so the chain-predicate figures below are unchanged by
        task 6's addition too. Sprint 6 step 4 task 7 then added
        Sync-OERStructureDirectoryRoleAssignment.ps1, a ninth Sync-OERStructure* handler, selected by the
        glob, moving the scanned-file count from 16 to 17; it carries no chain either (every declared-value
        question it asks goes through Test-OERDeclaredProperty, and the window through
        Resolve-OERDirectoryRoleAssignmentChange), so the chain figures are unchanged by it. Re-measured
        with this gate's own counters on 2026-09-29 (a standalone script replicating this gate's exact
        scan -- same file enumeration, same three-link chain predicate, same handler-path set -- run
        against the tree after task 7's handler landed):
          - scanned files: 17 (the 9 Sync-OERStructure* handlers + the 8 named document consumers).
          - source/**/*.ps1: 241 files (240 after task 6 -- whose two new private files,
            Select-OERManagedDirectoryRoleAssignment.ps1 and Resolve-OERDirectoryRoleAssignmentChange.ps1,
            closed a 14-file rise from the stale 226 of 2026-09-28 that sprint 6 step 4 tasks 1-5 had
            begun -- and task 7's handler made it 241).
          - chain predicate, module-wide: 25 (unchanged from 2026-09-28 -- none of the three new files
            contains the chain).
          - of those, in-scope: exactly ONE -- the $PimResult check in Sync-OERStructureGroup.ps1
            that $script:declaredValueAllowlist documents below, keyed with its literal ('Applied').
        Sprint 8 step 1 then added Resolve-OERStructureRoleAssignmentScope.ps1, a ninth document
        consumer (the roleAssignments scope pre-pass), moving the scanned-file count from 17 to 18.
        It carries no chain: it reads only the entries' scope, role and principal values. Re-measured
        on 2026-10-04 with a standalone script replicating this gate's exact scan (same file
        enumeration, same three-link chain predicate, same handler-path set), first against fa7f274
        and then against the tree with that step's three new private files
        (ConvertTo-OERCanonicalScope.ps1, ConvertTo-OERScopeSplat.ps1 and the pre-pass):
          - scanned files: 18 (the 9 Sync-OERStructure* handlers + the 9 named document consumers).
          - source/**/*.ps1: 252 files (249 at fa7f274 -- the 241 above had gone stale by then --
            plus the three new files).
          - chain predicate, module-wide: 26, the same at fa7f274 and after the three new files, none
            of which contains the chain. The rise from 25 predates this step: it happened between
            2026-09-29 and fa7f274, where the only commits whose diffs touch the chain's text are #12
            and #13.
          - of those, in-scope: still exactly ONE, the $PimResult check above.
        Sprint 11 step 2 then added Get-OERAccessReviewTargetMismatch.ps1, a tenth document consumer
        (the access review target check), moving the scanned-file count from 18 to 19. It carries no
        chain: it asks the declared-value question through Test-OERDeclaredProperty. Re-measured on
        2026-10-13 with a parse-only script replicating this gate's file selection and three-link
        chain predicate:
          - scanned files: 19 (the 9 Sync-OERStructure* handlers + the 10 named document consumers).
          - source/**/*.ps1: 290 files (the 252 above had gone stale by then).
          - chain predicate, module-wide: 29. None of the rise from 26 is in this step's files
            (Get-OERAccessReviewTargetMismatch.ps1, Resolve-OERAssignmentPolicyId.ps1 and the edited
            Sync-OERStructureAccessReview.ps1 and Resolve-OERAccessReviewScopeTarget.ps1 hold no chain).
          - of those, in-scope: still exactly ONE, the $PimResult check above.

        HOW THE MODULE-WIDE NUMBER MOVED, since a bare figure invites the next reader to trust it:
        it was 27 before fix round 2, and 25 after -- NOT because the scan changed (the module-wide
        count walks every MemberExpressionAst in source/ regardless of consumer and regardless of
        scope, so neither broadening the DETECTION shape nor widening the SCOPE moves it), but
        because round 2 MIGRATED two chains out of existence in Resolve-OERGroupEligibilityChange.ps1
        and Read-OERStructureDocument.ps1. Round 3 widened the scope by three more files and moved it
        by zero, exactly as the invariant above predicts: those three carry no chain at all. In-scope
        counts along the way: 3 before round 2's migration (the $PimResult check plus the two sites
        the widened scope exposed), 1 after; round 3 left it at 1.

        WHY THE FLOOR BELOW IS "> 20" AND NOT "> 24". Before the Tasks 2/3/5/6 migration the
        handler-scoped count was 26; the migration is what makes any handler-scoped number unusable
        as this gate's non-vacuity floor -- a threshold checked against the post-migration in-scope
        "1" cannot tell a working scan from a predicate that stopped firing, since both numbers are
        small. The module-wide count is the usable one, and the floor is deliberately kept loose so
        an unrelated refactor does not redden a gate that is working. The margin is now 9 (29 against
        a floor of 20, measured 2026-10-13) and SHRINKS with every future migration, which is the intended direction:
        when it does redden, that is the loud, safe failure -- re-measure with this gate's own
        counter, update the four figures above, and re-place the floor deliberately. Do not lower
        the floor to make a red build pass without doing that.

        This is its own parse pass rather than folded into Pass 1's shared walk, matching Pass 6's own
        stated reason above: a mistake here cannot perturb the six existing gates' proven reachability
        closure or catch-clause scan.
        =====================================================================================
    #>
    <#
        The ten apply-document consumers outside the Sync-OERStructure* glob (see SCOPE above).
        Named one by one on purpose: a second glob -- 'Resolve-OER*Change.ps1', say -- would be
        another implicit claim about which files walk document nodes, and it would be wrong, since
        Resolve-OERAssignmentPolicyChange.ps1 matches that shape and takes no document node at all.
        It was exactly such an implicit claim that let these files go unscanned through two rounds.
        Sprint 6 step 2 added Resolve-OERDeclaredApprover.ps1, which reads a declared approvers block
        before the approval diffs. Sprint 6 step 4 task 6 added
        Resolve-OERDirectoryRoleAssignmentChange.ps1, which reads a declared directoryRoleAssignments[]
        entry's durationDays before the Sync-OERStructureDirectoryRoleAssignment.ps1 handler diffs it
        against the live schedule. Sprint 8 step 1 added Resolve-OERStructureRoleAssignmentScope.ps1,
        the roleAssignments scope pre-pass, which reads every declared roleAssignments[] entry's
        scope, role and principal before the engine dispatches the first one. Sprint 11 step 2 added
        Get-OERAccessReviewTargetMismatch.ps1, which reads a declared accessReviews[] entry's
        accessPackage and assignmentPolicy before the access review handler updates a review it found
        by display name.
    #>
    $script:declaredValueDocumentConsumerNames = @(
        'Get-OERAccessReviewTargetMismatch.ps1'
        'Get-OEROmittedPruneCollection.ps1'
        'Read-OERStructureDocument.ps1'
        'Resolve-OERAccessReviewChange.ps1'
        'Resolve-OERDeclaredApprover.ps1'
        'Resolve-OERDirectoryRoleAssignmentChange.ps1'
        'Resolve-OERGroupEligibilityChange.ps1'
        'Resolve-OERGroupPimPolicyChange.ps1'
        'Resolve-OERRoleManagementPolicyChange.ps1'
        'Resolve-OERStructureRoleAssignmentScope.ps1'
    )
    $script:declaredValueHandlerFiles = @($script:cmdletRefFiles | Where-Object {
            ($_.RelativePath -match '^source[\\/]Private[\\/]Sync-OERStructure[^\\/]*\.ps1$') -or
            (($_.RelativePath -match '^source[\\/]Private[\\/]') -and
                ($script:declaredValueDocumentConsumerNames -contains [System.IO.Path]::GetFileName($_.RelativePath)))
        })
    $script:declaredValueHandlerPaths = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]@($script:declaredValueHandlerFiles | ForEach-Object { $_.RelativePath -replace '/', '\' }),
        [System.StringComparer]::OrdinalIgnoreCase)

    <#
        The chain predicate, expressed against the AST rather than a text pattern. Matches
        "<expr>.PSObject.Properties.Name" -- three MemberExpressionAst links, each a NON-STATIC member
        access (Static is $false; a static member access such as [Foo]::Bar builds the same node type
        with Static set, and PSObject/Properties/Name is never one) whose Member is a plain string
        literal 'PSObject', 'Properties' and 'Name' in that order, inside out. Returns the ROOT
        expression (the AST node for <expr>) rather than a bare boolean, so a caller can render it as
        the allowlist anchor text -- e.g. the VariableExpressionAst for $PimResult -- instead of losing
        that context.
    #>
    function Test-OERPropertiesNameMember {
        param($Member, [string]$Expected)
        return ($Member -is [System.Management.Automation.Language.StringConstantExpressionAst]) -and
            ($Member.Value -eq $Expected)
    }

    function Get-OERPropertiesNameChainRoot {
        param($MemberExpr)

        if ($MemberExpr -isnot [System.Management.Automation.Language.MemberExpressionAst]) { return $null }
        if ($MemberExpr.Static) { return $null }
        if (-not (Test-OERPropertiesNameMember -Member $MemberExpr.Member -Expected 'Name')) { return $null }

        $Mid = $MemberExpr.Expression
        if ($Mid -isnot [System.Management.Automation.Language.MemberExpressionAst]) { return $null }
        if ($Mid.Static) { return $null }
        if (-not (Test-OERPropertiesNameMember -Member $Mid.Member -Expected 'Properties')) { return $null }

        $Inner = $Mid.Expression
        if ($Inner -isnot [System.Management.Automation.Language.MemberExpressionAst]) { return $null }
        if ($Inner.Static) { return $null }
        if (-not (Test-OERPropertiesNameMember -Member $Inner.Member -Expected 'PSObject')) { return $null }

        return $Inner.Expression
    }

    <#
        Fix round 1, finding S2. Extracts the property-name literal a chain node is tested against,
        so the allowlist key can name it specifically instead of exempting every use of the same
        variable. Returns $null (no literal, hence no possible allowlist match -- see the DETECTION
        SHAPE note above) unless the chain node is the exact, immediate LEFT operand of a
        -contains-family comparison whose RIGHT operand is a literal string. Reference equality
        (not -eq) on Parent.Left: two structurally-identical-looking chains are still different AST
        node instances, and only the SAME instance FindAll already visited should ever match here.
    #>
    function Get-OERContainsLiteral {
        param($ChainNode)

        $Parent = $ChainNode.Parent
        if ($Parent -isnot [System.Management.Automation.Language.BinaryExpressionAst]) { return $null }
        if (-not [System.Object]::ReferenceEquals($Parent.Left, $ChainNode)) { return $null }
        if ($Parent.Operator -notin @(
                [System.Management.Automation.Language.TokenKind]::Icontains,
                [System.Management.Automation.Language.TokenKind]::Inotcontains,
                [System.Management.Automation.Language.TokenKind]::Ccontains,
                [System.Management.Automation.Language.TokenKind]::Cnotcontains)) { return $null }

        $Right = $Parent.Right
        if ($Right -is [System.Management.Automation.Language.StringConstantExpressionAst] -or
            $Right -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) {
            return $Right.Value
        }
        return $null
    }

    <#
        The allowlist. Keyed '<FileName>:<VariableOrContext>:<PropertyLiteral>' (fix round 1, finding
        S2 -- the property literal joined the key so a future site cannot hide behind a reused
        variable name), never a bare line number -- line numbers rot on the next unrelated edit to
        the same file, the same reasoning $script:scrubExemptions and $script:cloudHostExemptions
        above are keyed against. Every entry must carry a written reason (spec pre-decision for issue
        #70: a blanket exemption is not acceptable). Proven load-bearing rather than decorative by
        mutation -- see task-8-report.md: removing this single entry reddens the assertion below on
        exactly the site it names, and a second, differently-keyed $PimResult site reddens too rather
        than being silently covered by this one.
    #>
    $script:declaredValueAllowlist = @{
        'Sync-OERStructureGroup.ps1:$PimResult:Applied' = 'reads the RESULT object returned by Set-OERGroupPimPolicy (a transport response), not an apply-document node -- Test-OERDeclaredProperty''s own help states the predicate is for apply-document nodes, so the declared-value rule does not govern this check'
    }

    $script:declaredValuePropsNameChainCount = 0
    $script:declaredValueViolations = @()
    $script:declaredValueParseFailures = @()

    foreach ($File in $script:cmdletRefFiles) {
        $RelativePath = ($File.RelativePath -replace '/', '\')

        $FileTokens = $null
        $FileErrors = $null
        $FileAst = [System.Management.Automation.Language.Parser]::ParseInput(
            $File.Text, $File.Path, [ref]$FileTokens, [ref]$FileErrors)

        if ($FileErrors.Count -gt 0) {
            # Already reported by Pass 1's own "parses every scanned source file" assertion; recorded
            # here too so THIS gate's non-vacuity counts are never silently thinned by a file that
            # dropped out for the same reason -- matches the Sovereign cloud endpoint hygiene
            # Describe's own $script:sovereignParseFailures pattern above.
            $script:declaredValueParseFailures += $RelativePath
            continue
        }

        $IsHandlerFile = $script:declaredValueHandlerPaths.Contains($RelativePath)
        # From the NATIVE RelativePath, not the '\'-normalized $RelativePath: '\' is not a directory
        # separator on Linux or macOS, where GetFileName of the normalized string is the whole path.
        $FileBaseName = [System.IO.Path]::GetFileName($File.RelativePath)

        $MemberNodes = $FileAst.FindAll({
                $args[0] -is [System.Management.Automation.Language.MemberExpressionAst]
            }, $true)
        foreach ($MemberNode in $MemberNodes) {
            $ChainRoot = Get-OERPropertiesNameChainRoot -MemberExpr $MemberNode
            if ($null -eq $ChainRoot) { continue }

            $script:declaredValuePropsNameChainCount++
            if (-not $IsHandlerFile) { continue }

            <#
                Fix round 1: no operator filter here at all -- every resolved chain in a handler file
                is a candidate violation regardless of what consumes it (see DETECTION SHAPE above).
                A literal is looked up ONLY to check the allowlist; its absence does not exempt
                anything, it just means no allowlist entry can possibly match.
            #>
            $PropertyLiteral = Get-OERContainsLiteral -ChainNode $MemberNode
            $IsAllowlisted = $false
            if ($null -ne $PropertyLiteral) {
                $AllowlistKey = '{0}:{1}:{2}' -f $FileBaseName, $ChainRoot.Extent.Text.Trim(), $PropertyLiteral
                $IsAllowlisted = $script:declaredValueAllowlist.ContainsKey($AllowlistKey)
            }
            if ($IsAllowlisted) { continue }

            $script:declaredValueViolations += '{0}:{1} -- {2}' -f
                $RelativePath, $MemberNode.Extent.StartLineNumber, $MemberNode.Parent.Extent.Text.Trim()
        }
    }

    <#
        =====================================================================================
        Pass 8: Az-context hygiene. The module acquires an ARM bearer token through AzAuth and
        sends it itself (Invoke-OERArmRequest); it deliberately never calls Connect-AzAccount or
        Set-AzContext, so it never establishes an Az PowerShell context. That property is the
        premise Az.Resources was removed from the manifest on (PR #2, 2026-09-21), and it is what
        source/Public/Connect-OER.ps1's help now promises a caller.

        Until now the property was proven only by MOCK-BASED tests -- the
        'Should -Invoke ... Connect-AzAccount -Times 0' assertion in
        tests/Unit/Private/Initialize-OERAuth.Tests.ps1. Those assertions are sound, but they are
        load-bearing on something they do not control: Pester's Mock resolves the command it is
        given and throws when it cannot, so they only run while Az.Accounts is resolved into
        output/RequiredModules. A session that removed Az.Accounts and then deleted the failing
        Mock and its -Times 0 assertion to get back to green would delete the proof, and nothing
        would say so. That gap was flagged on PR #2 and this pass closes it.

        This gate proves the PROPERTY directly and is independent of what is installed: it reads
        the source text and asks the PowerShell parser what is CALLED there. No Az module needs to
        be present for it to run, and no mock can weaken it.

        DETECTION SHAPE. One AST pass over every source/**/*.ps1, collecting every CommandAst and
        rejecting any whose command name matches '-Az' unless it is explicitly allowed. The AST is
        used rather than a text scan for the reason the bearer-scrub gate gives: a parser does not
        see comments or comment-based help, and source/ is full of prose that names
        Connect-AzAccount and Invoke-AzRestMethod precisely to say the module does NOT call them.
        A grep would drown in those; the parser never offers them.

        KNOWN LIMIT, stated rather than papered over. A command name built at run time is invisible
        here: GetCommandName() returns $null for '& $Variable', so a call assembled into a variable
        would not be detected. Measured on this tree, 26 CommandAst nodes have no static name --
        25 whose first element is a VariableExpressionAst ('& $Fail', '& $CollectIds', '& $Describe',
        '& $ValidatePimBlock') and one MemberExpressionAst ('& $Section.Handler' in
        Invoke-OERStructure.ps1). PR #2 verified by hand that every one of them invokes a LOCAL
        SCRIPTBLOCK, never a command name, and that the module contains no Invoke-Expression, no
        [scriptblock]::Create and no string-built command name. If a dynamic dispatch on a real
        command name is ever introduced, this gate cannot see it and the review must.
    #>
    $script:azContextAllowedCommands = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]@(
            # AzAuth's own token surface. Acquiring a token is the whole design; it establishes no
            # context. Get-AzTokenCache and Clear-AzTokenCache are named here for completeness --
            # measured on this tree they appear only in comments, never as a call.
            'Get-AzToken'
            'Get-AzTokenCache'
            'Clear-AzTokenCache'
            # The module's OWN internal helper, defined inside Initialize-OERAuth.ps1. It wraps
            # Get-AzToken; the name merely matches the pattern.
            'Invoke-AzTokenCall'
        ),
        [System.StringComparer]::OrdinalIgnoreCase)

    <#
        NO EXEMPTIONS. There was one, briefly, and its removal is worth recording.

        source/Public/Disconnect-OER.ps1 used to call Disconnect-AzAccount behind a Get-Command
        guard, so this gate was first written with that one call exempted, pinned to the file, plus
        an assertion that the exemption still matched exactly one live site. That assertion is what
        made the exemption self-retiring, and it did its job: when the call was removed (Philip's
        decision, 2026-09-21 -- the module never establishes an Az context, so the call could only
        ever reach the operator's OWN Az session and on-disk token cache) the gate went red asking
        for the exemption to be retired rather than silently leaving that file exempt. It was
        retired in the same pull request, so the exemption never reached main.

        The allowlist below is therefore the whole of it. Do not reintroduce a per-file exemption:
        the module now calls no Az cmdlet at all outside AzAuth's token surface.
    #>

    $script:azContextParsedFileCount = 0
    $script:azContextCommandAstCount = 0
    $script:azContextAzCallCount     = 0
    $script:azContextParseFailures   = @()
    $script:azContextViolations      = @()

    foreach ($File in $script:cmdletRefFiles) {
        $RelativePath = ($File.RelativePath -replace '/', '\')

        $FileTokens = $null
        $FileErrors = $null
        $FileAst = [System.Management.Automation.Language.Parser]::ParseInput(
            $File.Text, $File.Path, [ref]$FileTokens, [ref]$FileErrors)

        if ($FileErrors.Count -gt 0) {
            # Recorded, not skipped silently: a file that stopped parsing would otherwise thin this
            # gate's non-vacuity counts without anything noticing.
            $script:azContextParseFailures += $RelativePath
            continue
        }
        $script:azContextParsedFileCount++

        $CommandNodes = @($FileAst.FindAll({
                    $args[0] -is [System.Management.Automation.Language.CommandAst]
                }, $true))
        $script:azContextCommandAstCount += $CommandNodes.Count

        foreach ($CommandNode in $CommandNodes) {
            $CommandName = $CommandNode.GetCommandName()

            # $null for a dynamically dispatched call -- see KNOWN LIMIT above.
            if ([string]::IsNullOrEmpty($CommandName)) { continue }
            if ($CommandName -notmatch '-Az') { continue }

            $script:azContextAzCallCount++

            if ($script:azContextAllowedCommands.Contains($CommandName)) { continue }

            $script:azContextViolations += '{0}:{1} -- calls {2}: {3}' -f
                $RelativePath, $CommandNode.Extent.StartLineNumber, $CommandName,
                (($CommandNode.Extent.Text -split "`n")[0].Trim())
        }
    }

    <#
        =====================================================================================
        Pass 9: transport gate hygiene (Sprint 8 step 4b round 1, finding F7; round 2, A20). Three
        gates stand in front of the module's two transports, and a gate is worth only what holds it
        in place.

          - The session gate (A18): never a Graph call under a Microsoft Graph SDK session this
            module did not connect. Invoke-GraphSingle asks Get-OERGraphSessionState and throws
            New-OERGraphSessionChangedError.
          - The latch gate (A19): never a Graph or ARM call for a command whose sign-in was refused.
            Both transports read Get-OERSignInRefusal and throw New-OERSignInRefusedError. ARM has
            no session gate, by design: its token is not a Graph SDK session.
          - The supersession gate (A20): never a Graph or ARM call while a command runs whose
            sign-in another command has since replaced. Both transports read
            Get-OERSignInSupersession and throw New-OERSignInSupersededError.

        A gate refuses by throwing, and a throw alone is not a gate. Measured 2026-10-05, a function
        carries on past its OWN throw under -ErrorAction SilentlyContinue or Ignore when no try is
        active up the call stack, so a gate is a throw immediately followed by a return. Every unit
        test of a gate runs inside Pester's own try, where everything propagates and a missing
        return cannot show -- so no unit suite can see a gate that was deleted from one of the three
        Graph send paths, or one that was moved to the wrong side of the bearer token. This pass
        reads the structure of the two wrapper files instead.

        WHAT A GATE IS. Each gate is an if whose first clause body holds a throw of its error
        factory immediately followed by a return. The session gate's condition calls
        Get-OERGraphSessionState. The latch and the supersession gate share one shape, recognised
        by one function (Get-OERAssignedGateStart) given the reader and the error factory, so the
        two cannot drift apart: the reader's result assigned to a variable and an if whose
        condition reads that variable, the gate starting at the assignment -- or an if whose
        condition calls the reader itself, starting at the if. The assignment must be the
        statement DIRECTLY before its if, in the same block (as Get-OERAssignedGateStart reads
        it): with any statement between the two, or the assignment in another block, the if is no
        gate, since a statement there could reassign the variable, or sign in again, before the if
        reads it.

        WHAT A GATED STATEMENT IS. A transport statement is the try whose BODY holds a call that
        reaches the wire: Invoke-MgGraphRequest outside the nested helper Invoke-GraphAttempt (the
        helper is the one direct sender, and is counted on its own), a call of Invoke-GraphAttempt,
        or Invoke-WebRequest in the ARM wrapper. A send in a catch or finally block, or in no try
        at all, is a violation of its own. Each such try must hold exactly the calls the file's
        shape names -- one Invoke-MgGraphRequest and one Invoke-GraphAttempt for Graph, one
        Invoke-WebRequest for ARM -- so a second send cannot hide inside a gated try.

        It is gated when every required gate -- all three for Graph, the latch and the supersession
        gate for ARM -- is among the statements BEFORE it in the very block that holds it, IN
        ORDER: the session gate's if before the latch gate starts, and the latch gate's if before
        the supersession gate starts. That is the order the refusals are reported in (a changed
        session as GraphSessionChanged ahead of a refused sign-in as SignInRefused, and that ahead
        of a replaced one as SignInSuperseded), and a gate out of order is a violation of its own.
        Where one kind of gate stands more than once before the statement, the last one is the one
        judged. There is NO climb into enclosing blocks: a gate in an outer block does not cover a
        request that runs after a sign-in or a sleep placed between the two, so a gate hoisted
        above an enclosing if, or above the retry loop, is refused. From the earliest required
        gate's start to the transport statement no statement may call Initialize-OERAuth or
        Start-Sleep -- between two of the gates included -- and inside the transport statement no
        such call may stand ahead of ANY of its requests, each judged at its own position.

        POSITION IS READ FROM THE TREE, never from a line number: a return added after an unrelated
        throw elsewhere in these files moves every line below it and changes nothing here.

        THE COUNTS ARE EXACT. Three Graph transport statements (the attempt loop, the claims retry
        and the token refresh retry) and one ARM statement. A fourth statement that is gated still
        reddens the gate, so a new send path is a deliberate edit of the expected number; one that
        is ungated reddens the gate on its own.

        THE ARM BEARER MARKERS. Invoke-ArmCall materializes the cached token with
        `$Plain = ...ArmToken...Password`. Every `$Plain =` assignment (bar the `$Plain = $null`
        that clears it), every `.ArmToken` member read and every `['ArmToken']` or `["ArmToken"]`
        index read in that function is a marker, and each must start after the LAST gate -- the
        supersession gate's if -- ends: a token materialized between the latch and the
        supersession gate is the plaintext token of a command that gate may yet refuse.

        WHO MAY CALL WHAT. Each command in $script:transportGateOwners has a SET of owner files: it
        may be called in no other file under source/, and every owner listed must really call it,
        so a stale owner is a failure, not a pass, and the list cannot outgrow the code.
        Get-MgContext is read only by the session fingerprint. Lock-OERSignIn, Unlock-OERSignIn and
        Register-OERSignInIdentity are called only by Initialize-OERAuth: a second Register site
        can stamp an identity on a command that never signed in, or whose sign-in was refused, or
        stamp a command again with the identity a later sign-in switched the state to, so that
        command is never seen as superseded. Get-OERSignInRefusal and Get-OERSignInSupersession, the readers the gates consult, are
        called only by the two wrappers: a reader anywhere else is a gate no static check places.
        Get-OERSignInRefusal has one more owner, Initialize-OERAuth (BL-74): it reads the latch once,
        before it latches its caller, to refuse a SIGN-IN under a latched outer command, and refuses
        no request -- the transports' latch gates still do that, and this pass still places them -- so
        the reason the rule exists does not apply to it. Get-OERSignInSupersession has the same one
        more owner (BL-91): Initialize-OERAuth reads the supersession once, directly after its BL-74
        check and before it latches its caller, with -OutsideCaller, to refuse a SIGN-IN under a
        superseded outer command, and refuses no request -- the transports' supersession gates still do
        that, and this pass still places them.
        Get-OERSignInIdentity is called only by Register-OERSignInIdentity, which stores it,
        Get-OERSignInSupersession, which compares it, and Checkpoint-OERSignIn, which takes a
        command's snapshot of it and compares that snapshot with the identity the state carries
        now (BL-76, BL-81): building the snapshot's value through the same function is what keeps
        its terms identical to the remembered ones, and a second identity builder there is exactly
        the drift this rule exists to stop. Checkpoint-OERSignIn's own callers get no row: the
        snapshot is a value a command keeps in its own variable, never a gate in front of a
        request. Invoke-MgGraphRequest and Invoke-WebRequest are called only by their wrapper.
        Invoke-RestMethod, which sends the module's one network call outside the two transports and
        its one deliberately unauthenticated call (the tenant lookup of a tenant named by domain), is
        called only by Resolve-OERTenantDomain, and Resolve-OERTenantDomain only by
        Initialize-OERAuth, which compares the tenant ID it returns with the tenant each token was
        issued for. The lookup carries no credential of any kind: a second sender could add one, or
        send a secret to a request that needs none, so the call's own parameters are held as well.
        Set-OERSessionUncertain, the single owner of the session-uncertain marker (A10, BL-89), is
        called only by Initialize-OERAuth, which sets the marker at every entry past its BL-74 and BL-91 checks and
        puts it back or clears it at its two success ends, Connect-OER, which sets it first thing, and
        Disconnect-OER, which clears it: a fourth caller could clear the marker for a session whose last
        sign-in was refused, and a command that names no tenant would then act on the previous tenant.
        The marker's variable, $script:_OERSessionUncertain, is read and written in no file but the
        helper's own.
        Get-OERDocumentTenantMismatch, the single owner of the comparison of a document's tenantId
        (BL-88, A14), is called only by Invoke-OERStructure, so a second apply path cannot compare -- or
        skip comparing -- on rules of its own.
        Get-OERSubscriptionHomeTenant, the single owner of whether a subscription belongs to the tenant
        the session's Microsoft Graph token was issued for (BL-150, A19), is called only by
        Resolve-OERInventoryScopeTree, which keeps another tenant's subscriptions out of the export's
        Azure walk, Invoke-OERStructure, which refuses a role assignment or role management policy at
        a scope in one, and Get-OERInventory, which reads neither at a -Scope or -Subscription in one
        (A20, BL-152); a fourth caller would decide on rules of its own which tenant's subscription it
        may read or write in.
        Every row of $script:transportGateOwners is enforced by the It that reads the table as a whole
        (BL-101): for each row, no caller outside its owners and every owner really calling it, with
        exactly the sixteen commands that It lists (a row added or removed edits that list in the
        same change), one row per command, and a call found for every row's command. So a
        row added without an It of its own is enforced all the same -- before BL-101 such a row was
        inert, since each row was asserted only by its own It. The per-row Its below still assert
        their own row and carry that row's reason: a new row still gets one, for its explanation, but
        no longer needs one to be enforced.

        WHO MAY NAME THE RECLAIM (Sprint 9 step 3, final review I2, Ruling F2). -ReclaimGraphSession
        is the one way past the session gate's refusal in Initialize-OERAuth (A18) and past the
        session-uncertain refusal (A10), and the one key that clears the marker without a tenant. No
        command is called to pass it, so it is held as a NAME: ReclaimGraphSession appears under source/
        only in Connect-OER.ps1, which passes it, and Initialize-OERAuth.ps1, which declares and reads
        it, and both must really name it. A parameter of that name on any command, a prefix of it on an
        Initialize-OERAuth call (PowerShell binds -R to it), a variable or parameter declaration in any
        scope, and a string constant or expandable string holding it -- a member name, a hashtable key,
        an index -- each count; comments do not, since the AST never sees them. A shorter prefix of it
        written as a key of a hashtable splatted into an Initialize-OERAuth call counts too (BL-93), since
        a splat binds an abbreviated key as the command line binds an abbreviated parameter: a key the
        call's own function writes into the splat variable by a literal ($P = @{ Recl = $true }, or +=),
        a member or index assignment, or .Add (Find-OERSplatKeyWrite). And since Connect-OER passes the
        switch on its own, no file under source/ may call Connect-OER at all (BL-93): a call of it is a
        second reclaim caller that no name scan sees.

        WHO MAY FORWARD A TENANT (BL-96). An internal call passes -TenantId on to a command that signs in
        only when it is set -- if ($TenantId) { $AuthParams.TenantId = $TenantId } -- never an empty
        value: Initialize-OERAuth reads an empty -TenantId as no tenant named and acts on the current
        session's tenant, and every public -TenantId but Connect-OER's carries [ValidateNotNullOrEmpty()],
        which stops the cmdlet at binding. The commands that sign in ($script:signInCommands) are
        Initialize-OERAuth and every module function that calls it, directly (by a name that resolves to
        it) or through the call edges of Pass 2, found by a boolean fixed point as transportReach is. A
        site is a parameter whose name is a prefix of TenantId (-TenantId, -Tenant, -TenantId:$X) on a
        call of one of them, and a TenantId key, in any letter case, that the call's own function writes
        into a variable it splats into one, in the four shapes Find-OERSplatKeyWrite reads. A positional
        argument written on a call of Initialize-OERAuth is a site too, and always a violation: -TenantId
        is Initialize-OERAuth's first parameter, so it binds by position 0, and the value is never judged.
        A value that follows a parameter is that parameter's, unless the parameter's name is a prefix of
        one of Initialize-OERAuth's switches, which take none ($script:signInSwitchParameters: the
        switches its param block declares, and -Verbose and -Debug, which its [CmdletBinding()] adds),
        or is vb or db, their aliases (final review F1: Initialize-OERAuth -Verbose $TenantId binds
        $TenantId to -TenantId by position). A site is
        guarded when its value is a non-empty string literal, or a variable and the site lies in the body
        of an if or elseif clause -- never an else -- whose condition is that variable alone, at any
        depth. Any other site is a violation, unless an entry of $script:tenantForwardExemptions names it
        by its file, its splat variable and the exact text of its value: Connect-OER's own call, the
        documented exception, and the three transport refreshes, which renew the session's own sign-in
        with the state's tenant label. Each entry must match exactly one site, so an entry cannot unguard
        another site of its file, and one that matches none is stale.

        THE MARKER IS SET WHERE THE LATCH IS SET, AND PUT BACK WHERE IT IS RELEASED. In
        Initialize-OERAuth exactly three Set-OERSessionUncertain calls stand, each a statement of its own
        (an assignment counts): one directly after the Lock-OERSignIn statement, and one directly after
        each Register-OERSignInIdentity statement, in the same block. Set before the BL-74 check, the
        BL-74 refusal would mark the session for a command that never signed in; set later than
        directly after the latch, a refusal between the two would leave the session marked certain; and
        a success end that does not put the marker back leaves it as the entry set it.

        THE IDENTITY IS REMEMBERED WHERE THE LATCH IS RELEASED. In Initialize-OERAuth every
        Register-OERSignInIdentity call is the statement directly after an Unlock-OERSignIn call in
        the same block, each call standing alone as its statement and both passing -Invocation as
        the same variable, and the two are called equally often -- so a Register without its
        Unlock, or an Unlock without its Register, is a violation. A success end that releases the
        latch without remembering the identity leaves that command's later requests unchecked by
        the supersession gate, silently: the unit suites mock Initialize-OERAuth, and only its own
        tests would notice. Strict on purpose: a Register made conditional, piped, assigned or
        handed its invocation positionally is refused, not judged.

        WHERE A SIGN-IN IS CALLED (final review of round 1, F1). Lock-OERSignIn latches the frame
        that called Initialize-OERAuth -- the command's own frame only while the call stands in the
        command's own function. Measured: a `& { }` script block carries an invocation of its own,
        so a call moved into one, or into a nested function, latches a frame that ends at once and
        leaves the command free to send after a refused sign-in, with every unit test still green
        (they mock Initialize-OERAuth). So every Initialize-OERAuth call under source/ must have
        the file's own top-level function as its nearest enclosing function -- in the Graph
        wrapper Invoke-GraphSingle, and in the ARM wrapper Invoke-ArmCallWithRefresh, the two
        transport refreshes -- and no script block expression may stand between the call and that
        function. A foreach, if or try statement block is part of the function; a `{ ... }` passed
        to &, ., ForEach-Object, Where-Object, Invoke-Command or anything else is not. That is
        stricter than the engine (a ForEach-Object script block inside a function was measured to
        carry the function's own invocation) on purpose: one structural rule, no list of which
        script blocks happen to be safe. Comments and help text are not code and the AST never
        sees them, so Initialize-OERAuth.ps1's own .EXAMPLE lines are not call sites.

        KNOWN LIMITS, stated rather than implied. The gate proves the SHAPE of a gate, not that its
        condition can be true: that is the unit suites' job, and so is the proof that
        Get-OERSignInSupersession walks every frame of the call stack. The pairing rule proves
        where Register-OERSignInIdentity stands, not what it stores, and removing BOTH calls of one
        success end leaves the remaining pair matched: the exact count of two pairs is what catches
        that, so a new success end is a deliberate edit of that number. A command name built at run
        time (a call through a variable) is invisible to GetCommandName(), the same limit the Az
        context gate records. The ownership scan resolves a module-qualified name, the three
        Invoke-WebRequest aliases and the Invoke-RestMethod alias irm, and nothing else -- through
        Resolve-OERTransportCommandName, which the bearer-scrub gate's transport detection shares. A
        bearer read spelled any other way (`.Item('ArmToken')`, a key held in a variable) is not a
        marker. The reclaim rule cannot see a name or a key built at run time ('Reclaim' +
        'GraphSession'), a key merged into the splat from another variable ($P += $Other), a hashtable
        literal wrapped in a cast or [ordered], a key written into the splat variable outside the
        function that calls Initialize-OERAuth, a key that reaches the splat through parameter binding
        (a parameter named with a prefix of the switch, forwarded with @PSBoundParameters), a shorter
        prefix written as a key in any shape other than the four Find-OERSplatKeyWrite reads -- for
        example through a second variable holding the same hashtable ($Q = $P; $Q.Rec = $true), as a
        hashtable from a command, a parenthesised or sub-expression or a + expression
        ($P = (@{ Rec = $true }), $P = $P + @{ Rec = $true }), with .set_Item() or .Item(...) =, or as
        a parameter default (param($P = @{ Rec = $true })) -- or a call of Connect-OER through a name
        built at run time. The tenant-forward rule judges the variable a guard tests, not what was
        assigned to it: a variable reassigned between the if and the write
        passes, and an exemption names the text of its value, not where that variable got its value
        (the claims step-up's $TenantId). It cannot see a splat built outside the function that calls the
        command (in another function, or handed in as a parameter), a key merged in from another
        variable ($A += $Other), a hashtable literal wrapped in a cast or [ordered], a key or a
        parameter name built at run time, an abbreviated key in a splat (@{ Tenant = $T }; an
        abbreviated parameter is seen), a tenant forwarded with @PSBoundParameters or @args, any
        TenantId key written in a shape other than the four Find-OERSplatKeyWrite reads -- for example
        through a second variable holding the same hashtable ($B = $A; $B.TenantId = $T), as a
        hashtable from a command, a parenthesised or sub-expression or a + expression
        ($A = (@{ TenantId = $T }), $A = $A + @{ TenantId = $T }), with .set_Item() or .Item(...) =,
        or as a parameter default (param($A = @{ TenantId = $T })) -- or a call through a name built
        at run time; and a module function that reaches a sign-in only through a module-qualified call
        of another module function (Omnicit.EntraRBAC\Get-OERGroup) gets no call edge for that call, so
        the fixed point leaves it out of the set. A positional argument is seen on Initialize-OERAuth
        alone, and there only when it is written on the call, not handed over in an array splat: on
        every other command that signs in it can bind -TenantId by position unseen -- by an automatic
        position where a function declares none, and on Get-OERManagementGroup by the Position 1 its
        -TenantId declares. The switch list reads no [Alias()] declared on a switch and no -WhatIf or
        -Confirm, which SupportsShouldProcess would add; Initialize-OERAuth declares neither, and a
        positional argument after either would be read as its value. The guard walk climbs from the
        site to the top of the file, across function and script-block boundaries ("at any depth"), so an
        if ($TenantId) around a nested function or a script block guards a site inside it, though that
        code may run where the test no longer holds.
        =====================================================================================
    #>
    $script:transportGateGraphPath = 'source\Private\Invoke-OERGraphRequest.ps1'
    $script:transportGateArmPath = 'source\Private\Invoke-OERArmRequest.ps1'

    # A set of owner files per command (see WHO MAY CALL WHAT in the Pass 9 comment): the command may
    # be CALLED nowhere else under source/, and every owner listed must really call it. The owner is
    # a file, not a function, so the rule is the same whichever function of that file calls it:
    # Initialize-OERAuth calls Get-OERSignInRefusal once, at its entry (BL-74), Get-OERSignInSupersession
    # once, directly after it (BL-91), Lock-OERSignIn once, directly after that, and Unlock-OERSignIn and Register-OERSignInIdentity at each of its two
    # successful ends.
    $script:signInMemoryPath = 'source\Private\Initialize-OERAuth.ps1'
    $script:tenantLookupPath = 'source\Private\Resolve-OERTenantDomain.ps1'
    $script:transportGateOwners = @(
        [PSCustomObject]@{ Command = 'Get-MgContext'; Owners = @('source\Private\Get-OERGraphSessionFingerprint.ps1') }
        [PSCustomObject]@{ Command = 'Lock-OERSignIn'; Owners = @($script:signInMemoryPath) }
        [PSCustomObject]@{ Command = 'Unlock-OERSignIn'; Owners = @($script:signInMemoryPath) }
        [PSCustomObject]@{ Command = 'Register-OERSignInIdentity'; Owners = @($script:signInMemoryPath) }
        [PSCustomObject]@{ Command = 'Get-OERSignInRefusal'; Owners = @($script:transportGateGraphPath, $script:transportGateArmPath, $script:signInMemoryPath) }
        [PSCustomObject]@{ Command = 'Get-OERSignInSupersession'; Owners = @($script:transportGateGraphPath, $script:transportGateArmPath, $script:signInMemoryPath) }
        [PSCustomObject]@{ Command = 'Get-OERSignInIdentity'; Owners = @(
                'source\Private\Register-OERSignInIdentity.ps1', 'source\Private\Get-OERSignInSupersession.ps1',
                'source\Private\Checkpoint-OERSignIn.ps1') }
        [PSCustomObject]@{ Command = 'Invoke-MgGraphRequest'; Owners = @($script:transportGateGraphPath) }
        [PSCustomObject]@{ Command = 'Invoke-WebRequest'; Owners = @($script:transportGateArmPath) }
        [PSCustomObject]@{ Command = 'Invoke-RestMethod'; Owners = @($script:tenantLookupPath) }
        [PSCustomObject]@{ Command = 'Resolve-OERTenantDomain'; Owners = @($script:signInMemoryPath) }
        [PSCustomObject]@{ Command = 'Set-OERSessionUncertain'; Owners = @('source\Private\Initialize-OERAuth.ps1', 'source\Public\Connect-OER.ps1', 'source\Public\Disconnect-OER.ps1') }
        [PSCustomObject]@{ Command = 'Get-OERDocumentTenantMismatch'; Owners = @('source\Public\Invoke-OERStructure.ps1') }
        [PSCustomObject]@{ Command = 'Get-OERSubscriptionHomeTenant'; Owners = @('source\Private\Resolve-OERInventoryScopeTree.ps1', 'source\Public\Invoke-OERStructure.ps1', 'source\Public\Get-OERInventory.ps1') }
        [PSCustomObject]@{ Command = 'Test-OERWriteRequest'; Owners = @($script:transportGateGraphPath, $script:transportGateArmPath) }
        [PSCustomObject]@{ Command = 'New-OERReadOnlySessionError'; Owners = @($script:transportGateGraphPath, $script:transportGateArmPath) }
    )
    # The command a call really names, through Resolve-OERTransportCommandName -- defined once, ahead of
    # Pass 1, and shared with the bearer-scrub gate's transport detection.
    function Get-OERCallName {
        param($CommandAst)

        return (Resolve-OERTransportCommandName -Name $CommandAst.GetCommandName())
    }

    # Every CommandAst under $Ast (nested functions and script blocks included) whose resolved name
    # is one of $Name.
    function Find-OERCallNamed {
        param($Ast, [string[]]$Name)

        $Found = $Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)
        foreach ($Call in $Found) {
            if ((Get-OERCallName -CommandAst $Call) -in $Name) { $Call }
        }
    }

    # THE TENANT LOOKUP CARRIES NO CREDENTIAL. Resolve-OERTenantDomain's one Invoke-RestMethod call goes
    # to the Microsoft Entra ID authority with nothing to authenticate it, and must stay that way: a
    # credential on it would send a secret to a request that needs none. Two lists, both read from the
    # call's own parameter names, both case-insensitive. The DENIED list is every credential-carrying
    # parameter of the cmdlet. It cannot stand alone: PowerShell binds an abbreviated name (-Head for
    # -Headers, -Cred for -Credential), and a parameter added to the cmdlet later is on no list, so the
    # ALLOWED list pins the call to exactly the five parameters the lookup is specified to send.
    $script:tenantLookupDeniedParameters = @(
        'Headers', 'Authentication', 'Token', 'Credential', 'UseDefaultCredentials', 'WebSession',
        'SessionVariable', 'Certificate', 'CertificateThumbprint', 'PreserveAuthorizationOnRedirect',
        'AllowUnencryptedAuthentication'
    )
    $script:tenantLookupAllowedParameters = @('Uri', 'Method', 'TimeoutSec', 'OperationTimeoutSeconds', 'ErrorAction')

    # One report per tree: how many Invoke-RestMethod calls (an alias or a module-qualified name
    # included), and which of them name a denied parameter, a parameter outside the allowed list, or
    # pass a splatted variable -- a splat hides its parameter names from this scan, so it is refused.
    function Get-OERTenantLookupReport {
        param($Ast)

        $Calls = @(Find-OERCallNamed -Ast $Ast -Name 'Invoke-RestMethod')
        $Report = [PSCustomObject]@{
            Calls      = $Calls.Count
            Denied     = [System.Collections.Generic.List[string]]::new()
            Unexpected = [System.Collections.Generic.List[string]]::new()
            Splats     = 0
        }
        foreach ($Call in $Calls) {
            foreach ($Element in $Call.CommandElements) {
                if ($Element -is [System.Management.Automation.Language.CommandParameterAst]) {
                    if ($Element.ParameterName -in $script:tenantLookupDeniedParameters) { $Report.Denied.Add($Element.ParameterName) }
                    if ($Element.ParameterName -notin $script:tenantLookupAllowedParameters) { $Report.Unexpected.Add($Element.ParameterName) }
                } elseif ($Element -is [System.Management.Automation.Language.VariableExpressionAst] -and $Element.Splatted) {
                    $Report.Splats++
                }
            }
        }
        return $Report
    }

    # True when the first clause body of the if holds a throw of the named error factory that is
    # immediately followed by a return. Both halves are load-bearing -- see the Pass 9 comment.
    function Test-OERGateBody {
        param($IfAst, [string]$ErrorFactory)

        $Body = @($IfAst.Clauses[0].Item2.Statements)
        for ($Index = 0; $Index -lt ($Body.Count - 1); $Index++) {
            if ($Body[$Index] -isnot [System.Management.Automation.Language.ThrowStatementAst]) { continue }
            if ($Body[$Index + 1] -isnot [System.Management.Automation.Language.ReturnStatementAst]) { continue }
            if ($null -eq $Body[$Index].Pipeline) { continue }
            if ((@(Find-OERCallNamed -Ast $Body[$Index].Pipeline -Name $ErrorFactory)).Count -gt 0) { return $true }
        }
        return $false
    }

    # The four gates, in the order they must stand before a transport statement: the reader each
    # one's condition consults and the error factory its if throws. Session is a bare if on its
    # reader; Latch and Supersession are assign-then-if gates (Get-OERAssignedGateStart); Access is an
    # if whose condition calls its reader (Test-OERWriteRequest) itself, which the same recogniser
    # reads (the gate then starts at the if).
    $script:transportGateKinds = [ordered]@{
        Session      = [PSCustomObject]@{ Label = 'the session gate'; Reader = 'Get-OERGraphSessionState'; ErrorFactory = 'New-OERGraphSessionChangedError' }
        Latch        = [PSCustomObject]@{ Label = 'the latch gate'; Reader = 'Get-OERSignInRefusal'; ErrorFactory = 'New-OERSignInRefusedError' }
        Supersession = [PSCustomObject]@{ Label = 'the supersession gate'; Reader = 'Get-OERSignInSupersession'; ErrorFactory = 'New-OERSignInSupersededError' }
        Access       = [PSCustomObject]@{ Label = 'the access gate'; Reader = 'Test-OERWriteRequest'; ErrorFactory = 'New-OERReadOnlySessionError' }
    }

    # Where an assign-then-if gate STARTS when its if is Statements[Index], or -1 when that statement
    # is no such gate. The if's first clause body must throw the error factory and then return
    # (Test-OERGateBody), and its condition must either call the reader itself -- the gate then starts
    # at the if -- or read the variable that the statement just before it assigned from the reader --
    # the gate then starts at that assignment. The latch and the supersession gate are both this shape,
    # so one recogniser serves both, given the reader and the error factory.
    function Get-OERAssignedGateStart {
        param($Statements, [int]$Index, [string]$Reader, [string]$ErrorFactory)

        $Statement = $Statements[$Index]
        if ($Statement -isnot [System.Management.Automation.Language.IfStatementAst]) { return -1 }
        if (-not (Test-OERGateBody -IfAst $Statement -ErrorFactory $ErrorFactory)) { return -1 }
        $Condition = $Statement.Clauses[0].Item1
        if ((@(Find-OERCallNamed -Ast $Condition -Name $Reader)).Count -gt 0) { return $Index }
        if ($Index -eq 0) { return -1 }
        $Previous = $Statements[$Index - 1]
        if ($Previous -isnot [System.Management.Automation.Language.AssignmentStatementAst]) { return -1 }
        if ($Previous.Left -isnot [System.Management.Automation.Language.VariableExpressionAst]) { return -1 }
        if ((@(Find-OERCallNamed -Ast $Previous.Right -Name $Reader)).Count -eq 0) { return -1 }
        $AssignedName = $Previous.Left.VariablePath.UserPath
        $Reads = @($Condition.FindAll({
                    $args[0] -is [System.Management.Automation.Language.VariableExpressionAst]
                }, $true) | Where-Object { $_.VariablePath.UserPath -eq $AssignedName })
        if ($Reads.Count -eq 0) { return -1 }
        return ($Index - 1)
    }

    # The last gate of each kind among Statements[0..Before-1], keyed as in $script:transportGateKinds:
    # the index of the statement it STARTS at (-1 when that kind is absent), the index of its if, where
    # it ends, and the if itself.
    function Find-OERTransportGates {
        param($Statements, [int]$Before)

        $Found = @{}
        foreach ($Kind in $script:transportGateKinds.Keys) {
            $Found[$Kind] = [PSCustomObject]@{ Start = -1; End = -1; If = $null }
        }
        $Session = $script:transportGateKinds['Session']
        for ($Index = 0; $Index -lt $Before; $Index++) {
            $Statement = $Statements[$Index]
            if ($Statement -isnot [System.Management.Automation.Language.IfStatementAst]) { continue }

            if ((@(Find-OERCallNamed -Ast $Statement.Clauses[0].Item1 -Name $Session.Reader)).Count -gt 0 -and
                (Test-OERGateBody -IfAst $Statement -ErrorFactory $Session.ErrorFactory)) {
                $Found['Session'] = [PSCustomObject]@{ Start = $Index; End = $Index; If = $Statement }
            }

            foreach ($Kind in 'Latch', 'Supersession', 'Access') {
                $Start = Get-OERAssignedGateStart -Statements $Statements -Index $Index `
                    -Reader $script:transportGateKinds[$Kind].Reader -ErrorFactory $script:transportGateKinds[$Kind].ErrorFactory
                if ($Start -ge 0) { $Found[$Kind] = [PSCustomObject]@{ Start = $Start; End = $Index; If = $Statement } }
            }
        }
        return $Found
    }

    # Where a call sits: the nearest enclosing try inside $Boundary (the function that must hold every
    # transport statement), and whether the call lies in that try's BODY. A call in a catch or finally
    # block is not in the body, and a call with no try around it at all has no Try.
    function Get-OERTransportPlacement {
        param($Call, $Boundary)

        $Child = $Call
        for ($Node = $Call.Parent; $null -ne $Node -and -not [System.Object]::ReferenceEquals($Node, $Boundary); $Node = $Node.Parent) {
            if ($Node -is [System.Management.Automation.Language.TryStatementAst]) {
                return [PSCustomObject]@{ Try = $Node; InBody = [System.Object]::ReferenceEquals($Child, $Node.Body) }
            }
            $Child = $Node
        }
        return [PSCustomObject]@{ Try = $null; InBody = $false }
    }

    # The verdict on one transport statement (a try): every required gate -- the latch and the
    # supersession gate and the access gate, with the session gate ahead of them when one is required -- must be among
    # the statements BEFORE it in the very block that holds it, each gate's if ending before the next
    # gate starts, with no statement from the earliest gate's start up to it calling Initialize-OERAuth
    # or Start-Sleep. There is deliberately NO climb into enclosing blocks: a gate in an outer block
    # does not cover a statement that runs after a sign-in or a sleep placed between the two, so a
    # gate hoisted above an enclosing if, or above a retry loop, is refused. Returns the Reason it is
    # NOT gated ($null when it is) and the if of its last gate, the access gate.
    function Get-OERTransportGateFailure {
        param($Transport, [bool]$RequireSessionGate)

        $Block = $Transport.Parent
        if ($Block -isnot [System.Management.Automation.Language.StatementBlockAst] -and
            $Block -isnot [System.Management.Automation.Language.NamedBlockAst]) {
            return [PSCustomObject]@{ Reason = 'is not a statement of a block, so no gate can precede it'; LastGate = $null }
        }
        $Statements = @($Block.Statements)
        $Index = [System.Array]::IndexOf($Statements, $Transport)
        $Gates = Find-OERTransportGates -Statements $Statements -Before $Index

        # The required gates, in the order they must stand.
        $Required = @(if ($RequireSessionGate) { 'Session' }) + @('Latch', 'Supersession', 'Access')
        $Labels = @($Required | ForEach-Object { $script:transportGateKinds[$_].Label })

        $Absent = @(for ($Kind = 0; $Kind -lt $Required.Count; $Kind++) {
                if ($Gates[$Required[$Kind]].Start -lt 0) { $Labels[$Kind] }
            })
        if ($Absent.Count -gt 0) {
            return [PSCustomObject]@{
                Reason   = 'is not preceded, in its own statement block, by {0}' -f ($Absent -join ' and ')
                LastGate = $null
            }
        }

        $OutOfOrder = @(for ($Kind = 1; $Kind -lt $Required.Count; $Kind++) {
                $Earlier = $Gates[$Required[$Kind - 1]]
                $Later = $Gates[$Required[$Kind]]
                if ($Earlier.End -ge $Later.Start) {
                    '{0} (line {1}) does not end before {2} (line {3}) starts' -f $Labels[$Kind - 1],
                    $Earlier.If.Extent.StartLineNumber, $Labels[$Kind], $Statements[$Later.Start].Extent.StartLineNumber
                }
            })
        if ($OutOfOrder.Count -gt 0) {
            return [PSCustomObject]@{
                Reason   = 'has its gates out of order: {0}; they must stand as {1}' -f ($OutOfOrder -join ', and '), ($Labels -join ', then ')
                LastGate = $null
            }
        }

        $Start = $Gates[$Required[0]].Start
        for ($Between = $Start; $Between -lt $Index; $Between++) {
            $Hit = @(Find-OERCallNamed -Ast $Statements[$Between] -Name 'Initialize-OERAuth', 'Start-Sleep') |
                Select-Object -First 1
            if ($Hit) {
                return [PSCustomObject]@{
                    Reason   = 'has a call to {0} (line {1}) between its first gate and itself' -f
                    (Get-OERCallName -CommandAst $Hit), $Hit.Extent.StartLineNumber
                    LastGate = $null
                }
            }
        }
        return [PSCustomObject]@{ Reason = $null; LastGate = $Gates[$Required[-1]].If }
    }

    # One file's transport statements: every call of a command named in $CallsPerStatement inside
    # $OwnerFunction. A call outside the owner function is Misplaced; one inside $ExemptFunction (the
    # nested helper that is the one direct sender) is only counted; one that is not in the BODY of a
    # try is a violation of its own. The rest are grouped by the try that holds them, and each try is
    # checked for its gates, for holding exactly the calls $CallsPerStatement names (command name to
    # the number of calls one statement holds), and, call by call, for an Initialize-OERAuth or
    # Start-Sleep ahead of that call's own position.
    function Get-OERTransportGateReport {
        param(
            $Ast,
            [string]$FileLabel,
            [string]$OwnerFunction,
            [hashtable]$CallsPerStatement,
            [string]$ExemptFunction,
            [bool]$RequireSessionGate
        )

        $Definitions = @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
        $Owners = @($Definitions | Where-Object { $_.Name -eq $OwnerFunction })
        $ExemptCount = 0
        if ($ExemptFunction) { $ExemptCount = @($Definitions | Where-Object { $_.Name -eq $ExemptFunction }).Count }
        $Report = [PSCustomObject]@{
            OwnerCount  = $Owners.Count
            Owner       = $null
            ExemptCount = $ExemptCount
            ExemptCalls = 0
            Statements  = [System.Collections.Generic.List[object]]::new()
            Misplaced   = [System.Collections.Generic.List[string]]::new()
            Violations  = [System.Collections.Generic.List[string]]::new()
        }
        if ($Owners.Count -ne 1) { return $Report }
        $Report.Owner = $Owners[0]

        $Groups = [System.Collections.Generic.List[object]]::new()
        foreach ($Call in @(Find-OERCallNamed -Ast $Ast -Name @($CallsPerStatement.Keys))) {
            $InOwner = $false
            $InExempt = $false
            for ($Node = $Call.Parent; $null -ne $Node; $Node = $Node.Parent) {
                if ($Node -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { continue }
                if ($Node.Name -eq $OwnerFunction) { $InOwner = $true }
                if ($ExemptFunction -and $Node.Name -eq $ExemptFunction) { $InExempt = $true }
            }
            if ($InExempt) { $Report.ExemptCalls++; continue }
            if (-not $InOwner) {
                $Report.Misplaced.Add(('{0}:{1} -- {2} is called outside {3}' -f
                        $FileLabel, $Call.Extent.StartLineNumber, (Get-OERCallName -CommandAst $Call), $OwnerFunction))
                continue
            }

            $Placement = Get-OERTransportPlacement -Call $Call -Boundary $Report.Owner
            if ($null -eq $Placement.Try -or -not $Placement.InBody) {
                $Report.Violations.Add(('{0}:{1} -- {2} is called outside the body of a try statement (in a catch or finally block, or in none)' -f
                        $FileLabel, $Call.Extent.StartLineNumber, (Get-OERCallName -CommandAst $Call)))
                continue
            }

            $Group = $null
            foreach ($Candidate in $Groups) {
                if ([System.Object]::ReferenceEquals($Candidate.Statement, $Placement.Try)) { $Group = $Candidate; break }
            }
            if ($null -eq $Group) {
                $Group = [PSCustomObject]@{ Statement = $Placement.Try; Calls = [System.Collections.Generic.List[object]]::new() }
                $Groups.Add($Group)
            }
            $Group.Calls.Add($Call)
        }

        foreach ($Group in $Groups) {
            $Reasons = [System.Collections.Generic.List[string]]::new()
            $Failure = Get-OERTransportGateFailure -Transport $Group.Statement -RequireSessionGate $RequireSessionGate
            if ($Failure.Reason) { $Reasons.Add($Failure.Reason) }

            foreach ($Command in $CallsPerStatement.Keys) {
                $Held = @($Group.Calls | Where-Object { (Get-OERCallName -CommandAst $_) -eq $Command }).Count
                if ($Held -ne $CallsPerStatement[$Command]) {
                    $Reasons.Add(('holds {0} call(s) of {1}, expected {2}' -f $Held, $Command, $CallsPerStatement[$Command]))
                }
            }

            # Each call is judged at its OWN position: a sign-in or a sleep that falls between two calls
            # of one statement is ahead of the second one's request even when it follows the first.
            foreach ($Call in $Group.Calls) {
                $Early = @(Find-OERCallNamed -Ast $Group.Statement -Name 'Initialize-OERAuth', 'Start-Sleep' |
                        Where-Object { $_.Extent.StartOffset -lt $Call.Extent.StartOffset }) | Select-Object -First 1
                if ($Early) {
                    $Reasons.Add(('has a call to {0} (line {1}) ahead of the {2} request at line {3}' -f
                            (Get-OERCallName -CommandAst $Early), $Early.Extent.StartLineNumber,
                            (Get-OERCallName -CommandAst $Call), $Call.Extent.StartLineNumber))
                }
            }

            $Reason = $null
            if ($Reasons.Count -gt 0) { $Reason = (@($Reasons | Select-Object -Unique)) -join '; ' }
            $Line = $Group.Statement.Extent.StartLineNumber
            $Report.Statements.Add([PSCustomObject]@{ Line = $Line; Reason = $Reason; LastGate = $Failure.LastGate })
            if ($Reason) { $Report.Violations.Add(('{0}:{1} -- the transport statement {2}' -f $FileLabel, $Line, $Reason)) }
        }
        return $Report
    }

    # The places the ARM wrapper's function materializes the bearer token: the `$Plain = ...` assignment
    # (not the `$Plain = $null` in the finally block, which is the clearing), every `.ArmToken` member
    # read and every `['ArmToken']` / `["ArmToken"]` index read. The assignment and both read forms are
    # markers, so neither renaming the variable nor indexing the state instead of dotting into it can
    # slip a materialization in ahead of the gate.
    function Find-OERArmBearerMarker {
        param($Function)

        $Function.FindAll({
                $args[0] -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $args[0].Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
                $args[0].Left.VariablePath.UserPath -eq 'Plain' -and
                $args[0].Right.Extent.Text.Trim() -ne '$null'
            }, $true)
        $Function.FindAll({
                $args[0] -is [System.Management.Automation.Language.MemberExpressionAst] -and
                -not $args[0].Static -and
                $args[0].Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                $args[0].Member.Value -eq 'ArmToken'
            }, $true)
        $Function.FindAll({
                $args[0] -is [System.Management.Automation.Language.IndexExpressionAst] -and
                $args[0].Index -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                $args[0].Index.Value -eq 'ArmToken'
            }, $true)
    }

    # Every bearer marker of a gate report's owner function that starts before the end of the LAST
    # gate -- the access gate's if -- of one of its statements: a gate placed after the
    # materialization comes too late, and so does one between the latch gate and the materialization.
    function Get-OERArmBearerViolation {
        param($Report, [string]$FileLabel)

        if ($null -eq $Report.Owner) { return }
        foreach ($Marker in @(Find-OERArmBearerMarker -Function $Report.Owner)) {
            foreach ($ArmStatement in $Report.Statements) {
                if ($null -eq $ArmStatement.LastGate) { continue }
                if ($Marker.Extent.StartOffset -lt $ArmStatement.LastGate.Extent.EndOffset) {
                    '{0}:{1} -- the bearer token is materialized before the last gate (the access gate) ends: {2}' -f
                    $FileLabel, $Marker.Extent.StartLineNumber, $Marker.Extent.Text.Trim()
                }
            }
        }
    }

    # The statement a call IS: the call's pipeline when that pipeline holds the call alone and stands
    # directly in a statement block; $null when the call is piped, assigned, part of a condition or
    # an argument -- anything but a statement of its own.
    function Get-OERCallStatement {
        param($Call)

        $Pipeline = $Call.Parent
        if ($Pipeline -isnot [System.Management.Automation.Language.PipelineAst]) { return $null }
        if (@($Pipeline.PipelineElements).Count -ne 1) { return $null }
        if ($Pipeline.Parent -isnot [System.Management.Automation.Language.StatementBlockAst] -and
            $Pipeline.Parent -isnot [System.Management.Automation.Language.NamedBlockAst]) { return $null }
        return $Pipeline
    }

    # The variable a call passes as -Invocation (its name, as written), or $null when it passes none,
    # passes it positionally, or passes anything but a plain variable.
    function Get-OERInvocationVariable {
        param($Call)

        $Elements = @($Call.CommandElements)
        for ($Index = 1; $Index -lt $Elements.Count; $Index++) {
            $Element = $Elements[$Index]
            if ($Element -isnot [System.Management.Automation.Language.CommandParameterAst]) { continue }
            if ($Element.ParameterName -ne 'Invocation') { continue }
            $Argument = $Element.Argument
            if ($null -eq $Argument -and ($Index + 1) -lt $Elements.Count) { $Argument = $Elements[$Index + 1] }
            if ($Argument -is [System.Management.Automation.Language.VariableExpressionAst]) { return $Argument.VariablePath.UserPath }
            return $null
        }
        return $null
    }

    # Where Initialize-OERAuth remembers a sign-in (see THE IDENTITY IS REMEMBERED WHERE THE LATCH IS
    # RELEASED in the Pass 9 comment). Every Register-OERSignInIdentity call must be the statement
    # directly after an Unlock-OERSignIn call statement in the same block, both passing -Invocation as
    # the same variable, and the two must be called equally often. The two conditions together mean
    # every Unlock has its Register directly after it: a statement has one predecessor, so Registers
    # that each follow an Unlock and are as many as the Unlocks follow every one of them. Returns the
    # number of calls of each, the number of correct pairs, and one line per violation.
    function Get-OERSignInMemoryReport {
        param($Ast, [string]$FileLabel)

        $Unlocks = @(Find-OERCallNamed -Ast $Ast -Name 'Unlock-OERSignIn')
        $Registers = @(Find-OERCallNamed -Ast $Ast -Name 'Register-OERSignInIdentity')
        $Report = [PSCustomObject]@{
            Unlocks    = $Unlocks.Count
            Registers  = $Registers.Count
            Pairs      = 0
            Violations = [System.Collections.Generic.List[string]]::new()
        }
        # Index-aligned with $Unlocks; an Unlock that is not a statement of its own holds $null here.
        $UnlockStatements = [System.Collections.Generic.List[object]]::new()
        foreach ($UnlockCall in $Unlocks) { $UnlockStatements.Add((Get-OERCallStatement -Call $UnlockCall)) }

        foreach ($Register in $Registers) {
            $Reason = $null
            $Statement = Get-OERCallStatement -Call $Register
            $Unlock = $null
            if ($null -eq $Statement) {
                $Reason = 'is not a statement of its own (it is piped, assigned, or part of another statement)'
            } else {
                $Siblings = @($Statement.Parent.Statements)
                $Index = [System.Array]::IndexOf($Siblings, $Statement)
                for ($Candidate = 0; $Index -gt 0 -and $Candidate -lt $Unlocks.Count; $Candidate++) {
                    if ([System.Object]::ReferenceEquals($UnlockStatements[$Candidate], $Siblings[$Index - 1])) { $Unlock = $Unlocks[$Candidate] }
                }
                if ($null -eq $Unlock) { $Reason = 'is not the statement directly after an Unlock-OERSignIn call in the same block' }
            }
            if ($null -ne $Unlock) {
                $RegisterVariable = Get-OERInvocationVariable -Call $Register
                $UnlockVariable = Get-OERInvocationVariable -Call $Unlock
                if ($null -eq $RegisterVariable -or $null -eq $UnlockVariable -or $RegisterVariable -ne $UnlockVariable) {
                    $RegisterShown = 'no -Invocation variable'
                    if ($RegisterVariable) { $RegisterShown = '-Invocation $' + $RegisterVariable }
                    $UnlockShown = 'no -Invocation variable'
                    if ($UnlockVariable) { $UnlockShown = '-Invocation $' + $UnlockVariable }
                    $Reason = 'passes {0}, but the Unlock-OERSignIn directly before it passes {1}' -f $RegisterShown, $UnlockShown
                } else {
                    $Report.Pairs++
                }
            }
            if ($Reason) {
                $Report.Violations.Add(('{0}:{1} -- Register-OERSignInIdentity {2}: {3}' -f
                        $FileLabel, $Register.Extent.StartLineNumber, $Reason, $Register.Extent.Text.Trim()))
            }
        }

        if ($Unlocks.Count -ne $Registers.Count) {
            $Alone = @(for ($Candidate = 0; $Candidate -lt $Unlocks.Count; $Candidate++) {
                    $Followed = $false
                    $Statement = $UnlockStatements[$Candidate]
                    if ($null -ne $Statement) {
                        $Siblings = @($Statement.Parent.Statements)
                        $Index = [System.Array]::IndexOf($Siblings, $Statement)
                        if (($Index + 1) -lt $Siblings.Count) {
                            $Followed = @($Registers | Where-Object {
                                    [System.Object]::ReferenceEquals((Get-OERCallStatement -Call $_), $Siblings[$Index + 1])
                                }).Count -gt 0
                        }
                    }
                    if (-not $Followed) { $Unlocks[$Candidate].Extent.StartLineNumber }
                })
            $Where = ''
            if ($Alone.Count -gt 0) { $Where = '; the Unlock-OERSignIn at line(s) {0} has no Register-OERSignInIdentity directly after it' -f ($Alone -join ', ') }
            $Report.Violations.Add(('{0} -- calls Unlock-OERSignIn {1} time(s) and Register-OERSignInIdentity {2} time(s){3}' -f
                    $FileLabel, $Unlocks.Count, $Registers.Count, $Where))
        }
        return $Report
    }

    # Where each Initialize-OERAuth call stands (see WHERE A SIGN-IN IS CALLED in the Pass 9 comment).
    # The nearest enclosing function of every call must be the file's own top-level function -- or,
    # in the two wrapper files, the nested function named here -- with no script block expression
    # between the call and it. Returns how many calls were judged, the name of each call's nearest
    # enclosing function, and one line per call that breaks the rule.
    $script:signInCallSiteFunction = @{
        'source\Private\Invoke-OERGraphRequest.ps1' = 'Invoke-GraphSingle'
        'source\Private\Invoke-OERArmRequest.ps1'   = 'Invoke-ArmCallWithRefresh'
    }
    function Get-OERSignInCallSiteReport {
        param($Calls, $TopFunction, [string]$RelativePath)

        $Report = [PSCustomObject]@{
            Sites      = 0
            Enclosing  = [System.Collections.Generic.List[string]]::new()
            Violations = [System.Collections.Generic.List[string]]::new()
        }
        $Expected = $script:signInCallSiteFunction[$RelativePath]
        foreach ($Call in @($Calls)) {
            $Report.Sites++
            $Reason = $null
            $Function = $null
            for ($Node = $Call.Parent; $null -ne $Node; $Node = $Node.Parent) {
                if ($Node -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) {
                    $Reason = 'stands inside a script block ({ ... }), which runs in a frame of its own'
                    break
                }
                if ($Node -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
                    $Function = $Node
                    break
                }
            }
            if ($Function) { $Report.Enclosing.Add($Function.Name) }
            if (-not $Reason) {
                if ($null -eq $Function) {
                    $Reason = 'stands in no function at all'
                } elseif ($Expected) {
                    if ($Function.Name -ne $Expected) {
                        $Reason = 'stands in the function {0}, not in {1}' -f $Function.Name, $Expected
                    }
                } elseif (-not [System.Object]::ReferenceEquals($Function, $TopFunction)) {
                    $Reason = 'stands in the nested function {0}, not in the file''s own function' -f $Function.Name
                }
            }
            if ($Reason) {
                $Report.Violations.Add(('{0}:{1} -- Initialize-OERAuth {2}: {3}' -f
                        $RelativePath, $Call.Extent.StartLineNumber, $Reason, $Call.Extent.Text.Trim()))
            }
        }
        return $Report
    }

    # --- The two wrapper files, parsed from the text already read into $script:hygieneFiles. ---
    $script:transportGateParseFailures = @()
    $TransportAsts = @{}
    foreach ($TransportPath in @($script:transportGateGraphPath, $script:transportGateArmPath)) {
        $TransportFile = @($script:hygieneFiles | Where-Object {
                ($_.RelativePath -replace '/', '\') -eq $TransportPath
            })[0]
        if (-not $TransportFile) {
            $script:transportGateParseFailures += '{0} -- not among the scanned files' -f $TransportPath
            continue
        }
        $TransportTokens = $null
        $TransportErrors = $null
        $TransportAst = [System.Management.Automation.Language.Parser]::ParseInput(
            $TransportFile.Text, $TransportFile.Path, [ref]$TransportTokens, [ref]$TransportErrors)
        if ($TransportErrors.Count -gt 0) {
            $script:transportGateParseFailures += '{0} -- {1} parse error(s), first: {2}' -f
                $TransportPath, $TransportErrors.Count, $TransportErrors[0].Message
            continue
        }
        $TransportAsts[$TransportPath] = $TransportAst
    }

    $script:transportGraphReport = $null
    if ($TransportAsts.ContainsKey($script:transportGateGraphPath)) {
        $script:transportGraphReport = Get-OERTransportGateReport -Ast $TransportAsts[$script:transportGateGraphPath] `
            -FileLabel $script:transportGateGraphPath -OwnerFunction 'Invoke-GraphSingle' `
            -CallsPerStatement @{ 'Invoke-MgGraphRequest' = 1; 'Invoke-GraphAttempt' = 1 } -ExemptFunction 'Invoke-GraphAttempt' `
            -RequireSessionGate $true
    }

    $script:transportArmReport = $null
    $script:transportArmBearerMarkers = 0
    $script:transportArmBearerViolations = @()
    if ($TransportAsts.ContainsKey($script:transportGateArmPath)) {
        $script:transportArmReport = Get-OERTransportGateReport -Ast $TransportAsts[$script:transportGateArmPath] `
            -FileLabel $script:transportGateArmPath -OwnerFunction 'Invoke-ArmCall' `
            -CallsPerStatement @{ 'Invoke-WebRequest' = 1 } -ExemptFunction '' -RequireSessionGate $false

        if ($null -ne $script:transportArmReport.Owner) {
            $script:transportArmBearerMarkers = @(Find-OERArmBearerMarker -Function $script:transportArmReport.Owner).Count
            $script:transportArmBearerViolations = @(Get-OERArmBearerViolation -Report $script:transportArmReport -FileLabel $script:transportGateArmPath)
        }
    }

    # --- Who may call what: one pass over the command names Pass 1 already collected per file. ---
    # Per command: the calls made by its owners together (Sites), the calls each owner file makes
    # (OwnerFileSites), one line per other file that calls it (Violations), and one line per listed
    # owner that never calls it (Stale) -- a stale owner fails its rule as a foreign caller does.
    $script:transportOwnerSites = @{}
    $script:transportOwnerFileSites = @{}
    $script:transportOwnerViolations = @{}
    $script:transportOwnerStale = @{}
    foreach ($Rule in $script:transportGateOwners) {
        $script:transportOwnerSites[$Rule.Command] = 0
        $script:transportOwnerFileSites[$Rule.Command] = @{}
        foreach ($Owner in $Rule.Owners) { $script:transportOwnerFileSites[$Rule.Command][$Owner] = 0 }
        $script:transportOwnerViolations[$Rule.Command] = [System.Collections.Generic.List[string]]::new()
        $script:transportOwnerStale[$Rule.Command] = [System.Collections.Generic.List[string]]::new()
    }
    foreach ($Unit in $script:sourceUnits) {
        $UnitCounts = @{}
        foreach ($Name in $Unit.CommandNames) {
            $Canonical = Resolve-OERTransportCommandName -Name $Name
            if ($script:transportOwnerSites.ContainsKey($Canonical)) { $UnitCounts[$Canonical] = 1 + [int]$UnitCounts[$Canonical] }
        }
        foreach ($Command in @($UnitCounts.Keys)) {
            if ($script:transportOwnerFileSites[$Command].ContainsKey($Unit.RelativePath)) {
                $script:transportOwnerSites[$Command] += $UnitCounts[$Command]
                $script:transportOwnerFileSites[$Command][$Unit.RelativePath] += $UnitCounts[$Command]
            } else {
                $script:transportOwnerViolations[$Command].Add(('{0} -- calls {1} ({2} time(s)); only {3} may' -f
                        $Unit.RelativePath, $Command, $UnitCounts[$Command], (@($script:transportOwnerFileSites[$Command].Keys | Sort-Object) -join ' and ')))
            }
        }
    }
    foreach ($Rule in $script:transportGateOwners) {
        foreach ($Owner in $Rule.Owners) {
            if ($script:transportOwnerFileSites[$Rule.Command][$Owner] -gt 0) { continue }
            $script:transportOwnerStale[$Rule.Command].Add(('{0} -- listed as an owner of {1}, but calls it nowhere (or is not among the parsed files)' -f
                    $Owner, $Rule.Command))
        }
    }

    # --- The tenant lookup's call, from the text of its owner file already read into $script:hygieneFiles. ---
    $script:tenantLookupReport = $null
    $TenantLookupFile = @($script:hygieneFiles | Where-Object {
            ($_.RelativePath -replace '/', '\') -eq $script:tenantLookupPath
        })[0]
    if ($TenantLookupFile) {
        $TenantLookupTokens = $null
        $TenantLookupErrors = $null
        $TenantLookupAst = [System.Management.Automation.Language.Parser]::ParseInput(
            $TenantLookupFile.Text, $TenantLookupFile.Path, [ref]$TenantLookupTokens, [ref]$TenantLookupErrors)
        if ($TenantLookupErrors.Count -eq 0) {
            $script:tenantLookupReport = Get-OERTenantLookupReport -Ast $TenantLookupAst
        }
    }

    # Known answers: the checker above must reach each verdict below, or a green gate proves nothing.
    # Each case is the text of a miniature, and the counts it must report as Calls/Denied/Unexpected/Splats.
    $script:tenantLookupKnownAnswers = @(
        @{ Case = 'the specified call'; Expect = '1/0/0/0'; Text = 'function F { Invoke-RestMethod -Uri $Uri -Method Get -TimeoutSec 30 -OperationTimeoutSeconds 30 -ErrorAction Stop }' }
        @{ Case = 'no call at all'; Expect = '0/0/0/0'; Text = 'function F { Get-Date }' }
        @{ Case = 'two calls'; Expect = '2/0/0/0'; Text = 'function F { Invoke-RestMethod -Uri $A; Invoke-RestMethod -Uri $B }' }
        @{ Case = 'the alias irm'; Expect = '1/0/0/0'; Text = 'function F { irm -Uri $Uri }' }
        @{ Case = 'a module-qualified name'; Expect = '1/0/0/0'; Text = 'function F { Microsoft.PowerShell.Utility\Invoke-RestMethod -Uri $Uri }' }
        @{ Case = 'a header'; Expect = '1/1/1/0'; Text = 'function F { Invoke-RestMethod -Uri $Uri -Headers @{} }' }
        @{ Case = 'a credential'; Expect = '1/1/1/0'; Text = 'function F { Invoke-RestMethod -Uri $Uri -Credential $C }' }
        @{ Case = 'a denied name in lower case'; Expect = '1/1/1/0'; Text = 'function F { Invoke-RestMethod -Uri $Uri -token $T }' }
        @{ Case = 'an abbreviated header parameter'; Expect = '1/0/1/0'; Text = 'function F { Invoke-RestMethod -Uri $Uri -Head @{} }' }
        @{ Case = 'a parameter on no list'; Expect = '1/0/1/0'; Text = 'function F { Invoke-RestMethod -Uri $Uri -UserAgent x }' }
        @{ Case = 'a splatted argument'; Expect = '1/0/0/1'; Text = 'function F { Invoke-RestMethod @Params }' }
    )
    $script:tenantLookupKnownAnswerFailures = [System.Collections.Generic.List[string]]::new()
    foreach ($Case in $script:tenantLookupKnownAnswers) {
        $CaseTokens = $null
        $CaseErrors = $null
        $CaseAst = [System.Management.Automation.Language.Parser]::ParseInput($Case.Text, [ref]$CaseTokens, [ref]$CaseErrors)
        $CaseReport = Get-OERTenantLookupReport -Ast $CaseAst
        $Got = '{0}/{1}/{2}/{3}' -f $CaseReport.Calls, $CaseReport.Denied.Count, $CaseReport.Unexpected.Count, $CaseReport.Splats
        if ($CaseErrors.Count -gt 0 -or $Got -ne $Case.Expect) {
            $script:tenantLookupKnownAnswerFailures.Add(('{0} -- expected {1} (calls/denied/unexpected/splats), got {2}{3}' -f
                    $Case.Case, $Case.Expect, $Got, $(if ($CaseErrors.Count -gt 0) { ' with a parse error' } else { '' })))
        }
    }

    # --- Where Initialize-OERAuth remembers a sign-in: its whole file, from the tree Pass 1 parsed. ---
    $script:signInMemoryReport = $null
    $MemoryUnit = @($script:sourceUnits | Where-Object { $_.RelativePath -eq $script:signInMemoryPath })[0]
    if ($MemoryUnit -and $MemoryUnit.Definition) {
        $MemoryRoot = $MemoryUnit.Definition
        while ($null -ne $MemoryRoot.Parent) { $MemoryRoot = $MemoryRoot.Parent }
        $script:signInMemoryReport = Get-OERSignInMemoryReport -Ast $MemoryRoot -FileLabel $script:signInMemoryPath
    }

    # --- The session-uncertain marker (A10, BL-89; see THE MARKER IS SET WHERE THE LATCH IS SET in the
    # Pass 9 comment). ---
    # The statement a call stands in, when it stands alone in a block: a pipeline of that call only, or
    # an assignment whose right-hand side is such a pipeline ([bool]$X = Set-..., $null = Set-...).
    # $null for a call that is piped, nested in an expression, or part of any other statement.
    function Get-OERCallOrAssignmentStatement {
        param($Call)

        $Pipeline = $Call.Parent
        if ($Pipeline -isnot [System.Management.Automation.Language.PipelineAst]) { return $null }
        if (@($Pipeline.PipelineElements).Count -ne 1) { return $null }
        $Statement = $Pipeline
        if ($Pipeline.Parent -is [System.Management.Automation.Language.AssignmentStatementAst]) {
            if (-not [System.Object]::ReferenceEquals($Pipeline.Parent.Right, $Pipeline)) { return $null }
            $Statement = $Pipeline.Parent
        }
        if ($Statement.Parent -isnot [System.Management.Automation.Language.StatementBlockAst] -and
            $Statement.Parent -isnot [System.Management.Automation.Language.NamedBlockAst]) { return $null }
        return $Statement
    }

    # Every Set-OERSessionUncertain call in the tree must be the statement directly after a
    # Lock-OERSignIn statement or a Register-OERSignInIdentity statement in the same block. Returns the
    # number of Set calls, how many follow the Lock and how many follow a Register, and one line per
    # violation. A statement has one predecessor, so a Set counted after a Register follows a Register
    # no other Set follows: two after Registers, with two Registers, means every Register has its Set.
    function Get-OERSessionUncertainPositionReport {
        param($Ast, [string]$FileLabel)

        $Sets = @(Find-OERCallNamed -Ast $Ast -Name 'Set-OERSessionUncertain')
        $Report = [PSCustomObject]@{
            Sets          = $Sets.Count
            AfterLock     = 0
            AfterRegister = 0
            Violations    = [System.Collections.Generic.List[string]]::new()
        }
        $Anchors = [System.Collections.Generic.List[object]]::new()
        foreach ($Kind in 'Lock-OERSignIn', 'Register-OERSignInIdentity') {
            foreach ($Call in @(Find-OERCallNamed -Ast $Ast -Name $Kind)) {
                $Statement = Get-OERCallOrAssignmentStatement -Call $Call
                if ($null -ne $Statement) { $Anchors.Add([PSCustomObject]@{ Kind = $Kind; Statement = $Statement }) }
            }
        }
        foreach ($Set in $Sets) {
            $Statement = Get-OERCallOrAssignmentStatement -Call $Set
            $Reason = $null
            if ($null -eq $Statement) {
                $Reason = 'is not a statement of its own (it is piped, or part of another statement or expression)'
            } else {
                $Siblings = @($Statement.Parent.Statements)
                $Index = [System.Array]::IndexOf($Siblings, $Statement)
                $Anchor = $null
                if ($Index -gt 0) {
                    $Anchor = @($Anchors | Where-Object { [System.Object]::ReferenceEquals($_.Statement, $Siblings[$Index - 1]) })[0]
                }
                if ($null -eq $Anchor) {
                    $Reason = 'is not the statement directly after the Lock-OERSignIn statement or a Register-OERSignInIdentity statement in the same block'
                } elseif ($Anchor.Kind -eq 'Lock-OERSignIn') {
                    $Report.AfterLock++
                } else {
                    $Report.AfterRegister++
                }
            }
            if ($Reason) {
                $Report.Violations.Add(('{0}:{1} -- Set-OERSessionUncertain {2}: {3}' -f
                        $FileLabel, $Set.Extent.StartLineNumber, $Reason, $Set.Extent.Text.Trim()))
            }
        }
        return $Report
    }

    $script:sessionUncertainPositionReport = $null
    if ($MemoryUnit -and $MemoryUnit.Definition) {
        $script:sessionUncertainPositionReport = Get-OERSessionUncertainPositionReport -Ast $MemoryRoot -FileLabel $script:signInMemoryPath
    }

    # Known answers: each miniature carries the counts it must report as Sets/AfterLock/AfterRegister/Violations.
    $FixtureEntry = '$C = Lock-OERSignIn; [bool]$W = Set-OERSessionUncertain -Value $true'
    $FixtureCached = 'if ($Hit) { Unlock-OERSignIn -Invocation $C; Register-OERSignInIdentity -Invocation $C; $null = Set-OERSessionUncertain -Value $W; return }'
    $FixtureEnd = 'try { Unlock-OERSignIn -Invocation $C; Register-OERSignInIdentity -Invocation $C; $null = Set-OERSessionUncertain -Value $W } finally { }'
    $script:sessionUncertainPositionKnownAnswers = @(
        @{ Case = 'the specified shape'; Expect = '3/1/2/0'; Text = "function F { $FixtureEntry; $FixtureCached; $FixtureEnd }" }
        @{ Case = 'the set before the latch'; Expect = '3/0/2/1'; Text = "function F { [bool]`$W = Set-OERSessionUncertain -Value `$true; `$C = Lock-OERSignIn; $FixtureCached; $FixtureEnd }" }
        @{ Case = 'a statement between the latch and the set'; Expect = '3/0/2/1'; Text = "function F { `$C = Lock-OERSignIn; `$X = 1; [bool]`$W = Set-OERSessionUncertain -Value `$true; $FixtureCached; $FixtureEnd }" }
        @{ Case = 'a success end that does not put it back'; Expect = '2/1/1/0'; Text = "function F { $FixtureEntry; $FixtureCached; try { Unlock-OERSignIn -Invocation `$C; Register-OERSignInIdentity -Invocation `$C } finally { } }" }
        @{ Case = 'the put-back in a nested block'; Expect = '3/1/1/1'; Text = "function F { $FixtureEntry; $FixtureCached; try { Unlock-OERSignIn -Invocation `$C; Register-OERSignInIdentity -Invocation `$C; if (`$Y) { `$null = Set-OERSessionUncertain -Value `$W } } finally { } }" }
        @{ Case = 'a piped put-back'; Expect = '3/1/1/1'; Text = "function F { $FixtureEntry; $FixtureCached; try { Unlock-OERSignIn -Invocation `$C; Register-OERSignInIdentity -Invocation `$C; Set-OERSessionUncertain -Value `$W | Out-Null } finally { } }" }
        @{ Case = 'a fourth set'; Expect = '4/1/2/1'; Text = "function F { $FixtureEntry; $FixtureCached; $FixtureEnd; `$null = Set-OERSessionUncertain -Value `$false }" }
    )
    $script:sessionUncertainPositionKnownAnswerFailures = [System.Collections.Generic.List[string]]::new()
    foreach ($Case in $script:sessionUncertainPositionKnownAnswers) {
        $CaseTokens = $null
        $CaseErrors = $null
        $CaseAst = [System.Management.Automation.Language.Parser]::ParseInput($Case.Text, [ref]$CaseTokens, [ref]$CaseErrors)
        $CaseReport = Get-OERSessionUncertainPositionReport -Ast $CaseAst -FileLabel $Case.Case
        $Got = '{0}/{1}/{2}/{3}' -f $CaseReport.Sets, $CaseReport.AfterLock, $CaseReport.AfterRegister, $CaseReport.Violations.Count
        if ($CaseErrors.Count -gt 0 -or $Got -ne $Case.Expect) {
            $script:sessionUncertainPositionKnownAnswerFailures.Add(('{0} -- expected {1} (sets/after lock/after register/violations), got {2}{3}' -f
                    $Case.Case, $Case.Expect, $Got, $(if ($CaseErrors.Count -gt 0) { ' with a parse error' } else { '' })))
        }
    }

    # The marker's variable: every reference to _OERSessionUncertain, in any scope ($script:, a bare
    # name, which reads the module scope's variable from inside a function, or ${...}), whatever the
    # letter case. A file whose text never names the variable cannot hold a reference to it, so only the
    # files that do are parsed again. KNOWN LIMIT: a reference the AST cannot see -- Get-Variable or
    # Set-Variable with the name as a string, or a name built at run time -- is not found.
    function Find-OERSessionUncertainVariable {
        param($Ast)

        $Ast.FindAll({
                $args[0] -is [System.Management.Automation.Language.VariableExpressionAst] -and
                (($args[0].VariablePath.UserPath -replace '^[A-Za-z]+:', '') -eq '_OERSessionUncertain')
            }, $true)
    }

    $script:sessionUncertainOwnerPath = 'source\Private\Set-OERSessionUncertain.ps1'
    $script:sessionUncertainVariableOwnerSites = 0
    $script:sessionUncertainVariableFiles = 0
    $script:sessionUncertainVariableViolations = [System.Collections.Generic.List[string]]::new()
    foreach ($File in $script:hygieneFiles) {
        if ($File.RelativePath -notmatch '^source[\\/]') { continue }
        if ($File.Extension -notin '.ps1', '.psm1', '.psd1') { continue }
        if ($File.Text -notmatch '_OERSessionUncertain') { continue }
        $script:sessionUncertainVariableFiles++
        $Relative = $File.RelativePath -replace '/', '\'
        $VariableTokens = $null
        $VariableErrors = $null
        $VariableAst = [System.Management.Automation.Language.Parser]::ParseInput(
            $File.Text, $File.Path, [ref]$VariableTokens, [ref]$VariableErrors)
        if ($VariableErrors.Count -gt 0) {
            $script:sessionUncertainVariableViolations.Add(('{0} -- names _OERSessionUncertain and does not parse, so its references cannot be placed' -f $Relative))
            continue
        }
        foreach ($Reference in @(Find-OERSessionUncertainVariable -Ast $VariableAst)) {
            if ($Relative -eq $script:sessionUncertainOwnerPath) {
                $script:sessionUncertainVariableOwnerSites++
            } else {
                $script:sessionUncertainVariableViolations.Add(('{0}:{1} -- {2}' -f $Relative, $Reference.Extent.StartLineNumber, $Reference.Extent.Text))
            }
        }
    }

    # Known answers for the variable scan: the number of references each miniature must report.
    $script:sessionUncertainVariableKnownAnswers = @(
        @{ Case = 'a script-scoped write'; Expect = 1; Text = '$script:_OERSessionUncertain = $true' }
        @{ Case = 'a bare read'; Expect = 1; Text = 'if ($_OERSessionUncertain) { }' }
        @{ Case = 'a braced name in another letter case'; Expect = 1; Text = '${SCRIPT:_oerSessionUncertain}' }
        @{ Case = 'a read inside an expandable string'; Expect = 1; Text = '"$script:_OERSessionUncertain"' }
        @{ Case = 'a longer name'; Expect = 0; Text = '$script:_OERSessionUncertainty = 1' }
        @{ Case = 'the name as a string'; Expect = 0; Text = 'Get-Variable -Name _OERSessionUncertain -Scope Script' }
    )
    $script:sessionUncertainVariableKnownAnswerFailures = [System.Collections.Generic.List[string]]::new()
    foreach ($Case in $script:sessionUncertainVariableKnownAnswers) {
        $CaseTokens = $null
        $CaseErrors = $null
        $CaseAst = [System.Management.Automation.Language.Parser]::ParseInput($Case.Text, [ref]$CaseTokens, [ref]$CaseErrors)
        $Got = @(Find-OERSessionUncertainVariable -Ast $CaseAst).Count
        if ($CaseErrors.Count -gt 0 -or $Got -ne $Case.Expect) {
            $script:sessionUncertainVariableKnownAnswerFailures.Add(('{0} -- expected {1} reference(s), got {2}{3}' -f
                    $Case.Case, $Case.Expect, $Got, $(if ($CaseErrors.Count -gt 0) { ' with a parse error' } else { '' })))
        }
    }

    # --- The session reclaim (final review I2, Ruling F2; see WHO MAY NAME THE RECLAIM in the Pass 9
    # comment). ---
    # Every place a tree names ReclaimGraphSession: a variable or a parameter declaration, in any scope
    # and letter case; a command parameter of that name on any command, or a shorter prefix of it on a
    # call of Initialize-OERAuth, which PowerShell binds to the same switch (-R is enough); and a string
    # constant or an expandable string whose text holds the name -- a member name, a hashtable key, an
    # index, a quoted or a bareword string. A comment is a token, never an AST node, so help text and
    # comments naming the switch are not references.
    function Find-OERReclaimGraphSessionName {
        param($Ast)

        $Ast.FindAll({
                $Node = $args[0]
                if ($Node -is [System.Management.Automation.Language.VariableExpressionAst]) {
                    return (($Node.VariablePath.UserPath -replace '^[A-Za-z]+:', '') -eq 'ReclaimGraphSession')
                }
                if ($Node -is [System.Management.Automation.Language.CommandParameterAst]) {
                    if ($Node.ParameterName -eq 'ReclaimGraphSession') { return $true }
                    return ($Node.ParameterName.Length -gt 0 -and
                        $Node.Parent -is [System.Management.Automation.Language.CommandAst] -and
                        (Resolve-OERTransportCommandName -Name $Node.Parent.GetCommandName()) -eq 'Initialize-OERAuth' -and
                        'ReclaimGraphSession'.StartsWith($Node.ParameterName, [System.StringComparison]::OrdinalIgnoreCase))
                }
                if ($Node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or
                    $Node -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) {
                    return ($Node.Value -match 'ReclaimGraphSession')
                }
                return $false
            }, $true)
    }

    # True when $Ast is the variable $Name, read without any scope: prefix and in any letter case.
    function Test-OERVariableNamed {
        param($Ast, [string]$Name)

        return ($Ast -is [System.Management.Automation.Language.VariableExpressionAst] -and
            (($Ast.VariablePath.UserPath -replace '^[A-Za-z]+:', '') -eq ($Name -replace '^[A-Za-z]+:', '')))
    }

    # THE FOUR WAYS A KEY IS WRITTEN INTO A SPLAT (BL-93). Every key node -- a constant string -- that
    # $Scope writes into the hashtable held in the variable $Variable (named without its scope: prefix,
    # in any letter case), in these four shapes and no other:
    #   1. a member assignment            $V.Key = ...
    #   2. an index assignment            $V['Key'] = ...
    #   3. a hashtable literal assigned   $V = @{ Key = ... }   or   $V += @{ Key = ... }
    #   4. an Add call                    $V.Add('Key', ...)
    # Not returned: a key that is not a constant (held in a variable, or built at run time), a key merged
    # in from another variable ($V += $Other), a literal wrapped in a cast or [ordered], and a write made
    # outside $Scope. The whole scope is searched, nested script blocks and functions included.
    function Find-OERSplatKeyWrite {
        param($Scope, [string]$Variable)

        $Writes = $Scope.FindAll({
                $args[0] -is [System.Management.Automation.Language.AssignmentStatementAst] -or
                $args[0] -is [System.Management.Automation.Language.InvokeMemberExpressionAst]
            }, $true)
        foreach ($Write in $Writes) {
            if ($Write -is [System.Management.Automation.Language.InvokeMemberExpressionAst]) {
                # 4. $V.Add('Key', ...)
                $Arguments = @($Write.Arguments)
                if ((Test-OERVariableNamed -Ast $Write.Expression -Name $Variable) -and
                    $Write.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                    $Write.Member.Value -eq 'Add' -and $Arguments.Count -gt 0 -and
                    $Arguments[0] -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                    $Arguments[0]
                }
                continue
            }
            $Left = $Write.Left
            if ($Left -is [System.Management.Automation.Language.MemberExpressionAst]) {
                # 1. $V.Key = ...
                if ((Test-OERVariableNamed -Ast $Left.Expression -Name $Variable) -and
                    $Left.Member -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                    $Left.Member
                }
            } elseif ($Left -is [System.Management.Automation.Language.IndexExpressionAst]) {
                # 2. $V['Key'] = ...
                if ((Test-OERVariableNamed -Ast $Left.Target -Name $Variable) -and
                    $Left.Index -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                    $Left.Index
                }
            } elseif ((Test-OERVariableNamed -Ast $Left -Name $Variable) -and
                $Write.Operator -in [System.Management.Automation.Language.TokenKind]::Equals, [System.Management.Automation.Language.TokenKind]::PlusEquals) {
                # 3. $V = @{ Key = ... } or $V += @{ Key = ... }: the hashtable must be the whole
                # right-hand side, so a literal handed to a command is not the splat's. The parser gives
                # a lone expression as a CommandExpressionAst, not as a pipeline of one element; both
                # forms are read.
                $Elements = if ($Write.Right -is [System.Management.Automation.Language.PipelineAst]) { @($Write.Right.PipelineElements) } else { @($Write.Right) }
                if ($Elements.Count -eq 1 -and $Elements[0] -is [System.Management.Automation.Language.CommandExpressionAst] -and
                    $Elements[0].Expression -is [System.Management.Automation.Language.HashtableAst]) {
                    foreach ($Pair in $Elements[0].Expression.KeyValuePairs) {
                        if ($Pair.Item1 -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $Pair.Item1 }
                    }
                }
            }
        }
    }

    # Every abbreviated ReclaimGraphSession key written into a hashtable that is splatted into a call of
    # Initialize-OERAuth (BL-93): a splat binds an abbreviated key exactly as the command line binds an
    # abbreviated parameter, so `$P = @{ Recl = $true }; Initialize-OERAuth @P` passes the switch. For
    # each splatted variable of each such call, the writes are read (Find-OERSplatKeyWrite) in the
    # call's nearest enclosing function, or in $Ast itself when there is none. A key is reported when it
    # is a shorter prefix of the name in any letter case: the full name is a string constant, so
    # Find-OERReclaimGraphSessionName already reports it, and counting it twice would only double an
    # owner's sites. Each key node is reported once, however many calls splat its variable. -Census, when
    # given, counts the splatted variables read (Calls) and the distinct keys read from their writes
    # (Keys), whatever their names, so the real tree's scan can show it read the tree's splats.
    function Find-OERReclaimSplatKey {
        param($Ast, [hashtable]$Census)

        $FullName = 'ReclaimGraphSession'
        $Read = [System.Collections.Generic.HashSet[object]]::new()
        foreach ($Call in @(Find-OERCallNamed -Ast $Ast -Name 'Initialize-OERAuth')) {
            foreach ($Element in $Call.CommandElements) {
                if ($Element -isnot [System.Management.Automation.Language.VariableExpressionAst] -or -not $Element.Splatted) { continue }
                if ($null -ne $Census) { $Census.Calls++ }
                $Scope = $Call.Parent
                while ($null -ne $Scope -and -not [System.Object]::ReferenceEquals($Scope, $Ast) -and
                    $Scope -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
                    $Scope = $Scope.Parent
                }
                if ($null -eq $Scope) { $Scope = $Ast }
                foreach ($Key in @(Find-OERSplatKeyWrite -Scope $Scope -Variable $Element.VariablePath.UserPath)) {
                    if (-not $Read.Add($Key)) { continue }
                    if ($null -ne $Census) { $Census.Keys++ }
                    $Value = [string]$Key.Value
                    if ($Value.Length -gt 0 -and $Value.Length -lt $FullName.Length -and
                        $FullName.StartsWith($Value, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $Key
                    }
                }
            }
        }
    }

    # A file whose text names ReclaimGraphSession is parsed again and searched whole. Any other file can
    # bind the switch only through an abbreviated parameter on an Initialize-OERAuth call, so only the
    # call nodes Pass 1 kept for the sign-in call-site rule are searched there -- or through an
    # abbreviated key splatted into one, so its top-level function is searched for those
    # (Find-OERReclaimSplatKey). A call outside that function is a violation of the sign-in call-site
    # rule below on its own.
    $script:reclaimOwnerPaths = @('source\Private\Initialize-OERAuth.ps1', 'source\Public\Connect-OER.ps1')
    $script:reclaimOwnerSites = @{}
    foreach ($Owner in $script:reclaimOwnerPaths) { $script:reclaimOwnerSites[$Owner] = 0 }
    $script:reclaimViolations = [System.Collections.Generic.List[string]]::new()
    $script:reclaimFilesSearched = 0
    $script:reclaimSplatCensus = @{ Calls = 0; Keys = 0 }
    $ReclaimUnits = @{}
    foreach ($Unit in $script:sourceUnits) { $ReclaimUnits[$Unit.RelativePath] = $Unit }
    foreach ($File in $script:hygieneFiles) {
        if ($File.RelativePath -notmatch '^source[\\/]') { continue }
        if ($File.Extension -notin '.ps1', '.psm1', '.psd1') { continue }
        $Relative = $File.RelativePath -replace '/', '\'
        $References = @()
        $SplatKeys = @()
        if ($File.Text -match 'ReclaimGraphSession') {
            $script:reclaimFilesSearched++
            $ReclaimTokens = $null
            $ReclaimErrors = $null
            $ReclaimAst = [System.Management.Automation.Language.Parser]::ParseInput(
                $File.Text, $File.Path, [ref]$ReclaimTokens, [ref]$ReclaimErrors)
            if ($ReclaimErrors.Count -gt 0) {
                $script:reclaimViolations.Add(('{0} -- names ReclaimGraphSession and does not parse, so its references cannot be placed' -f $Relative))
                continue
            }
            $References = @(Find-OERReclaimGraphSessionName -Ast $ReclaimAst)
            $SplatKeys = @(Find-OERReclaimSplatKey -Ast $ReclaimAst -Census $script:reclaimSplatCensus)
        } elseif ($ReclaimUnits.ContainsKey($Relative)) {
            $References = @(foreach ($Call in $ReclaimUnits[$Relative].SignInCalls) { Find-OERReclaimGraphSessionName -Ast $Call })
            if ($null -ne $ReclaimUnits[$Relative].Definition) {
                $SplatKeys = @(Find-OERReclaimSplatKey -Ast $ReclaimUnits[$Relative].Definition -Census $script:reclaimSplatCensus)
            }
        }
        # A splat key counts exactly as a reference does; its line names the key and the splat.
        $Sites = @(
            foreach ($Reference in $References) { '{0}:{1} -- {2}' -f $Relative, $Reference.Extent.StartLineNumber, $Reference.Extent.Text }
            foreach ($Key in $SplatKeys) {
                "{0}:{1} -- key '{2}' of a hashtable splatted into Initialize-OERAuth, which binds -ReclaimGraphSession" -f
                $Relative, $Key.Extent.StartLineNumber, $Key.Value
            }
        )
        foreach ($Site in $Sites) {
            if ($script:reclaimOwnerSites.ContainsKey($Relative)) {
                $script:reclaimOwnerSites[$Relative]++
            } else {
                $script:reclaimViolations.Add($Site)
            }
        }
    }
    $script:reclaimStale = [System.Collections.Generic.List[string]]::new()
    foreach ($Owner in $script:reclaimOwnerPaths) {
        if ($script:reclaimOwnerSites[$Owner] -gt 0) { continue }
        $script:reclaimStale.Add(('{0} -- listed as an owner of ReclaimGraphSession, but names it nowhere (or is not among the scanned files)' -f $Owner))
    }

    # Known answers for the reclaim scan: the number of references each miniature must report.
    $script:reclaimKnownAnswers = @(
        @{ Case = 'the switch on an Initialize-OERAuth call'; Expect = 1; Text = 'Initialize-OERAuth -TenantId $T -ReclaimGraphSession' }
        @{ Case = 'the switch with a value, on another command'; Expect = 1; Text = 'Connect-Something -ReclaimGraphSession:$true' }
        @{ Case = 'an abbreviated switch on an Initialize-OERAuth call'; Expect = 1; Text = 'Initialize-OERAuth -IncludeARM -Reclaim' }
        @{ Case = 'a one-letter switch in lower case on a module-qualified call'; Expect = 1; Text = 'Omnicit.EntraRBAC\Initialize-OERAuth -r' }
        @{ Case = 'a member assignment'; Expect = 1; Text = '$AuthParams.ReclaimGraphSession = $true' }
        @{ Case = 'a hashtable key'; Expect = 1; Text = '$P = @{ ReclaimGraphSession = $true }' }
        @{ Case = 'a quoted hashtable key in another letter case'; Expect = 1; Text = '$P = @{ ''reclaimgraphsession'' = $true }' }
        @{ Case = 'an index string'; Expect = 1; Text = '$P[''ReclaimGraphSession''] = $true' }
        @{ Case = 'a parameter declaration'; Expect = 1; Text = 'function F { param([switch]$ReclaimGraphSession) }' }
        @{ Case = 'a scope-qualified variable'; Expect = 1; Text = 'if ($script:ReclaimGraphSession) { }' }
        @{ Case = 'an expandable string'; Expect = 1; Text = '$Line = "-ReclaimGraphSession:$Value"' }
        @{ Case = 'a comment'; Expect = 0; Text = "# Initialize-OERAuth -ReclaimGraphSession`n`$X = 1" }
        @{ Case = 'help text'; Expect = 0; Text = "function F {`n<#`n.PARAMETER ReclaimGraphSession`nNot code.`n#>`nparam() }" }
        @{ Case = 'an abbreviation on another command'; Expect = 0; Text = 'Get-ChildItem -R' }
        @{ Case = 'another switch of Initialize-OERAuth'; Expect = 0; Text = 'Initialize-OERAuth -IncludeARM -ForceRefresh' }
        @{ Case = 'a longer variable name'; Expect = 0; Text = '$ReclaimGraphSessionAfter = 1' }
        @{ Case = 'an abbreviated key in a hashtable literal splatted into Initialize-OERAuth'; Expect = 1; Text = '$P = @{ Recl = $true }; Initialize-OERAuth @P' }
        @{ Case = 'an abbreviated key set as a member of the splat'; Expect = 1; Text = '$P = @{}; $P.Rec = $true; Initialize-OERAuth @P' }
        @{ Case = 'a one-letter key set by index, in lower case'; Expect = 1; Text = '$P = @{}; $P[''r''] = $true; Initialize-OERAuth @P' }
        @{ Case = 'an abbreviated key added with Add'; Expect = 1; Text = '$P = @{}; $P.Add(''Reclaim'', $true); Initialize-OERAuth @P' }
        @{ Case = 'an abbreviated key added with += on a module-qualified call'; Expect = 1; Text = '$P = @{ TenantId = $T }; $P += @{ ReclaimGraph = $true }; Omnicit.EntraRBAC\Initialize-OERAuth @P' }
        @{ Case = 'an abbreviated key inside the function that splats it'; Expect = 1; Text = 'function F { $P = @{ Rec = $true }; Initialize-OERAuth @P }' }
        @{ Case = 'other keys splatted into Initialize-OERAuth'; Expect = 0; Text = '$P = @{ TenantId = $T; IncludeARM = $true }; $P.ForceRefresh = $true; Initialize-OERAuth @P' }
        @{ Case = 'an abbreviated key splatted into another command'; Expect = 0; Text = '$P = @{ Recl = $true }; Get-Thing @P' }
        @{ Case = 'an abbreviated key in a hashtable that is not the splat'; Expect = 0; Text = '$Q = @{ Recl = $true }; $P = @{}; Initialize-OERAuth @P' }
        @{ Case = 'an abbreviated key written in another function'; Expect = 0; Text = 'function G { $P = @{ Rec = $true } }; function F { Initialize-OERAuth @P }' }
    )
    $script:reclaimKnownAnswerFailures = [System.Collections.Generic.List[string]]::new()
    foreach ($Case in $script:reclaimKnownAnswers) {
        $CaseTokens = $null
        $CaseErrors = $null
        $CaseAst = [System.Management.Automation.Language.Parser]::ParseInput($Case.Text, [ref]$CaseTokens, [ref]$CaseErrors)
        $Got = @(Find-OERReclaimGraphSessionName -Ast $CaseAst).Count + @(Find-OERReclaimSplatKey -Ast $CaseAst).Count
        if ($CaseErrors.Count -gt 0 -or $Got -ne $Case.Expect) {
            $script:reclaimKnownAnswerFailures.Add(('{0} -- expected {1} reference(s), got {2}{3}' -f
                    $Case.Case, $Case.Expect, $Got, $(if ($CaseErrors.Count -gt 0) { ' with a parse error' } else { '' })))
        }
    }

    # --- No file under source/ calls Connect-OER (BL-93; see WHO MAY NAME THE RECLAIM). ---
    # Connect-OER passes -ReclaimGraphSession on its own, so a call of it is a reclaim no name scan sees.
    # The command names Pass 1 collected per file decide which files call it (the name module-qualified
    # or not, and a quoted name after & as well); only those files are parsed again, from the text
    # already read, so each call is reported with its line. A name built at run time is not seen.
    # One function does the detection and the placement, for the real tree here and for the miniatures
    # of the Connect-OER It, the pattern Get-OERSignInCallSiteReport follows. It reports how many units
    # it examined (Units), how many Connect-OER calls their collected names hold (Named), how many of
    # those it placed again in the parsed text (Placed), and one line per placed call plus one per file
    # whose two counts differ (Lines). $TextByPath maps a unit's relative path to its text.
    function Get-OERConnectOerCallerReport {
        param([object[]]$Units, [hashtable]$TextByPath)

        $Report = [PSCustomObject]@{
            Units  = 0
            Named  = 0
            Placed = 0
            Lines  = [System.Collections.Generic.List[string]]::new()
        }
        foreach ($Unit in $Units) {
            $Report.Units++
            $Count = @($Unit.CommandNames | Where-Object { (Resolve-OERTransportCommandName -Name $_) -eq 'Connect-OER' }).Count
            if ($Count -eq 0) { continue }
            $Report.Named += $Count
            $CallerText = $TextByPath[$Unit.RelativePath]
            $CallerCalls = @()
            if ($null -ne $CallerText) {
                $CallerErrors = $null
                $CallerAst = [System.Management.Automation.Language.Parser]::ParseInput($CallerText, [ref]$null, [ref]$CallerErrors)
                $CallerCalls = @(Find-OERCallNamed -Ast $CallerAst -Name 'Connect-OER')
            }
            $Report.Placed += $CallerCalls.Count
            foreach ($Call in $CallerCalls) {
                $Report.Lines.Add(('{0}:{1} -- calls Connect-OER: {2}' -f
                        $Unit.RelativePath, $Call.Extent.StartLineNumber, ($Call.Extent.Text -split "`n")[0].Trim()))
            }
            if ($CallerCalls.Count -ne $Count) {
                $Report.Lines.Add(('{0} -- calls Connect-OER {1} time(s) by the names Pass 1 collected, and {2} call(s) were placed again' -f
                        $Unit.RelativePath, $Count, $CallerCalls.Count))
            }
        }
        return $Report
    }

    $SourceTextByPath = @{}
    foreach ($File in $script:hygieneFiles) {
        if ($File.RelativePath -match '^source[\\/]') { $SourceTextByPath[($File.RelativePath -replace '/', '\')] = $File.Text }
    }
    $script:connectOerReport = Get-OERConnectOerCallerReport -Units $script:sourceUnits -TextByPath $SourceTextByPath
    $script:connectOerCallers = $script:connectOerReport.Lines

    # --- A tenant is forwarded only when it is set (BL-96; see WHO MAY FORWARD A TENANT in the Pass 9
    # comment). ---
    # The commands that sign in: Initialize-OERAuth, every module function whose collected command names
    # include a name that resolves to it, and every module function that reaches one of those along
    # $script:callEdges. A boolean fixed point, the shape transportReach takes in Pass 2, so a cycle is
    # a non-event.
    $SignInReach = @{ 'Initialize-OERAuth' = $true }
    foreach ($Unit in $script:sourceUnits) {
        if (-not $Unit.FunctionName) { continue }
        $Direct = $SignInReach[$Unit.FunctionName] -eq $true
        foreach ($Name in $Unit.CommandNames) {
            if ((Resolve-OERTransportCommandName -Name $Name) -eq 'Initialize-OERAuth') { $Direct = $true; break }
        }
        $SignInReach[$Unit.FunctionName] = $Direct
    }
    # The seeds alone -- Initialize-OERAuth and its direct callers -- so the It can tell the set the call
    # edges add from the set the seeds already are.
    $script:signInDirectCommands = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($Name in @($SignInReach.Keys)) {
        if ($SignInReach[$Name]) { $null = $script:signInDirectCommands.Add($Name) }
    }
    $Changed = $true
    while ($Changed) {
        $Changed = $false
        foreach ($Unit in $script:sourceUnits) {
            if (-not $Unit.FunctionName) { continue }
            if ($SignInReach[$Unit.FunctionName]) { continue }
            foreach ($Edge in $script:callEdges[$Unit.FunctionName]) {
                if ($SignInReach[$Edge]) {
                    $SignInReach[$Unit.FunctionName] = $true
                    $Changed = $true
                    break
                }
            }
        }
    }
    $script:signInCommands = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($Name in @($SignInReach.Keys)) {
        if ($SignInReach[$Name]) { $null = $script:signInCommands.Add($Name) }
    }

    # Initialize-OERAuth's switch parameters: a switch takes no value, so the element after one on a call
    # of Initialize-OERAuth is a positional argument, not its value. The switches its own param block
    # declares are read from it, and -Verbose and -Debug join them when that param block carries
    # [CmdletBinding()], which adds both as common switches (final review F1: measured on a throwaway
    # function of the same shape, -Verbose 'x', -vb, -Debug, -db and the prefixes -V and -D each leave
    # the string to bind -TenantId by position). Their aliases vb and db are kept apart and matched whole
    # (Test-OERSignInSwitchName); PowerShell binds a prefix of an alias too, but the one shorter prefix
    # of either, v or d, is a prefix of Verbose or Debug already. Not read: an [Alias()] declared on a
    # switch, and -WhatIf and -Confirm, which SupportsShouldProcess would add; Initialize-OERAuth
    # declares neither.
    $script:signInSwitchParameters = [System.Collections.Generic.List[string]]::new()
    $script:signInSwitchAliases = [System.Collections.Generic.List[string]]::new()
    $SignInUnit = @($script:sourceUnits | Where-Object { $_.FunctionName -eq 'Initialize-OERAuth' })[0]
    if ($null -ne $SignInUnit -and $null -ne $SignInUnit.Definition.Body.ParamBlock) {
        foreach ($Parameter in $SignInUnit.Definition.Body.ParamBlock.Parameters) {
            if ($Parameter.StaticType -eq [System.Management.Automation.SwitchParameter]) {
                $script:signInSwitchParameters.Add($Parameter.Name.VariablePath.UserPath)
            }
        }
        foreach ($Attribute in $SignInUnit.Definition.Body.ParamBlock.Attributes) {
            if ($Attribute.TypeName.GetReflectionAttributeType() -eq [System.Management.Automation.CmdletBindingAttribute]) {
                $script:signInSwitchParameters.Add('Verbose')
                $script:signInSwitchParameters.Add('Debug')
                $script:signInSwitchAliases.Add('vb')
                $script:signInSwitchAliases.Add('db')
                break
            }
        }
    }

    # The sites that pass an unguarded tenant on by design. Each entry is matched on its file, its splat
    # variable and the exact text of its value, and must match exactly one site of the real tree.
    $script:tenantForwardExemptions = @(
        [PSCustomObject]@{ Path = 'source\Public\Connect-OER.ps1'; Splat = 'AuthParams'; Value = '$ResolvedTenant'
            Reason = 'Connect-OER''s own sign-in, the documented exception (CLAUDE.md, A10): $ResolvedTenant is the -TenantId it was given, a bound blank one refused first with InvalidTenantId, or the TenantId of the profile -TenantAlias names, which Get-OERConfiguration returns only when it is set; it is empty only when neither -TenantId nor -TenantAlias is bound, and Initialize-OERAuth reads that as no tenant named' }
        [PSCustomObject]@{ Path = 'source\Private\Invoke-OERGraphRequest.ps1'; Splat = 'ClaimsParams'; Value = '$TenantId'
            Reason = 'the Graph transport''s claims step-up renews the session''s own sign-in with the state''s tenant label as it is ($TenantId is assigned from $script:_OERAuthState.TenantId directly above), which a state Initialize-OERAuth built never holds empty (the tenant named, the label of the session it inherited, or organizations); the step-up has no state check of its own, but with no state its AuthMethod is $null as well, which the ValidateSet on Initialize-OERAuth''s -AuthMethod refuses at parameter binding, so that call fails before its body runs and the $null tenant is never read; this clears the tenant only, not that path: what the wrapper does after that binding failure is a separate, open finding (Sprint 10 step 10 final review, O1, read in the code and not run: outside a try and under a preference other than Stop it carries on past the error and retries the request without a step-up)' }
        [PSCustomObject]@{ Path = 'source\Private\Invoke-OERGraphRequest.ps1'; Splat = 'RefreshParams'; Value = '$script:_OERAuthState.TenantId'
            Reason = 'the Graph transport''s token-rejected refresh renews the session''s own sign-in with the state''s tenant label as it is; it runs only with a state ($TokenInvalid -and $script:_OERAuthState), whose label Initialize-OERAuth never leaves empty' }
        [PSCustomObject]@{ Path = 'source\Private\Invoke-OERArmRequest.ps1'; Splat = 'RefreshParams'; Value = '$script:_OERAuthState.TenantId'
            Reason = 'the ARM transport''s 401 refresh renews the session''s own sign-in with the state''s tenant label as it is; Invoke-ArmCallWithRefresh returns before it when there is no state, and Initialize-OERAuth never leaves the label of a state empty' }
    )
    foreach ($Exemption in $script:tenantForwardExemptions) {
        $Exemption | Add-Member -NotePropertyName Id -NotePropertyValue ('{0} @{1} TenantId = {2}' -f $Exemption.Path, $Exemption.Splat, $Exemption.Value)
    }

    # The expression a statement holds when it is one lone expression -- a pipeline of one
    # CommandExpressionAst, or that CommandExpressionAst itself (the parser gives the right-hand side of
    # an assignment either way) -- and the node unchanged otherwise.
    function Get-OERLoneExpression {
        param($Ast)

        if ($Ast -is [System.Management.Automation.Language.PipelineAst]) {
            $Elements = @($Ast.PipelineElements)
            if ($Elements.Count -eq 1) { $Ast = $Elements[0] }
        }
        if ($Ast -is [System.Management.Automation.Language.CommandExpressionAst] -and @($Ast.Redirections).Count -eq 0) {
            return $Ast.Expression
        }
        return $Ast
    }

    # The value a key node returned by Find-OERSplatKeyWrite is written with: the right-hand side of the
    # member or index assignment, the value of its pair in the hashtable literal, or the second argument
    # of .Add -- each as its lone expression. $null when the write carries none (an .Add with one
    # argument).
    function Get-OERSplatKeyValue {
        param($Key)

        $Parent = $Key.Parent
        $Value = $null
        if ($Parent -is [System.Management.Automation.Language.InvokeMemberExpressionAst]) {
            $Arguments = @($Parent.Arguments)
            if ($Arguments.Count -gt 1) { $Value = $Arguments[1] }
        } elseif ($Parent -is [System.Management.Automation.Language.HashtableAst]) {
            foreach ($Pair in $Parent.KeyValuePairs) {
                if ([System.Object]::ReferenceEquals($Pair.Item1, $Key)) { $Value = $Pair.Item2; break }
            }
        } elseif ($Parent.Parent -is [System.Management.Automation.Language.AssignmentStatementAst]) {
            $Value = $Parent.Parent.Right
        }
        if ($null -eq $Value) { return $null }
        return (Get-OERLoneExpression -Ast $Value)
    }

    # True when $Anchor lies in the body of an if or elseif clause -- never an else -- whose condition is
    # the lone variable $Value names (if ($TenantId) { ... }), at any depth above it.
    function Test-OERTenantForwardGuard {
        param($Anchor, $Value)

        $Child = $Anchor
        $Node = $Anchor.Parent
        while ($null -ne $Node) {
            if ($Node -is [System.Management.Automation.Language.IfStatementAst]) {
                foreach ($Clause in $Node.Clauses) {
                    if (-not [System.Object]::ReferenceEquals($Clause.Item2, $Child)) { continue }
                    $Condition = Get-OERLoneExpression -Ast $Clause.Item1
                    if ($Condition -is [System.Management.Automation.Language.VariableExpressionAst] -and
                        [string]::Equals($Condition.VariablePath.UserPath, $Value.VariablePath.UserPath, [System.StringComparison]::OrdinalIgnoreCase)) {
                        return $true
                    }
                }
            }
            $Child = $Node
            $Node = $Node.Parent
        }
        return $false
    }

    # True when $Name is a prefix, in any letter case, of one of Initialize-OERAuth's switch parameters
    # ($script:signInSwitchParameters), or one of their aliases whole ($script:signInSwitchAliases):
    # PowerShell binds it to that switch, which takes no value.
    function Test-OERSignInSwitchName {
        param([string]$Name)

        if ($Name.Length -eq 0) { return $false }
        foreach ($Switch in $script:signInSwitchParameters) {
            if ($Switch.StartsWith($Name, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
        foreach ($Alias in $script:signInSwitchAliases) {
            if ([string]::Equals($Alias, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
        return $false
    }

    # Every site under $Ast that passes -TenantId to a command in $SignInCommand: a parameter whose name
    # is a prefix of TenantId on such a call (its value the -TenantId:$X argument, or else the next
    # element), a TenantId key (any letter case) written by the call's nearest enclosing function -- or
    # $Ast, when there is none -- into a variable splatted into the call, in the four shapes
    # Find-OERSplatKeyWrite reads, and a positional argument written on a call of Initialize-OERAuth, whose
    # first parameter, -TenantId, binds by position 0 (one handed over in an array splat is not read). The
    # element after a parameter is that parameter's value -- never a positional argument -- unless the
    # parameter has one already (-Name:$X), the element is a parameter or a splat, or the call is of
    # Initialize-OERAuth and the name is a prefix of one of its switches, -Verbose and -Debug among them,
    # or one of their aliases vb and db whole (Test-OERSignInSwitchName). Each key node counts once,
    # however many calls splat its variable. A positional argument read here is always a violation, its
    # value never judged. Any other site is
    # guarded when its value is a non-empty string literal, or a variable and the site lies in the body of
    # an if or elseif clause whose condition is that variable alone (Test-OERTenantForwardGuard). An
    # unguarded site that an entry of $script:tenantForwardExemptions names exactly -- this $RelativePath,
    # the splat variable and the value's text -- goes to Exempted as that entry's Id; any other is a
    # violation. SignInCalls counts the calls of Initialize-OERAuth read for positional arguments.
    function Get-OERTenantForwardReport {
        param($Ast, [string[]]$SignInCommand, [string]$RelativePath)

        $Report = [PSCustomObject]@{
            Sites       = 0
            Violations  = [System.Collections.Generic.List[string]]::new()
            Exempted    = [System.Collections.Generic.List[string]]::new()
            SignInCalls = 0
        }
        $SignIn = [System.Collections.Generic.HashSet[string]]::new([string[]]@($SignInCommand), [System.StringComparer]::OrdinalIgnoreCase)
        $Read = [System.Collections.Generic.HashSet[object]]::new()
        $Found = [System.Collections.Generic.List[object]]::new()
        foreach ($Call in @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true))) {
            $Command = Get-OERCallName -CommandAst $Call
            if (-not $Command -or -not $SignIn.Contains($Command)) { continue }
            $IsInitialize = [string]::Equals($Command, 'Initialize-OERAuth', [System.StringComparison]::OrdinalIgnoreCase)
            if ($IsInitialize) { $Report.SignInCalls++ }
            $Elements = @($Call.CommandElements)
            for ($Index = 1; $Index -lt $Elements.Count; $Index++) {
                $Element = $Elements[$Index]
                if ($Element -is [System.Management.Automation.Language.CommandParameterAst]) {
                    $Next = $null
                    if ($null -eq $Element.Argument -and $Index + 1 -lt $Elements.Count -and
                        -not ($IsInitialize -and (Test-OERSignInSwitchName -Name $Element.ParameterName))) {
                        $Candidate = $Elements[$Index + 1]
                        if ($Candidate -isnot [System.Management.Automation.Language.CommandParameterAst] -and
                            -not ($Candidate -is [System.Management.Automation.Language.VariableExpressionAst] -and $Candidate.Splatted)) {
                            $Next = $Candidate
                        }
                    }
                    if ($Element.ParameterName.Length -gt 0 -and
                        'TenantId'.StartsWith($Element.ParameterName, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $Value = if ($null -ne $Element.Argument) { $Element.Argument } else { $Next }
                        $Found.Add([PSCustomObject]@{ Anchor = $Element; Value = $Value; Splat = ''; Command = $Command; Positional = $false
                                Through = ('the parameter -{0}' -f $Element.ParameterName) })
                    }
                    # The value is the parameter's, so it is never read again as a positional argument.
                    if ($null -ne $Next) { $Index++ }
                } elseif ($Element -is [System.Management.Automation.Language.VariableExpressionAst] -and $Element.Splatted) {
                    $Scope = $Call.Parent
                    while ($null -ne $Scope -and -not [System.Object]::ReferenceEquals($Scope, $Ast) -and
                        $Scope -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
                        $Scope = $Scope.Parent
                    }
                    if ($null -eq $Scope) { $Scope = $Ast }
                    $Splat = $Element.VariablePath.UserPath
                    foreach ($Key in @(Find-OERSplatKeyWrite -Scope $Scope -Variable $Splat)) {
                        if (-not [string]::Equals([string]$Key.Value, 'TenantId', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                        if (-not $Read.Add($Key)) { continue }
                        $Found.Add([PSCustomObject]@{ Anchor = $Key; Value = (Get-OERSplatKeyValue -Key $Key); Splat = $Splat; Command = $Command; Positional = $false
                                Through = ('the key {0} of the splat @{1}' -f $Key.Value, $Splat) })
                    }
                } elseif ($IsInitialize) {
                    $Found.Add([PSCustomObject]@{ Anchor = $Element; Value = $Element; Splat = ''; Command = $Command; Positional = $true
                            Through = 'a positional argument' })
                }
            }
        }
        foreach ($Site in $Found) {
            $Report.Sites++
            if ($Site.Positional) {
                $Report.Violations.Add(("{0}:{1} -- passes the positional argument '{2}' to {3}, which binds it by position, the first to -TenantId; name the parameter" -f
                        $RelativePath, $Site.Anchor.Extent.StartLineNumber, $Site.Anchor.Extent.Text, $Site.Command))
                continue
            }
            $Value = $Site.Value
            if ($Value -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $Value.Value.Length -gt 0) { continue }
            if ($Value -is [System.Management.Automation.Language.VariableExpressionAst] -and
                (Test-OERTenantForwardGuard -Anchor $Site.Anchor -Value $Value)) { continue }
            $ValueText = if ($null -ne $Value) { $Value.Extent.Text } else { '' }
            $Exemption = @($script:tenantForwardExemptions | Where-Object {
                    [string]::Equals($_.Path, $RelativePath, [System.StringComparison]::OrdinalIgnoreCase) -and
                    [string]::Equals($_.Splat, $Site.Splat, [System.StringComparison]::OrdinalIgnoreCase) -and
                    [string]::Equals($_.Value, $ValueText, [System.StringComparison]::Ordinal) })
            if ($Exemption.Count -gt 0) {
                $Report.Exempted.Add($Exemption[0].Id)
                continue
            }
            $Report.Violations.Add(("{0}:{1} -- passes -TenantId to {2} through {3} as '{4}', which is neither a non-empty literal nor a variable an enclosing if tests" -f
                    $RelativePath, $Site.Anchor.Extent.StartLineNumber, $Site.Command, $Site.Through, $ValueText))
        }
        return $Report
    }

    # The real tree: every unit whose collected command names include a command that signs in is read
    # whole, from the tree Pass 1 parsed.
    $script:tenantForwardSites = 0
    $script:tenantForwardFiles = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $script:tenantForwardSiteFiles = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $script:tenantForwardViolations = [System.Collections.Generic.List[string]]::new()
    $script:tenantForwardExempted = [System.Collections.Generic.List[string]]::new()
    $script:tenantForwardSignInCalls = 0
    foreach ($Unit in $script:sourceUnits) {
        $CallsSignIn = $false
        foreach ($Name in $Unit.CommandNames) {
            if ($script:signInCommands.Contains([string](Resolve-OERTransportCommandName -Name $Name))) { $CallsSignIn = $true; break }
        }
        if (-not $CallsSignIn) { continue }
        $null = $script:tenantForwardFiles.Add($Unit.RelativePath)
        $ForwardReport = Get-OERTenantForwardReport -Ast $Unit.Ast -SignInCommand @($script:signInCommands) -RelativePath $Unit.RelativePath
        $script:tenantForwardSites += $ForwardReport.Sites
        $script:tenantForwardSignInCalls += $ForwardReport.SignInCalls
        if ($ForwardReport.Sites -gt 0) { $null = $script:tenantForwardSiteFiles.Add($Unit.RelativePath) }
        foreach ($Violation in $ForwardReport.Violations) { $script:tenantForwardViolations.Add($Violation) }
        foreach ($Id in $ForwardReport.Exempted) { $script:tenantForwardExempted.Add($Id) }
    }
    # Every exemption matches exactly one site: none is stale, and none covers a second site.
    $script:tenantForwardExemptionFailures = [System.Collections.Generic.List[string]]::new()
    foreach ($Exemption in $script:tenantForwardExemptions) {
        $Matched = @($script:tenantForwardExempted | Where-Object { $_ -eq $Exemption.Id }).Count
        if ($Matched -ne 1) {
            $script:tenantForwardExemptionFailures.Add(('{0} -- matched {1} site(s), not exactly one; reason it was written for: {2}' -f
                    $Exemption.Id, $Matched, $Exemption.Reason))
        }
    }

    # Known answers for the tenant-forward checker: the sites, the violations and the exempted sites
    # (none unless a case says so) each miniature must report, with three commands that sign in --
    # Initialize-OERAuth, a public cmdlet and a private helper -- in source\Public\Get-OERFixture.ps1
    # unless a case names another file.
    $script:tenantForwardKnownAnswers = @(
        @{ Case = 'a guarded member write'; Sites = 1; Violations = 0; Text = 'function F { $A = @{}; if ($TenantId) { $A.TenantId = $TenantId }; Initialize-OERAuth @A }' }
        @{ Case = 'an unguarded member write'; Sites = 1; Violations = 1; Text = 'function F { $A = @{}; $A.TenantId = $TenantId; Initialize-OERAuth @A }' }
        @{ Case = 'an unguarded direct parameter'; Sites = 1; Violations = 1; Text = 'function F { Initialize-OERAuth -TenantId $TenantId }' }
        @{ Case = 'a guarded direct parameter'; Sites = 1; Violations = 0; Text = 'function F { if ($TenantId) { Initialize-OERAuth -TenantId $TenantId } else { Initialize-OERAuth } }' }
        @{ Case = 'an unguarded hashtable literal'; Sites = 1; Violations = 1; Text = 'function F { $A = @{ TenantId = $TenantId }; Initialize-OERAuth @A }' }
        @{ Case = 'an unguarded index write'; Sites = 1; Violations = 1; Text = 'function F { $A = @{}; $A[''TenantId''] = $TenantId; Initialize-OERAuth @A }' }
        @{ Case = 'a write guarded by another variable'; Sites = 1; Violations = 1; Text = 'function F { $A = @{}; if ($Other) { $A.TenantId = $TenantId }; Initialize-OERAuth @A }' }
        @{ Case = 'a write in the else branch'; Sites = 1; Violations = 1; Text = 'function F { $A = @{}; if ($TenantId) { } else { $A.TenantId = $TenantId }; Initialize-OERAuth @A }' }
        @{ Case = 'a literal tenant'; Sites = 1; Violations = 0; Text = 'function F { Initialize-OERAuth -TenantId ''organizations'' }' }
        @{ Case = 'an abbreviated parameter'; Sites = 1; Violations = 1; Text = 'function F { Initialize-OERAuth -Tenant $TenantId }' }
        @{ Case = 'the colon form'; Sites = 1; Violations = 1; Text = 'function F { Initialize-OERAuth -TenantId:$TenantId }' }
        @{ Case = 'a public cmdlet that signs in'; Sites = 1; Violations = 1; Text = 'function F { Get-OERGroup -TenantId $TenantId -All }' }
        @{ Case = 'a command that does not sign in'; Sites = 0; Violations = 0; Text = 'function F { ConvertTo-OERInventory -TenantId $DocumentTenantId }' }
        @{ Case = 'a hashtable not splatted into a sign-in'; Sites = 0; Violations = 0; Text = 'function F { $C = @{ TenantId = $TenantId }; Export-Thing @C }' }
        @{ Case = 'the write in another function'; Sites = 0; Violations = 0; Text = 'function F { $A = @{}; $A.TenantId = $TenantId }; function G { Initialize-OERAuth @A }' }
        @{ Case = 'a key added with Add'; Sites = 1; Violations = 1; Text = 'function F { $A = @{}; $A.Add(''TenantId'', $TenantId); Initialize-OERAuth @A }' }
        @{ Case = 'a key added with +='; Sites = 1; Violations = 1; Text = 'function F { $A = @{}; $A += @{ TenantId = $TenantId }; Initialize-OERAuth @A }' }
        @{ Case = 'a module-qualified call'; Sites = 1; Violations = 1; Text = 'function F { Omnicit.EntraRBAC\Initialize-OERAuth -TenantId $TenantId }' }
        @{ Case = 'a guarded private sign-in'; Sites = 1; Violations = 0; Text = 'function F { $R = @{}; if ($TenantId) { $R.TenantId = $TenantId }; Resolve-OERReviewerScope @R }' }
        @{ Case = 'an empty literal'; Sites = 1; Violations = 1; Text = 'function F { Initialize-OERAuth -TenantId '''' }' }
        # The exemption matcher: file, splat variable and value text must all match an entry.
        @{ Case = 'the exempt ARM refresh shape in its own file'; Path = 'source\Private\Invoke-OERArmRequest.ps1'; Sites = 1; Violations = 0; Exempted = 1
            Text = 'function Invoke-ArmCallWithRefresh { $RefreshParams = @{ TenantId = $script:_OERAuthState.TenantId; ForceRefresh = $true }; Initialize-OERAuth @RefreshParams }' }
        @{ Case = 'the exempt value in another splat of that file'; Path = 'source\Private\Invoke-OERArmRequest.ps1'; Sites = 1; Violations = 1
            Text = 'function F { $Params = @{ TenantId = $script:_OERAuthState.TenantId }; Initialize-OERAuth @Params }' }
        @{ Case = 'another value in the exempt splat of that file'; Path = 'source\Private\Invoke-OERArmRequest.ps1'; Sites = 1; Violations = 1
            Text = 'function F { $RefreshParams = @{ TenantId = $CallTenant }; Initialize-OERAuth @RefreshParams }' }
        @{ Case = 'the exempt ARM refresh shape in another file'; Sites = 1; Violations = 1
            Text = 'function F { $RefreshParams = @{ TenantId = $script:_OERAuthState.TenantId }; Initialize-OERAuth @RefreshParams }' }
        @{ Case = 'a write guarded by an elseif'; Sites = 1; Violations = 0; Text = 'function F { $A = @{}; if ($Other) { } elseif ($TenantId) { $A.TenantId = $TenantId }; Initialize-OERAuth @A }' }
        @{ Case = 'a guarded colon form'; Sites = 1; Violations = 0; Text = 'function F { if ($TenantId) { Initialize-OERAuth -TenantId:$TenantId } }' }
        @{ Case = 'one key, its splat used by two calls'; Sites = 1; Violations = 1; Text = 'function F { $A = @{ TenantId = $TenantId }; Initialize-OERAuth @A; Initialize-OERAuth @A -IncludeARM }' }
        @{ Case = 'the key written twice into a splat used once'; Sites = 2; Violations = 1; Text = 'function F { $A = @{}; if ($TenantId) { $A.TenantId = $TenantId }; $A[''TenantId''] = $TenantId; Initialize-OERAuth @A }' }
        @{ Case = 'a -TenantId with no value'; Sites = 1; Violations = 1; Text = 'function F { Initialize-OERAuth -TenantId -IncludeARM }' }
        # A positional argument on Initialize-OERAuth binds -TenantId by position, and is always refused.
        @{ Case = 'a positional variable'; Sites = 1; Violations = 1; Text = 'function F { Initialize-OERAuth $TenantId }' }
        @{ Case = 'a positional empty literal'; Sites = 1; Violations = 1; Text = 'function F { Initialize-OERAuth '''' }' }
        @{ Case = 'a positional variable under an if on it'; Sites = 1; Violations = 1; Text = 'function F { if ($TenantId) { Initialize-OERAuth $TenantId } }' }
        @{ Case = 'a positional argument after a switch'; Sites = 1; Violations = 1; Text = 'function F { Initialize-OERAuth -IncludeARM $TenantId }' }
        # -Verbose and -Debug, which [CmdletBinding()] adds, are switches too, by name, by prefix and by
        # their aliases vb and db (final review F1).
        @{ Case = 'a positional argument after -Verbose'; Sites = 1; Violations = 1; Text = 'function F { Initialize-OERAuth -Verbose $TenantId }' }
        @{ Case = 'a positional argument after the alias -vb'; Sites = 1; Violations = 1; Text = 'function F { Initialize-OERAuth -vb $TenantId }' }
        @{ Case = 'a positional argument after -D, a prefix of -Debug'; Sites = 1; Violations = 1; Text = 'function F { Initialize-OERAuth -D $TenantId }' }
        @{ Case = 'a positional argument after the alias -DB'; Sites = 1; Violations = 1; Text = 'function F { Initialize-OERAuth -DB $TenantId }' }
        @{ Case = 'a guarded splat after -Verbose'; Sites = 1; Violations = 0; Text = 'function F { $A = @{}; if ($TenantId) { $A.TenantId = $TenantId }; Initialize-OERAuth -Verbose @A }' }
        @{ Case = 'a positional argument on a module-qualified call'; Sites = 1; Violations = 1; Text = 'function F { Omnicit.EntraRBAC\Initialize-OERAuth $TenantId }' }
        @{ Case = 'a guarded splat, a named value and a switch'; Sites = 1; Violations = 0; Text = 'function F { $A = @{}; if ($TenantId) { $A.TenantId = $TenantId }; Initialize-OERAuth @A -AuthMethod Interactive -IncludeARM }' }
        @{ Case = 'a positional argument on another command that signs in, a stated limit'; Sites = 0; Violations = 0; Text = 'function F { Get-OERGroup $TenantId }' }
    )
    $script:tenantForwardKnownAnswerFailures = [System.Collections.Generic.List[string]]::new()
    foreach ($Case in $script:tenantForwardKnownAnswers) {
        $CaseErrors = $null
        $CaseAst = [System.Management.Automation.Language.Parser]::ParseInput($Case.Text, [ref]$null, [ref]$CaseErrors)
        $CasePath = if ($Case.ContainsKey('Path')) { $Case.Path } else { 'source\Public\Get-OERFixture.ps1' }
        $CaseExempted = if ($Case.ContainsKey('Exempted')) { $Case.Exempted } else { 0 }
        $CaseReport = Get-OERTenantForwardReport -Ast $CaseAst -SignInCommand @('Initialize-OERAuth', 'Get-OERGroup', 'Resolve-OERReviewerScope') `
            -RelativePath $CasePath
        if ($CaseErrors.Count -gt 0 -or $CaseReport.Sites -ne $Case.Sites -or $CaseReport.Violations.Count -ne $Case.Violations -or
            $CaseReport.Exempted.Count -ne $CaseExempted) {
            $script:tenantForwardKnownAnswerFailures.Add(('{0} -- expected {1} site(s), {2} violation(s) and {3} exempted, got {4}, {5} and {6}{7}' -f
                    $Case.Case, $Case.Sites, $Case.Violations, $CaseExempted, $CaseReport.Sites, $CaseReport.Violations.Count,
                    $CaseReport.Exempted.Count, $(if ($CaseErrors.Count -gt 0) { ' with a parse error' } else { '' })))
        }
    }

    # --- Known answers: the checker above must refuse each way of leaving a statement ungated. ---
    # A guard that has only ever been shown green is a guard-shaped-but-inert test, so every case
    # here is a miniature of a real regression and carries the verdict it must reach. The
    # placeholders stand for the three gates (SESSION, LATCH, SUPERSEDE), a statement between the
    # latch and the supersession gate (GAP), one between the gates and the request (BETWEEN) and one
    # ahead of all of them (EARLY); a case passes '' for a gate it leaves out. No placeholder is a part
    # of another, and no gate text holds one, so the replacements cannot reach into each other.
    function New-OERGateFixtureText {
        param([string[]]$Lines, [string]$Session, [string]$Latch, [string]$Supersede, [string]$Gap = '', [string]$Between = '', [string]$Early = '', [string]$Access = $FixtureAccess)

        return (($Lines -join "`n").Replace('SESSION', $Session).Replace('LATCH', $Latch).Replace('GAP', $Gap).Replace('SUPERSEDE', $Supersede).Replace('ACCESS', $Access).Replace('BETWEEN', $Between).Replace('EARLY', $Early))
    }

    $FixtureSession = 'if ((Get-OERGraphSessionState) -eq ''Changed'') { throw (New-OERGraphSessionChangedError); return }'
    $FixtureLatch = '$R = Get-OERSignInRefusal; if ($null -ne $R) { throw (New-OERSignInRefusedError -Command $R); return }'
    $FixtureSupersede = '$S = Get-OERSignInSupersession; if ($null -ne $S) { throw (New-OERSignInSupersededError -Command $S); return }'
    $FixtureAccess = 'if ((Test-OERWriteRequest -Method $M -Uri $U -Transport ''Graph'') -and $script:_OERAuthState.Access -cne ''ReadWrite'') { throw (New-OERReadOnlySessionError -Method $M); return }'
    $FixtureAccessNoReturn = 'if ((Test-OERWriteRequest -Method $M -Uri $U -Transport ''Graph'') -and $script:_OERAuthState.Access -cne ''ReadWrite'') { throw (New-OERReadOnlySessionError -Method $M) }'
    $FixtureAccessOtherThrow = 'if ((Test-OERWriteRequest -Method $M -Uri $U -Transport ''Graph'') -and $script:_OERAuthState.Access -cne ''ReadWrite'') { throw (New-OERSignInRefusedError -Command $M); return }'
    $FixtureAccessNoRead = 'if ($script:_OERAuthState.Access -cne ''ReadWrite'') { throw (New-OERReadOnlySessionError -Method $M); return }'
    $FixtureLoop = @(
        'function Invoke-Fixture {'
        '    while ($true) {'
        '        SESSION'
        '        LATCH'
        '        GAP'
        '        SUPERSEDE'
        '        ACCESS'
        '        BETWEEN'
        '        try { Invoke-MgGraphRequest @InvokeParams } catch { throw }'
        '    }'
        '}'
    )
    $FixtureBeforeLoop = @(
        'function Invoke-Fixture {'
        '    SESSION'
        '    LATCH'
        '    SUPERSEDE'
        '    ACCESS'
        '    while ($true) {'
        '        try { Invoke-MgGraphRequest @InvokeParams } catch { throw }'
        '    }'
        '}'
    )
    $FixtureInsideTry = @(
        'function Invoke-Fixture {'
        '    while ($true) {'
        '        try { SESSION; LATCH; SUPERSEDE; ACCESS; Invoke-MgGraphRequest @InvokeParams } catch { throw }'
        '    }'
        '}'
    )
    $FixtureNested = @(
        'function Invoke-Fixture {'
        '    while ($true) {'
        '        if ($true) { SESSION; LATCH; SUPERSEDE; ACCESS }'
        '        try { Invoke-MgGraphRequest @InvokeParams } catch { throw }'
        '    }'
        '}'
    )
    $FixtureSecond = @(
        'function Invoke-Fixture {'
        '    while ($true) {'
        '        SESSION'
        '        LATCH'
        '        SUPERSEDE'
        '        ACCESS'
        '        try { Invoke-MgGraphRequest @InvokeParams } catch { throw }'
        '    }'
        '    try { Invoke-MgGraphRequest @Other } catch { throw }'
        '}'
    )
    $FixtureAuthInside = @(
        'function Invoke-Fixture {'
        '    while ($true) {'
        '        SESSION'
        '        LATCH'
        '        SUPERSEDE'
        '        ACCESS'
        '        try { Initialize-OERAuth @AuthParams; Invoke-MgGraphRequest @InvokeParams } catch { throw }'
        '    }'
        '}'
    )
    $FixtureAlias = @(
        'function Invoke-Fixture {'
        '    LATCH'
        '    SUPERSEDE'
        '    ACCESS'
        '    try { iwr @InvokeParams } catch { throw }'
        '}'
    )

    # The gates above an enclosing if, with the try (and, in one case, a sign-in) inside it: the shape
    # a climbing check used to accept, and the hole the review found.
    $FixtureIfBlock = @(
        'function Invoke-Fixture {'
        '    SESSION'
        '    LATCH'
        '    SUPERSEDE'
        '    ACCESS'
        '    if ($Run) {'
        '        BETWEEN'
        '        try { Invoke-MgGraphRequest @InvokeParams } catch { throw }'
        '    }'
        '}'
    )
    # A second send in a catch or finally block, behind a sleep and a sign-in, of a try whose body is
    # gated and holds its one send.
    $FixtureCatchSend = @(
        'function Invoke-Fixture {'
        '    while ($true) {'
        '        SESSION'
        '        LATCH'
        '        SUPERSEDE'
        '        ACCESS'
        '        try { Invoke-MgGraphRequest @InvokeParams } catch { Start-Sleep -Seconds 1; Initialize-OERAuth @AuthParams; return Invoke-MgGraphRequest @InvokeParams }'
        '    }'
        '}'
    )
    $FixtureFinallySend = @(
        'function Invoke-Fixture {'
        '    while ($true) {'
        '        SESSION'
        '        LATCH'
        '        SUPERSEDE'
        '        ACCESS'
        '        try { Invoke-MgGraphRequest @InvokeParams } catch { throw } finally { Invoke-MgGraphRequest @InvokeParams }'
        '    }'
        '}'
    )
    # A second send in the same gated try body, after a sleep and a sign-in, and a plain second send.
    $FixtureSleepThenSend = @(
        'function Invoke-Fixture {'
        '    while ($true) {'
        '        SESSION'
        '        LATCH'
        '        SUPERSEDE'
        '        ACCESS'
        '        try { Invoke-MgGraphRequest @InvokeParams; Start-Sleep -Seconds 1; Initialize-OERAuth @AuthParams; Invoke-MgGraphRequest @InvokeParams } catch { throw }'
        '    }'
        '}'
    )
    $FixtureTwoSends = @(
        'function Invoke-Fixture {'
        '    while ($true) {'
        '        SESSION'
        '        LATCH'
        '        SUPERSEDE'
        '        ACCESS'
        '        try { Invoke-MgGraphRequest @InvokeParams; Invoke-MgGraphRequest @Other } catch { throw }'
        '    }'
        '}'
    )
    # The real two-command shape of a Graph statement, and the same with a sign-in between its two calls.
    $FixtureTwoCommands = @(
        'function Invoke-Fixture {'
        '    while ($true) {'
        '        SESSION'
        '        LATCH'
        '        SUPERSEDE'
        '        ACCESS'
        '        try { if ($Direct) { return Invoke-MgGraphRequest @InvokeParams }; BETWEEN $Attempt = Invoke-GraphAttempt @InvokeParams } catch { throw }'
        '    }'
        '}'
    )

    # The ARM shape with bearer reads around its two gates: EARLY ahead of both, GAP between the latch
    # and the supersession gate, BETWEEN after both, and the clearing in the finally block, which is
    # not a marker.
    $FixtureArmBearer = @(
        'function Invoke-Fixture {'
        '    EARLY'
        '    LATCH'
        '    GAP'
        '    SUPERSEDE'
        '    ACCESS'
        '    BETWEEN'
        '    try { Invoke-WebRequest @InvokeParams } catch { throw } finally { $Plain = $null }'
        '}'
    )
    $FixturePlainByMember = '$Plain = [System.Net.NetworkCredential]::new('''', $script:_OERAuthState.ArmToken).Password'
    $FixturePlainByIndex = '$Plain = [System.Net.NetworkCredential]::new('''', $script:_OERAuthState[''ArmToken'']).Password'

    $FixtureLatchNoReturn = '$R = Get-OERSignInRefusal; if ($null -ne $R) { throw (New-OERSignInRefusedError -Command $R) }'
    $FixtureLatchOtherThrow = '$R = Get-OERSignInRefusal; if ($null -ne $R) { throw ''refused''; return }'
    $FixtureLatchNoRead = '$R = Get-OERSignInRefusal; if ($true) { throw (New-OERSignInRefusedError -Command $R); return }'
    $FixtureSessionNoReturn = 'if ((Get-OERGraphSessionState) -eq ''Changed'') { throw (New-OERGraphSessionChangedError) }'
    $FixtureSupersedeNoReturn = '$S = Get-OERSignInSupersession; if ($null -ne $S) { throw (New-OERSignInSupersededError -Command $S) }'
    # A latch gate copied and only half renamed: it reads the supersession but throws SignInRefused.
    $FixtureSupersedeOtherThrow = '$S = Get-OERSignInSupersession; if ($null -ne $S) { throw (New-OERSignInRefusedError -Command $S); return }'
    $FixtureSupersedeNoRead = '$S = Get-OERSignInSupersession; if ($true) { throw (New-OERSignInSupersededError -Command $S); return }'
    $FixtureSupersedeInCondition = 'if ($null -ne (Get-OERSignInSupersession)) { throw (New-OERSignInSupersededError -Command ''a command''); return }'
    $FixtureSupersedeNested = 'if ($Check) { ' + $FixtureSupersede + ' }'

    # What one statement of each shape must hold; a case without Counts is a one-send Graph statement.
    $CountsGraph = @{ 'Invoke-MgGraphRequest' = 1 }
    $CountsWeb = @{ 'Invoke-WebRequest' = 1 }
    $CountsBoth = @{ 'Invoke-MgGraphRequest' = 1; 'Invoke-GraphAttempt' = 1 }

    $FixtureCases = @(
        [PSCustomObject]@{ Name = 'all three gates, a benign statement between'; Statements = 1; Violations = 0; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede -Between '$A = $null') }
        [PSCustomObject]@{ Name = 'latch gate missing'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch '' -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'session gate missing, one required'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session '' -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'session gate missing, none required (the ARM shape)'; Statements = 1; Violations = 0; Session = $false
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session '' -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'latch gate throws and never returns'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatchNoReturn -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'session gate throws and never returns'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSessionNoReturn -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'latch gate throws something other than SignInRefused'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatchOtherThrow -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'latch gate never reads the refusal'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatchNoRead -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'Start-Sleep between the gates and the request'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede -Between 'Start-Sleep -Seconds 1') }
        [PSCustomObject]@{ Name = 'Initialize-OERAuth between the gates and the request'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede -Between 'Initialize-OERAuth @AuthParams') }
        [PSCustomObject]@{ Name = 'Initialize-OERAuth inside the transport statement, ahead of the request'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureAuthInside -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'gates before the retry loop'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureBeforeLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'gates inside the try that holds the request'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureInsideTry -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'gates nested in an if block, not direct statements'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureNested -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'a second, ungated transport statement'; Statements = 2; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureSecond -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'a gated call through an Invoke-WebRequest alias'; Statements = 1; Violations = 0; Session = $false; Counts = $CountsWeb
            Text = (New-OERGateFixtureText -Lines $FixtureAlias -Session '' -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'an ungated call through an Invoke-WebRequest alias'; Statements = 1; Violations = 1; Session = $false; Counts = $CountsWeb
            Text = (New-OERGateFixtureText -Lines $FixtureAlias -Session '' -Latch '' -Supersede '') }
        [PSCustomObject]@{ Name = 'gates above an enclosing if, the try inside it'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureIfBlock -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'gates above an enclosing if, a sign-in after them inside it'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureIfBlock -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede -Between 'Initialize-OERAuth @AuthParams') }
        [PSCustomObject]@{ Name = 'a second send in a catch block of a gated try'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureCatchSend -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'a second send in a finally block of a gated try'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureFinallySend -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'a second send after Start-Sleep and a sign-in in the same try body'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureSleepThenSend -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'two sends of one command in the same try body'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureTwoSends -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'the two-command Graph shape, gated'; Statements = 1; Violations = 0; Session = $true; Counts = $CountsBoth
            Text = (New-OERGateFixtureText -Lines $FixtureTwoCommands -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'a sign-in between the two calls of one statement'; Statements = 1; Violations = 1; Session = $true; Counts = $CountsBoth
            Text = (New-OERGateFixtureText -Lines $FixtureTwoCommands -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede -Between 'Initialize-OERAuth @AuthParams;') }

        # The supersession gate (A20), and the order of the three gates.
        [PSCustomObject]@{ Name = 'supersession gate missing'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede '') }
        [PSCustomObject]@{ Name = 'supersession gate missing, the ARM shape'; Statements = 1; Violations = 1; Session = $false; Counts = $CountsWeb
            Text = (New-OERGateFixtureText -Lines $FixtureArmBearer -Session '' -Latch $FixtureLatch -Supersede '') }
        [PSCustomObject]@{ Name = 'supersession gate throws SignInRefused, not SignInSuperseded'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersedeOtherThrow) }
        [PSCustomObject]@{ Name = 'supersession gate throws and never returns'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersedeNoReturn) }
        [PSCustomObject]@{ Name = 'supersession gate never reads the supersession'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersedeNoRead) }
        [PSCustomObject]@{ Name = 'supersession gate calling its reader in its own condition'; Statements = 1; Violations = 0; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersedeInCondition) }
        [PSCustomObject]@{ Name = 'supersession gate nested in an if block'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersedeNested) }
        [PSCustomObject]@{ Name = 'supersession gate ahead of the latch gate'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureSupersede -Supersede $FixtureLatch) }
        [PSCustomObject]@{ Name = 'supersession gate ahead of the latch gate, the ARM shape'; Statements = 1; Violations = 1; Session = $false; Counts = $CountsWeb
            Text = (New-OERGateFixtureText -Lines $FixtureArmBearer -Session '' -Latch $FixtureSupersede -Supersede $FixtureLatch) }
        [PSCustomObject]@{ Name = 'latch gate ahead of the session gate'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureLatch -Latch $FixtureSession -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'all three gates, a benign statement between the latch and the supersession gate'; Statements = 1; Violations = 0; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Gap '$A = $null' -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'Start-Sleep between the latch and the supersession gate'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Gap 'Start-Sleep -Seconds 1' -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'Initialize-OERAuth between the latch and the supersession gate'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Gap 'Initialize-OERAuth @AuthParams' -Supersede $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'Initialize-OERAuth between the session and the latch gate'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session ($FixtureSession + '; Initialize-OERAuth @AuthParams') -Latch $FixtureLatch -Supersede $FixtureSupersede) }

        # The access gate (D7, read-only session), and its place after the supersession gate.
        [PSCustomObject]@{ Name = 'access gate missing'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede -Access '') }
        [PSCustomObject]@{ Name = 'access gate missing, the ARM shape'; Statements = 1; Violations = 1; Session = $false; Counts = $CountsWeb
            Text = (New-OERGateFixtureText -Lines $FixtureArmBearer -Session '' -Latch $FixtureLatch -Supersede $FixtureSupersede -Access '') }
        [PSCustomObject]@{ Name = 'access gate throws and never returns'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede -Access $FixtureAccessNoReturn) }
        [PSCustomObject]@{ Name = 'access gate throws something other than ReadOnlySession'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede -Access $FixtureAccessOtherThrow) }
        [PSCustomObject]@{ Name = 'access gate never asks Test-OERWriteRequest'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede -Access $FixtureAccessNoRead) }
        [PSCustomObject]@{ Name = 'access gate ahead of the supersession gate'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureAccess -Access $FixtureSupersede) }
        [PSCustomObject]@{ Name = 'Initialize-OERAuth between the supersession and the access gate'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede ($FixtureSupersede + '; Initialize-OERAuth @AuthParams')) }
        [PSCustomObject]@{ Name = 'access gate nested in an if block'; Statements = 1; Violations = 1; Session = $true
            Text = (New-OERGateFixtureText -Lines $FixtureLoop -Session $FixtureSession -Latch $FixtureLatch -Supersede $FixtureSupersede -Access ('if ($Check) { ' + $FixtureAccess + ' }')) }
        [PSCustomObject]@{ Name = 'the bearer token materialized between the supersession and the access gate'; Statements = 1; Violations = 0; Session = $false; Counts = $CountsWeb; Bearer = 2
            Text = (New-OERGateFixtureText -Lines $FixtureArmBearer -Session '' -Latch $FixtureLatch -Supersede ($FixtureSupersede + '; ' + $FixturePlainByMember)) }

        # Bearer = the number of ARM bearer markers that must be found before the last gate, the
        # access gate, ends.
        [PSCustomObject]@{ Name = 'the ARM shape with both gates, the bearer token read by member after them'; Statements = 1; Violations = 0; Session = $false; Counts = $CountsWeb; Bearer = 0
            Text = (New-OERGateFixtureText -Lines $FixtureArmBearer -Session '' -Latch $FixtureLatch -Supersede $FixtureSupersede -Between $FixturePlainByMember) }
        [PSCustomObject]@{ Name = 'the bearer token read by index after both gates'; Statements = 1; Violations = 0; Session = $false; Counts = $CountsWeb; Bearer = 0
            Text = (New-OERGateFixtureText -Lines $FixtureArmBearer -Session '' -Latch $FixtureLatch -Supersede $FixtureSupersede -Between $FixturePlainByIndex) }
        [PSCustomObject]@{ Name = 'the bearer token read by single-quoted index ahead of the last gate'; Statements = 1; Violations = 0; Session = $false; Counts = $CountsWeb; Bearer = 1
            Text = (New-OERGateFixtureText -Lines $FixtureArmBearer -Session '' -Latch $FixtureLatch -Supersede $FixtureSupersede -Between $FixturePlainByMember -Early '$Early = $script:_OERAuthState[''ArmToken'']') }
        [PSCustomObject]@{ Name = 'the bearer token read by double-quoted index ahead of the last gate'; Statements = 1; Violations = 0; Session = $false; Counts = $CountsWeb; Bearer = 1
            Text = (New-OERGateFixtureText -Lines $FixtureArmBearer -Session '' -Latch $FixtureLatch -Supersede $FixtureSupersede -Between $FixturePlainByMember -Early '$Early = $script:_OERAuthState["ArmToken"]') }
        [PSCustomObject]@{ Name = 'the bearer token read by member ahead of the last gate'; Statements = 1; Violations = 0; Session = $false; Counts = $CountsWeb; Bearer = 1
            Text = (New-OERGateFixtureText -Lines $FixtureArmBearer -Session '' -Latch $FixtureLatch -Supersede $FixtureSupersede -Between $FixturePlainByMember -Early '$Early = $script:_OERAuthState.ArmToken') }
        [PSCustomObject]@{ Name = 'the bearer token materialized between the latch and the supersession gate'; Statements = 1; Violations = 0; Session = $false; Counts = $CountsWeb; Bearer = 2
            Text = (New-OERGateFixtureText -Lines $FixtureArmBearer -Session '' -Latch $FixtureLatch -Gap $FixturePlainByMember -Supersede $FixtureSupersede) }
    )

    $script:transportGateKnownAnswerCount = 0
    $script:transportGateKnownAnswerFailures = @()
    foreach ($Case in $FixtureCases) {
        $CaseTokens = $null
        $CaseErrors = $null
        $CaseAst = [System.Management.Automation.Language.Parser]::ParseInput($Case.Text, [ref]$CaseTokens, [ref]$CaseErrors)
        if ($CaseErrors.Count -gt 0) {
            $script:transportGateKnownAnswerFailures += '{0} -- the fixture does not parse: {1}' -f $Case.Name, $CaseErrors[0].Message
            continue
        }
        $CaseCounts = $Case.Counts
        if ($null -eq $CaseCounts) { $CaseCounts = $CountsGraph }
        $CaseReport = Get-OERTransportGateReport -Ast $CaseAst -FileLabel $Case.Name -OwnerFunction 'Invoke-Fixture' `
            -CallsPerStatement $CaseCounts -ExemptFunction '' -RequireSessionGate $Case.Session
        $script:transportGateKnownAnswerCount++
        if ($CaseReport.OwnerCount -ne 1 -or
            $CaseReport.Statements.Count -ne $Case.Statements -or
            $CaseReport.Violations.Count -ne $Case.Violations) {
            $script:transportGateKnownAnswerFailures += '{0} -- expected {1} transport statement(s) and {2} violation(s), got {3} and {4}' -f
                $Case.Name, $Case.Statements, $Case.Violations, $CaseReport.Statements.Count, $CaseReport.Violations.Count
        }
        if ($null -ne $Case.Bearer) {
            $CaseBearer = @(Get-OERArmBearerViolation -Report $CaseReport -FileLabel $Case.Name).Count
            if ($CaseBearer -ne $Case.Bearer) {
                $script:transportGateKnownAnswerFailures += '{0} -- expected {1} bearer marker(s) before the last gate ends, got {2}' -f
                    $Case.Name, $Case.Bearer, $CaseBearer
            }
        }
    }

    # --- Known answers for the pairing rule: a miniature of Initialize-OERAuth's two success ends. ---
    # CACHED is the cached return, CONNECTED the end of a new connection; each case fills both.
    $MemoryTemplate = @(
        'function Initialize-OERAuth {'
        '    $SignInCaller = Lock-OERSignIn'
        '    if ($Cached) {'
        '        CACHED'
        '        return'
        '    }'
        '    try {'
        '        Connect-Fixture @ConnectParams'
        '        CONNECTED'
        '    } finally {'
        '        $Secret = $null'
        '    }'
        '}'
    ) -join "`n"
    $MemoryPair = 'Unlock-OERSignIn -Invocation $SignInCaller; Register-OERSignInIdentity -Invocation $SignInCaller'
    $MemoryUnlock = 'Unlock-OERSignIn -Invocation $SignInCaller'
    $MemoryRegister = 'Register-OERSignInIdentity -Invocation $SignInCaller'

    $SignInMemoryCases = @(
        [PSCustomObject]@{ Name = 'both success ends release and remember'; Unlocks = 2; Registers = 2; Pairs = 2; Violations = 0
            Text = $MemoryTemplate.Replace('CACHED', $MemoryPair).Replace('CONNECTED', $MemoryPair) }
        [PSCustomObject]@{ Name = 'the Register missing after one Unlock'; Unlocks = 2; Registers = 1; Pairs = 1; Violations = 1
            Text = $MemoryTemplate.Replace('CACHED', $MemoryPair).Replace('CONNECTED', $MemoryUnlock) }
        [PSCustomObject]@{ Name = 'a Register with a different invocation variable'; Unlocks = 2; Registers = 2; Pairs = 1; Violations = 1
            Text = $MemoryTemplate.Replace('CACHED', $MemoryPair).Replace('CONNECTED', ($MemoryUnlock + '; Register-OERSignInIdentity -Invocation $Other')) }
        [PSCustomObject]@{ Name = 'a Register not directly after its Unlock'; Unlocks = 2; Registers = 2; Pairs = 1; Violations = 1
            Text = $MemoryTemplate.Replace('CACHED', $MemoryPair).Replace('CONNECTED', ($MemoryUnlock + '; Write-Verbose ''released''; ' + $MemoryRegister)) }
        [PSCustomObject]@{ Name = 'a Register ahead of its Unlock'; Unlocks = 2; Registers = 2; Pairs = 1; Violations = 1
            Text = $MemoryTemplate.Replace('CACHED', $MemoryPair).Replace('CONNECTED', ($MemoryRegister + '; ' + $MemoryUnlock)) }
        [PSCustomObject]@{ Name = 'a Register made conditional, in an if directly after its Unlock'; Unlocks = 2; Registers = 2; Pairs = 1; Violations = 1
            Text = $MemoryTemplate.Replace('CACHED', $MemoryPair).Replace('CONNECTED', ($MemoryUnlock + '; if ($Remember) { ' + $MemoryRegister + ' }')) }
        [PSCustomObject]@{ Name = 'a Register handed its invocation positionally'; Unlocks = 2; Registers = 2; Pairs = 1; Violations = 1
            Text = $MemoryTemplate.Replace('CACHED', $MemoryPair).Replace('CONNECTED', ($MemoryUnlock + '; Register-OERSignInIdentity $SignInCaller')) }
        [PSCustomObject]@{ Name = 'a second Register after a paired one, with no Unlock of its own'; Unlocks = 2; Registers = 3; Pairs = 2; Violations = 2
            Text = $MemoryTemplate.Replace('CACHED', ($MemoryPair + '; ' + $MemoryRegister)).Replace('CONNECTED', $MemoryPair) }
        # Not a pairing violation: the exact count of two pairs in the It is what refuses this one.
        [PSCustomObject]@{ Name = 'both calls of one success end removed'; Unlocks = 1; Registers = 1; Pairs = 1; Violations = 0
            Text = $MemoryTemplate.Replace('CACHED', $MemoryPair).Replace('CONNECTED', '') }
    )

    $script:signInMemoryKnownAnswerCount = 0
    $script:signInMemoryKnownAnswerFailures = @()
    foreach ($Case in $SignInMemoryCases) {
        $CaseTokens = $null
        $CaseErrors = $null
        $CaseAst = [System.Management.Automation.Language.Parser]::ParseInput($Case.Text, [ref]$CaseTokens, [ref]$CaseErrors)
        if ($CaseErrors.Count -gt 0) {
            $script:signInMemoryKnownAnswerFailures += '{0} -- the fixture does not parse: {1}' -f $Case.Name, $CaseErrors[0].Message
            continue
        }
        $CaseReport = Get-OERSignInMemoryReport -Ast $CaseAst -FileLabel $Case.Name
        $script:signInMemoryKnownAnswerCount++
        if ($CaseReport.Unlocks -ne $Case.Unlocks -or $CaseReport.Registers -ne $Case.Registers -or
            $CaseReport.Pairs -ne $Case.Pairs -or $CaseReport.Violations.Count -ne $Case.Violations) {
            $script:signInMemoryKnownAnswerFailures += '{0} -- expected {1} Unlock, {2} Register, {3} pair(s) and {4} violation(s), got {5}, {6}, {7} and {8}' -f
                $Case.Name, $Case.Unlocks, $Case.Registers, $Case.Pairs, $Case.Violations,
                $CaseReport.Unlocks, $CaseReport.Registers, $CaseReport.Pairs, $CaseReport.Violations.Count
        }
    }

    # --- Where every Initialize-OERAuth call stands: the call nodes Pass 1 kept per file. ---
    # The public-file count comes from the command names Pass 1 collected, the sites from the call
    # nodes it kept: fewer sites than files means the site scan lost calls the name scan still sees.
    $script:signInCallSites = 0
    $script:signInCallPublicSites = 0
    $script:signInCallPublicFiles = 0
    $script:signInCallFiles = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $script:signInCallTransportSites = @{}
    $script:signInCallViolations = [System.Collections.Generic.List[string]]::new()
    foreach ($TransportPath in @($script:signInCallSiteFunction.Keys)) { $script:signInCallTransportSites[$TransportPath] = 0 }
    foreach ($Unit in $script:sourceUnits) {
        $IsPublic = $Unit.RelativePath -match '^source\\Public\\'
        if ($IsPublic) {
            foreach ($Name in $Unit.CommandNames) {
                if ((Resolve-OERTransportCommandName -Name $Name) -eq 'Initialize-OERAuth') { $script:signInCallPublicFiles++; break }
            }
        }
        if (@($Unit.SignInCalls).Count -eq 0) { continue }

        $CallReport = Get-OERSignInCallSiteReport -Calls $Unit.SignInCalls -TopFunction $Unit.Definition -RelativePath $Unit.RelativePath
        $script:signInCallSites += $CallReport.Sites
        if ($IsPublic) { $script:signInCallPublicSites += $CallReport.Sites }
        $null = $script:signInCallFiles.Add($Unit.RelativePath)
        foreach ($Violation in $CallReport.Violations) { $script:signInCallViolations.Add($Violation) }
        if ($script:signInCallTransportSites.ContainsKey($Unit.RelativePath)) {
            $script:signInCallTransportSites[$Unit.RelativePath] = @($CallReport.Enclosing |
                    Where-Object { $_ -eq $script:signInCallSiteFunction[$Unit.RelativePath] }).Count
        }
    }

    # --- Known answers for the call-site rule, each a miniature with the verdict it must reach. ---
    $SignInCallCases = @(
        [PSCustomObject]@{ Name = 'a direct call in the begin block of a public cmdlet'; Path = 'source\Public\Get-OERFixture.ps1'; Sites = 1; Violations = 0
            Text = 'function Get-OERFixture { [CmdletBinding()] param() begin { Initialize-OERAuth @AuthParams } process { } }' }
        [PSCustomObject]@{ Name = 'a call in foreach, if and try statement blocks of the command''s own function'; Path = 'source\Public\Get-OERFixture.ps1'; Sites = 1; Violations = 0
            Text = 'function Get-OERFixture { begin { foreach ($T in $Tenants) { if ($T) { try { Initialize-OERAuth -TenantId $T } catch { throw } } } } }' }
        [PSCustomObject]@{ Name = 'a call inside & { }'; Path = 'source\Public\Get-OERFixture.ps1'; Sites = 1; Violations = 1
            Text = 'function Get-OERFixture { begin { & { Initialize-OERAuth @AuthParams } } }' }
        [PSCustomObject]@{ Name = 'a call inside a dot-sourced script block'; Path = 'source\Public\Get-OERFixture.ps1'; Sites = 1; Violations = 1
            Text = 'function Get-OERFixture { begin { . { Initialize-OERAuth @AuthParams } } }' }
        [PSCustomObject]@{ Name = 'a call inside a nested function of a public cmdlet'; Path = 'source\Public\Get-OERFixture.ps1'; Sites = 1; Violations = 1
            Text = 'function Get-OERFixture { begin { function Invoke-SignIn { Initialize-OERAuth @AuthParams }; Invoke-SignIn } }' }
        [PSCustomObject]@{ Name = 'a call inside a ForEach-Object script block'; Path = 'source\Public\Get-OERFixture.ps1'; Sites = 1; Violations = 1
            Text = 'function Get-OERFixture { begin { $Tenants | ForEach-Object { Initialize-OERAuth -TenantId $PSItem } } }' }
        [PSCustomObject]@{ Name = 'a call in no function at all'; Path = 'source\Public\Get-OERFixture.ps1'; Sites = 1; Violations = 1
            Text = 'Initialize-OERAuth @AuthParams' }
        [PSCustomObject]@{ Name = 'the Graph transport refreshes in Invoke-GraphSingle'; Path = 'source\Private\Invoke-OERGraphRequest.ps1'; Sites = 2; Violations = 0
            Text = 'function Invoke-OERGraphRequest { function Invoke-GraphSingle { if ($Claims) { Initialize-OERAuth @ClaimsParams }; if ($Rejected) { Initialize-OERAuth @RefreshParams } }; Invoke-GraphSingle }' }
        [PSCustomObject]@{ Name = 'the ARM transport refresh in Invoke-ArmCallWithRefresh'; Path = 'source\Private\Invoke-OERArmRequest.ps1'; Sites = 1; Violations = 0
            Text = 'function Invoke-OERArmRequest { function Invoke-ArmCallWithRefresh { Initialize-OERAuth @RefreshParams }; Invoke-ArmCallWithRefresh }' }
        [PSCustomObject]@{ Name = 'a Graph transport refresh moved out of Invoke-GraphSingle into another nested function'; Path = 'source\Private\Invoke-OERGraphRequest.ps1'; Sites = 1; Violations = 1
            Text = 'function Invoke-OERGraphRequest { function Invoke-GraphRefresh { Initialize-OERAuth @RefreshParams }; function Invoke-GraphSingle { Invoke-GraphRefresh }; Invoke-GraphSingle }' }
        [PSCustomObject]@{ Name = 'a call in the Graph wrapper''s own top-level function'; Path = 'source\Private\Invoke-OERGraphRequest.ps1'; Sites = 1; Violations = 1
            Text = 'function Invoke-OERGraphRequest { Initialize-OERAuth @AuthParams }' }
    )

    $script:signInCallKnownAnswerCount = 0
    $script:signInCallKnownAnswerFailures = @()
    foreach ($Case in $SignInCallCases) {
        $CaseTokens = $null
        $CaseErrors = $null
        $CaseAst = [System.Management.Automation.Language.Parser]::ParseInput($Case.Text, [ref]$CaseTokens, [ref]$CaseErrors)
        if ($CaseErrors.Count -gt 0) {
            $script:signInCallKnownAnswerFailures += '{0} -- the fixture does not parse: {1}' -f $Case.Name, $CaseErrors[0].Message
            continue
        }
        $CaseTop = $CaseAst.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false) |
            Select-Object -First 1
        $CaseReport = Get-OERSignInCallSiteReport -Calls @(Find-OERCallNamed -Ast $CaseAst -Name 'Initialize-OERAuth') `
            -TopFunction $CaseTop -RelativePath $Case.Path
        $script:signInCallKnownAnswerCount++
        if ($CaseReport.Sites -ne $Case.Sites -or $CaseReport.Violations.Count -ne $Case.Violations) {
            $script:signInCallKnownAnswerFailures += '{0} -- expected {1} call site(s) and {2} violation(s), got {3} and {4}' -f
                $Case.Name, $Case.Sites, $Case.Violations, $CaseReport.Sites, $CaseReport.Violations.Count
        }
    }
}

Describe 'Source encoding' -Tags 'SourceHygiene' {

    It 'finds authored files in every scanned root' {
        <#
            Guards the whole Describe: an empty collection would make every other It vacuously pass,
            because a foreach over nothing asserts nothing.

            Asserted PER ROOT, not as one total. A single total of 100 tolerated losing 76% of the
            tree, and losing the ENTIRE source/ root (208 files) or the entire tests/ root (214)
            still cleared it.

            Each floor sits just under its own root's real count, not at a shared round number. A
            floor of 190 against tests/ 214 left 24 files of slack -- enough for a small directory
            such as tests/Unit/Formats to vanish without tripping anything. This is defence in depth
            rather than the primary guard: the named-control assertion below is what actually catches
            an enumeration that breaks, and per-file QA gates catch a single deleted test. What a
            floor adds is a signal when a whole directory silently stops being scanned, and it only
            adds it while the slack stays small. Raise each number when the tree genuinely grows.
        #>
        $SourceCount = @($script:hygieneFiles | Where-Object { $_.RelativePath -match '^source[\\/]' }).Count
        $TestCount = @($script:hygieneFiles | Where-Object { $_.RelativePath -match '^tests[\\/]' }).Count

        $SourceCount | Should -BeGreaterThan 190 -Because (
            'source/ held 208 authored files at the time this gate was written; a scan that drops below 190 has lost a directory, not shrunk')
        $TestCount | Should -BeGreaterThan 205 -Because (
            'tests/ held 214 authored files at the time this gate was written; a scan that drops below 205 has lost a directory, not shrunk')
    }

    It 'scans the named control files' {
        # A named control cannot erode the way a threshold can. These two files are the ones whose
        # disappearance a count would hide: one per scanned root.
        $script:hygieneFilePaths.Contains('source\Private\Invoke-OERGraphRequest.ps1') |
            Should -BeTrue -Because 'the Graph wrapper must be in the encoding scan; if it is not, the source/ enumeration is broken'
        $script:hygieneFilePaths.Contains('tests\QA\sourcehygiene.tests.ps1') |
            Should -BeTrue -Because 'this gate scans itself; if it is not in its own collection, the tests/ enumeration is broken'
    }

    It 'contains no byte above 0x7F in any authored file' {
        $Offenders = foreach ($File in $script:hygieneFiles) {
            <#
                Fast path on the DECODED text. A single regex over one string costs ~0.08s across the
                whole tree; the per-byte foreach below costs ~3.5s, and CI is always cold, so that
                loop dominated tests/QA/ runtime for no benefit. Safe because invalid UTF-8 decodes
                to U+FFFD, which is itself above 0x7F, so a file that is not valid UTF-8 still trips
                the match -- as does a UTF-8 BOM, which decodes to U+FEFF.

                The byte-level count and offset are kept for the diagnostic and run only for a file
                already known to be dirty, so their per-byte work never touches the clean path.
            #>
            if ($File.Text -notmatch '[^\x00-\x7F]') { continue }

            $Count = 0
            foreach ($Byte in $File.Bytes) {
                if ($Byte -gt 0x7F) { $Count++ }
            }
            $FirstOffset = [Array]::FindIndex($File.Bytes, [Predicate[byte]] { param($B) $B -gt 0x7F })
            '{0} ({1} non-ASCII bytes, first at offset {2})' -f $File.RelativePath, $Count, $FirstOffset
        }
        $Offenders -join "`n" | Should -BeNullOrEmpty -Because @'
CLAUDE.md requires authored .ps1/.psd1/.psm1/.ps1xml files to be ASCII-only. Use -- instead of an
em-dash, straight quotes instead of smart quotes, and ASCII hyphens instead of box-drawing runs.
PSScriptAnalyzer's PSUseBOMForUnicodeEncodedFile does NOT cover this: it inverts to a pass the moment
the file gains a BOM, and it never sees anything under tests/ at all.
'@
    }

    It 'carries no UTF-8 BOM in any authored file' {
        $Offenders = foreach ($File in $script:hygieneFiles) {
            if ($File.Bytes.Length -ge 3 -and
                $File.Bytes[0] -eq 0xEF -and $File.Bytes[1] -eq 0xBB -and $File.Bytes[2] -eq 0xBF) {
                $File.RelativePath
            }
        }
        $Offenders -join "`n" | Should -BeNullOrEmpty -Because @'
CLAUDE.md requires authored files to be UTF-8 WITHOUT a BOM. A BOM also silently disables
PSScriptAnalyzer's PSUseBOMForUnicodeEncodedFile rule, so a BOM-carrying file can hide non-ASCII
content from the analyzer entirely. There is deliberately NO allow-list here: source/Private/Write-CmdletError.ps1
was the one historical exception (a verbatim copy from Omnicit.PIM) and commit b482b8c forked it, so
the exception no longer applies.
'@
    }
}

Describe 'Bearer-token hygiene' -Tags 'SourceHygiene' {

    It 'parses every scanned source file' {
        $script:parseFailures -join "`n" | Should -BeNullOrEmpty -Because @'
A source file that fails to parse produces no CommandAst and no CatchClauseAst, so it silently drops
out of BOTH the transport-file counter and the catch counter below -- an unterminated here-string at
the top of a file removes it from this gate without failing anything. Fix the syntax error; do not
exclude the file.
'@
    }

    It 'scans a meaningful number of catch clauses' {
        <#
            Without this, a detection bug that matched no files would make the gate below pass
            vacuously -- prove a guard can FAIL, not just that it can pass.

            The previous thresholds (50 files, 200 catches) tolerated losing 46% and 22% of the scan
            respectively. These were set just under the values measured after the call-closure
            widening (117 transport-reaching files, 318 catches of the 338 in source/). Measured again
            in Sprint 10 step 10: 151 transport-reaching files and 408 catches of the 438 in source/,
            so the floors now sit well under them -- a scan that lost up to 40 of those files, or up
            to 97 of those catches, would still pass.
        #>
        $script:scrubTransportFileCount | Should -BeGreaterThan 110
        $script:scrubCatchCount | Should -BeGreaterThan 310
    }

    It 'counts every catch of the named control file' {
        <#
            The named positive control. source/Private/Invoke-OERGraphRequest.ps1 is the module's
            Graph transport wrapper and the one file that can never legitimately leave this scan.
            The exact count is asserted rather than a floor so that a catch which stops being seen --
            because a parse broke, or the enumeration changed -- fails HERE with a clear cause instead
            of quietly shrinking a total. If a catch is genuinely added to or removed from that file,
            update this number deliberately.
        #>
        $ControlPath = 'source\Private\Invoke-OERGraphRequest.ps1'

        $script:scrubCatchByFile.ContainsKey($ControlPath) |
            Should -BeTrue -Because 'the Graph wrapper must be detected as a transport file; if it is not, transport detection is broken'
        # 11 -> 12 when the Retry-After header read was made shape-tolerant: the single
        # .Response.Headers.GetValues catch was replaced by two (one guarding the .Response.Headers
        # property read, one inside the Get-RetryAfterHeaderValue reader itself).
        # 12 -> 13 with -ExpectedErrorCode: ConvertTo-SoftFailureRecord guards the response rebuild, since
        # an exception escaping there would replace the Graph error the caller needs to see.
        # 13 -> 14 with issue #73 (a failure on page N no longer discards what was already read): the
        # -All paging loop wraps its Invoke-GraphSingle call in its OWN try/catch so it can attach
        # PartialValue/NextLink/PageNumber to the failing Exception before re-throwing -- a second,
        # separate catch clause from the ones already inside Invoke-GraphSingle, so it needs its own
        # scrub-first statement even though the inner function already scrubbed on its own paths. The
        # comment-based help's final .EXAMPLE also shows a try/catch, but that text lives inside the
        # <# ... #> block comment and produces no CatchClauseAst, so it is not part of this count.
        $script:scrubCatchByFile[$ControlPath] | Should -Be 14 -Because (
            'source/Private/Invoke-OERGraphRequest.ps1 holds 14 catch clauses and every one of them scrubs first')
    }

    It 'calls Remove-OERErrorRecord as the first statement of every Graph/ARM catch' {
        $script:scrubViolations -join "`n" | Should -BeNullOrEmpty -Because @'
CLAUDE.md SECURITY rule 6: the raw HttpRequestMessage stored in $Error carries Authorization: Bearer
<token> in plain text, so Remove-OERErrorRecord -Record $PSItem must be the FIRST statement of every
catch in a file that reaches Graph, ARM or a token acquisition -- directly or through any module
function it calls. The older $Error.Remove($PSItem) idiom never worked -- a module has its own
private $Error list, and the ErrorRecord bound to $PSItem is a different instance than the one
PowerShell appended to the caller's $global:Error, so reference-equality removal no-ops.
If a catch is genuinely exempt (no HTTP record can reach it), add it to $script:scrubExemptions with
a written reason rather than deleting this assertion.
'@
    }

    It 'classifies a file that calls transport by an alias or a module-qualified name as Pass 1 does, through the resolver gate 10 uses' {
        <#
            Known answers for Pass 1's own direct-transport test (BL-93). No file under source/ calls a
            transport command by an alias or a module-qualified name, so the real tree holds no positive
            control of that test; these miniatures are the control. Each is parsed, its command names are
            collected the way Pass 1 collects them (GetCommandName() of each CommandAst), and the very
            function Pass 1 calls, Test-OERCallsTransportDirectly, must reach the verdict. Pass 1 must also
            have classified every source unit through that function, so a Pass 1 that judges a file
            without it fails here.
        #>
        $script:pass1TransportClassifications | Should -Be $script:sourceUnits.Count -Because (
            'Pass 1 classifies every source file through Test-OERCallsTransportDirectly, the function the cases below run; a different count means Pass 1 judges transport some other way')
        $Files = @(
            @{ Text = 'function F { irm $U }'; Expect = $true }
            @{ Text = 'function F { iwr $U }'; Expect = $true }
            @{ Text = 'function F { Microsoft.PowerShell.Utility\Invoke-RestMethod -Uri $U }'; Expect = $true }
            @{ Text = 'function F { Invoke-OERGraphRequest -Uri $U }'; Expect = $true }
            @{ Text = 'function F { Get-ChildItem }'; Expect = $false }
        )
        foreach ($File in $Files) {
            $FileErrors = $null
            $FileAst = [System.Management.Automation.Language.Parser]::ParseInput($File.Text, [ref]$null, [ref]$FileErrors)
            $FileErrors.Count | Should -Be 0 -Because ('the miniature {0} must parse' -f $File.Text)
            $Names = @(foreach ($Call in $FileAst.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                    $Name = $Call.GetCommandName()
                    if ($Name) { $Name }
                })
            Test-OERCallsTransportDirectly -CommandNames $Names | Should -Be $File.Expect -Because (
                'Pass 1 must judge {0} as calling transport: {1}' -f $File.Text, $File.Expect)
        }

        # And the resolver it reads: each name must resolve to a command in $script:transportCommands.
        $Cases = @(
            @{ Name = 'irm'; Expect = 'Invoke-RestMethod' }
            @{ Name = 'IRM'; Expect = 'Invoke-RestMethod' }
            @{ Name = 'iwr'; Expect = 'Invoke-WebRequest' }
            @{ Name = 'curl'; Expect = 'Invoke-WebRequest' }
            @{ Name = 'wget'; Expect = 'Invoke-WebRequest' }
            @{ Name = 'Microsoft.PowerShell.Utility\Invoke-RestMethod'; Expect = 'Invoke-RestMethod' }
            @{ Name = 'Omnicit.EntraRBAC\Invoke-OERGraphRequest'; Expect = 'Invoke-OERGraphRequest' }
            @{ Name = 'Get-AzToken'; Expect = 'Get-AzToken' }
        )
        foreach ($Case in $Cases) {
            $Resolved = Resolve-OERTransportCommandName -Name $Case.Name
            $Resolved | Should -BeExactly $Case.Expect -Because ('{0} must resolve to {1}' -f $Case.Name, $Case.Expect)
            $script:transportCommands -contains $Resolved | Should -BeTrue -Because ('{0} is a transport command, so a file that calls it must scrub in every catch' -f $Case.Name)
        }
        Resolve-OERTransportCommandName -Name 'Get-ChildItem' | Should -BeExactly 'Get-ChildItem'
        $script:transportCommands -contains (Resolve-OERTransportCommandName -Name 'Get-ChildItem') | Should -BeFalse
    }
}

Describe 'Duration encoder hygiene' -Tags 'SourceHygiene' {

    It 'scans a meaningful number of -f format-operator expressions' {
        # Without this, a predicate typo (e.g. the wrong TokenKind, or a BinaryExpressionAst that
        # never reaches this branch) would make the assertion below pass VACUOUSLY -- prove the AST
        # walk still finds -f operators before trusting that none of them build a duration.
        $script:durationFormatOperatorCount | Should -BeGreaterThan 20 -Because (
            'source/ carries well over 20 -f format-operator expressions (Graph/ARM URI templates
in particular); a count that drops near zero means the BinaryExpressionAst branch stopped firing,
not that the tree stopped using -f')
    }

    It 'builds no ISO 8601 duration by hand outside ConvertTo-OERDuration' {
        $script:durationFormatViolations -join "`n" | Should -BeNullOrEmpty -Because @'
CLAUDE.md: ConvertTo-OERDuration is the sole int-to-ISO encoder. A file that instead formats a
'PT{0}H'/'P{0}D'-shaped literal with the -f operator (New-OERPimRuleSet.ps1 used to carry
maximumDuration = ("PT{0}H" -f $ActivationMaxHours)) bypasses that owner and can drift from it --
XmlConvert::ToString(([timespan]::FromHours($n))) and a hand-rolled "PT{0}H" -f $n happen to agree
for the values in range today, but nothing enforces that agreement going forward. Route the value
through ConvertTo-OERDuration instead of formatting the literal in place.
'@
    }
}

Describe 'Cmdlet reference hygiene' -Tags 'SourceHygiene' {

    It 'scans a meaningful number of source files and cmdlet-name tokens' {
        <#
            Without this, a detection bug that matched no files (a broken regex, an empty file list)
            would make the assertion below pass VACUOUSLY -- prove the scan can find something before
            trusting that it found nothing wrong. Thresholds sit just under the measured values,
            RE-MEASURED after round-1 finding I-3 widened the verb set from a hardcoded 14 to all 23
            verbs actually used in the tree (205 source/**/*.ps1 files, 3291 Verb-OER... tokens --
            up from 2040 because Convert/ConvertTo/Write/Sync/Resolve and others are now in scope).
        #>
        $script:cmdletRefFiles.Count | Should -BeGreaterThan 195 -Because (
            'source/ held 205 .ps1 files at the time this gate was written; a scan that drops below 195 has lost a directory, not shrunk')
        $script:cmdletRefTokenCount | Should -BeGreaterThan 3100 -Because (
            'source/**/*.ps1 carried 3291 Verb-OER... tokens after the I-3 verb-set widening; a scan that drops below 3100 has broken detection (e.g. a shrunk verb set), not found fewer references')
    }

    It 'every Verb-OER... token in source/**/*.ps1 resolves to a real Public or Private function' {
        $script:cmdletRefViolations -join "`n" | Should -BeNullOrEmpty -Because @'
A comment-based help block naming a cmdlet that does not exist under source/Public or source/Private
is stale documentation pointing a reader at a command that will fail if they run it -- for example
ConvertTo-OERAccessReviewDecision.ps1 once described itself as "used by Get-OERAccessReviewDecision",
a cmdlet this module has never exported (the real callers are Get-OERAccessReviewInstanceDecision and
Get-OERAccessReviewInstance -IncludeDecisions). This is a TEXT scan over the whole file, not an AST
walk, specifically because a stale reference lives in PROSE -- a comment token the parser never turns
into a CommandAst -- so an AST-only pass would never see it. Fix the reference; do not exempt a file
from this scan.
'@
    }
}

Describe 'ARM api-version documentation hygiene' -Tags 'SourceHygiene' {

    It 'finds the rationale doc and its ## arm-transport section' {
        # Guards the two assertions below: an unreadable file or a renamed/removed heading would
        # leave $script:armTransportSection empty, which would make the per-version check below
        # pass VACUOUSLY (every -notmatch against an empty haystack is true, so every version would
        # be reported "undocumented" -- loud, not vacuous, but still the wrong failure to debug).
        # This isolates "the section could not be found" from "a version is missing from it".
        (Test-Path -LiteralPath $script:rationalePath) | Should -BeTrue -Because (
            'docs/development/rationale.md must exist for this gate to read anything')
        $script:armTransportSection | Should -Not -BeNullOrEmpty -Because (
            'the ## arm-transport heading must be present with a non-empty body, or every version below reports as undocumented for the wrong reason')
    }

    It 'scans a meaningful number of ARM api-version literals' {
        # Same non-vacuous-scan proof as the other Describes in this file. rationale.md itself
        # records 44 as the measured total (grep -rno 'api-version=[0-9-]*' source/) -- 41 real
        # request-path sites plus 3 inside Invoke-OERArmRequest's own comment-based help.
        $script:armApiVersionSiteCount | Should -BeGreaterThan 35 -Because (
            'source/**/*.ps1 carried 43 api-version=... literals when this gate was written; a scan that drops below 35 has broken detection, not found fewer pinned versions')
    }

    It 'every distinct ARM api-version literal in source/ is documented in rationale.md ## arm-transport' {
        $script:armApiVersionUndocumented -join ', ' | Should -BeNullOrEmpty -Because @'
docs/development/rationale.md ## arm-transport is the single documented list of pinned ARM
api-versions (CLAUDE.md ## ARM Requests deliberately delegates there instead of carrying its own
copy, per the 2026-08-25 trim). A version pinned in source/ but missing from that section is
un-reviewable: nothing forces a reader auditing the ARM surface to notice a new or bumped
api-version exists. Add it to the "Pinned api-versions" bullet (and the regeneration note's grep
count) in the same edit that introduces or changes the literal in source/.
'@
    }
}

Describe 'Sovereign cloud endpoint hygiene' -Tags 'SourceHygiene' {

    It 'parses every file this gate scans' {
        $script:sovereignParseFailures -join "`n" | Should -BeNullOrEmpty -Because (
            'a source file that fails to parse drops out of both scans below with no violation reported, the same silent-loss failure mode Pass 1 above documents; Pass 1 already asserts the whole tree parses, so this failing points at a file that parses for that gate and not for this one')
    }

    It 'derives its host list from the cloud-endpoint table and finds the documented set' {
        <#
            Final whole-branch review, Finding 4. The scanned host list used to be a THIRD partial
            copy of the table -- retyped here, with nothing asserting it still covered the table's
            rows. A fifth cloud added to Get-OERCloudEndpoint.ps1 would then have fallen outside the
            very gate that exists to stop that drift.

            The list is now derived from the table's own AST (see the derivation block in BeforeAll),
            so the literal scan below covers a new cloud's hosts the moment the table names them. The
            comparison against $script:cloudHostDocumented is what still makes adding a cloud a
            DELIBERATE edit rather than a silent one: it reddens until a human updates that list, the
            README endpoint table and the about topic together.

            The comparison is asserted BEFORE the exact count deliberately, and the order was
            settled by running the mutation rather than by reasoning: with a fifth 'Germany' row
            added to the table, a count-first order reported only "Expected 10 ... but got 13",
            which says a cloud was added but not which files have to change with it. The
            comparison's own message names all three. The count stays afterwards as the backstop the
            comparison cannot be -- Compare-Object over two EMPTY collections returns nothing and
            would pass vacuously if the derivation ever produced nothing AND the documented control
            were emptied in the same edit.
        #>
        $script:cloudHostDerivationFailure | Should -BeNullOrEmpty -Because (
            'the whole list this gate scans for is read out of the cloud-endpoint table; if that read failed, everything below it is measuring the fallback control instead of the real table')

        $Difference = @(Compare-Object -ReferenceObject @($script:cloudHostDocumented | Sort-Object) `
                -DifferenceObject @($script:cloudHostDerived) |
                ForEach-Object { '{0} {1}' -f $_.SideIndicator, $_.InputObject })
        $Difference -join "`n" | Should -BeNullOrEmpty -Because @'
The hosts derived from source/Private/Get-OERCloudEndpoint.ps1 no longer match the documented list in
this gate ($script:cloudHostDocumented). A '=>' line is a host the table resolves and this gate does
not name -- most likely a cloud was added to the table. Adding a cloud is a deliberate, multi-file
edit: update $script:cloudHostDocumented here, the endpoint table in README.md's Sovereign Clouds
section, and the same table in source/en-US/about_Omnicit.EntraRBAC.help.txt, in the same change that
adds the row. A '<=' line is the reverse -- a host this gate names that the table no longer resolves.
Do not delete this assertion to get past it.
'@

        $script:cloudHostDerived.Count | Should -Be 10 -Because (
            'the four rows of the table resolve ten distinct hosts (USGovDoD shares its ARM and authority hosts with USGov); a count of zero means the AST derivation stopped firing, and any other count means the table gained or lost a cloud')
    }

    It 'scans a meaningful number of source files and finds a meaningful number of cloud-host literals' {
        <#
            Without this, a predicate typo -- the wrong AST node type, a pattern that never matches --
            would make the violation assertion below pass VACUOUSLY. Thresholds sit just under the
            measured values: 205 source/**/*.ps1 files (the same count Cmdlet reference hygiene above
            measures), and 21 quoted https:// literals naming one of the ten cloud hosts -- 20 inside
            Get-OERCloudEndpoint.ps1's own table plus the one documented fallback in
            Invoke-OERArmRequest.ps1. A count that drops near zero means the AST walk stopped firing,
            not that the tree stopped naming cloud hosts.
        #>
        $script:cmdletRefFiles.Count | Should -BeGreaterThan 195 -Because (
            'source/ held 205 .ps1 files at the time this gate was written; a scan that drops below 195 has lost a directory, not shrunk')
        $script:cloudHostSiteCount | Should -BeGreaterThan 15 -Because (
            'source/**/*.ps1 carried 21 quoted cloud-host literals (all inside the table owner and the documented ARM fallback) when this gate was written; a scan that drops below 15 has broken detection, not found fewer literals')
    }

    It 'hardcodes no cloud-host literal outside Get-OERCloudEndpoint.ps1 and its documented exemptions' {
        $script:cloudHostViolations -join "`n" | Should -BeNullOrEmpty -Because @'
Get-OERCloudEndpoint.ps1 is the single owner of the Graph/ARM/authority host table for every
sovereign cloud this module supports (CLAUDE.md ## Code Style). A second file hardcoding one of the
hostnames that table resolves -- the set is derived from the table itself and listed by the
derivation assertion above, and each violation line below names the offending literal -- is a second
copy that can silently drift from the table, and on a sovereign tenant sends a request or a
credential to the wrong cloud boundary. Read the host from
Get-OERCloudEndpoint instead. If a NEW file genuinely needs its own copy for a reason as strong as
Invoke-OERArmRequest.ps1's documented public-cloud fallback, add it to $script:cloudHostExemptions
with a written reason rather than deleting this assertion.
'@
    }

    It 'counts Get-AzToken call sites and never passes -TokenCache to one' {
        <#
            Non-vacuity first, same shape as the Bearer-token hygiene Describe's named-control catch
            count above: source/Private/Initialize-OERAuth.ps1 is the module's only Get-AzToken
            caller today and calls it exactly twice (the Graph token, then the optional ARM token),
            both by splat. An EXACT count, not a floor -- if a call site is genuinely added or
            removed, update this number deliberately rather than widen it into a range.
        #>
        $script:getAzTokenCallCount | Should -Be 2 -Because (
            'source/Private/Initialize-OERAuth.ps1 calls Get-AzToken exactly twice today; a count that drops to zero means the CommandAst walk stopped firing, and a count that changes for another reason should update this assertion deliberately')

        $script:tokenCacheViolations -join "`n" | Should -BeNullOrEmpty -Because @'
Spike condition 6 (docs/development/rationale.md ## sovereign-clouds): AzAuth.Core contains exactly
one hardcoded authority, reached only when -TokenCache is passed to Get-AzToken
(CacheManager.InitializeCacheManagerAsync hardcodes AzureCloudInstance.AzurePublic). Passing
-TokenCache anywhere in this module would silently defeat the AZURE_AUTHORITY_HOST override every
sovereign-cloud sign-in depends on. Detected via CommandAst.GetCommandName() and a
CommandParameterAst named TokenCache, never a text grep, for the same reason the bearer-scrub gate
above gives: a grep would false-positive on a mention inside comment-based help.
'@
    }
}

Describe 'suffix.ps1 / psm1 mirror sync' -Tags 'SourceHygiene' {

    It 'keeps the whole mirrored region byte-identical between suffix.ps1 and the dev-mode psm1' {
        <#
            CLAUDE.md ## Module Layout describes suffix.ps1 as "Update-TypeData -Force blocks +
            Register-ArgumentCompleter calls, each mirrored verbatim in the dev-mode psm1", and
            CLAUDE.md ## Argument Completion rule 4 repeats the requirement for the completers
            specifically ("Register in suffix.ps1 AND mirror it in the dev-mode psm1. Drift means
            completion works from the built module but not from source, or vice versa.") -- this gate
            is what keeps both true. (Fix round 1, M-2: the previous version of this comment put a
            PARAPHRASE in quote marks as though it were verbatim CLAUDE.md text; this repo cites
            CLAUDE.md by name deliberately, so a misquote is a maintenance hazard -- corrected to the
            real line. Fix round 2, M-7: the region used to stop at the first completer, so it
            covered only the Update-TypeData half of the rule it cites. The Register-ArgumentCompleter
            half was UNCOVERED -- the two files happened to be identical there, so the hole was
            dormant, not benign.) Task 8a re-verified (md5 523aaaf9...) that the two regions were
            byte-identical before its own edit and required the same check afterward.

            The region is located by CONTENT anchors, not line numbers (line numbers drift on every
            unrelated edit, per agent-rules.md section 5): it starts at the first Update-TypeData
            occurrence in each file and now runs to END OF FILE, so one comparison covers the type
            data AND every completer registration. Anchoring the end at EOF rather than at a marker
            comment is deliberate: any future block appended to suffix.ps1 is inside the compared
            region automatically, with no gate edit and no second silent hole.

            One difference between the files is legitimate and is normalised away first. The
            dev-mode loader carries a comment-only paragraph ("Formats are loaded natively...")
            between the type data and the completers that suffix.ps1 does not have -- ModuleBuilder
            appends suffix.ps1 verbatim AFTER the built loader's own boilerplate, so that paragraph
            only ever existed in the dev-mode copy. The strip is applied to BOTH strings rather than
            just the psm1: it is a no-op on suffix.ps1 today, and writing it symmetrically means the
            gate cannot start passing for the wrong reason if that paragraph is ever moved or
            duplicated.
        #>
        $SuffixPath = Join-Path -Path $script:projectPath -ChildPath 'source\suffix.ps1'
        $Psm1Path = Join-Path -Path $script:projectPath -ChildPath 'source\Omnicit.EntraRBAC.psm1'
        $SuffixText = [System.IO.File]::ReadAllText($SuffixPath)
        $Psm1Text = [System.IO.File]::ReadAllText($Psm1Path)

        # The dev-mode-only paragraph: the marker line, its continuation lines, and the blank line
        # that closes the paragraph. '.' does not match a newline here (no (?s)), so '.*\r?\n'
        # consumes exactly one line per repetition and the lazy quantifier stops at the first blank
        # line after the marker.
        $DevModeOnlyParagraph = '(?m)^# Formats are loaded natively(?:.*\r?\n)*?\r?\n'

        $SuffixStart = $SuffixText.IndexOf('Update-TypeData')
        $Psm1Start = $Psm1Text.IndexOf('Update-TypeData')
        $SuffixRegion = if ($SuffixStart -ge 0) { ($SuffixText.Substring($SuffixStart) -replace $DevModeOnlyParagraph, '') } else { $null }
        $Psm1Region = if ($Psm1Start -ge 0) { ($Psm1Text.Substring($Psm1Start) -replace $DevModeOnlyParagraph, '') } else { $null }

        # Isolates "the start anchor did not find anything" from "the regions differ" below -- a
        # $null vs $null pair would otherwise pass the equality check vacuously.
        $SuffixRegion | Should -Not -BeNullOrEmpty -Because (
            'the mirrored region must be found in suffix.ps1 via its start anchor, or this gate is comparing nothing')
        $Psm1Region | Should -Not -BeNullOrEmpty -Because (
            'the mirrored region must be found in the psm1 mirror via its start anchor, or this gate is comparing nothing')

        # Proves the widened region actually reaches the completer half. Without this, an end anchor
        # that silently truncated back to the type data would leave the completers uncovered again
        # and the equality check would still pass -- the exact dormant hole M-7 closed.
        $SuffixRegion | Should -Match 'Register-ArgumentCompleter' -Because (
            'the compared region must include the Register-ArgumentCompleter calls, or CLAUDE.md ## Argument Completion rule 4 is unenforced again')
        $Psm1Region | Should -Match 'Register-ArgumentCompleter' -Because (
            'the compared region must include the Register-ArgumentCompleter calls, or CLAUDE.md ## Argument Completion rule 4 is unenforced again')

        $Psm1Region | Should -BeExactly $SuffixRegion -Because (
            'suffix.ps1 is appended verbatim to the built module, so every Update-TypeData call AND every Register-ArgumentCompleter call registered there must be mirrored byte-for-byte in the dev-mode psm1 loader -- otherwise a from-source import (Import-Module ./source/Omnicit.EntraRBAC.psd1) and the built module register different type data, or offer different tab-completion, for the same session')
    }
}

Describe 'Apply-document declared-value hygiene' -Tags 'SourceHygiene' {

    It 'parses every file this gate scans' {
        $script:declaredValueParseFailures -join "`n" | Should -BeNullOrEmpty -Because (
            'a source file that fails to parse drops out of both scans below with no violation reported, the same silent-loss failure mode Pass 1 above documents; Pass 1 already asserts the whole tree parses, so this failing points at a file that parses for that gate and not for this one')
    }

    It 'scans exactly the expected nineteen apply-document-walking files, by name' {
        <#
            Named-FILE control, not a bare count (fix round 2). CLAUDE.md ## Module Layout and
            ## declared-property in docs/development/rationale.md both treat the Sync-OERStructure*
            family as a fixed cohort -- nine since the directory role assignment handler joined:
            AccessPackage, AccessReview, AdministrativeUnit, Catalog, DirectoryRoleAssignment,
            DirectoryRoleManagementPolicy, Group, RoleAssignment and RoleManagementPolicy. Fix round 2
            added two non-Sync document consumers; fix round 3 added the remaining three Resolve-OER*Change helpers that
            take a -Declared document node, which round 2 had left out while claiming to cover every
            such file; sprint 6 added Get-OEROmittedPruneCollection.ps1, which walks the whole document
            for Invoke-OERStructure's -Prune warning. Sprint 6 step 2 added
            Resolve-OERDeclaredApprover.ps1, which reads a declared approvers block before the
            approval diffs. The directory-role policy section added
            Sync-OERStructureDirectoryRoleManagementPolicy.ps1. Sprint 6 step 4 task 6 added
            Resolve-OERDirectoryRoleAssignmentChange.ps1, a fifth Resolve-OER*Change helper that reads
            a declared directoryRoleAssignments[] entry's durationDays. Sprint 6 step 4 task 7 added its
            own Sync handler, Sync-OERStructureDirectoryRoleAssignment.ps1. Sprint 8 step 1 added
            Resolve-OERStructureRoleAssignmentScope.ps1, the roleAssignments scope pre-pass. Sprint 11
            step 2 added Get-OERAccessReviewTargetMismatch.ps1, the access review target check.
            Asserting the NAMES rather than the count says
            which file left the scan when one does -- a plain count told you only that "7" became "6", which is precisely the kind
            of silent narrowing this gate exists to stop. A file that appears means a new handler or
            document consumer was added and needs a deliberate look at whether it reads
            PSObject.Properties.Name directly, not a pass-through.
        #>
        $Expected = @(
            'Get-OERAccessReviewTargetMismatch.ps1'
            'Get-OEROmittedPruneCollection.ps1'
            'Read-OERStructureDocument.ps1'
            'Resolve-OERAccessReviewChange.ps1'
            'Resolve-OERDeclaredApprover.ps1'
            'Resolve-OERDirectoryRoleAssignmentChange.ps1'
            'Resolve-OERGroupEligibilityChange.ps1'
            'Resolve-OERGroupPimPolicyChange.ps1'
            'Resolve-OERRoleManagementPolicyChange.ps1'
            'Resolve-OERStructureRoleAssignmentScope.ps1'
            'Sync-OERStructureAccessPackage.ps1'
            'Sync-OERStructureAccessReview.ps1'
            'Sync-OERStructureAdministrativeUnit.ps1'
            'Sync-OERStructureCatalog.ps1'
            'Sync-OERStructureDirectoryRoleAssignment.ps1'
            'Sync-OERStructureDirectoryRoleManagementPolicy.ps1'
            'Sync-OERStructureGroup.ps1'
            'Sync-OERStructureRoleAssignment.ps1'
            'Sync-OERStructureRoleManagementPolicy.ps1'
        )
        # The NATIVE RelativePath, never a '\'-normalized copy: '\' is not a directory separator on
        # Linux or macOS, where GetFileName of a normalized path returns the whole path.
        $Actual = @($script:declaredValueHandlerFiles |
                ForEach-Object { [System.IO.Path]::GetFileName($_.RelativePath) } |
                Sort-Object)

        ($Actual -join ', ') | Should -BeExactly ($Expected -join ', ') -Because (
            'this gate scans exactly these nineteen files: the nine source/Private/Sync-OERStructure*.ps1 handlers plus the ten document consumers named in the SCOPE note (Read-OERStructureDocument.ps1, Get-OEROmittedPruneCollection.ps1, Resolve-OERDeclaredApprover.ps1, the roleAssignments scope pre-pass Resolve-OERStructureRoleAssignmentScope.ps1, the access review target check Get-OERAccessReviewTargetMismatch.ps1 and the five Resolve-OER*Change helpers that take a -Declared document node); a name missing here means the selection stopped matching that file and silently narrowed the gate, and a name added means a new apply-document walker needs a deliberate look')
    }

    It 'scans a meaningful number of PSObject.Properties.Name member-access chains module-wide' {
        <#
            Without this, a predicate typo in Get-OERPropertiesNameChainRoot -- the wrong AST node
            type in the FindAll predicate, or a member name that never matches -- would make the
            violation assertion below pass VACUOUSLY. The handler-scoped count alone cannot serve as
            that proof: after Tasks 2/3/5/6 it is exactly 1, and a broken scan reporting 0 looks almost
            identical. This instead asserts the SAME chain predicate still finds a substantial number
            of matches across the whole tree, where the true count (29, re-measured on 2026-10-13 for
            Sprint 11 step 2 with a replica of this gate's own counter -- 26 on 2026-10-04, 25 on fix round 3, and
            27 until round 2 migrated two chains away) is large enough that "the predicate stopped matching anything" and "the tree only ever had a
            handful" cannot be confused with each other. Keep this figure in step with the CURRENT
            MEASUREMENTS block above; nothing reddens when it goes stale, which is how it last did.
        #>
        $script:declaredValuePropsNameChainCount | Should -BeGreaterThan 20 -Because (
            'source/**/*.ps1 carried 29 PSObject.Properties.Name member-access chains (AST-derived, not a text count) when this figure was last re-measured; a count that drops near zero means the chain-matching predicate stopped firing, not that the tree stopped reading PSObject.Properties.Name')
    }

    It 'calls Test-OERDeclaredProperty or Test-OERDeclaredNull instead of reading PSObject.Properties.Name directly in an apply-document-walking file' {
        $script:declaredValueViolations -join "`n" | Should -BeNullOrEmpty -Because @'
CLAUDE.md ## Code Style: Test-OERDeclaredProperty and Test-OERDeclaredNull are the single owners of
the apply engine's declared-value rule (docs/development/rationale.md#declared-property). A property
on an apply-document node is declared only when it is present AND not null; one of the nineteen scanned
apply-document walkers (the nine Sync-OERStructure* handlers and the ten document consumers named in
the SCOPE note) that instead reads a node's ".PSObject.Properties.Name" directly
-- whether compared inline with -contains, assigned to a variable for a later comparison, or consumed
any other way -- and pairs
that with a separate null check treats an explicit JSON null the same as a declared value -- coerced
downstream ([string]$null is '', [bool]$null is $false, [int]$null is 0) into silently overwriting
live tenant state on every apply run. Issue #56 found this shape three times over; #67, #68, #69 and
#70 each found it rebuilt in a new handler after the previous fix landed, and an intermediate
variable was enough to hide the first version of this very gate. Migrate the site to
Test-OERDeclaredProperty (or Test-OERDeclaredNull for the explicit-null-only case), or -- if the read
genuinely inspects something other than an apply-document node -- add it to
$script:declaredValueAllowlist with a written reason. Do not delete this assertion to get past it.
'@
    }
}

Describe 'Az context hygiene' -Tags 'SourceHygiene' {

    It 'parses a meaningful number of source files and command nodes' {
        <#
            Non-vacuity guard, the same shape dochygiene.tests.ps1 and the Cmdlet reference gate
            above use. A scan that parsed nothing, or that walked no command nodes, would report no
            violations and pass -- green while proving nothing at all. These thresholds sit just
            under the values measured on 2026-09-21 (210 files parsed, 2,919 CommandAst nodes).
        #>
        $script:azContextParseFailures | Should -BeNullOrEmpty -Because (
            'a source file that no longer parses silently drops out of this scan; fix the file rather than letting the gate measure less than the tree')
        $script:azContextParsedFileCount | Should -BeGreaterThan 195 -Because (
            'source/ held 210 parseable .ps1 files when this gate was written; below 195 the scan has lost a directory, not shrunk')
        $script:azContextCommandAstCount | Should -BeGreaterThan 2700 -Because (
            'source/**/*.ps1 carried 2919 CommandAst nodes when this gate was written; below 2700 the AST walk has broken, not found less code')
    }

    It 'still recognises the Az command shape it is written to detect' {
        <#
            The sharper half of the non-vacuity guard, and the one specific to THIS gate. The two
            assertions above prove files were parsed and commands were walked; neither would notice
            if the '-Az' matcher itself stopped matching. A broken matcher yields zero violations
            AND zero recognised Az calls, which is indistinguishable from a clean tree unless the
            positive count is asserted too. Measured on 2026-09-21 after Disconnect-OER stopped
            calling Disconnect-AzAccount: 4 calls -- Get-AzToken twice and the module's own
            internal Invoke-AzTokenCall twice, all four in Initialize-OERAuth.ps1.
        #>
        $script:azContextAzCallCount | Should -BeGreaterThan 0 -Because (
            'the scan must be able to SEE an Az-shaped command name at all; zero recognised calls means the matcher is broken, not that the module stopped calling AzAuth')
    }

    It 'never calls an Az cmdlet that could establish an Az context' {
        $script:azContextViolations -join "`n" | Should -BeNullOrEmpty -Because @'
Omnicit.EntraRBAC acquires an ARM bearer token through AzAuth and sends it itself from
Invoke-OERArmRequest. It must never call Connect-AzAccount, Set-AzContext or any other Az cmdlet
that establishes or mutates an Az PowerShell context: Az.Accounts cannot reliably reuse an
externally acquired token (docs/development/rationale.md#arm-transport), the module is not
listed as depending on any Az module, and Connect-OER's help promises a caller that -IncludeARM
creates no Az context. That promise, and the removal of Az.Resources from the manifest, both rest
on this property.

This is the direct proof of it. Do NOT satisfy this gate by adding the offending command to
$script:azContextAllowedCommands, and do not reintroduce a per-file exemption -- the allowlist
covers AzAuth's token surface and the module's own internal helper, and nothing else in this
module calls an Az cmdlet at all. A new Az call is a design change that needs a decision recorded
in docs/development/rationale.md, a manifest dependency, and new help text, not an entry here.
'@
    }
}

Describe 'Transport gate hygiene' -Tags 'SourceHygiene' {

    It 'finds both transport wrappers, their nested functions and the exact number of transport statements' {
        <#
            Non-vacuity first, and the exact counts the rest of this Describe is measured against. A
            scan that found no wrapper, or a transport statement fewer than the file really holds,
            would make every assertion below pass over less than the tree -- green while proving
            nothing, the failure this file exists to stop.

            EXACT counts, not floors. Three Graph transport statements: the attempt loop, the claims
            step-up retry and the token refresh retry, each a try whose body calls Invoke-MgGraphRequest
            directly or Invoke-GraphAttempt. One ARM statement: the Invoke-WebRequest in Invoke-ArmCall.
            Invoke-GraphAttempt is the one direct sender, so exactly one call of Invoke-MgGraphRequest
            sits inside it. A new send path is a deliberate edit of these numbers, which is what makes
            a call site that the scan cannot place a loud failure and not a silent one. The two
            bearer markers are the `$Plain = ...` assignment and the ArmToken read beside it, both
            ordered against the last gate, the supersession gate.
        #>
        $script:transportGateParseFailures -join "`n" | Should -BeNullOrEmpty -Because (
            'a wrapper that does not parse yields no transport statement at all, so every gate below would pass over nothing; fix the syntax error rather than the gate')
        $script:parseFailures -join "`n" | Should -BeNullOrEmpty -Because (
            'a source file that does not parse drops out of the ownership scan below with no violation reported')
        $script:sourceUnits.Count | Should -BeGreaterThan 195 -Because (
            'source/ held well over 195 parseable files when this gate was written; below that the ownership scan has lost a directory, not shrunk')

        $script:transportGraphReport | Should -Not -BeNullOrEmpty -Because 'the Graph wrapper must be among the scanned files'
        $script:transportArmReport | Should -Not -BeNullOrEmpty -Because 'the ARM wrapper must be among the scanned files'

        $script:transportGraphReport.OwnerCount | Should -Be 1 -Because (
            'Invoke-GraphSingle must be found exactly once in the Graph wrapper; a rename or a second definition leaves this gate checking nothing')
        $script:transportGraphReport.ExemptCount | Should -Be 1 -Because (
            'Invoke-GraphAttempt must be found exactly once; it is the helper whose own Invoke-MgGraphRequest call is not a transport statement')
        $script:transportGraphReport.ExemptCalls | Should -Be 1 -Because (
            'Invoke-GraphAttempt holds exactly one direct Invoke-MgGraphRequest call; a second one is a send path this gate does not place')
        $script:transportArmReport.OwnerCount | Should -Be 1 -Because (
            'Invoke-ArmCall must be found exactly once in the ARM wrapper')

        $script:transportGraphReport.Statements.Count | Should -Be 3 -Because (
            'Invoke-GraphSingle holds three transport statements (the attempt loop, the claims retry and the token refresh retry); a different count means a send path was added or removed, and the expected number is then updated deliberately')
        $script:transportArmReport.Statements.Count | Should -Be 1 -Because (
            'Invoke-ArmCall holds one Invoke-WebRequest statement; a different count means a send path was added or removed')
        $script:transportArmBearerMarkers | Should -Be 2 -Because (
            'Invoke-ArmCall materializes the bearer token with one $Plain assignment and one ArmToken read; a different count means the markers this gate orders against the supersession gate stopped matching')
    }

    It 'recognises a gated transport statement and flags each way of leaving one ungated' {
        <#
            The checker itself, run on miniatures of real regressions with the verdict each must
            reach. The mutation proofs show the gate can fail on the real wrappers; these show it
            keeps failing for the same reasons, and in this run, on every machine.
        #>
        $script:transportGateKnownAnswerCount | Should -Be 54 -Because (
            'the known-answer table holds fifty-four cases; a lower count means cases stopped running, and a higher one means the expected number here is updated deliberately')
        $script:transportGateKnownAnswerFailures -join "`n" | Should -BeNullOrEmpty -Because @'
The transport gate checker no longer reaches the verdict a known-answer case requires. Each line
names the case and the count it expected. The checker is what the other assertions in this Describe
rest on, so fix it rather than the case; a case is changed only when the rule it models changed.
'@
    }

    It 'holds every row of the owner table: no caller outside its owners, and every owner really calls it' {
        <#
            The owner table read as a whole (BL-101). Each per-row It below asserts one row and carries
            that row's reason; this one asserts every row, so a row added to $script:transportGateOwners
            without an It of its own is enforced all the same. Measured in Sprint 9 step 6b, before this
            It existed: the Get-OERDocumentTenantMismatch row alone, with its owner list emptied, left
            the gate green, since nothing read the row. Non-vacuity: the table holds EXACTLY the
            sixteen commands listed below (the two read-only session rows, Test-OERWriteRequest and
            New-OERReadOnlySessionError, owned by the two wrappers, were added with the access gate), compared as a sorted set (BL-124 point 5, Sprint 11 step
            15). Until then a floor of fourteen held it (since the Get-OERSubscriptionHomeTenant row
            was added, BL-150; it held thirteen when this It was written), and a floor sees a row
            removed and a new one added in the same edit as no change at all. A row deleted from the
            table is seen by its own It only where that It also asserts the row's call count
            (Get-MgContext, Lock-OERSignIn, Unlock-OERSignIn, Invoke-MgGraphRequest,
            Invoke-WebRequest, Invoke-RestMethod, Get-OERSubscriptionHomeTenant), which then reads
            $null; the Its of the other seven rows read those rows only through the violation and
            stale lists, whose missing key joins to an empty string, and stay green (all thirteen
            measured, BL-101, and the fourteenth in Sprint 11 step 6c). For those seven only this
            set sees a deletion. A row added or removed is a rule change, so it edits the list in
            this It in the same change. One row per command (a second row for a
            command replaces the first one's owners in the scan above), and the owners of every row
            really call its command, so no row is a rule over nothing. That last check is the only one
            that sees a row with no owner at all for a command nothing calls: such a row reports neither
            a foreign caller nor a stale owner.
        #>
        $ExpectedCommands = @(
            'Get-MgContext'
            'Get-OERDocumentTenantMismatch'
            'Get-OERSignInIdentity'
            'Get-OERSignInRefusal'
            'Get-OERSignInSupersession'
            'Get-OERSubscriptionHomeTenant'
            'Invoke-MgGraphRequest'
            'Invoke-RestMethod'
            'Invoke-WebRequest'
            'Lock-OERSignIn'
            'New-OERReadOnlySessionError'
            'Register-OERSignInIdentity'
            'Resolve-OERTenantDomain'
            'Set-OERSessionUncertain'
            'Test-OERWriteRequest'
            'Unlock-OERSignIn'
        )
        $ActualCommands = [string[]]@($script:transportGateOwners | ForEach-Object { $_.Command })
        [System.Array]::Sort($ActualCommands, [System.StringComparer]::Ordinal)
        $Missing = @($ExpectedCommands | Where-Object { $_ -notin $ActualCommands })
        $Extra = @($ActualCommands | Where-Object { $_ -notin $ExpectedCommands })
        ($ActualCommands -join ', ') | Should -BeExactly ($ExpectedCommands -join ', ') -Because (
            'the owner table must hold exactly the commands this It lists, so a row added or removed is a rule change that edits this list in the same change; missing from the table: [{0}]; not in this list: [{1}]' -f
                ($Missing -join ', '), ($Extra -join ', '))
        $Commands = @($script:transportGateOwners | ForEach-Object { $_.Command })
        $Duplicates = @($Commands | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
        $Duplicates -join ', ' | Should -BeNullOrEmpty -Because (
            'each command has one row: the scan keys its counts on the command, so a second row replaces the owners of the first, and widening a rule is an edit of its one row')

        $Failures = [System.Collections.Generic.List[string]]::new()
        $NoCall = [System.Collections.Generic.List[string]]::new()
        foreach ($Rule in $script:transportGateOwners) {
            foreach ($Line in $script:transportOwnerViolations[$Rule.Command]) { $Failures.Add($Line) }
            foreach ($Line in $script:transportOwnerStale[$Rule.Command]) { $Failures.Add($Line) }
            if (-not ($script:transportOwnerSites[$Rule.Command] -gt 0)) { $NoCall.Add($Rule.Command) }
        }
        $Failures -join "`n" | Should -BeNullOrEmpty -Because @'
Each command in the owner table may be called only in its owner files, and every owner listed must
really call it (WHO MAY CALL WHAT in the Pass 9 comment, and CLAUDE.md ## Testing Conventions). Each
line names a file that calls a command it does not own, or an owner that calls its command nowhere. The
per-row It of that command, where there is one, gives the reason the rule exists. Route the call through
an owner, or remove the stale owner from its row. A row is widened only deliberately, with the reason
written into the gate's text, never to make this pass.
'@
        $NoCall -join ', ' | Should -BeNullOrEmpty -Because (
            'the owners of every row must really call its command, or that row is a rule over nothing; a row listed here has no call by any owner')
    }

    It 'reads the Graph SDK session with Get-MgContext only in Get-OERGraphSessionFingerprint.ps1' {
        $script:transportOwnerSites['Get-MgContext'] | Should -BeGreaterThan 0 -Because (
            'the owner must really call Get-MgContext, or this rule has nothing to be the only owner of')
        $script:transportOwnerViolations['Get-MgContext'] -join "`n" | Should -BeNullOrEmpty -Because @'
Get-OERGraphSessionFingerprint is the single reader of the Microsoft Graph SDK session
(CLAUDE.md ## Authentication Architecture): the session gate, Connect-OER and Initialize-OERAuth all
compare fingerprints it builds, and a second Get-MgContext call is a second, unchecked reading of
which session a request would go out under. Read the session through that helper.
'@
    }

    It 'sets and releases the sign-in latch with Lock-OERSignIn and Unlock-OERSignIn only in Initialize-OERAuth.ps1' {
        $script:transportOwnerSites['Lock-OERSignIn'] | Should -BeGreaterThan 0 -Because (
            'Initialize-OERAuth must really call Lock-OERSignIn, or this rule has nothing to be the only owner of')
        $script:transportOwnerSites['Unlock-OERSignIn'] | Should -BeGreaterThan 0 -Because (
            'Initialize-OERAuth must really call Unlock-OERSignIn, or this rule has nothing to be the only owner of')
        $Violations = @($script:transportOwnerViolations['Lock-OERSignIn']) + @($script:transportOwnerViolations['Unlock-OERSignIn'])
        $Violations -join "`n" | Should -BeNullOrEmpty -Because @'
The sign-in latch is set at the entry of Initialize-OERAuth and released only when that sign-in
succeeds (CLAUDE.md ## Authentication Architecture). A second place that sets it can refuse a command
that signed in fine; a second place that releases it can reopen both transports for a command whose
sign-in was refused, which is the very hole the latch closes. Keep both calls in Initialize-OERAuth.
'@
    }

    It 'remembers a sign-in with Register-OERSignInIdentity only in Initialize-OERAuth.ps1' {
        $script:transportOwnerStale['Register-OERSignInIdentity'] -join "`n" | Should -BeNullOrEmpty -Because (
            'Initialize-OERAuth must really call Register-OERSignInIdentity, or this rule has nothing to be the only owner of')
        $script:transportOwnerViolations['Register-OERSignInIdentity'] -join "`n" | Should -BeNullOrEmpty -Because @'
Initialize-OERAuth remembers which identity a command signed in as only where that sign-in succeeded,
directly after it releases the command's latch (CLAUDE.md ## Authentication Architecture). A second
place that calls Register-OERSignInIdentity can stamp an identity on a command that never signed in, or
on one whose sign-in was refused, or stamp a command again with the identity another command's sign-in
has since switched the state to. The supersession gate then compares the state with a sign-in that never
happened, and a command remembered with the current identity is never superseded: the gate lets through
the very requests it exists to refuse. Keep the call in Initialize-OERAuth, directly after each
Unlock-OERSignIn.
'@
    }

    It 'remembers the identity directly after each Unlock-OERSignIn in Initialize-OERAuth, passing the same invocation' {
        <#
            The pairing rule (THE IDENTITY IS REMEMBERED WHERE THE LATCH IS RELEASED in the Pass 9
            comment). The violations are asserted ahead of the exact counts, so a broken pair is
            reported by its line rather than as a number. The counts then refuse what no pairing
            violation shows: Initialize-OERAuth has exactly two success ends, the cached return and
            the end of a new connection, each holding one correct pair, so removing both calls of one
            end, or adding a success end, is a deliberate edit of these numbers.
        #>
        $script:signInMemoryReport | Should -Not -BeNullOrEmpty -Because (
            'Initialize-OERAuth.ps1 must be among the parsed source files, or the pairing rule judges nothing')

        $script:signInMemoryKnownAnswerCount | Should -Be 9 -Because (
            'the pairing known-answer table holds nine cases; a lower count means cases stopped running, and a higher one means the expected number here is updated deliberately')
        $script:signInMemoryKnownAnswerFailures -join "`n" | Should -BeNullOrEmpty -Because @'
The pairing checker no longer reaches the verdict a known-answer case requires. Each line names the
case and the counts it expected. Fix the checker rather than the case; a case is changed only when the
rule it models changed.
'@

        $script:signInMemoryReport.Violations -join "`n" | Should -BeNullOrEmpty -Because @'
Initialize-OERAuth remembers which identity the calling command signed in as (Register-OERSignInIdentity)
at exactly the places where it releases that command's latch (Unlock-OERSignIn): the cached return and the
end of a new connection that went the whole way. Every Register-OERSignInIdentity call is the statement
directly after an Unlock-OERSignIn call in the same block, both calls standing alone as statements and
passing -Invocation as the same variable, and the two are called equally often. A success end that
releases the latch without remembering the identity leaves that command's requests unchecked by the
supersession gate, silently: the unit suites mock Initialize-OERAuth. Put the Register call back as the
statement directly after its Unlock, passing the same -Invocation variable.
'@

        $script:signInMemoryReport.Unlocks | Should -Be 2 -Because (
            'Initialize-OERAuth releases the latch at its two success ends, the cached return and the end of a new connection; a different count means a success end was added or removed, and the expected number here is then updated deliberately')
        $script:signInMemoryReport.Registers | Should -Be 2 -Because (
            'Initialize-OERAuth remembers the identity at the same two success ends at which it releases the latch')
        $script:signInMemoryReport.Pairs | Should -Be 2 -Because (
            'each of the two success ends holds an Unlock-OERSignIn and, as the statement directly after it, a Register-OERSignInIdentity passing the same invocation')
    }

    It 'sets and clears the session-uncertain marker with Set-OERSessionUncertain only in Initialize-OERAuth, Connect-OER and Disconnect-OER' {
        $script:transportOwnerStale['Set-OERSessionUncertain'] -join "`n" | Should -BeNullOrEmpty -Because (
            'Initialize-OERAuth, Connect-OER and Disconnect-OER must each really call Set-OERSessionUncertain; an owner listed here that calls it nowhere is a stale rule, not a pass')
        $script:transportOwnerViolations['Set-OERSessionUncertain'] -join "`n" | Should -BeNullOrEmpty -Because @'
The session-uncertain marker (A10, BL-89) says that the last sign-in did not succeed, so the module's
session may not be the one that sign-in asked for; while it is set, Initialize-OERAuth refuses a sign-in
that names no tenant. Initialize-OERAuth sets it at every entry and clears it only for a sign-in that
named its tenant or was Connect-OER's, Connect-OER sets it first thing, and Disconnect-OER clears it. A
fourth caller can clear it after a refused sign-in, and the next command that names no tenant then acts
on the previous tenant -- the loop over tenant profiles that applied one tenant's document, prune
included, in another. Change the marker only in those three files.
'@
    }

    It 'compares a structure document''s tenantId with Get-OERDocumentTenantMismatch only in Invoke-OERStructure.ps1' {
        $script:transportOwnerStale['Get-OERDocumentTenantMismatch'] -join "`n" | Should -BeNullOrEmpty -Because (
            'Invoke-OERStructure must really call Get-OERDocumentTenantMismatch, or this rule has nothing to be the only owner of; an owner listed here that calls it nowhere is a stale rule, not a pass')
        $script:transportOwnerViolations['Get-OERDocumentTenantMismatch'] -join "`n" | Should -BeNullOrEmpty -Because @'
Get-OERDocumentTenantMismatch is the single owner of the comparison between a structure document's
tenantId and the tenant the document is applied in (BL-88, A14): Invoke-OERStructure calls it before the
sign-in, against a -TenantId that is a tenant ID, and after it, against the tenants the session's tokens
were issued for, and refuses the document with DocumentTenantMismatch before anything is read or written
for it. A second caller is a second apply path that compares -- or skips comparing -- on rules of its
own, so a document exported from one tenant could be applied in another through it. Apply a document
only through Invoke-OERStructure.
'@
    }

    It 'decides a subscription''s home tenant with Get-OERSubscriptionHomeTenant only in Resolve-OERInventoryScopeTree.ps1, Invoke-OERStructure.ps1 and Get-OERInventory.ps1' {
        # The call count is read first, so a row deleted from the table (whose violation and stale lists
        # would then be empty) turns this It red as well.
        $script:transportOwnerSites['Get-OERSubscriptionHomeTenant'] | Should -BeGreaterThan 0 -Because (
            'the owner table must hold a row for Get-OERSubscriptionHomeTenant and its owners must really call it, or this rule has nothing to be the only owner of')
        $script:transportOwnerStale['Get-OERSubscriptionHomeTenant'] -join "`n" | Should -BeNullOrEmpty -Because (
            'Resolve-OERInventoryScopeTree, Invoke-OERStructure and Get-OERInventory must each really call Get-OERSubscriptionHomeTenant, or this rule has nothing to be the only owner of; an owner listed here that calls it nowhere is a stale rule, not a pass')
        $script:transportOwnerViolations['Get-OERSubscriptionHomeTenant'] -join "`n" | Should -BeNullOrEmpty -Because @'
Get-OERSubscriptionHomeTenant is the single owner of whether an Azure subscription belongs to the tenant
the session's Microsoft Graph token was issued for (BL-150, A19), by the tenantId Azure Resource Manager
returns for it: Resolve-OERInventoryScopeTree keeps another tenant's subscriptions, and those it cannot
decide, out of the export's Azure walk, Invoke-OERStructure refuses a role assignment or a role
management policy at a scope in one with SubscriptionTenantMismatch before anything is read or written
for it, and Get-OERInventory reads neither at a -Scope or -Subscription in one (A20, BL-152). A fourth
caller decides on rules of its own which tenant's subscription it may read or write in, so a customer
subscription delegated through Azure Lighthouse could be exported or changed through it. Decide it only
through those three callers.
'@
    }

    It 'reads and writes $script:_OERSessionUncertain only in Set-OERSessionUncertain.ps1' {
        $script:sessionUncertainVariableKnownAnswerFailures -join "`n" | Should -BeNullOrEmpty -Because (
            'the variable scan no longer reaches the count a known-answer case requires, so a green result below would prove nothing; fix the scan rather than the case')
        @($script:sessionUncertainVariableKnownAnswers).Count | Should -Be 6 -Because (
            'the known-answer table holds six cases; a lower count means cases stopped running, and a higher one means the expected number here is updated deliberately')
        $script:sessionUncertainVariableOwnerSites | Should -BeGreaterThan 0 -Because (
            'Set-OERSessionUncertain.ps1 must really read and write the variable, or this rule has nothing to be the only owner of')
        $script:sessionUncertainVariableViolations -join "`n" | Should -BeNullOrEmpty -Because @'
Set-OERSessionUncertain is the single owner of the session-uncertain marker: it is the one reader and
the one writer of $script:_OERSessionUncertain, and it returns what the marker was. A second reader can
decide differently from Initialize-OERAuth whether the session is uncertain; a second writer can set or
clear the marker where the ownership rule above cannot see a call, which is the very hole that rule
closes. Read and change the marker through Set-OERSessionUncertain.
'@
    }

    It 'sets the marker directly after Lock-OERSignIn and puts it back directly after each Register-OERSignInIdentity in Initialize-OERAuth' {
        $script:sessionUncertainPositionReport | Should -Not -BeNullOrEmpty -Because (
            'Initialize-OERAuth.ps1 must be among the parsed source files, or the position rule judges nothing')
        @($script:sessionUncertainPositionKnownAnswers).Count | Should -Be 7 -Because (
            'the position known-answer table holds seven cases; a lower count means cases stopped running, and a higher one means the expected number here is updated deliberately')
        $script:sessionUncertainPositionKnownAnswerFailures -join "`n" | Should -BeNullOrEmpty -Because @'
The position checker no longer reaches the verdict a known-answer case requires. Each line names the
case and the counts it expected. Fix the checker rather than the case; a case is changed only when the
rule it models changed.
'@

        $script:sessionUncertainPositionReport.Violations -join "`n" | Should -BeNullOrEmpty -Because @'
Initialize-OERAuth marks the session uncertain at the statement directly after it latches its caller
(Lock-OERSignIn), so every refusal from there on -- the credential checks, the tenant lookup, the token
calls, GraphSessionChanged and ArmTokenAcquisitionFailed included -- leaves the marker set, while the
BL-74 and BL-91 refusals before the latch, which concern a sign-in that was never attempted, leave it as it was.
It puts the marker back, or clears it, at the statement directly after each
Register-OERSignInIdentity, which stands where a sign-in succeeded. Put each Set-OERSessionUncertain
call back as a statement of its own in one of those three places.
'@
        $script:sessionUncertainPositionReport.Sets | Should -Be 3 -Because (
            'Initialize-OERAuth sets the marker once at its entry and puts it back at its two success ends; a different count means a call was added or removed, and the expected number here is then updated deliberately')
        $script:sessionUncertainPositionReport.AfterLock | Should -Be 1 -Because (
            'the marker is set by the statement directly after the Lock-OERSignIn statement')
        $script:sessionUncertainPositionReport.AfterRegister | Should -Be 2 -Because (
            'each of the two Register-OERSignInIdentity statements, one per success end, is followed directly by the statement that puts the marker back')
    }

    It 'names ReclaimGraphSession only in Connect-OER.ps1 and Initialize-OERAuth.ps1' {
        $script:reclaimKnownAnswerFailures -join "`n" | Should -BeNullOrEmpty -Because (
            'the reclaim scan no longer reaches the count a known-answer case requires, so a green result below would prove nothing; fix the scan rather than the case')
        @($script:reclaimKnownAnswers).Count | Should -Be 26 -Because (
            'the known-answer table holds twenty-six cases; a lower count means cases stopped running, and a higher one means the expected number here is updated deliberately')
        $script:reclaimStale -join "`n" | Should -BeNullOrEmpty -Because (
            'Connect-OER, which passes the switch, and Initialize-OERAuth, which declares and reads it, must each really name it; an owner listed here that names it nowhere is a stale rule, not a pass')
        $script:reclaimFilesSearched | Should -BeGreaterThan 1 -Because (
            'at least the two owner files name ReclaimGraphSession in their text; fewer files searched means the scan lost them')
        # Non-vacuity of the splat-key scan (BL-93), measured when it was written: 92 splatted
        # Initialize-OERAuth calls under source/ and 114 keys written into their splats.
        $script:reclaimSplatCensus.Calls | Should -BeGreaterThan 85 -Because (
            'the Initialize-OERAuth calls under source/ splat their parameters (92 splatted calls when this was written); fewer read means the splat-key scan stopped reaching the files')
        $script:reclaimSplatCensus.Keys | Should -BeGreaterThan 100 -Because (
            'the splats of those calls are written with 114 keys (TenantId, IncludeARM and the rest) when this was written; fewer read means the splat-key scan stopped reading the writes')
        $script:reclaimViolations -join "`n" | Should -BeNullOrEmpty -Because @'
-ReclaimGraphSession is the one way past two of Initialize-OERAuth's refusals: the Graph SDK session gate
(A18), which refuses a session another Connect-MgGraph started, and the session-uncertain refusal (A10,
BL-89), which refuses a sign-in that names no tenant after a refused one. It is also the one key that
clears the session-uncertain marker without naming a tenant. Connect-OER passes it, as the operator's
explicit instruction to sign in, and Initialize-OERAuth declares and reads it. A third file that names
it -- passing it, abbreviating it on an Initialize-OERAuth call or as a key of a hashtable splatted into
one, setting it in a splat or forwarding it -- lets a command that names no tenant take another session
back, or act on the previous tenant after a refused sign-in, with every other gate green. Pass it only
from Connect-OER.
'@
    }

    It 'calls Connect-OER from no file under source/, since it passes -ReclaimGraphSession on its own' {
        # Known answers: the shapes the scan must see as a call of Connect-OER.
        Resolve-OERTransportCommandName -Name 'Omnicit.EntraRBAC\Connect-OER' | Should -BeExactly 'Connect-OER'
        $CallAst = [System.Management.Automation.Language.Parser]::ParseInput("& 'Connect-OER' -TenantId `$T", [ref]$null, [ref]$null)
        @(Find-OERCallNamed -Ast $CallAst -Name 'Connect-OER').Count | Should -Be 1
        <#
            The detection itself: each miniature is parsed, its command names are collected the way
            Pass 1 collects them (GetCommandName() of each CommandAst), and the function that scanned
            the real tree, Get-OERConnectOerCallerReport, must report the exact counts, as
            named/placed/lines. The real tree has no caller, so these are the scan's only positive
            control.
        #>
        $Path = 'source\Public\Get-OERFixture.ps1'
        $Cases = @(
            @{ Case = 'a plain call'; Expect = '1/1/1'; Text = 'Connect-OER -TenantAlias x' }
            @{ Case = 'a module-qualified call'; Expect = '1/1/1'; Text = 'Omnicit.EntraRBAC\Connect-OER' }
            @{ Case = 'a quoted name after &'; Expect = '1/1/1'; Text = "& 'Connect-OER'" }
            @{ Case = 'two calls, one in lower case'; Expect = '2/2/2'; Text = "function F { Connect-OER; connect-oer -Force }" }
            @{ Case = 'the name as an argument'; Expect = '0/0/0'; Text = 'Get-Command Connect-OER' }
            @{ Case = 'the name as a string'; Expect = '0/0/0'; Text = '$Name = ''Connect-OER''' }
            @{ Case = 'the name in a comment'; Expect = '0/0/0'; Text = "# Connect-OER -TenantAlias x`n`$X = 1" }
        )
        foreach ($Case in $Cases) {
            $CaseErrors = $null
            $CaseAst = [System.Management.Automation.Language.Parser]::ParseInput($Case.Text, [ref]$null, [ref]$CaseErrors)
            $CaseErrors.Count | Should -Be 0 -Because ('the miniature for {0} must parse' -f $Case.Case)
            $Names = @(foreach ($Call in $CaseAst.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                    $Name = $Call.GetCommandName()
                    if ($Name) { $Name }
                })
            $CaseReport = Get-OERConnectOerCallerReport -Units @([PSCustomObject]@{ RelativePath = $Path; CommandNames = $Names }) -TextByPath @{ $Path = $Case.Text }
            ('{0}/{1}/{2}' -f $CaseReport.Named, $CaseReport.Placed, $CaseReport.Lines.Count) | Should -BeExactly $Case.Expect -Because (
                'the Connect-OER scan must report {0} (named/placed/lines) for {1}' -f $Case.Expect, $Case.Case)
        }

        $script:sourceUnits.Count | Should -BeGreaterThan 195 -Because 'the scan must have read the tree'
        $script:connectOerReport.Units | Should -Be $script:sourceUnits.Count -Because (
            'the Connect-OER scan examines every source unit Pass 1 parsed; fewer means it stopped reaching them')
        $script:connectOerCallers -join "`n" | Should -BeNullOrEmpty -Because @'
Connect-OER passes -ReclaimGraphSession to Initialize-OERAuth on its own, as the operator's explicit
instruction to sign in. A source file that calls Connect-OER is a second reclaim caller: it takes back a
session another Connect-MgGraph started, and can clear the session-uncertain marker without naming a
tenant, with every other gate green -- the reclaim name scan never sees it, since the switch is named
only inside Connect-OER. Never call Connect-OER from module code.
'@
    }

    It 'passes -TenantId on to a command that signs in only when it is set, except where the rule names it' {
        @($script:tenantForwardKnownAnswers).Count | Should -Be 41 -Because (
            'the known-answer table holds forty-one cases; a lower count means cases stopped running, and a higher one means the expected number here is updated deliberately')
        $script:tenantForwardKnownAnswerFailures -join "`n" | Should -BeNullOrEmpty -Because (
            'the tenant-forward checker no longer reaches the verdict a known-answer case requires, so a green result below would prove nothing; fix the checker rather than the case')
        foreach ($Switch in 'IncludeARM', 'ForceRefresh', 'ReclaimGraphSession') {
            $script:signInSwitchParameters -contains $Switch | Should -BeTrue -Because (
                'Initialize-OERAuth declares -{0} as a switch, which takes no value; a switch list read without it would take the element after it for its value and miss a positional argument there' -f $Switch)
        }
        foreach ($Switch in 'Verbose', 'Debug') {
            $script:signInSwitchParameters -contains $Switch | Should -BeTrue -Because (
                'the [CmdletBinding()] on Initialize-OERAuth''s param block adds -{0}, a switch that takes no value; a switch list without it reads Initialize-OERAuth -{0} $TenantId as -{0} with a value and misses the positional argument that binds -TenantId' -f $Switch)
        }
        @($script:signInSwitchAliases) | Should -Be @('vb', 'db') -Because (
            'vb and db are the aliases of -Verbose and -Debug, and PowerShell binds Initialize-OERAuth -vb $TenantId as the switch followed by a positional argument; a switch list without them misses it')

        # Non-vacuity, measured when the rule was written: 150 commands sign in, 92 of them
        # Initialize-OERAuth and its direct callers and 58 only through the call edges, and the real tree
        # holds 97 forwarding sites in 94 files, every one of them a TenantId key of a splat, and 92
        # calls of Initialize-OERAuth, none with a positional argument.
        $script:signInCommands.Count | Should -BeGreaterThan 120 -Because (
            'Initialize-OERAuth and the module functions that reach it numbered 150 when this rule was written, 92 of them Initialize-OERAuth and its direct callers; a set at or below 120 has lost most of what only the call edges add')
        $script:signInCommands.Count | Should -BeGreaterThan $script:signInDirectCommands.Count -Because (
            'the fixed point adds every module function that reaches a sign-in only through the call edges (58 when this rule was written) to Initialize-OERAuth and its direct callers; a set no larger than those seeds has stopped following the edges')
        foreach ($Control in 'Initialize-OERAuth', 'Get-OERGroup', 'Resolve-OERReviewerScope', 'Invoke-OERStructure') {
            $script:signInCommands.Contains($Control) | Should -BeTrue -Because (
                '{0} signs in, directly or through the functions it calls, so the set of commands that sign in must hold it' -f $Control)
        }
        # Controls in the set ONLY through the call edges: Get-OERGroupRelation two hops away
        # (Invoke-OERGraphRequest, which signs in again for its refreshes), New-OERAccessReviewStage two
        # (Resolve-OERReviewerScope) and Resolve-OERDeclaredApprover four (Resolve-OERPrincipal,
        # Resolve-OERUserId, Invoke-OERGraphRequest).
        foreach ($Control in 'Get-OERGroupRelation', 'New-OERAccessReviewStage', 'Resolve-OERDeclaredApprover') {
            $script:signInDirectCommands.Contains($Control) | Should -BeFalse -Because (
                '{0} is a control for the call edges, so it must not call Initialize-OERAuth itself' -f $Control)
            $script:signInCommands.Contains($Control) | Should -BeTrue -Because (
                '{0} reaches Initialize-OERAuth only through the functions it calls, so the fixed point over the call edges must add it' -f $Control)
        }
        $script:signInCommands.Contains('ConvertTo-OERInventory') | Should -BeFalse -Because (
            'ConvertTo-OERInventory takes a -TenantId of its own and signs in nowhere, so a set that holds it no longer separates the commands that sign in from the rest')
        $script:tenantForwardSites | Should -BeGreaterThan 80 -Because (
            'the real tree forwarded a tenant at 97 sites when this rule was written; fewer means the scan stopped reaching the calls or reading their splats')
        $script:tenantForwardSiteFiles.Contains('source\Public\Invoke-OERStructure.ps1') | Should -BeTrue -Because (
            'Invoke-OERStructure forwards -TenantId to Initialize-OERAuth, and a refused or misdirected sign-in there applies one tenant''s document in another, so its site must be among those judged')
        foreach ($CallFile in $script:signInCallFiles) {
            $script:tenantForwardFiles.Contains($CallFile) | Should -BeTrue -Because (
                '{0} calls Initialize-OERAuth, so the tenant-forward scan must read it' -f $CallFile)
        }
        $script:tenantForwardSignInCalls | Should -Be $script:signInCallSites -Because (
            'the positional-argument check reads every call of Initialize-OERAuth, as many as the call-site rule places (92 when this rule was written); fewer means calls went unread')

        $script:tenantForwardExemptionFailures -join "`n" | Should -BeNullOrEmpty -Because (
            'each exemption names one site by its file, its splat variable and the exact text of its value; one that matches no site is stale and is deleted with the site, and one that matches two covers a site nobody exempted')
        $script:tenantForwardViolations -join "`n" | Should -BeNullOrEmpty -Because @'
An internal call passes -TenantId on to a command that signs in only when it is set (CLAUDE.md, A10).
An empty -TenantId reaches Initialize-OERAuth as no tenant named, so the sign-in acts on the current
session's tenant -- a reading the module allows for Connect-OER's own call alone -- and every public
-TenantId but Connect-OER's carries [ValidateNotNullOrEmpty()], so an empty one stops that cmdlet at
binding. Forward the tenant under a test of the same variable:
if ($TenantId) { $AuthParams.TenantId = $TenantId }. Never hand Initialize-OERAuth a positional
argument, after a switch included (-IncludeARM, -Verbose, -Debug): it binds -TenantId by position,
where no test of the value is seen. Connect-OER's own call
and the three transport refreshes are the named exemptions; do not add one to make this pass.
'@
    }

    It 'reads the sign-in latch with Get-OERSignInRefusal only in the two transport wrappers and in Initialize-OERAuth' {
        $script:transportOwnerStale['Get-OERSignInRefusal'] -join "`n" | Should -BeNullOrEmpty -Because (
            'both transport wrappers must really call Get-OERSignInRefusal for their latch gates, and Initialize-OERAuth for its BL-74 check; an owner listed here that calls it nowhere is a stale rule, not a pass')
        $script:transportOwnerViolations['Get-OERSignInRefusal'] -join "`n" | Should -BeNullOrEmpty -Because @'
Get-OERSignInRefusal is the reader the latch gate in front of every Graph and ARM request consults.
This Describe proves where the transports' gates stand -- in the block that holds the send, in order,
throwing and then returning -- and nothing proves any of that for a check in another file: a reader of
the latch outside the two transports is a gate no static check places, whose refusal may not stop a
request at all. Refuse requests in the two wrappers, through their latch gates. Initialize-OERAuth is
the one other owner (BL-74): it reads the latch once, before it latches its caller, to refuse a SIGN-IN
under a latched outer command -- no token call, no Connect-MgGraph -- and it refuses no request; the
transports' latch gates still do that, and this Describe still places them, so the reason this rule
exists does not apply to it. The list is never wider than the call requires.
'@
    }

    It 'reads the supersession with Get-OERSignInSupersession only in the two transport wrappers and in Initialize-OERAuth' {
        $script:transportOwnerStale['Get-OERSignInSupersession'] -join "`n" | Should -BeNullOrEmpty -Because (
            'both transport wrappers must really call Get-OERSignInSupersession for their supersession gates, and Initialize-OERAuth for its BL-91 check; an owner listed here that calls it nowhere is a stale rule, not a pass')
        $script:transportOwnerViolations['Get-OERSignInSupersession'] -join "`n" | Should -BeNullOrEmpty -Because @'
Get-OERSignInSupersession is the reader the supersession gate in front of every Graph and ARM request
consults. This Describe proves where the transports' gates stand -- in the block that holds the send,
after the latch gate, throwing and then returning -- and nothing proves any of that for a check in
another file: a reader of the supersession outside the two transports is a gate no static check places,
whose refusal may not stop a request at all. Refuse requests in the two wrappers, through their
supersession gates. Initialize-OERAuth is the one other owner (BL-91): it reads the supersession once,
directly after its BL-74 check and before it latches its caller, with -OutsideCaller, to refuse a
SIGN-IN under a superseded outer command -- no token call, no Connect-MgGraph -- and it refuses no
request; the transports' supersession gates still do that, and this Describe still places them, so the
reason this rule exists does not apply to it. The list is never wider than the call requires.
'@
    }

    It 'builds a sign-in identity with Get-OERSignInIdentity only in Register-OERSignInIdentity.ps1, Get-OERSignInSupersession.ps1 and Checkpoint-OERSignIn.ps1' {
        $script:transportOwnerStale['Get-OERSignInIdentity'] -join "`n" | Should -BeNullOrEmpty -Because (
            'Register-OERSignInIdentity, which stores the identity, Get-OERSignInSupersession, which compares it, and Checkpoint-OERSignIn, which takes a command''s snapshot of it and compares that snapshot with the identity the state carries now, must each really call Get-OERSignInIdentity; an owner listed here that calls it nowhere is a stale rule, not a pass')
        $script:transportOwnerViolations['Get-OERSignInIdentity'] -join "`n" | Should -BeNullOrEmpty -Because @'
Get-OERSignInIdentity is the single owner of what a sign-in's identity is: Register-OERSignInIdentity
stores the value it returns, Get-OERSignInSupersession compares the value it returns now with every
stored one, and Checkpoint-OERSignIn keeps the value it returns when a command begins and compares that
snapshot with the value it returns later (BL-76, BL-81), which is the one reason a third file may call
it. A fourth caller is a second identity builder in the making, and one that drifts from the identity
the comparisons use -- a term added or dropped on one side only -- makes a gate refuse a command it
should not, or let through one it should refuse. The list is never wider than the call requires: read
the identity only through those three helpers, and take a snapshot of it with Checkpoint-OERSignIn
instead of calling Get-OERSignInIdentity again.
'@
    }

    It 'sends on the wire only from the two wrappers: Invoke-MgGraphRequest in the Graph wrapper, Invoke-WebRequest in the ARM wrapper' {
        $script:transportOwnerSites['Invoke-MgGraphRequest'] | Should -BeGreaterThan 0 -Because (
            'the Graph wrapper must really call Invoke-MgGraphRequest, or this rule has nothing to be the only owner of')
        $script:transportOwnerSites['Invoke-WebRequest'] | Should -BeGreaterThan 0 -Because (
            'the ARM wrapper must really call Invoke-WebRequest, or this rule has nothing to be the only owner of')
        $Violations = @($script:transportOwnerViolations['Invoke-MgGraphRequest']) + @($script:transportOwnerViolations['Invoke-WebRequest'])
        $Violations -join "`n" | Should -BeNullOrEmpty -Because @'
CLAUDE.md ## Graph Requests and ## ARM Requests: every Graph call goes through Invoke-OERGraphRequest and
every ARM call through Invoke-OERArmRequest. Those two wrappers are where the session gate, the latch
gate, the supersession gate, the bearer scrub and the retry logic live, so a call to Invoke-MgGraphRequest
or Invoke-WebRequest from any other file sends a request past all of them. Route the call through the
wrapper.
'@
    }

    It 'looks a tenant up with Invoke-RestMethod only in Resolve-OERTenantDomain.ps1, and calls that only in Initialize-OERAuth.ps1' {
        $script:transportOwnerSites['Invoke-RestMethod'] | Should -BeGreaterThan 0 -Because (
            'Resolve-OERTenantDomain must really call Invoke-RestMethod, or this rule has nothing to be the only owner of')
        $script:transportOwnerStale['Invoke-RestMethod'] -join "`n" | Should -BeNullOrEmpty -Because (
            'Resolve-OERTenantDomain must really call Invoke-RestMethod; an owner listed here that calls it nowhere is a stale rule, not a pass')
        $script:transportOwnerViolations['Invoke-RestMethod'] -join "`n" | Should -BeNullOrEmpty -Because @'
Resolve-OERTenantDomain is the single owner of the module's one network call outside the Microsoft Graph
and Azure Resource Manager transports, and its one deliberately unauthenticated call: the OpenID
discovery GET that turns a tenant named by domain into its tenant ID. Every other request goes through
Invoke-OERGraphRequest or Invoke-OERArmRequest, where the gates, the bearer scrub and the retry logic
live, so an Invoke-RestMethod anywhere else is a second sender no check stands in front of -- and one a
credential could be added to, sending a secret to a request that needs none. Call Resolve-OERTenantDomain
instead, or route a Graph or ARM request through its wrapper.
'@
        $script:transportOwnerViolations['Resolve-OERTenantDomain'] -join "`n" | Should -BeNullOrEmpty -Because @'
Initialize-OERAuth is the one caller of Resolve-OERTenantDomain: it asks for the tenant ID of a tenant
named by domain before any token is requested, and compares the answer with the tenant each token was
issued for (TenantMismatch). A second caller is a second place that turns a name into a tenant ID by a
network call, with its own cache use and its own idea of what a failure means, and the comparison
Initialize-OERAuth makes is the only one that holds the answer against a token. Resolve the tenant
through Initialize-OERAuth.
'@
        # Last on purpose: until Initialize-OERAuth calls the helper, this is the one assertion that is
        # red, and it must not hide the ones above.
        $script:transportOwnerStale['Resolve-OERTenantDomain'] -join "`n" | Should -BeNullOrEmpty -Because (
            'Initialize-OERAuth must really call Resolve-OERTenantDomain, or this rule has nothing to be the only owner of; an owner listed here that calls it nowhere is a stale rule, not a pass')
    }

    It 'sends the tenant lookup with no credential' {
        $script:tenantLookupReport | Should -Not -BeNullOrEmpty -Because (
            'Resolve-OERTenantDomain.ps1 must be among the parsed source files, or this rule judges nothing')
        $script:tenantLookupKnownAnswerFailures.Count | Should -Be 0 -Because (
            'the checker no longer reaches the verdict a known-answer case requires: {0}' -f ($script:tenantLookupKnownAnswerFailures -join '; '))
        @($script:tenantLookupKnownAnswers).Count | Should -Be 11 -Because (
            'the known-answer table holds eleven cases; a lower count means cases stopped running, and a higher one means the expected number here is updated deliberately')

        $script:tenantLookupReport.Calls | Should -Be 1 -Because (
            'Resolve-OERTenantDomain holds exactly one Invoke-RestMethod call; a second one is a send path this rule does not place')
        $script:tenantLookupReport.Denied -join ', ' | Should -BeNullOrEmpty -Because @'
The tenant lookup is an unauthenticated GET to the Microsoft Entra ID authority: it needs no secret and
must carry none. A credential on it -- a header, a token, a credential object, a certificate, the
default credentials or a session -- would send that secret to a request that has no use for it, and to
whatever answers it, a redirect included. Remove the parameter.
'@
        $script:tenantLookupReport.Unexpected -join ', ' | Should -BeNullOrEmpty -Because @'
The tenant lookup sends exactly five parameters: Uri, Method, TimeoutSec, OperationTimeoutSeconds and ErrorAction. Any other
parameter is either a credential under a name the denied list does not know (PowerShell binds an
abbreviated parameter name, -Head for -Headers, and a cmdlet gains parameters over time) or a change to
what the module sends that needs a decision of its own. Remove it, or widen this list deliberately.
'@
        $script:tenantLookupReport.Splats | Should -Be 0 -Because (
            'a splatted argument hides its parameter names from this scan, so a credential could be passed through it unseen; write the parameters out')
    }

    It 'precedes every Graph transport statement with the session gate, the latch gate, the supersession gate and the access gate, in that order' {
        $script:transportGraphReport.Violations -join "`n" | Should -BeNullOrEmpty -Because @'
Every request the Graph wrapper sends passes four gates first, in the statement block that holds the
request and in this order: the session gate (an if on Get-OERGraphSessionState that throws
New-OERGraphSessionChangedError and then returns), the latch gate (the result of Get-OERSignInRefusal,
and an if on it that throws New-OERSignInRefusedError and then returns) and the supersession gate (the
result of Get-OERSignInSupersession, and an if on it that throws New-OERSignInSupersededError and then
returns) and the access gate (an if whose condition calls Test-OERWriteRequest and that throws
New-OERReadOnlySessionError and then returns: a write on a session not signed in with -ReadWrite). Each gate's if ends before the next gate starts, so a changed session is still reported as
GraphSessionChanged and a refused sign-in as SignInRefused. The return is load-bearing: a function
carries on past its OWN throw under -ErrorAction SilentlyContinue or Ignore when no try is active up the
call stack. The gates belong in the very block that holds the try, outside it, and with nothing from the
first of them to any request that signs in again or sleeps; a gate in an enclosing block, or above the
retry loop, does not count. Every send sits in the BODY of such a try (never a catch or finally block),
and a try holds exactly one Invoke-MgGraphRequest and one Invoke-GraphAttempt. Add the missing gate, put
the gates back in order or remove the extra send; do not exempt a statement.
'@
    }

    It 'sends a Graph request only from Invoke-GraphSingle and calls Invoke-GraphAttempt only there' {
        $script:transportGraphReport.Misplaced -join "`n" | Should -BeNullOrEmpty -Because @'
Invoke-GraphSingle is the one function whose transport statements this gate checks for all three gates,
so a call of Invoke-GraphAttempt or Invoke-MgGraphRequest from any other function in the Graph wrapper
is a send path no gate stands in front of. Route the call through Invoke-GraphSingle.
'@
    }

    It 'precedes the ARM transport statement with the latch gate, the supersession gate and the access gate, in that order, and materializes the bearer token after all three' {
        $script:transportArmReport.Misplaced -join "`n" | Should -BeNullOrEmpty -Because (
            'Invoke-ArmCall is the one function that sends an ARM request; a call of Invoke-WebRequest from any other function in the ARM wrapper is a send path no gate stands in front of')
        $script:transportArmReport.Violations -join "`n" | Should -BeNullOrEmpty -Because @'
The ARM wrapper's one request passes three gates first, in this order: the latch gate (the result of
Get-OERSignInRefusal, and an if on it that throws New-OERSignInRefusedError and then returns) and the
supersession gate (the result of Get-OERSignInSupersession, and an if on it that throws
New-OERSignInSupersededError and then returns) and the access gate (an if whose condition calls
Test-OERWriteRequest and that throws New-OERReadOnlySessionError and then returns), each gate's if ending
before the next one starts. Both stand in the very block that holds the try that sends the request, with no
Initialize-OERAuth or Start-Sleep from the first of them to that try. The send sits in the BODY of the
try, which holds exactly one Invoke-WebRequest. ARM has no session gate, by design: its token is not a
Graph SDK session. Add the missing gate, put the gates back in order or remove the extra send; do not
exempt a statement.
'@
        $script:transportArmBearerViolations -join "`n" | Should -BeNullOrEmpty -Because @'
The bearer token is materialized from the cached SecureString only at the request boundary, and only
AFTER the last gate, the access gate: a gate placed after the materialization has already put the
plaintext token of a refused or superseded command in memory. Keep all three gates ahead of the $Plain
assignment and of every ArmToken read, whether it dots into the auth state (.ArmToken) or indexes it
(['ArmToken']).
'@
    }

    It 'calls Initialize-OERAuth in the calling command''s own function, never in a nested function or a script block' {
        <#
            Lock-OERSignIn latches the frame that called Initialize-OERAuth. A call moved into a nested
            function or a script block latches a frame that ends at once, and the command it belonged
            to sends again after a refused sign-in -- with every unit test green, since they mock
            Initialize-OERAuth. Non-vacuity first: the public files that call Initialize-OERAuth are
            read from the command names the shared walk collected, and the sites judged here must
            cover them; the two transport refreshes must each be found in their nested function.
        #>
        $script:signInCallPublicFiles | Should -BeGreaterThan 80 -Because (
            '86 public files called Initialize-OERAuth when this rule was written; below 80 the command-name scan has lost files, not shrunk')
        $script:signInCallPublicSites | Should -BeGreaterOrEqual $script:signInCallPublicFiles -Because (
            'every public file that calls Initialize-OERAuth holds at least one call site; fewer sites than files means the call-site scan lost calls the command-name scan still sees')
        $script:signInCallFiles.Contains('source\Public\Invoke-OERStructure.ps1') | Should -BeTrue -Because (
            'Invoke-OERStructure, where a refused sign-in was found applying one tenant''s document to another, must be among the call sites this rule judged')
        $script:signInCallTransportSites['source\Private\Invoke-OERGraphRequest.ps1'] | Should -BeGreaterThan 0 -Because (
            'the Graph wrapper calls Initialize-OERAuth in Invoke-GraphSingle for its claims step-up and its token-rejected retry; none found there leaves its exception holding over nothing')
        $script:signInCallTransportSites['source\Private\Invoke-OERArmRequest.ps1'] | Should -BeGreaterThan 0 -Because (
            'the ARM wrapper calls Initialize-OERAuth in Invoke-ArmCallWithRefresh for its 401 retry; none found there leaves its exception holding over nothing')

        $script:signInCallKnownAnswerCount | Should -Be 11 -Because (
            'the call-site known-answer table holds eleven cases; a lower count means cases stopped running, and a higher one means the expected number here is updated deliberately')
        $script:signInCallKnownAnswerFailures -join "`n" | Should -BeNullOrEmpty -Because @'
The sign-in call-site checker no longer reaches the verdict a known-answer case requires. Each line
names the case and the counts it expected. Fix the checker rather than the case; a case is changed
only when the rule it models changed.
'@

        $script:signInCallViolations -join "`n" | Should -BeNullOrEmpty -Because @'
Initialize-OERAuth latches the frame that calls it (Lock-OERSignIn), so it must be called directly in
the command's own function -- in its begin, process or end block, inside a foreach, if or try there if
need be -- and never from a nested function, a & { } or . { } script block, a ForEach-Object or
Where-Object script block, Invoke-Command or any other script block: each of those latches a frame of
its own that ends at once, and the command then sends its requests after a refused sign-in. The two
transport refreshes are the exceptions, by design: Invoke-GraphSingle in the Graph wrapper and
Invoke-ArmCallWithRefresh in the ARM wrapper (CLAUDE.md ## Authentication Architecture).
'@
    }
}

Describe 'Private error record hygiene' -Tags 'SourceHygiene' {

    BeforeAll {
        $RootPath = (Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..\..')).Path

        function Test-OERStringExpression {
            param($Ast)
            while ($Ast -is [System.Management.Automation.Language.ParenExpressionAst]) {
                $Inner = $Ast.Pipeline
                if ($Inner -is [System.Management.Automation.Language.PipelineAst] -and
                    $Inner.PipelineElements.Count -eq 1 -and
                    $Inner.PipelineElements[0] -is [System.Management.Automation.Language.CommandExpressionAst]) {
                    $Ast = $Inner.PipelineElements[0].Expression
                } else {
                    return $false
                }
            }
            if ($Ast -is [System.Management.Automation.Language.StringConstantExpressionAst] -or
                $Ast -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) {
                return $true
            }
            if ($Ast -is [System.Management.Automation.Language.BinaryExpressionAst] -and
                $Ast.Operator -in @('Plus', 'Format')) {
                return ((Test-OERStringExpression -Ast $Ast.Left) -or (Test-OERStringExpression -Ast $Ast.Right))
            }
            # -join and -replace always yield a string (-replace is Ireplace/Creplace in the token kinds).
            if ($Ast -is [System.Management.Automation.Language.BinaryExpressionAst] -and
                $Ast.Operator -in @('Join', 'Ireplace', 'Creplace', 'Replace')) {
                return $true
            }
            if ($Ast -is [System.Management.Automation.Language.UnaryExpressionAst] -and $Ast.TokenKind -eq 'Join') {
                return $true
            }
            if ($Ast -is [System.Management.Automation.Language.ConvertExpressionAst] -and
                $Ast.Type.TypeName.FullName -in @('string', 'System.String')) {
                return $true
            }
            if ($Ast -is [System.Management.Automation.Language.SubExpressionAst]) {
                foreach ($Statement in @($Ast.SubExpression.Statements)) {
                    foreach ($Value in @(Get-OERValueExpression -Ast $Statement)) {
                        if (Test-OERStringExpression -Ast $Value) { return $true }
                    }
                }
                return $false
            }
            if ($Ast -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                $Ast.Static -and
                $Ast.Expression -is [System.Management.Automation.Language.TypeExpressionAst] -and
                $Ast.Expression.TypeName.FullName -in @('string', 'System.String') -and
                $Ast.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                $Ast.Member.Value -eq 'Format') {
                return $true
            }
            $false
        }

        # The expressions a statement can yield: one expression or command statement, or the last
        # statement of every branch of an if-expression (recursively); anything else yields nothing.
        function Get-OERValueExpression {
            param($Ast)
            if ($Ast -is [System.Management.Automation.Language.PipelineAst]) {
                if ($Ast.PipelineElements.Count -eq 1) {
                    $Element = $Ast.PipelineElements[0]
                    if ($Element -is [System.Management.Automation.Language.CommandExpressionAst]) { $Element.Expression }
                    elseif ($Element -is [System.Management.Automation.Language.CommandAst]) { $Element }
                }
            } elseif ($Ast -is [System.Management.Automation.Language.CommandExpressionAst]) {
                $Ast.Expression
            } elseif ($Ast -is [System.Management.Automation.Language.IfStatementAst]) {
                $Bodies = [System.Collections.Generic.List[object]]::new()
                foreach ($Clause in $Ast.Clauses) { $Bodies.Add($Clause.Item2) }
                if ($null -ne $Ast.ElseClause) { $Bodies.Add($Ast.ElseClause) }
                foreach ($Body in $Bodies) {
                    $Last = @($Body.Statements) | Select-Object -Last 1
                    if ($null -ne $Last) { Get-OERValueExpression -Ast $Last }
                }
            }
        }

        function Resolve-OERTypeName {
            param($TypeName)
            $Type = $null
            try { $Type = $TypeName.GetReflectionType() } catch { $Type = $null }
            if ($null -eq $Type) {
                $Text = $TypeName.FullName
                $Type = $Text -as [type]
                if ($null -eq $Type) { $Type = "System.$Text" -as [type] }
            }
            $Type
        }

        function Test-OERExceptionObjectExpression {
            param($Ast)
            while ($Ast -is [System.Management.Automation.Language.ParenExpressionAst]) {
                $Inner = $Ast.Pipeline
                if ($Inner -is [System.Management.Automation.Language.PipelineAst] -and
                    $Inner.PipelineElements.Count -eq 1) {
                    $Element = $Inner.PipelineElements[0]
                    if ($Element -is [System.Management.Automation.Language.CommandExpressionAst]) {
                        $Ast = $Element.Expression
                    } else {
                        $Ast = $Element
                    }
                } else {
                    return $false
                }
            }
            if ($Ast -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                $Ast.Static -and
                $Ast.Expression -is [System.Management.Automation.Language.TypeExpressionAst] -and
                $Ast.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                $Ast.Member.Value -eq 'new') {
                $Type = Resolve-OERTypeName -TypeName $Ast.Expression.TypeName
                return ($null -ne $Type -and [System.Exception].IsAssignableFrom($Type))
            }
            if ($Ast -is [System.Management.Automation.Language.CommandAst] -and
                $Ast.CommandElements.Count -gt 1 -and
                $Ast.CommandElements[0] -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                $Ast.CommandElements[0].Value -eq 'New-Object') {
                $TypeText = $null
                for ($Index = 1; $Index -lt $Ast.CommandElements.Count; $Index++) {
                    $Element = $Ast.CommandElements[$Index]
                    if ($Element -is [System.Management.Automation.Language.CommandParameterAst]) {
                        if ('TypeName' -like "$($Element.ParameterName)*" -and $Element.ParameterName.Length -gt 0) {
                            $Value = if ($null -ne $Element.Argument) { $Element.Argument } else { $Ast.CommandElements[$Index + 1] }
                            if ($Value -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $TypeText = $Value.Value }
                            break
                        }
                        if ($null -eq $Element.Argument) { $Index++ }
                        continue
                    }
                    if ($Element -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $TypeText = $Element.Value }
                    break
                }
                if ($null -eq $TypeText) { return $false }
                $Type = $TypeText -as [type]
                if ($null -eq $Type) { $Type = "System.$TypeText" -as [type] }
                return ($null -ne $Type -and [System.Exception].IsAssignableFrom($Type))
            }
            $false
        }

        function Get-OERInnermostFunction {
            param($Ast)
            $Node = $Ast.Parent
            while ($null -ne $Node -and $Node -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
                $Node = $Node.Parent
            }
            $Node
        }

        function Get-OERStringThrow {
            param(
                [Parameter(Mandatory)]$Ast,
                [Parameter(Mandatory)][string]$File
            )
            $Throws = $Ast.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.ThrowStatementAst] }, $true)
            foreach ($Throw in $Throws) {
                if ($null -eq $Throw.Pipeline) { continue }
                $Operand = $Throw.Pipeline
                if ($Operand -is [System.Management.Automation.Language.PipelineAst] -and
                    $Operand.PipelineElements.Count -eq 1 -and
                    $Operand.PipelineElements[0] -is [System.Management.Automation.Language.CommandExpressionAst]) {
                    $Operand = $Operand.PipelineElements[0].Expression
                } elseif ($Operand -is [System.Management.Automation.Language.PipelineAst] -and
                    $Operand.PipelineElements.Count -eq 1 -and
                    $Operand.PipelineElements[0] -is [System.Management.Automation.Language.CommandAst]) {
                    $Operand = $Operand.PipelineElements[0]
                } else {
                    continue
                }
                while ($Operand -is [System.Management.Automation.Language.ParenExpressionAst]) {
                    $Inner = $Operand.Pipeline
                    if ($Inner -is [System.Management.Automation.Language.PipelineAst] -and
                        $Inner.PipelineElements.Count -eq 1 -and
                        $Inner.PipelineElements[0] -is [System.Management.Automation.Language.CommandExpressionAst]) {
                        $Operand = $Inner.PipelineElements[0].Expression
                    } else {
                        break
                    }
                }
                $IsString = Test-OERStringExpression -Ast $Operand
                $IsException = -not $IsString -and (Test-OERExceptionObjectExpression -Ast $Operand)
                if (-not $IsString -and -not $IsException -and $Operand -is [System.Management.Automation.Language.VariableExpressionAst]) {
                    $Name = $Operand.VariablePath.UserPath
                    $Scope = Get-OERInnermostFunction -Ast $Throw
                    $Root = if ($null -ne $Scope) { $Scope } else { $Ast }
                    $Assignments = $Root.FindAll({
                            param($Node)
                            $Node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                            $Node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
                            $Node.Left.VariablePath.UserPath -eq $Name
                        }, $true)
                    foreach ($Assignment in $Assignments) {
                        if ($null -ne $Scope -and (Get-OERInnermostFunction -Ast $Assignment) -ne $Scope) { continue }
                        foreach ($Right in @(Get-OERValueExpression -Ast $Assignment.Right)) {
                            if (Test-OERStringExpression -Ast $Right) { $IsString = $true; break }
                            if (Test-OERExceptionObjectExpression -Ast $Right) { $IsException = $true }
                        }
                        if ($IsString) { break }
                    }
                }
                if ($IsString -or $IsException) {
                    $Kind = if ($IsString) { 'String' } else { 'Exception' }
                    [PSCustomObject]@{ File = $File; Line = $Throw.Extent.StartLineNumber; Operand = $Operand.Extent.Text; Kind = $Kind }
                }
            }
        }

        function ConvertTo-OERMiniatureThrow {
            param([string]$Code)
            $Errors = $null
            $Parsed = [System.Management.Automation.Language.Parser]::ParseInput($Code, [ref]$null, [ref]$Errors)
            @(Get-OERStringThrow -Ast $Parsed -File 'mini.ps1')
        }

        # Named exceptions, keyed by file name and operand text, never by line. Each stays a string
        # on purpose; the reasons are in docs/development/rationale.md#error-handling and
        # docs/development/rationale.md#role-lookup-unresolved.
        $ExceptionList = @(
            # E1: its published id through Invoke-OERStructure IS the message today, and the
            # internal RoleDefinitionUnresolved id must never be published by the apply engine.
            @{ File = 'Resolve-OERRoleDefinitionId.ps1'; Operand = '$NotFoundMessage' }
            # E2: the same no-match design as E1 for the policy lookup; a test pins FQID == message.
            @{ File = 'Get-OERRoleManagementPolicyId.ps1'; Operand = '$NotFoundMessage' }
        )

        $ParseFailures = [System.Collections.Generic.List[string]]::new()
        $FileCount = 0
        $ThrowCount = 0
        $TypedCount = 0
        $Found = [System.Collections.Generic.List[object]]::new()
        $Files = Get-ChildItem -Path (Join-Path -Path $RootPath -ChildPath 'source\Private'), (Join-Path -Path $RootPath -ChildPath 'source\Public') -Filter '*.ps1' -File
        foreach ($File in $Files) {
            $Errors = $null
            $Parsed = [System.Management.Automation.Language.Parser]::ParseFile($File.FullName, [ref]$null, [ref]$Errors)
            if ($Errors -and $Errors.Count -gt 0) { $ParseFailures.Add($File.Name); continue }
            $FileCount++
            $Throws = $Parsed.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.ThrowStatementAst] }, $true)
            $ThrowCount += @($Throws).Count
            foreach ($Throw in $Throws) {
                if ($Throw.Extent.Text -match '^throw\s+\[(System\.Management\.Automation\.)?ErrorRecord\]::new\(') { $TypedCount++ }
            }
            foreach ($Row in @(Get-OERStringThrow -Ast $Parsed -File $File.Name)) { $Found.Add($Row) }
        }
        $script:TypedErrorParseFailures = $ParseFailures
        $script:TypedErrorFileCount = $FileCount
        $script:TypedErrorThrowCount = $ThrowCount
        $script:TypedErrorTypedCount = $TypedCount
        $script:TypedErrorFound = $Found
        $script:TypedErrorExceptions = $ExceptionList
    }

    It 'parses the tree and scans a meaningful number of throw statements' {
        <#
            Non-vacuity guard. Measured on 2026-11-09 over source/Private and source/Public after
            Sprint 14 step 3 task 1: 317 files, 157 throw statements (156 before the final review of the step), 96 of them typed ErrorRecord
            throws (89 before the seven exception throws became typed records).
        #>
        $script:TypedErrorParseFailures | Should -BeNullOrEmpty -Because (
            'a source file that no longer parses silently drops out of this scan; fix the file rather than letting the gate measure less than the tree')
        $script:TypedErrorFileCount | Should -BeGreaterThan 190 -Because (
            'source/Private and source/Public held more than 190 parseable files when this gate was written; below that the scan has lost a directory')
        $script:TypedErrorThrowCount | Should -BeGreaterThan 145 -Because (
            'the tree held 157 throw statements when this gate was last measured; below 145 the AST walk has broken, not found less code')
        $script:TypedErrorTypedCount | Should -BeGreaterThan 88 -Because (
            'the tree held 96 typed ErrorRecord throws when this gate was last measured; below 88 the typed-throw recognition has broken')
    }

    It 'recognises the string throw shapes it is written to detect (known answers)' {
        $Flagged = [ordered]@{
            'single-quoted'   = "function F { throw 'a message' }"
            'double-quoted'   = 'function F { throw "a message $x" }'
            'parenthesised'   = "function F { throw ('a message') }"
            'plus'            = 'function F { throw ''a'' + $b }'
            'format'          = 'function F { throw (''{0} bad'' -f $x) }'
            'string variable' = 'function F { $Msg = ''x '' + $y; throw $Msg }'
            'string cast'              = 'function F { throw [string]$x }'
            'string cast variable'     = 'function F { $Msg = [string]$x; throw $Msg }'
            'if-expression assignment' = 'function F { $Msg = if ($a) { ''one'' } else { ''two'' }; throw $Msg }'
            'if-expression one branch' = 'function F { $Msg = if ($a) { $Rec } else { "two $b" }; throw $Msg }'
            'join'                     = 'function F { throw ($Parts -join '', '') }'
            'unary join'               = 'function F { throw (-join $Parts) }'
            'replace'                  = 'function F { throw ($Text -replace ''a'', ''b'') }'
            'subexpression'            = 'function F { throw $(''a '' + $b) }'
            'subexpression variable'   = 'function F { $Msg = $("x $y"); throw $Msg }'
            'string Format'            = 'function F { throw [string]::Format(''{0} bad'', $x) }'
            'System.String Format'     = 'function F { throw ([System.String]::Format(''{0}'', $x)) }'
        }
        foreach ($Name in $Flagged.Keys) {
            $Rows = @(ConvertTo-OERMiniatureThrow -Code $Flagged[$Name])
            $Rows.Count | Should -Be 1 -Because "the $Name throw is a string throw"
            $Rows[0].Kind | Should -BeExactly 'String' -Because "the $Name throw is reported as a string throw"
        }
        $Clean = [ordered]@{
            'bare rethrow'               = 'function F { try { 1 } catch { throw } }'
            'throw PSItem'               = 'function F { try { 1 } catch { throw $PSItem } }'
            'record variable'            = 'function F { $Err = [System.Management.Automation.ErrorRecord]::new([System.Exception]::new(''m''), ''Id'', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null); throw $Err }'
            'ErrorRecord'                = 'function F { throw [System.Management.Automation.ErrorRecord]::new([System.Exception]::new(''m''), ''Id'', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null) }'
            'command call'               = 'function F { throw (New-OERSignInRefusedError -Reason x) }'
            'variable in other function' = 'function G { $Msg = ''x'' } function F { throw $Msg }'
            'record from if'             = 'function F { $Err = if ($a) { [System.Management.Automation.ErrorRecord]::new([System.Exception]::new(''m''), ''Id'', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null) } else { $PSItem }; throw $Err }'
            'int cast'                   = 'function F { throw [int]$x }'
            'non-exception new'          = 'function F { throw [System.Text.StringBuilder]::new() }'
        }
        foreach ($Name in $Clean.Keys) {
            @(ConvertTo-OERMiniatureThrow -Code $Clean[$Name]).Count | Should -Be 0 -Because "the $Name throw is not a string throw"
        }
    }

    It 'recognises an exception-object throw (known answers)' {
        $Flagged = [ordered]@{
            'Exception new'      = 'function F { throw [System.Exception]::new(''m'') }'
            'derived new'        = 'function F { throw [System.InvalidOperationException]::new(''m'', $e) }'
            'short name'         = 'function F { throw [ArgumentException]::new(''m'', ''p'') }'
            'New-Object'         = 'function F { throw (New-Object System.ArgumentException ''m'') }'
            'exception variable' = 'function F { $Ex = [System.Exception]::new(''m''); throw $Ex }'
        }
        foreach ($Name in $Flagged.Keys) {
            $Rows = @(ConvertTo-OERMiniatureThrow -Code $Flagged[$Name])
            $Rows.Count | Should -Be 1 -Because "the $Name throw is an exception-object throw"
            $Rows[0].Kind | Should -BeExactly 'Exception' -Because "the $Name throw is reported as an exception-object throw"
        }
    }

    It 'has no stale entry in the exception list' {
        foreach ($Entry in $script:TypedErrorExceptions) {
            $Hits = @($script:TypedErrorFound | Where-Object { $_.File -eq $Entry.File -and $_.Operand -ceq $Entry.Operand })
            $Hits.Count | Should -Be 1 -Because "the exception for $($Entry.File) ($($Entry.Operand)) must match exactly one string throw; remove an entry whose throw is gone"
        }
    }

    It 'throws no string and no exception object outside the named exceptions' {
        $Violations = foreach ($Row in $script:TypedErrorFound) {
            $Listed = @($script:TypedErrorExceptions | Where-Object { $_.File -eq $Row.File -and $_.Operand -ceq $Row.Operand })
            if ($Listed.Count -eq 0) { "$($Row.File):$($Row.Line) throw $($Row.Operand) ($($Row.Kind))" }
        }
        $Violations -join "`n" | Should -BeNullOrEmpty -Because @'
A bare string throw gives the caller a record whose FullyQualifiedErrorId is the message text,
category OperationStopped and a RuntimeException: a caller that publishes the record as itself shows
the operator the message as the id. A throw of an exception object has the same defect (the id is
the exception's message too, and the category is OperationStopped). Throw a typed
[System.Management.Automation.ErrorRecord]::new(<exception>, '<ErrorId>', <ErrorCategory>, <target>)
with the same message instead. Do NOT add an entry to the exception list without a ruling recorded in
docs/development/rationale.md#error-handling.
'@
    }
}
