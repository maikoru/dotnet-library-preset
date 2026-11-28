# Asserts the vendoring machinery end to end: bootstrap.ps1 scaffolds a real
# scratch consumer against THIS repo (the PresetDir), and update-preset.ps1
# -Check — exactly the command preset-check.yml runs in CI — gates it. The
# scenarios pin what a green CI actually claims: byte-parity for vendored and
# materialized files, the repo's own zone below the .editorconfig marker, the
# import-and-keep-identity contract (preset bytes vendored, consumer identity
# free), forks visible only with a reason, and the pin requiring both
# "repository" and "ref" before anything compares.
#
# Usage: pwsh -File tests/update-preset/checks.ps1   (plain assertions, no
# Pester; scratch consumers live under $env:TEMP and are removed at the end;
# exits 1 after reporting every accumulated failure).
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$failures = New-Object System.Collections.Generic.List[string]
$passes = 0
$enc = [System.Text.UTF8Encoding]::new($false)

function Assert-True {
    param([bool]$Condition, [string]$What)
    if ($Condition) { $script:passes++; Write-Host "[ ok ] $What" }
    else { $script:failures.Add($What); Write-Host "[FAIL] $What" }
}

$upd = Join-Path $root 'preset\scripts\update-preset.ps1'
$boot = Join-Path $root 'preset\scripts\bootstrap.ps1'
$updRel = 'preset/scripts/update-preset.ps1'
$bootRel = 'preset/scripts/bootstrap.ps1'
$scratchRoot = Join-Path $env:TEMP ('netlib-preset-checks-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$scratches = @()

function New-Scratch {
    # One directory per scenario: a mutation in one case can never leak into another.
    param([string]$Name)
    $d = Join-Path $scratchRoot $Name
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    $script:scratches += $d
    return $d
}

function Copy-Consumer {
    # Duplicate the clean consumer so each scenario mutates its own copy.
    param([string]$Base, [string]$Name)
    $d = Join-Path $scratchRoot ('consumer-' + $Name)
    Copy-Item -LiteralPath $Base -Destination $d -Recurse
    $script:scratches += $d
    return $d
}

function Get-ConsumerText { param([string]$Dir, [string]$Rel)
    $p = Join-Path $Dir ($Rel -replace '/', [IO.Path]::DirectorySeparatorChar)
    if (Test-Path -LiteralPath $p) { return [IO.File]::ReadAllText($p) }
    return '' }
function Set-ConsumerText { param([string]$Dir, [string]$Rel, [string]$Text)
    $p = Join-Path $Dir ($Rel -replace '/', [IO.Path]::DirectorySeparatorChar)
    [IO.File]::WriteAllText($p, ($Text -replace "`r`n", "`n"), $script:enc) }
function Same-As-Repo { param([string]$ConsumerDir, [string]$ConsumerRel, [string]$RepoRel)
    $a = Join-Path $ConsumerDir ($ConsumerRel -replace '/', [IO.Path]::DirectorySeparatorChar)
    $b = Join-Path $root ($RepoRel -replace '/', [IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $a)) { return $false }
    $ba = [IO.File]::ReadAllBytes($a); $bb = [IO.File]::ReadAllBytes($b)
    if ($ba.Length -ne $bb.Length) { return $false }
    for ($i = 0; $i -lt $ba.Length; $i++) { if ($ba[$i] -ne $bb[$i]) { return $false } }
    return $true }

function Corrupt-ConsumerByte {
    # Flip one byte at the end of a file: the smallest possible drift.
    param([string]$Dir, [string]$Rel)
    $p = Join-Path $Dir ($Rel -replace '/', [IO.Path]::DirectorySeparatorChar)
    $b = [IO.File]::ReadAllBytes($p)
    $b[$b.Length - 1] = $b[$b.Length - 1] -bxor 0x01
    [IO.File]::WriteAllBytes($p, $b)
}

function Get-Pin { param([string]$Dir) $t = Get-ConsumerText $Dir 'preset.json'
    if (-not $t) { return [pscustomobject]@{ managed = @() } }   # scenario asserts fail, not the harness
    ConvertFrom-Json $t }
function Set-Pin { param([string]$Dir, $Pin) Set-ConsumerText $Dir 'preset.json' ($Pin | ConvertTo-Json -Depth 16) }
function Find-Entry { param($Pin, [string]$Path) @($Pin.managed | Where-Object { $_.path -eq $Path })[0] }

function Remove-ConsumerFile { param([string]$Dir, [string]$Rel)
    $p = Join-Path $Dir ($Rel -replace '/', [IO.Path]::DirectorySeparatorChar)
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p } }

function Invoke-Bootstrap {
    # The -Params contract is a hashtable, which pwsh -File cannot carry, so
    # the child runs -Command with the literal; the scaffold otherwise is
    # exactly the documented signature.
    param([string]$Dir, [hashtable]$Params, [string]$Ref)
    if (-not $Ref) { $Ref = $script:ref }
    $lit = '@{' + (($Params.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)='$($_.Value)'" }) -join ';') + '}'
    $cmd = "& '$boot' -Name 'netlib-scratch' -Dir '$Dir' -PresetDir '$root' -Ref '$Ref' -Params $lit"
    $out = & pwsh -NoProfile -Command $cmd 2>&1 | Out-String
    @{ code = $LASTEXITCODE; out = $out }
}

function Invoke-Check {
    # The CI form: run from the consumer dir with -ConsumerDir . — the same
    # arguments preset-check.yml passes.
    param([string]$Dir, [string]$Summary)
    if ($Summary) { $env:GITHUB_STEP_SUMMARY = $Summary }
    Push-Location $Dir
    try {
        $out = & pwsh -NoProfile -File $upd -Check -ConsumerDir '.' -PresetDir $root 2>&1 | Out-String
    } finally {
        Pop-Location
        if ($Summary) { $env:GITHUB_STEP_SUMMARY = $null }
    }
    @{ code = $LASTEXITCODE; out = $out }
}

function Invoke-Update {
    param([string]$Dir, [string]$NewRef, [string]$PDir)
    if (-not $PDir) { $PDir = $root }
    $out = & pwsh -NoProfile -File $upd -ConsumerDir $Dir -PresetDir $PDir -Ref $NewRef 2>&1 | Out-String
    @{ code = $LASTEXITCODE; out = $out }
}

function Invoke-ScratchGit {
    # Scratch-repo git with a throwaway identity; global config is never touched.
    param([string]$Dir, [string[]]$GitArgs)
    $out = & git -C $Dir -c 'user.name=Preset Checks' -c 'user.email=preset-checks@invalid' @GitArgs 2>&1 | Out-String
    @{ code = $LASTEXITCODE; out = $out }
}

try {
    # --- scripts exist, parse clean, keep the repo's own conventions ----------
    Assert-True (Test-Path -LiteralPath $upd) "exists: $updRel"
    Assert-True (Test-Path -LiteralPath $boot) "exists: $bootRel"
    foreach ($pair in @(@{ rel = $updRel; p = $upd }, @{ rel = $bootRel; p = $boot })) {
        if (-not (Test-Path -LiteralPath $pair.p)) { Assert-True $false "parser-clean: $($pair.rel) (file missing)"; continue }
        $errs = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($pair.p, [ref]$null, [ref]$errs)
        Assert-True ($null -ne $errs -and $errs.Count -eq 0) "parser-clean: $($pair.rel) (0 parse errors)"
        foreach ($e in @($errs)) { Write-Host "       line $($e.Extent.StartLineNumber): $($e.Message)" }
        $t = [IO.File]::ReadAllText($pair.p)
        Assert-True (-not $t.Contains("`r", [StringComparison]::Ordinal)) "line-endings: $($pair.rel) is LF-only (the repo pins *.ps1 to LF)"
        Assert-True ($t.StartsWith('# ') -and $t.Contains('Usage:', [StringComparison]::Ordinal)) "banner: $($pair.rel) states purpose and usage (12.3)"
        Assert-True (-not ($t -match '[A-Za-z]:\\')) "root: $($pair.rel) contains no absolute path literal"
    }
    # Provenance ban: the scripts ship inside this family's repos and state
    # their own reasons. (The banned names are needles only here; this test
    # file is not scanned, the same trade-off assert-verify.ps1 makes.)
    foreach ($pair in @(@{ rel = $updRel; p = $upd }, @{ rel = $bootRel; p = $boot })) {
        if (-not (Test-Path -LiteralPath $pair.p)) { continue }
        $t = [IO.File]::ReadAllText($pair.p)
        foreach ($needle in @('Tailored', 'tailored', 'DeltaStrike', 'Bitbucket', 'razorpier')) {
            Assert-True (-not $t.Contains($needle, [StringComparison]::OrdinalIgnoreCase)) "banned: $($pair.rel) does not mention '$needle'"
        }
    }

    New-Item -ItemType Directory -Force -Path $scratchRoot | Out-Null
    $refOut = Invoke-ScratchGit $root @('rev-parse', 'HEAD')
    $ref = $refOut.out.Trim()
    Assert-True ($ref -match '^[0-9a-f]{40}$') "fixture: preset HEAD is a sha (got '$ref')"

    $params = @{
        OS                = 'windows-latest'
        TEST_CMD          = 'dotnet test -c Release --no-build'
        PACK_CMD          = 'dotnet pack -c Release -o artifacts'
        RELEASE_ENV       = 'release'
        NUGET_ACCOUNT_VAR = 'NUGET_ACCOUNT'
    }

    # --- scenario 0: bootstrap scaffolds a clean consumer ---------------------
    $c0 = New-Scratch 'clean'
    $b0 = Invoke-Bootstrap $c0 $params
    Write-Host ($b0.out.TrimEnd())
    Assert-True ($b0.code -eq 0) "bootstrap: exit 0 scaffolding a scratch consumer (exit $($b0.code))"
    foreach ($rel in @(
        'preset.json', 'Directory.Build.props', 'Directory.Packages.props', 'global.json',
        '.editorconfig', '.gitattributes', '.csharpierrc.json', '.config/dotnet-tools.json',
        'docs/SECURITY.md', 'docs/CODE_OF_CONDUCT.md', 'docs/PRESET.md', 'docs/CONTRIBUTING.md',
        'CHANGELOG.md', 'LICENSE', 'THIRD-PARTY-NOTICES.md', 'verify.ps1',
        'preset/build/Preset.Build.props', 'preset/build/Preset.PackageVersions.props',
        '.github/workflows/ci-light.yml', '.github/workflows/ci-full.yml',
        '.github/workflows/release.yml', '.github/workflows/preset-check.yml')) {
        Assert-True (Test-Path -LiteralPath (Join-Path $c0 ($rel -replace '/', [IO.Path]::DirectorySeparatorChar))) "bootstrap: wrote $rel"
    }
    # Verbatim vendoring is byte-identity, not "similar text".
    foreach ($pair in @(
        @('verify.ps1', 'preset/scripts/verify.ps1'),
        @('.csharpierrc.json', 'preset/files/.csharpierrc.json'),
        @('.editorconfig', 'preset/files/.editorconfig'),
        @('docs/SECURITY.md', 'preset/docs/SECURITY.md'),
        @('docs/PRESET.md', 'preset/docs/PRESET.md'),
        @('preset/build/Preset.Build.props', 'preset/build/Preset.Build.props'))) {
        Assert-True (Same-As-Repo $c0 $pair[0] $pair[1]) "bootstrap: $($pair[0]) is byte-identical to $($pair[1])"
    }
    $pin0 = Get-Pin $c0
    Assert-True ($pin0.repository -eq 'Maikoru/dotnet-library-preset') "bootstrap: preset.json records the repository key the gate must read"
    Assert-True ($pin0.ref -eq $ref) 'bootstrap: preset.json pins the ref it was given'
    Assert-True (@($pin0.managed).Count -eq 14) "bootstrap: managed template is exactly the 14-entry contract (found $(@($pin0.managed).Count) entries)"
    $dbp = Get-ConsumerText $c0 'Directory.Build.props'
    Assert-True ($dbp.Contains('preset/build/Preset.Build.props', [StringComparison]::Ordinal)) 'bootstrap: Directory.Build.props imports the vendored preset props'
    Assert-True ($dbp.Contains('<Authors>', [StringComparison]::Ordinal)) 'bootstrap: Directory.Build.props keeps repo identity'
    Assert-True (-not ($dbp.Contains('<Version>', [StringComparison]::Ordinal))) 'bootstrap: identity props carry no <Version> (versions come from tags)'
    $dpp = Get-ConsumerText $c0 'Directory.Packages.props'
    $impIdx = $dpp.IndexOf('<Import', [StringComparison]::Ordinal)
    $verIdx = $dpp.IndexOf('<PackageVersion', [StringComparison]::Ordinal)
    Assert-True ($dpp.Contains('preset/build/Preset.PackageVersions.props', [StringComparison]::Ordinal)) 'bootstrap: Directory.Packages.props imports the shared versions'
    Assert-True ($impIdx -ge 0 -and ($verIdx -lt 0 -or $impIdx -lt $verIdx)) 'bootstrap: the versions import sits at the top of Directory.Packages.props'

    # Consumer-side materialization invariant (mirrors assert-templates):
    # no token residue survives, and every remaining brace pair is a real
    # GitHub expression.
    $tokenRx = [regex]'\{\{[A-Za-z0-9_]+\}\}'
    foreach ($wf in @('ci-light', 'ci-full', 'release', 'preset-check')) {
        $text = Get-ConsumerText $c0 ".github/workflows/$wf.yml"
        Assert-True ($tokenRx.Matches($text).Count -eq 0) "materialize: $wf.yml has no unsubstituted token"
        Assert-True ($text.Contains("runs-on: 'windows-latest'", [StringComparison]::Ordinal)) "materialize: $wf.yml substitutes {{OS}} and keeps the single quotes"
        $all = ([regex]::Matches($text, [regex]::Escape('{{'))).Count
        $gh = ([regex]::Matches($text, [regex]::Escape('${{'))).Count
        Assert-True ($all -eq $gh) "materialize: $wf.yml leaves only \`${{ \}}-style braces (found $all of $gh)"
    }
    $pc = Get-ConsumerText $c0 '.github/workflows/preset-check.yml'
    $pcTpl = [IO.File]::ReadAllText((Join-Path $root 'preset/workflows/preset-check.yml.tpl'))
    Assert-True (([regex]::Matches($pc, [regex]::Escape('${{'))).Count -eq ([regex]::Matches($pcTpl, [regex]::Escape('${{'))).Count) `
        'materialize: preset-check.yml keeps every GitHub expression from the template untouched'
    Assert-True ((Get-ConsumerText $c0 '.github/workflows/release.yml').Contains('user: ${{ vars.NUGET_ACCOUNT }}', [StringComparison]::Ordinal)) `
        'materialize: {{NUGET_ACCOUNT_VAR}} substitutes inside the GH expression, never the expression itself'

    # --- scenario A: the CI command on a clean consumer exits 0 ---------------
    $ra = Invoke-Check $c0
    Write-Host ($ra.out.TrimEnd())
    Assert-True ($ra.code -eq 0) "check: clean bootstrapped consumer exits 0 (exit $($ra.code))"
    Assert-True (-not $ra.out.Contains('DRIFT', [StringComparison]::Ordinal)) 'check: clean run prints no DRIFT line'
    Assert-True (-not $ra.out.Contains('FORK ', [StringComparison]::Ordinal)) 'check: clean run prints no fork without cause'

    # --- scenario B: one corrupted byte fails with DRIFT <that path> ----------
    $cB = Copy-Consumer $c0 'corrupt'
    Corrupt-ConsumerByte $cB 'docs/SECURITY.md'
    $rB = Invoke-Check $cB
    Write-Host ($rB.out.TrimEnd())
    Assert-True ($rB.code -eq 1) "check: a single flipped byte in docs/SECURITY.md exits 1 (exit $($rB.code))"
    Assert-True ($rB.out.Contains('DRIFT docs/SECURITY.md', [StringComparison]::Ordinal)) 'check: failure names the drifted path (DRIFT docs/SECURITY.md)'
    Assert-True (@(($rB.out -split "`r?`n") | Where-Object { $_ -match '^DRIFT ' }).Count -eq 1) 'check: only the corrupted file is reported (one DRIFT line)'
    $cB2 = Copy-Consumer $c0 'corrupt-fixed'
    $rB2 = Invoke-Check $cB2
    Assert-True ($rB2.code -eq 0 -and -not $rB2.out.Contains('DRIFT', [StringComparison]::Ordinal)) 'check: an untouched copy of the same consumer stays green (the failure is the byte, not the copy)'

    # --- scenario C: forked needs a reason; every fork prints ----------------
    $cC = Copy-Consumer $c0 'forked-noreason'
    $pinC = Get-Pin $cC
    $eC = Find-Entry $pinC 'docs/SECURITY.md'
    $eC.mode = 'forked'
    Set-Pin $cC $pinC
    $rC1 = Invoke-Check $cC
    Write-Host ($rC1.out.TrimEnd())
    Assert-True ($rC1.code -eq 1) "check: mode=forked without a reason exits 1 (exit $($rC1.code))"
    Assert-True ($rC1.out.Contains('FORK-missing-reason', [StringComparison]::Ordinal)) 'check: the failure carries the FORK-missing-reason token'
    Assert-True ($rC1.out.Contains('DRIFT docs/SECURITY.md', [StringComparison]::Ordinal)) 'check: the reasonless fork names its path'
    Assert-True (-not $rC1.out.Contains('FORK docs/SECURITY.md:', [StringComparison]::Ordinal)) 'check: a reasonless fork prints no FORK line — only a reasoned one may be listed'

    $eC | Add-Member -NotePropertyName reason -NotePropertyValue 'scratch: this repo keeps a stricter security contact' -Force
    Set-Pin $cC $pinC
    $summary = Join-Path $scratchRoot 'step-summary.md'
    $rC2 = Invoke-Check $cC -Summary $summary
    Write-Host ($rC2.out.TrimEnd())
    Assert-True ($rC2.code -eq 0) "check: a fork with a reason exits 0 (exit $($rC2.code))"
    Assert-True ($rC2.out.Contains('FORK docs/SECURITY.md: scratch: this repo keeps a stricter security contact', [StringComparison]::Ordinal)) 'check: the fork prints FORK <path>: <reason> to stdout'
    Assert-True ((Test-Path -LiteralPath $summary) -and ((Get-Content -LiteralPath $summary -Raw) -match 'FORK docs/SECURITY\.md:')) 'check: the fork line also lands in GITHUB_STEP_SUMMARY'

    # The mode key may also be spelled "action" (the documented schema example).
    $cI = Copy-Consumer $c0 'action-alias'
    $pinI = Get-Pin $cI
    $eI = Find-Entry $pinI 'docs/CODE_OF_CONDUCT.md'
    $eI.PSObject.Properties.Remove('mode')
    $eI | Add-Member -NotePropertyName action -NotePropertyValue 'forked' -Force
    $eI | Add-Member -NotePropertyName reason -NotePropertyValue 'scratch: org-wide text under local review' -Force
    Set-Pin $cI $pinI
    $rI = Invoke-Check $cI
    Assert-True ($rI.code -eq 0 -and $rI.out.Contains('FORK docs/CODE_OF_CONDUCT.md:', [StringComparison]::Ordinal)) 'check: "action" is accepted where "mode" is documented (PRESET.md example spelling)'

    # --- scenario D: exact+params is not vacuous ------------------------------
    # Hand-alter one substituted token value in the consumer: the params
    # comparison must catch it. (If the check skipped exact files or compared
    # template-against-template, this edit would sail through.)
    $cD = Copy-Consumer $c0 'token-edit'
    $ciLight = Get-ConsumerText $cD '.github/workflows/ci-light.yml'
    Set-ConsumerText $cD '.github/workflows/ci-light.yml' $ciLight.Replace("runs-on: 'windows-latest'", "runs-on: 'ubuntu-latest'")
    $rD = Invoke-Check $cD
    Write-Host ($rD.out.TrimEnd())
    Assert-True ($rD.code -eq 1) "check: a hand-edited token value in ci-light.yml exits 1 (exit $($rD.code))"
    Assert-True ($rD.out.Contains('DRIFT .github/workflows/ci-light.yml', [StringComparison]::Ordinal)) 'check: the drift names the materialized workflow, not the template'
    Assert-True (@(($rD.out -split "`r?`n") | Where-Object { $_ -match '^DRIFT ' }).Count -eq 1) 'check: only the edited workflow is reported — params round-trip is per-entry'

    # --- scenario E: prefix mode — the marker line is the boundary ------------
    $cE1 = Copy-Consumer $c0 'editorconfig-above'
    $ec = Get-ConsumerText $cE1 '.editorconfig'
    Set-ConsumerText $cE1 '.editorconfig' $ec.Replace('indent_size = 4', 'indent_size = 3')
    $rE1 = Invoke-Check $cE1
    Write-Host ($rE1.out.TrimEnd())
    Assert-True ($rE1.code -eq 1 -and $rE1.out.Contains('DRIFT .editorconfig', [StringComparison]::Ordinal)) 'check: editing the managed head above the marker fails with DRIFT .editorconfig'

    $cE2 = Copy-Consumer $c0 'editorconfig-below'
    $ec2 = Get-ConsumerText $cE2 '.editorconfig'
    Assert-True ((($ec2.TrimEnd("`n") -split "`n")[-1] -eq '# --- repo rules ---')) 'fixture: the marker is the last managed line after bootstrap'
    Set-ConsumerText $cE2 '.editorconfig' ($ec2.TrimEnd("`n") + "`n" + '# scratch-local rule below the marker' + "`n" + '[*.sql]' + "`n" + 'indent_size = 2' + "`n")
    $rE2 = Invoke-Check $cE2
    Write-Host ($rE2.out.TrimEnd())
    Assert-True ($rE2.code -eq 0) "check: appending below the marker stays green (exit $($rE2.code)) — the repo zone is the consumer's to own"

    $cE3 = Copy-Consumer $c0 'editorconfig-nomarker'
    Set-ConsumerText $cE3 '.editorconfig' ($ec2 -replace '(?m)^# --- repo rules ---\r?\n?', '')
    $rE3 = Invoke-Check $cE3
    Write-Host ($rE3.out.TrimEnd())
    Assert-True ($rE3.code -eq 1 -and $rE3.out.Contains('DRIFT .editorconfig', [StringComparison]::Ordinal)) 'check: dropping the marker line fails the prefix entry (no boundary, nothing to compare)'

    # --- scenario F: the pin itself is gated ---------------------------------
    $cF = Copy-Consumer $c0 'no-repository'
    $pinF = Get-Pin $cF
    $pinF.PSObject.Properties.Remove('repository')
    Set-Pin $cF $pinF
    $rF = Invoke-Check $cF
    Write-Host ($rF.out.TrimEnd())
    Assert-True ($rF.code -eq 1) "check: preset.json without a repository key exits 1 (exit $($rF.code))"
    Assert-True ($rF.out.Contains('DRIFT preset.json', [StringComparison]::Ordinal) -and $rF.out.Contains('repository', [StringComparison]::Ordinal)) 'check: the failure is reported on the pin file and says what is missing (repository)'
    Assert-True (@(($rF.out -split "`r?`n") | Where-Object { $_ -match '^DRIFT ' }).Count -eq 1) 'check: a broken pin stops the gate before the per-file loop (only preset.json is named)'

    $cF2 = Copy-Consumer $c0 'no-ref'
    $pinF2 = Get-Pin $cF2
    $pinF2.PSObject.Properties.Remove('ref')
    Set-Pin $cF2 $pinF2
    $rF2 = Invoke-Check $cF2
    Assert-True ($rF2.code -eq 1 -and $rF2.out.Contains('ref', [StringComparison]::Ordinal)) 'check: a pin without a ref fails the same way (the gate compares against a commit)'

    # --- scenario G: import-and-keep-identity contract ------------------------
    # The consumer's own props are identity: rewriting them must NOT drift.
    $cG1 = Copy-Consumer $c0 'identity-rewrite'
    $dbpG = Get-ConsumerText $cG1 'Directory.Build.props'
    Set-ConsumerText $cG1 'Directory.Build.props' $dbpG.Replace('<Authors>Maikoru</Authors>', '<Authors>Scratch Author</Authors>')
    $rG1 = Invoke-Check $cG1
    Write-Host ($rG1.out.TrimEnd())
    Assert-True ($rG1.code -eq 0) "check: consumer identity props bytes are the repo's own — rewriting Authors stays green (exit $($rG1.code))"

    $cG2 = Copy-Consumer $c0 'identity-noimport'
    $dbpG2 = Get-ConsumerText $cG2 'Directory.Build.props'
    Set-ConsumerText $cG2 'Directory.Build.props' ($dbpG2 -replace '(?s)\s*<Import[^>]*/>', "`n")
    $rG2 = Invoke-Check $cG2
    Write-Host ($rG2.out.TrimEnd())
    Assert-True ($rG2.code -eq 1 -and $rG2.out.Contains('DRIFT Directory.Build.props', [StringComparison]::Ordinal)) 'check: removing the preset import is drift on the managed path'

    $cG3 = Copy-Consumer $c0 'identity-corrupt'
    Corrupt-ConsumerByte $cG3 'preset/build/Preset.Build.props'
    $rG3 = Invoke-Check $cG3
    Write-Host ($rG3.out.TrimEnd())
    Assert-True ($rG3.code -eq 1 -and $rG3.out.Contains('DRIFT Directory.Build.props', [StringComparison]::Ordinal)) 'check: a byte-level change to the vendored props is drift on its importing entry'

    # --- scenario X: hygiene files PRESET.md's table promises ------------------
    # (rule-to-gate row "hygiene files present | preset-check file-existence +
    # heading checks"). SECURITY/CODE_OF_CONDUCT existence is already exact-mode
    # vendoring; the gate adds LICENSE, THIRD-PARTY-NOTICES and the [Unreleased]
    # heading — each missing item is its own DRIFT line, exit 1.
    $cX0 = Copy-Consumer $c0 'hygiene-control'
    $rX0 = Invoke-Check $cX0
    Assert-True ($rX0.code -eq 0 -and -not $rX0.out.Contains('DRIFT', [StringComparison]::Ordinal)) 'hygiene: all-present control consumer stays green'

    $cX1 = Copy-Consumer $c0 'hygiene-nolicense'
    Remove-ConsumerFile $cX1 'LICENSE'
    $rX1 = Invoke-Check $cX1
    Write-Host ($rX1.out.TrimEnd())
    Assert-True ($rX1.code -eq 1 -and $rX1.out.Contains('DRIFT LICENSE:', [StringComparison]::Ordinal)) 'hygiene: missing LICENSE fails with its own DRIFT LICENSE line'
    Assert-True (@(($rX1.out -split "`r?`n") | Where-Object { $_ -match '^DRIFT ' }).Count -eq 1) 'hygiene: only the absent file is reported (one DRIFT line)'

    $cX2 = Copy-Consumer $c0 'hygiene-nonotices'
    Remove-ConsumerFile $cX2 'THIRD-PARTY-NOTICES.md'
    $rX2 = Invoke-Check $cX2
    Write-Host ($rX2.out.TrimEnd())
    Assert-True ($rX2.code -eq 1 -and $rX2.out.Contains('DRIFT THIRD-PARTY-NOTICES.md:', [StringComparison]::Ordinal)) 'hygiene: missing THIRD-PARTY-NOTICES.md fails with its own DRIFT line'

    $cX3 = Copy-Consumer $c0 'hygiene-noheading'
    $cl = Get-ConsumerText $cX3 'CHANGELOG.md'
    Set-ConsumerText $cX3 'CHANGELOG.md' $cl.Replace('## [Unreleased]', '## [0.1.0] - 2026-01-01')
    $rX3 = Invoke-Check $cX3
    Write-Host ($rX3.out.TrimEnd())
    Assert-True ($rX3.code -eq 1 -and $rX3.out.Contains('DRIFT CHANGELOG.md:', [StringComparison]::Ordinal) -and $rX3.out.Contains('[Unreleased]', [StringComparison]::Ordinal)) 'hygiene: a changelog without the [Unreleased] heading fails naming the heading'

    # --- scenario H: update mode — refuse mismatched Ref, then work ------------
    $fake = '0123456789abcdef0123456789abcdef01234567'
    $cH = Copy-Consumer $c0 'update'
    $null = Invoke-ScratchGit $cH @('init', '-b', 'main', '.')
    $null = Invoke-ScratchGit $cH @('add', '-A')
    $null = Invoke-ScratchGit $cH @('commit', '-m', 'chore: adopt preset at scratch state')
    # Commit a drifted state so re-vendoring produces a visible diff.
    $cilH = Get-ConsumerText $cH '.github/workflows/ci-light.yml'
    Set-ConsumerText $cH '.github/workflows/ci-light.yml' $cilH.Replace("run: 'dotnet test -c Release --no-build'", "run: 'dotnet test'")
    $ecH = Get-ConsumerText $cH '.editorconfig'
    Set-ConsumerText $cH '.editorconfig' $ecH.Replace('indent_size = 4', 'indent_size = 8')
    $null = Invoke-ScratchGit $cH @('add', '-A')
    $null = Invoke-ScratchGit $cH @('commit', '-m', 'chore: drift managed files at the scratch pin')

    # H1: -Ref naming bytes the checkout does not have must fail BEFORE copying.
    $rH1 = Invoke-Update $cH $fake
    Write-Host ($rH1.out.TrimEnd())
    Assert-True ($rH1.code -eq 1) "update: -Ref that does not match -PresetDir HEAD refuses the run (exit $($rH1.code))"
    Assert-True ($rH1.out.Contains($fake) -and $rH1.out.Contains($ref)) 'update: the refusal names both shas (requested -Ref and the checkout HEAD)'
    $pinAfter1 = Get-ConsumerText $cH 'preset.json'
    Assert-True ($pinAfter1.Contains($ref) -and -not $pinAfter1.Contains($fake)) 'update: refusal leaves the ref in preset.json untouched'
    Assert-True ((Get-ConsumerText $cH '.github/workflows/ci-light.yml').Contains("run: 'dotnet test'", [StringComparison]::Ordinal) `
        -and (Get-ConsumerText $cH '.editorconfig').Contains('indent_size = 8', [StringComparison]::Ordinal)) 'update: refusal copies nothing (committed drift state untouched)'

    # H2: matched -Ref works: re-vendor, diff --stat, ref recorded, nothing staged.
    $rH2 = Invoke-Update $cH $ref
    Write-Host ($rH2.out.TrimEnd())
    Assert-True ($rH2.code -eq 0) "update: matched -Ref exits 0 re-vendoring from the preset dir (exit $($rH2.code))"
    Assert-True ($rH2.out.Contains('diff --stat', [StringComparison]::Ordinal)) 'update: prints the consumer git diff --stat'
    Assert-True ($rH2.out.Contains('.editorconfig', [StringComparison]::Ordinal) -and $rH2.out.Contains('ci-light.yml', [StringComparison]::Ordinal) -and $rH2.out.Contains('changed', [StringComparison]::Ordinal)) 'update: the stat names the re-vendored files and ends with the changed-total line'
    $pinH = Get-Pin $cH
    Assert-True ($pinH.ref -eq $ref) 'update: preset.json records the -Ref that was verified against the checkout'
    Assert-True ($pinH.repository -eq 'Maikoru/dotnet-library-preset') 'update: bumping ref keeps the repository key intact'
    $ecH2 = Get-ConsumerText $cH '.editorconfig'
    Assert-True ($ecH2.Contains('indent_size = 4', [StringComparison]::Ordinal) -and -not $ecH2.Contains('indent_size = 8', [StringComparison]::Ordinal)) 'update: the managed head was re-vendored over the committed corruption'
    $rHCheck = Invoke-Check $cH
    Assert-True ($rHCheck.code -eq 0) "update: the re-vendored consumer passes -Check afterwards (exit $($rHCheck.code))"
    $porcelain = @((Invoke-ScratchGit $cH @('status', '--porcelain')).out -split "`r?`n" | Where-Object { $_ -ne '' })
    Assert-True ($porcelain.Count -gt 0) 'update: leaves changes in the working tree for the human to review'
    $staged = @($porcelain | Where-Object { $_[0] -ne ' ' })
    Assert-True ($staged.Count -eq 0) "update: nothing is staged (found staged: $($staged -join ' | '))"

    # H3: a real bump — a clone advanced one commit past the pin, adopted exactly.
    $null = Invoke-ScratchGit $scratchRoot @('clone', '--quiet', $root, 'pin2')
    $pin2 = Join-Path $scratchRoot 'pin2'
    $sec2 = Get-ConsumerText $pin2 'preset/docs/SECURITY.md'
    Set-ConsumerText $pin2 'preset/docs/SECURITY.md' ($sec2 + "`n" + '<!-- scratch pin revision for update mode -->' + "`n")
    $null = Invoke-ScratchGit $pin2 @('add', '-A')
    $null = Invoke-ScratchGit $pin2 @('commit', '-m', 'docs: scratch revision of the security contact')
    $revRefOut = Invoke-ScratchGit $pin2 @('rev-parse', 'HEAD')
    $revRef = $revRefOut.out.Trim()
    Assert-True ($revRef -match '^[0-9a-f]{40}$' -and $revRef -ne $ref) "fixture: clone HEAD advanced to a new sha ($($revRef.Substring(0, 7)))"
    $rH3 = Invoke-Update $cH $revRef $pin2
    Write-Host ($rH3.out.TrimEnd())
    Assert-True ($rH3.code -eq 0) "update: bumping to the clone's verified HEAD exits 0 (exit $($rH3.code))"
    $pinH3 = Get-Pin $cH
    Assert-True ($pinH3.ref -eq $revRef) 'update: ref really bumped to the newly adopted commit'
    Assert-True ((Get-ConsumerText $cH 'docs/SECURITY.md').Contains('scratch pin revision for update mode', [StringComparison]::Ordinal)) 'update: vendored files re-copied from the advanced pin'
    $rH4 = Invoke-Update $cH $fake $pin2
    Assert-True ($rH4.code -eq 1 -and $rH4.out.Contains($revRef) -and (Get-Pin $cH).ref -eq $revRef) 'update: mismatched -Ref against the advanced pin refuses again (ref stays at the verified bump)'

    # --- bootstrap guards -------------------------------------------------------
    $cG = New-Scratch 'dirty-target'
    Set-Content -LiteralPath (Join-Path $cG 'occupied.txt') -Value 'x'
    $bg = Invoke-Bootstrap $cG $params
    Assert-True ($bg.code -ne 0 -and $bg.out.Contains('update-preset', [StringComparison]::Ordinal)) 'bootstrap: refuses to scaffold a non-empty directory and points at update-preset.ps1'
    $cP = New-Scratch 'missing-param'
    $partial = @{} + $params
    $partial.Remove('NUGET_ACCOUNT_VAR')
    $bp = Invoke-Bootstrap $cP $partial
    Assert-True ($bp.code -ne 0 -and $bp.out.Contains('NUGET_ACCOUNT_VAR', [StringComparison]::Ordinal)) 'bootstrap: missing token params fail loudly, naming the token'
}
finally {
    foreach ($dir in $scratches + @($scratchRoot)) {
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $scratchRoot) { Write-Host "[warn] scratch root left behind: $scratchRoot" }
}

Write-Host ''
if ($failures.Count -gt 0) {
    Write-Host "FAILED: $($failures.Count) assertion(s) failed, $passes passed."
    exit 1
}
Write-Host "PASSED: $passes assertions."
exit 0
