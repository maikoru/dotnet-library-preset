# Asserts the preset repo skeleton: every canonical file exists and keeps the
# invariants that make it safe to vendor into consumer repos.
#
# Usage: pwsh -File tests/assert-skeleton.ps1   (plain assertions, no Pester;
# exits 1 on the first accumulated failure report).
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$failures = New-Object System.Collections.Generic.List[string]
$passes = 0

function Assert-True {
    param([bool]$Condition, [string]$What)
    if ($Condition) { $script:passes++; Write-Host "[ ok ] $What" }
    else { $script:failures.Add($What); Write-Host "[FAIL] $What" }
}

# --- required files -----------------------------------------------------
$required = @(
    'preset/build/Preset.Build.props'
    'preset/build/Preset.PackageVersions.props'
    'preset/files/.editorconfig'
    'preset/files/.csharpierrc.json'
    'preset/files/.config/dotnet-tools.json'
    'preset/files/.gitattributes'
    'preset/docs/SECURITY.md'
    'preset/docs/CODE_OF_CONDUCT.md'
    'docs/adr/0001-vendoring-with-drift-gate.md'
)
foreach ($rel in $required) {
    Assert-True (Test-Path -LiteralPath (Join-Path $root $rel)) "exists: $rel"
}

# --- repo-own LF pin ------------------------------------------------------
# A checkout-stable working tree is the precondition for any byte-compare
# (drift gate, skeleton test) under core.autocrlf=true; the root file pins it.
Assert-True (Test-Path -LiteralPath (Join-Path $root '.gitattributes')) `
    'exists: .gitattributes (repo root, LF pin)'

# --- Preset.Build.props carries no repo identity -------------------------
# A vendored build-props file must not hardcode one repo's name, package URLs,
# authors element, or target frameworks; those belong to the consumer.
$build = Join-Path $root 'preset/build/Preset.Build.props'
if (Test-Path -LiteralPath $build) {
    $banned = @('Tailored', 'PackageProjectUrl', '<Authors>', 'net1')
    foreach ($needle in $banned) {
        $hits = @(Select-String -LiteralPath $build -Pattern $needle -SimpleMatch)
        Assert-True ($hits.Count -eq 0) "Preset.Build.props: no '$needle' (found $($hits.Count))"
        foreach ($h in $hits) { Write-Host "       line $($h.LineNumber): $($h.Line.Trim())" }
    }
}

# --- .editorconfig ends with the repo-section marker ---------------------
# The drift gate compares the managed prefix up to this marker; the marker
# must be the exact final line of the canonical file.
$editorconfig = Join-Path $root 'preset/files/.editorconfig'
if (Test-Path -LiteralPath $editorconfig) {
    $lines = @(Get-Content -LiteralPath $editorconfig)
    Assert-True ($lines[-1] -eq '# --- repo rules ---') `
        ".editorconfig last line is the marker (was: '$($lines[-1])')"

    # The managed base must carry no rule silence whose rationale belongs to a
    # single codebase: at a consumer the reason would be untrue. Those rules are
    # re-added per repo below the marker. Absent rule ids => absent lines.
    foreach ($rule in 'MA0048', 'MA0016', 'MA0023', 'MA0051', 'S1244') {
        $hits = @(Select-String -LiteralPath $editorconfig -Pattern $rule -SimpleMatch)
        Assert-True ($hits.Count -eq 0) `
            ".editorconfig base: no '$rule' suppression (found $($hits.Count))"
        foreach ($h in $hits) { Write-Host "       line $($h.LineNumber): $($h.Line.Trim())" }
    }

    # The severities-block rationale must state this family's own reason; lore
    # about the codebase where a rule first fired must not reappear here.
    foreach ($lore in 'Number.isInteger', 'ordinal ===', "JS's", 'splitAtTopLevelOnly', 'port.mjs') {
        $hits = @(Select-String -LiteralPath $editorconfig -Pattern $lore -SimpleMatch)
        Assert-True ($hits.Count -eq 0) `
            ".editorconfig: no lore reference '$lore' (found $($hits.Count))"
        foreach ($h in $hits) { Write-Host "       line $($h.LineNumber): $($h.Line.Trim())" }
    }

    # Repo-path-scoped sections name one repo's files; they belong to that repo's
    # zone below the marker. The [tests/**] block is ruled org-generic and stays.
    $repoPaths = @(Select-String -LiteralPath $editorconfig -Pattern 'src/Tailored' -SimpleMatch)
    Assert-True ($repoPaths.Count -eq 0) `
        ".editorconfig base: no repo-path sections 'src/Tailored' (found $($repoPaths.Count))"
    foreach ($h in $repoPaths) { Write-Host "       line $($h.LineNumber): $($h.Line.Trim())" }
    $testBlock = @(Select-String -LiteralPath $editorconfig -Pattern '[tests/**/*.cs]' -SimpleMatch)
    Assert-True ($testBlock.Count -ge 1) ".editorconfig base: [tests/**] block present (org-generic)"
}

# --- Preset.PackageVersions.props: central versions, exactly the shared set
$versions = Join-Path $root 'preset/build/Preset.PackageVersions.props'
if (Test-Path -LiteralPath $versions) {
    Assert-True (
        @(Select-String -LiteralPath $versions -Pattern '<ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally>' -SimpleMatch).Count -ge 1
    ) 'Preset.PackageVersions.props: ManagePackageVersionsCentrally is true'

    $expected = [ordered]@{
        'MinVer' = '8.0.0'
        'Microsoft.CodeAnalysis.NetAnalyzers' = '11.0.100'
        'SonarAnalyzer.CSharp' = '10.37.0.15768'
        'Meziantou.Analyzer' = '3.0.342'
        'Roslynator.Analyzers' = '5.0.1'
        'AsyncFixer' = '2.1.0'
        'CSharpier.MsBuild' = '1.4.1'
    }
    $text = Get-Content -LiteralPath $versions -Raw
    $found = @{}
    foreach ($m in [regex]::Matches($text, '<PackageVersion\s+Include="([^"]+)"\s+Version="([^"]+)"')) {
        $found[$m.Groups[1].Value] = $m.Groups[2].Value
    }
    foreach ($id in $expected.Keys) {
        Assert-True ($found[$id] -eq $expected[$id]) `
            "PackageVersion $id = $($expected[$id]) (found: '$($found[$id])')"
    }
    Assert-True ($found.Count -eq $expected.Count) `
        "exactly $($expected.Count) PackageVersion items (found: $($found.Count))"
}

Write-Host ''
if ($failures.Count -gt 0) {
    Write-Host "FAILED: $($failures.Count) assertion(s) failed, $passes passed."
    exit 1
}
Write-Host "PASSED: $passes assertions."
exit 0
