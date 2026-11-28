# Asserts the two shipped scripts: verify.ps1 (the light CI tier as one local
# command) and the generalized release driver.
#
# These scripts are vendored verbatim into consumer repos, so their text IS
# their contract: verify.ps1's gate sequence and format-first order (12.5/3.12
# make it the local twin of ci-light), the release driver's five-value config
# block (it replaces what was hardcoded to one repo), the guards the
# rule-to-gate table promises (12.6: nothing commits or tags unless every gate
# held), the 12.3 banner, and zero leakage of a foreign repo's identity.
# Behavioral proof lives in tests/smoke-release.ps1 (scratch git repos).
#
# Usage: pwsh -File tests/assert-verify.ps1   (plain assertions, no Pester;
# exits 1 after reporting every accumulated failure).
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$failures = New-Object System.Collections.Generic.List[string]
$passes = 0

function Assert-True {
    param([bool]$Condition, [string]$What)
    if ($Condition) { $script:passes++; Write-Host "[ ok ] $What" }
    else { $script:failures.Add($What); Write-Host "[FAIL] $What" }
}

function Get-ScriptText {
    param([string]$Rel)
    $p = Join-Path $root ($Rel -replace '/', [IO.Path]::DirectorySeparatorChar)
    if (Test-Path -LiteralPath $p) { return [IO.File]::ReadAllText($p) }
    return $null
}

function Assert-Has {
    param([string]$Text, [string]$Needle, [string]$What)
    $ok = ($null -ne $Text) -and $Text.Contains($Needle, [StringComparison]::Ordinal)
    Assert-True $ok $What
}

function Assert-Ordered {
    # Every marker must appear, each strictly after the previous one.
    param([string]$Text, [string[]]$Markers, [string]$What)
    if ($null -eq $Text) { Assert-True $false $What; return }
    $pos = -1
    foreach ($m in $Markers) {
        $i = $Text.IndexOf($m, [StringComparison]::Ordinal)
        if ($i -le $pos) { Assert-True $false "$What (marker '$m' out of order or missing)"; return }
        $pos = $i
    }
    Assert-True $true $What
}

$verify = 'preset/scripts/verify.ps1'
$release = 'preset/scripts/release.ps1'
$scripts = @($verify, $release)
$scannedFiles = $scripts + @('tests/smoke-release.ps1')

# --- required files ----------------------------------------------------------
foreach ($rel in $scripts) {
    Assert-True (Test-Path -LiteralPath (Join-Path $root ($rel -replace '/', [IO.Path]::DirectorySeparatorChar))) `
        "exists: $rel"
}

# --- parser-clean ------------------------------------------------------------
$verifyText = Get-ScriptText $verify
$releaseText = Get-ScriptText $release
foreach ($rel in $scripts) {
    $p = Join-Path $root ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $p)) { Assert-True $false "parser-clean: $rel (file missing)"; continue }
    $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$null, [ref]$errs)
    Assert-True ($null -ne $errs -and $errs.Count -eq 0) "parser-clean: $rel (0 parse errors)"
    foreach ($e in @($errs)) { Write-Host "       line $($e.Extent.StartLineNumber): $($e.Message)" }
}

# --- shared script properties --------------------------------------------------
# Banner (12.3): opens with a purpose comment, states usage. The root is
# resolved from the script's own location, so a vendored copy works from the
# consumer repo root; no absolute path or foreign-repo identity may leak in.
foreach ($rel in $scripts) {
    $text = Get-ScriptText $rel
    Assert-True ($null -ne $text -and $text.StartsWith('# ')) "banner: $rel opens with a purpose comment"
    Assert-Has $text 'Usage:' "banner: $rel states its usage"
    Assert-True ($null -ne $text -and $text.Contains('$PSScriptRoot', [StringComparison]::Ordinal)) `
        "root: $rel resolves the repo root from `$PSScriptRoot"
    $pathHits = @(($text -split "`r?`n") | Where-Object { $_ -match '[A-Za-z]:\\' })
    Assert-True ($pathHits.Count -eq 0) "root: $rel contains no absolute path literal"
    Assert-True ($null -ne $text -and -not $text.Contains("`r", [StringComparison]::Ordinal)) `
        "line-endings: $rel is LF-only (the repo pins *.ps1 to LF)"
}

# --- provenance ban ----------------------------------------------------------
# The scripts ship inside this family's repos and state their own reasons;
# a foreign repo's name is provenance and a hardcoded identity at once. The
# test files that assert this carry the tokens as needles only (the same
# trade-off assert-skeleton.ps1 makes).
foreach ($rel in $scannedFiles) {
    $text = Get-ScriptText $rel
    foreach ($needle in @('Tailored', 'tailored', 'DeltaStrike', 'Bitbucket', 'razorpier')) {
        $p = Join-Path $root ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
        $hits = @(); if (Test-Path -LiteralPath $p) { $hits = @(Select-String -LiteralPath $p -Pattern $needle -SimpleMatch -CaseSensitive:$false) }
        Assert-True ($hits.Count -eq 0) "banned: $rel does not mention '$needle' (found $($hits.Count))"
        foreach ($h in $hits) { Write-Host "       line $($h.LineNumber): $($h.Line.Trim())" }
    }
}

# --- verify.ps1: the light tier, exactly and in order --------------------------
Assert-True ($null -ne $verifyText) 'verify.ps1: content available for step assertions'
if ($null -ne $verifyText) {
    # No params: one sanctioned command, nothing to tune wrong. (An empty
    # param() block parses as a single blank-named variable; what must be
    # zero is the count of *named* parameters.)
    $vp = Join-Path $root ($verify -replace '/', [IO.Path]::DirectorySeparatorChar)
    $vErrs = $null
    $vAst = [System.Management.Automation.Language.Parser]::ParseFile($vp, [ref]$null, [ref]$vErrs)
    $namedParams = @($vAst.ParamVariables | Where-Object { -not [string]::IsNullOrWhiteSpace($_.Name) })
    Assert-True ($namedParams.Count -eq 0) "verify.ps1: takes no parameters (found $($namedParams.Count) named params)"

    # The exact gate sequence, one command per line, in the ci-light order:
    # tools, format check FIRST, Release build, tests against those binaries.
    $vLines = @($verifyText -split "`r?`n")
    $stepLines = @($vLines | Where-Object { $_ -match '^dotnet ' })
    $expectedSteps = @(
        'dotnet tool restore'
        'dotnet csharpier check .'
        'dotnet build -c Release --nologo $solution'
        'dotnet test -c Release --no-build $solution'
    )
    $stepsOk = ($stepLines.Count -eq $expectedSteps.Count)
    if ($stepsOk) {
        for ($i = 0; $i -lt $expectedSteps.Count; $i++) {
            if ($stepLines[$i] -cne $expectedSteps[$i]) { $stepsOk = $false }
        }
    }
    Assert-True $stepsOk "verify.ps1: steps are exactly tool restore -> csharpier check -> Release build -> test --no-build, in order (found: $($stepLines -join ' ; '))"
    Assert-Ordered $verifyText @('dotnet csharpier check .', 'dotnet build') `
        'verify.ps1: mentions csharpier check before dotnet build (format-first gate, 3.12)'

    # Solution auto-detection: *.slnx wins over legacy *.sln; the fallback is
    # the repo root itself. Both globs must appear, slnx discovered first.
    Assert-True ($verifyText.Contains("'*.slnx'", [StringComparison]::Ordinal) -and
                 $verifyText.Contains("'*.sln'", [StringComparison]::Ordinal)) `
        'verify.ps1: auto-detects *.slnx and *.sln'
    Assert-Ordered $verifyText @("'*.slnx'", "'*.sln'") 'verify.ps1: prefers *.slnx over *.sln'

    # Any nonzero gate exit propagates immediately: each of the four steps is
    # followed by its own exit-code check.
    $exitChecks = @($vLines | Where-Object { $_ -match '^\s*if \(\$LASTEXITCODE -ne 0\)' })
    Assert-True ($exitChecks.Count -ge 4) "verify.ps1: every gate propagates its exit code immediately (found $($exitChecks.Count) checks for 4 steps)"

    # It is the local twin of ci-light: the banner says so (12.5 parity).
    Assert-True ($verifyText.Contains('ci-light', [StringComparison]::Ordinal)) `
        'verify.ps1: banner names the pipeline it reproduces (ci-light)'
}

# --- release.ps1: the config block ----------------------------------------------
# Exactly five repo-owned values, pinned defaults, in this order, directly
# after the param block: the single edit site a consumer touches when its
# branch, tag prefix, changelog or release-commit style differs.
Assert-True ($null -ne $releaseText) 'release.ps1: content available for config assertions'
$cfgRest = $null
if ($null -ne $releaseText) {
    $rLines = @($releaseText -split "`r?`n")
    $cfgStart = -1
    for ($i = 0; $i -lt $rLines.Count; $i++) {
        if ($rLines[$i] -like '# --- repo configuration*') { $cfgStart = $i; break }
    }
    Assert-True ($cfgStart -ge 0) 'release.ps1: config block marker present'
    $names = @()
    $values = @{}
    $cfgEnd = $cfgStart
    if ($cfgStart -ge 0) {
        for ($i = $cfgStart + 1; $i -lt $rLines.Count; $i++) {
            $ln = $rLines[$i]
            if ($ln -match '^\$(\w+) = (.*)$') { $names += $Matches[1]; $values[$Matches[1]] = $Matches[2]; $cfgEnd = $i; continue }
            if ($ln -match '^#' -or $ln -eq '') { if ($names.Count -gt 0) { break } else { continue } }
            break
        }
    }
    $expectedNames = @('Branch', 'TagPrefix', 'ChangelogFile', 'SolutionFile', 'ReleaseMessageFormat')
    $namesOk = ($names.Count -eq $expectedNames.Count)
    if ($namesOk) {
        for ($i = 0; $i -lt $expectedNames.Count; $i++) {
            if ($names[$i] -cne $expectedNames[$i]) { $namesOk = $false }
        }
    }
    Assert-True $namesOk "release.ps1: config block has exactly the five vars [$($expectedNames -join ', ')] (found [$($names -join ', ')])"
    $expectedValues = [ordered]@{
        Branch = "'main'"
        TagPrefix = "'v'"
        ChangelogFile = "'CHANGELOG.md'"
        SolutionFile = '$null'
        ReleaseMessageFormat = "'chore(release): {version}'"
    }
    foreach ($k in $expectedValues.Keys) {
        Assert-True ($values[$k] -ceq $expectedValues[$k]) `
            "release.ps1: `$k default is $($expectedValues[$k]) (found '$($values[$k])')"
    }

    # The body outside the config block must not keep any governed literal:
    # every 'main', 'CHANGELOG.md', 'chore(release)', 'v*' or "v$ construction
    # has to route through the config vars.
    $cfgBlock = @($rLines[$cfgStart..$cfgEnd])
    $rest = @()
    if ($cfgStart -ge 0) { $rest = $rLines[0..($cfgStart - 1)] + $rLines[($cfgEnd + 1)..($rLines.Count - 1)] } else { $rest = $rLines }
    $restText = $rest -join "`n"
    $literalChecks = [ordered]@{
        'no bare ''main'' outside the config block' = { $restText -notmatch '\bmain\b' }
        'no CHANGELOG.md literal outside the config block' = { $restText -notmatch 'CHANGELOG\.md' }
        'no chore(release) literal outside the config block' = { $restText -notmatch 'chore\(release\)' }
        'no ''v*'' glob literal outside the config block' = { $restText -notmatch "'v\*'" }
        'no "v$" tag construction outside the config block' = { $restText -notmatch '"v\$' }
        'no case-colliding local $branch (would silently overwrite $Branch)' = { -not ($restText -match '(?i)\$branch\s*=') }
    }
    foreach ($k in $literalChecks.Keys) {
        Assert-True (& $literalChecks[$k]) "release.ps1: $k"
        if (-not (& $literalChecks[$k])) {
            foreach ($ln in $rest) { if ($ln -match 'main|CHANGELOG\.md|chore\(release\)|''v\*''|"v\$|(?i)^\s*\$branch\s*=') { Write-Host "       $($ln.Trim())" } }
        }
    }
    # And the config vars are actually used: the body references each one.
    foreach ($v in $expectedNames) {
        $uses = @($rest | Where-Object { $_ -match [regex]::Escape("`$$v") })
        Assert-True ($uses.Count -ge 1) "release.ps1: body references `$$v (found $($uses.Count) uses)"
    }

    # --- release.ps1: guards the rule-to-gate table promises (12.6) --------------
    $guardChecks = @(
        'Must be on'                          # on the configured branch
        'is not clean'                        # clean tree
        'is not vX.Y.Z'                       # last tag parseable before guessing
        'already exists'                      # target tag free
        'No commits since'                    # something to release
        'section is empty'                    # non-empty [Unreleased]
        '-Version must look like'             # explicit version format
        '-Preview must be a positive integer' # preview number
        'dotnet tool restore | Out-Null'      # green gate 0: pinned tools
        'dotnet csharpier check .'            # green gate 1: format (3.12)
        '$solution -c Release --nologo'       # green gate 2: Release build
        '$solution -c Release --no-build'     # green gate 3: tests on those binaries
        'changed files other than'            # build rewrote nothing but the changelog
        'git fetch origin $Branch --quiet'    # origin reachable before tagging
        'HEAD..origin/$Branch --count'        # origin not advanced during the run
        'The release commit ($releaseMsg) is in place but UNTAGGED' # honest mid-flight state
        'git checkout -- $ChangelogFile'      # every abort reverts the changelog
        '$ReleaseMessageFormat.Replace('      # commit message from the format var
        'git tag -a $tag -m $msg'             # annotated tag, release/pre-release wording
        '--follow-tags'                       # push keeps commit and tag together
    )
    foreach ($needle in $guardChecks) {
        Assert-True ($releaseText.Contains($needle, [StringComparison]::Ordinal)) `
            "release.ps1: guard survives: '$needle'"
    }
}

Write-Host ''
if ($failures.Count -gt 0) {
    Write-Host "FAILED: $($failures.Count) assertion(s) failed, $passes passed."
    exit 1
}
Write-Host "PASSED: $passes assertions."
exit 0
