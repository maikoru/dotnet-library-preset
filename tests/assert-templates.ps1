# Asserts the workflow templates and the preset docs.
#
# The .tpl files are what every consumer materializes into .github/workflows,
# so their trigger shape and step order ARE the CI weighting rule (12.5) and
# the formatter-first gate (3.12); their token set is the substitution
# contract the vendoring script enforces (exactly {{OS}} {{TEST_CMD}}
# {{PACK_CMD}} {{RELEASE_ENV}} {{NUGET_ACCOUNT_VAR}}); and PRESET.md's
# rule-to-gate table is what keeps rule claims honest (1.2/1.3), including
# naming the review-only rules as review-only.
#
# Usage: pwsh -File tests/assert-templates.ps1   (plain assertions, no Pester;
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

function Get-RepoText {
    param([string]$Rel)
    $p = Join-Path $root ($Rel -replace '/', [IO.Path]::DirectorySeparatorChar)
    if (Test-Path -LiteralPath $p) { return [IO.File]::ReadAllText($p) }
    return $null
}

function Assert-Has {
    param([string]$Text, [string]$Needle, [string]$What)
    $ok = ($null -ne $Text) -and $Text.Contains($Needle, [StringComparison]::OrdinalIgnoreCase)
    Assert-True $ok $What
}

function Assert-HasNot {
    param([string]$Text, [string]$Needle, [string]$What)
    $ok = ($null -ne $Text) -and (-not $Text.Contains($Needle, [StringComparison]::OrdinalIgnoreCase))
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

$light = 'preset/workflows/ci-light.yml.tpl'
$full = 'preset/workflows/ci-full.yml.tpl'
$release = 'preset/workflows/release.yml.tpl'
$pcheck = 'preset/workflows/preset-check.yml.tpl'
$presetmd = 'preset/docs/PRESET.md'
$contrib = 'preset/docs/CONTRIBUTING.md.tpl'
$tplFiles = @($light, $full, $release, $pcheck)
$allFiles = $tplFiles + @($presetmd, $contrib)

# --- required files --------------------------------------------------------
foreach ($rel in $allFiles) {
    Assert-True (Test-Path -LiteralPath (Join-Path $root ($rel -replace '/', [IO.Path]::DirectorySeparatorChar))) `
        "exists: $rel"
}

# --- YAML validity ----------------------------------------------------------
# js-yaml is the parse oracle (node is available; no bash assumed). Quoted
# {{TOKEN}} scalars parse as plain strings; unquoted ones would parse as flow
# mappings, which the templates must not rely on.
foreach ($rel in $tplFiles) {
    $p = Join-Path $root ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $p)) { Assert-True $false "js-yaml parses: $rel (file missing)"; continue }
    $out = & npx --yes js-yaml -- $p 2>&1 | Out-String
    Assert-True ($LASTEXITCODE -eq 0) "js-yaml parses: $rel"
    if ($LASTEXITCODE -ne 0) { Write-Host ($out.TrimEnd()) }
}

$lightText = Get-RepoText $light
$fullText = Get-RepoText $full
$releaseText = Get-RepoText $release
$pcheckText = Get-RepoText $pcheck
$presetmdText = Get-RepoText $presetmd
$contribText = Get-RepoText $contrib

# --- banner format (12.3: purpose / usage / reasons) ------------------------
foreach ($rel in $tplFiles) {
    $text = Get-RepoText $rel
    Assert-True ($null -ne $text -and $text.StartsWith('# ')) "banner: $rel opens with a comment stating its purpose"
    Assert-Has $text 'Usage:' "banner: $rel states its usage (materialization + the check that consumes it)"
}

# --- trigger gates (12.5) -----------------------------------------------------
# Light tier: pull requests only. Branch pushes must trigger nothing; the heavy
# tier owns main and tags.
Assert-Has $lightText 'pull_request' 'ci-light: triggers on pull_request'
Assert-HasNot $lightText 'push:' 'ci-light: no push trigger'
Assert-HasNot $lightText 'tags:' 'ci-light: no tag trigger'
Assert-HasNot $lightText '{{PACK_CMD}}' 'ci-light: no pack step (weight creep check)'
Assert-HasNot $lightText 'dotnet pack' 'ci-light: no dotnet pack'
Assert-HasNot $lightText 'upload-artifact' 'ci-light: no artifact upload'

# Full tier: only the branch that is the artifact people clone, plus tags.
Assert-Has $fullText 'branches: [main]' 'ci-full: triggers on main pushes'
Assert-Has $fullText "tags: ['v*']" "ci-full: triggers on v* tags"
Assert-HasNot $fullText 'pull_request' 'ci-full: no pull_request trigger (PRs stay light)'

# Release: tag-only, never a branch or PR event.
Assert-Has $releaseText "tags: ['v*']" "release: triggers on v* tags only"
Assert-HasNot $releaseText 'pull_request' 'release: no pull_request trigger'
Assert-HasNot $releaseText 'branches:' 'release: no branch trigger'

# Preset check: a gate, not a build — runs where drift can still be fixed
# (PRs and the main branch), never on tags.
Assert-Has $pcheckText 'pull_request' 'preset-check: triggers on pull_request'
Assert-Has $pcheckText 'branches: [main]' 'preset-check: triggers on main pushes'
Assert-Has $pcheckText 'push:' 'preset-check: push trigger present (main only)'
Assert-HasNot $pcheckText 'tags:' 'preset-check: no tag trigger'

# --- runner identity is never a constant --------------------------------------
# Presets parameterize, they do not choose: a pinned runner label would move a
# consumer between platforms by default when the update only promised new
# weights, so every tier targets {{OS}} and no template may name a label.
foreach ($rel in $tplFiles) {
    $text = Get-RepoText $rel
    Assert-Has $text "runs-on: '{{OS}}'" "runs-on: $rel targets the {{OS}} parameter"
    foreach ($runner in @('ubuntu-latest', 'windows-latest')) {
        Assert-HasNot $text $runner "runs-on: $rel does not hardcode '$runner'"
    }
}

# --- step contract ------------------------------------------------------------
# ci-light equals the local verify command: checkout, pinned SDK, tools,
# format check FIRST, Release build, then the repo's own test command.
Assert-Ordered $lightText @(
    'actions/checkout@v4',
    'global-json-file',
    'dotnet tool restore',
    'dotnet csharpier check .',
    'dotnet restore',
    'dotnet build -c Release --no-restore',
    '{{TEST_CMD}}'
) 'ci-light: steps checkout -> setup-dotnet -> tool restore -> csharpier check -> restore -> build -> TEST_CMD, in order'
Assert-Ordered $fullText @(
    'actions/checkout@v4',
    'dotnet restore',
    'dotnet build -c Release --no-restore',
    '{{TEST_CMD}}',
    '{{PACK_CMD}}',
    'actions/upload-artifact@v4'
) 'ci-full: restore -> build -> TEST_CMD -> PACK_CMD -> artifact upload, in order'
Assert-Has $fullText "runs-on: '{{OS}}'" 'ci-full: runs on the {{OS}} parameter'

# Bare project restore is mandatory wherever the build uses --no-restore: it is
# the project restore (distinct from the earlier `dotnet tool restore`), and
# dropping it would break every consumer CI. Matched as a whole line so the
# tool-restore step can never satisfy it.
foreach ($rel in @($light, $full, $release)) {
    $bareLines = @((Get-RepoText $rel) -split "`r?`n" | Where-Object { $_ -match '^\s*run:\s*dotnet restore\s*$' })
    Assert-True ($bareLines.Count -eq 1) "restore: $rel has exactly one bare 'run: dotnet restore' step (found $($bareLines.Count))"
}

# preset-check reads the pin, fetches it unauthenticated, then runs the check.
Assert-Has $pcheckText 'preset.json' 'preset-check: reads the pin from preset.json'
Assert-Has $pcheckText 'path: .preset-pin' 'preset-check: checks out the pin at .preset-pin'
Assert-Has $pcheckText 'repository: ${{ steps.pin.outputs.repository }}' 'preset-check: repository comes from the pin, not from this file'
Assert-Has $pcheckText 'ref: ${{ steps.pin.outputs.ref }}' 'preset-check: ref comes from the pin'
Assert-Has $pcheckText 'pwsh -File .preset-pin/preset/scripts/update-preset.ps1 -Check -ConsumerDir . -PresetDir .preset-pin' `
    'preset-check: exact update-preset.ps1 invocation promised to the drift check'

# --- token contract -----------------------------------------------------------
# Exactly five tokens exist; each template uses exactly its declared subset,
# and no GitHub Actions expression is shaped like a token.
$allTokens = @('OS', 'TEST_CMD', 'PACK_CMD', 'RELEASE_ENV', 'NUGET_ACCOUNT_VAR')
$expectedTokens = [ordered]@{
    $light   = @('OS', 'TEST_CMD')
    $full    = @('OS', 'TEST_CMD', 'PACK_CMD')
    $release = @('OS', 'RELEASE_ENV', 'NUGET_ACCOUNT_VAR')
    $pcheck  = @('OS')
}
$tokenRx = [regex]'\{\{[A-Za-z0-9_]+\}\}'
foreach ($rel in $tplFiles) {
    $text = Get-RepoText $rel
    if ($null -eq $text) { Assert-True $false "tokens: $rel (file missing)"; continue }
    $found = @($tokenRx.Matches($text) | ForEach-Object { $_.Value.Trim('{', '}') } | Sort-Object -Unique)
    $want = @($expectedTokens[$rel])
    Assert-True (@(Compare-Object $found $want).Count -eq 0) `
        "tokens: $rel uses exactly [$($want -join ', ')] (found [$($found -join ', ')])"
    # A token in a comment would be substituted there too, corrupting the
    # comment; literal tokens may only live in materialized values.
    $inComment = @(($text -split "`r?`n") | Where-Object { $_ -match '^\s*#' -and $tokenRx.IsMatch($_) })
    Assert-True ($inComment.Count -eq 0) "tokens: $rel has no literal token inside a comment"
    # Materialization invariant (what the drift check compares against):
    # substituting the five literal tokens leaves no {{...}} behind, and the
    # real GitHub expressions (${{ ... }}) survive untouched.
    $subst = $text
    foreach ($t in $allTokens) { $subst = $subst.Replace('{{' + $t + '}}', 'X') }
    Assert-True ($tokenRx.Matches($subst).Count -eq 0) "materialize: no token residue in $rel"
    $ghBefore = ([regex]::Matches($text, [regex]::Escape('${{'))).Count
    $ghAfter = ([regex]::Matches($subst, [regex]::Escape('${{'))).Count
    Assert-True ($ghBefore -eq $ghAfter) "materialize: GH expressions untouched in $rel ($ghBefore keep)"
    $bracesAfter = ([regex]::Matches($subst, [regex]::Escape('{{'))).Count
    Assert-True ($bracesAfter -eq $ghAfter) "materialize: after substitution only \`${{ \}}-style braces remain in $rel"
}
Assert-Has $releaseText '${{ vars.{{NUGET_ACCOUNT_VAR}} }}' 'release: NuGet account var name is the {{NUGET_ACCOUNT_VAR}} parameter inside a GH expression'
Assert-Has $releaseText "environment: '{{RELEASE_ENV}}'" 'release: environment name is the {{RELEASE_ENV}} parameter'

# --- release logic parity -------------------------------------------------------
# The template is today's working release pipeline with exactly two
# substitutions; anything else would silently fork the publishing logic.
$releaseSource = if ($env:RELEASE_SOURCE_YML) { $env:RELEASE_SOURCE_YML } else { 'D:\Dev\tailored\.github\workflows\release.yml' }
if ($null -eq $releaseText) {
    Assert-True $false 'release: byte-identical to the live release pipeline after token substitution (template missing)'
} elseif (Test-Path -LiteralPath $releaseSource) {
    $subst = $releaseText.Replace('{{RELEASE_ENV}}', 'release').Replace('{{NUGET_ACCOUNT_VAR}}', 'NUGET_ACCOUNT').Replace('{{OS}}', 'windows-latest')
    # quoting exists only for YAML parsing of token-first scalars
    $subst = $subst.Replace("environment: 'release'", 'environment: release').Replace("runs-on: 'windows-latest'", 'runs-on: windows-latest')
    $strip = {
        param([string]$s)
        $lines = @($s.Trim("`r", "`n") -split "`r?`n")
        $i = 0
        while ($i -lt $lines.Count -and ($lines[$i] -match '^\s*(#|$)')) { $i++ }
        , @($lines[$i..($lines.Count - 1)])
    }
    $tplLines = & $strip $subst
    $srcLines = & $strip ([IO.File]::ReadAllText($releaseSource))
    $diff = @()
    if ($tplLines.Count -ne $srcLines.Count) {
        $diff += "line count $($tplLines.Count) vs source $($srcLines.Count)"
    } else {
        for ($i = 0; $i -lt $tplLines.Count; $i++) {
            if ($tplLines[$i] -cne $srcLines[$i]) { $diff += "line $($i + 1): tpl '$($tplLines[$i])' vs src '$($srcLines[$i])'" }
        }
    }
    Assert-True ($diff.Count -eq 0) 'release: byte-identical to the live release pipeline after token substitution'
    foreach ($d in $diff) { Write-Host "       $d" }
} else {
    Write-Host "[skip] release parity check: source not found ($releaseSource; set RELEASE_SOURCE_YML)"
}

# --- no foreign repo names ------------------------------------------------------
# Templates carry this family's own reasons, never another project's name: a
# name in a template reads as provenance and hardcodes a repo the gate must
# not know. (docs/PRESET.md and the CONTRIBUTING skeleton may name the
# reference consumer - that is this org's own documentation context.)
$bannedEverywhere = @('DeltaStrike', 'ReactiveUI', 'Bitbucket', 'tailwind-merge', 'razorpier')
$bannedInTpl = @('tailored', 'Maikoru')
foreach ($rel in $allFiles) {
    $text = Get-RepoText $rel
    $banned = $bannedEverywhere + $(if ($rel -like '*.yml.tpl') { $bannedInTpl } else { @() })
    foreach ($needle in $banned) {
        Assert-HasNot $text $needle "text: $rel does not mention '$needle'"
    }
}
# Preset-check must reach the pin through preset.json, not a baked-in default.
Assert-HasNot $pcheckText 'dotnet-library-preset' 'preset-check: the preset repo itself is not hardcoded either'

# --- PRESET.md: the rule-to-gate table (1.2/1.3) --------------------------------
# Coerce missing docs to empty here so the content assertions below fail one by
# one instead of throwing; the existence and ban checks above already treat a
# missing file strictly.
if ($null -eq $presetmdText) { $presetmdText = '' }
if ($null -eq $contribText) { $contribText = '' }
Assert-Has $presetmdText '| Playbook rule | Gate |' 'PRESET.md: rule-to-gate table header'
$gateRows = @(
    '| 3.11 analyzer packs every build, reasons inline | `Preset.Build.props` + warnings-as-errors; Release build fails |',
    '| 3.12 formatter owns, checked first, line endings pinned | `ci-light` step 1: `dotnet csharpier check`; `.gitattributes` vendored |',
    '| 12.6 versions from tags, changelog discipline, tag only after green | MinVer vendored; `release.ps1` computes/verifies/tags; a `preset-check` grep fails on `<Version>` in any csproj/props |',
    '| 12.5 light PR / full tag / nothing on branch pushes | `ci-light` (PR) == `verify.ps1`; `ci-full` on `main` push and tags; no trigger on other branches |',
    '| 12.3 one script per job, banner with purpose/usage/reasons | templates carry the banner format; `verify.ps1` is the sanctioned local entry |',
    '| 1.2/1.3 every rule names its gate | this table, vendored into each repo''s `docs/` as `PRESET.md` |',
    '| hygiene files present (SECURITY, CODE_OF_CONDUCT, LICENSE MIT, THIRD-PARTY-NOTICES, CHANGELOG `[Unreleased]` heading) | `preset-check` file-existence + heading checks |'
)
foreach ($row in $gateRows) {
    Assert-True ($presetmdText.Contains($row, [StringComparison]::Ordinal)) "PRESET.md: gate row verbatim: $($row.Split('|')[1].Trim())"
}
# 12.4 must be marked honestly, not claimed as a gate.
$row124 = @(($presetmdText -split "`r?`n") | Where-Object { $_ -like '*| 12.4*' })
Assert-True ($row124.Count -eq 1) 'PRESET.md: exactly one 12.4 row'
Assert-True ($row124.Count -eq 1 -and $row124[0].Contains('review-only', [StringComparison]::Ordinal)) 'PRESET.md: 12.4 row marks the rule review-only'
Assert-True ($row124.Count -eq 1 -and $row124[0].Contains('PR template checkbox', [StringComparison]::Ordinal)) 'PRESET.md: 12.4 row names the honest fallback (PR template checkbox)'

# --- PRESET.md: usage text (pin + drift gate, fork mode) ------------------------
foreach ($needle in @(
    'preset.json',
    '"repository"',
    '"ref"',
    'exact',
    'prefix',
    'forked',
    'reason',
    '# --- repo rules ---',
    'update-preset.ps1',
    'bootstrap.ps1',
    'verify.ps1',
    'migration note'
)) {
    Assert-Has $presetmdText $needle "PRESET.md: usage text covers '$needle'"
}
Assert-Has $presetmdText 'only shrink' 'PRESET.md: fork list is visible and can only shrink'
Assert-Has $presetmdText '{{OS}}' 'PRESET.md: documents the token {{OS}}'
Assert-Has $presetmdText '{{NUGET_ACCOUNT_VAR}}' 'PRESET.md: documents the token {{NUGET_ACCOUNT_VAR}}'

# --- CONTRIBUTING.md.tpl: managed sections, blank repo zones ---------------------
foreach ($h in @('## Ground rules', '## Layout', '## Formatting', '## Releasing', '## Pull requests')) {
    Assert-Has $contribText $h "CONTRIBUTING skeleton: section '$h'"
}
# The managed sections carry the org-wide practice, stated as this repo's own.
foreach ($needle in @('CSharpier', 'MinVer', 'OIDC', 'release', 'MIT')) {
    Assert-Has $contribText $needle "CONTRIBUTING skeleton: managed content mentions '$needle'"
}
# The repo-specific zones are visibly blank: only an HTML comment waits there,
# so a bootstrapped repo cannot mistake the template's own text for its rules.
foreach ($zone in @('Ground rules', 'Layout')) {
    $rx = [regex]("(?ms)^## $zone\s*\r?\n(.*?)(?=^## |\z)")
    $m = $rx.Match($contribText)
    if (-not $m.Success) { Assert-True $false "CONTRIBUTING skeleton: '$zone' zone extractable"; continue }
    $body = [regex]::Replace($m.Groups[1].Value, '(?s)<!--.*?-->', '')
    Assert-True ($body.Trim().Length -eq 0) "CONTRIBUTING skeleton: '$zone' is visibly blank (only comments, found: '$($body.Trim())')"
    Assert-True ($m.Groups[1].Value.Contains('repo-specific', [StringComparison]::Ordinal)) "CONTRIBUTING skeleton: '$zone' says the zone is repo-specific"
}
# The contributing skeleton has no tokens: it is vendored as text a human
# completes, not materialized; a stray brace pair would read as a bug.
Assert-HasNot $contribText '{{' 'CONTRIBUTING skeleton: contains no {{TOKEN}} braces'

Write-Host ''
if ($failures.Count -gt 0) {
    Write-Host "FAILED: $($failures.Count) assertion(s) failed, $passes passed."
    exit 1
}
Write-Host "PASSED: $passes assertions."
exit 0
