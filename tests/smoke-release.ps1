# Smoke-tests the generalized release driver end-to-end against throwaway git
# repos under $env:TEMP — the version-computation and guard paths that the
# static assertions in assert-verify.ps1 cannot prove, plus the changelog
# header-move through a real release commit.
#
# The driver anchors its repo at $PSScriptRoot (so a vendored copy works from
# the consumer root), which means each run must execute a COPY of
# preset/scripts/release.ps1 placed at the scratch root — exactly how a
# consumer vendors it. -SkipBuild means no dotnet invocation at all. The
# commit-path scratch has no origin remote on purpose: the release commit must
# land and the run must then abort at the fetch guard, WITHOUT a tag — proving
# the "tag only after origin is verified" ordering end-to-end. Git identity
# comes from `-c user.*` per command; global config is never touched.
#
# Usage: pwsh -File tests/smoke-release.ps1   (plain assertions, no Pester;
# exits 1 after reporting every accumulated failure).
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path -Parent $PSScriptRoot
$failures = New-Object System.Collections.Generic.List[string]
$passes = 0

function Assert-True {
    param([bool]$Condition, [string]$What)
    if ($Condition) { $script:passes++; Write-Host "[ ok ] $What" }
    else { $script:failures.Add($What); Write-Host "[FAIL] $What" }
}

function Invoke-Git {
    # Scratch-repo git with a throwaway identity: -c flags apply to the single
    # command, so neither global nor local config is written.
    param([string]$wd, [string[]]$GitArgs)
    & git -C $wd -c 'user.name=Preset Smoke' -c 'user.email=preset-smoke@invalid' @GitArgs 2>&1 | Out-String
}

$driverSrc = Join-Path $root 'preset/scripts/release.ps1'
$scratches = @()

function New-Scratch {
    param([string]$Name)
    $dir = Join-Path $env:TEMP ('netlib-preset-smoke-' + $Name + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    $script:scratches += $dir
    New-Item -ItemType Directory -Path $dir | Out-Null
    $null = Invoke-Git $dir @('init', '-b', 'main', '.')
    Set-Content -LiteralPath (Join-Path $dir 'CHANGELOG.md') -Value @'
# Changelog

All notable changes to this library are documented in this file; the format
follows Keep a Changelog and versions come from git tags.

## [Unreleased]

### Added

- Scratch entry the driver must move under a dated release header.

## [0.9.0] - 2026-01-01

### Added

- A prior section so the header-move path is exercised, not just appended to.
'@ -Encoding utf8
    # SDK pin so an accidental dotnet invocation in this scratch resolves
    # deterministically; -SkipBuild means nothing runs it here.
    Set-Content -LiteralPath (Join-Path $dir 'global.json') -Value '{"sdk":{"version":"11.0.100","rollForward":"latestFeature"}}' -Encoding utf8
    if (Test-Path -LiteralPath $driverSrc) {
        Copy-Item -LiteralPath $driverSrc -Destination (Join-Path $dir 'release.ps1')
    }
    $null = Invoke-Git $dir @('add', '-A')
    $null = Invoke-Git $dir @('commit', '-m', 'chore: bootstrap scratch repo')
    $null = Invoke-Git $dir @('commit', '--allow-empty', '-m', 'docs: changelog entries for the smoke run')
    return $dir
}

function Invoke-Driver {
    param([string]$dir, [string[]]$Switches)
    $out = & pwsh -NoProfile -File (Join-Path $dir 'release.ps1') @Switches 2>&1 | Out-String
    @{ code = $LASTEXITCODE; out = $out }
}

try {
    # --- scenario 1: untagged dry-runs and the two pre-commit guards ----------
    Assert-True (Test-Path -LiteralPath $driverSrc) "fixture: driver present to copy (preset/scripts/release.ps1)"
    $a = New-Scratch 'dry'

    $head = (Invoke-Git $a @('rev-parse', 'HEAD')).Trim()
    Assert-True ($head -match '^[0-9a-f]{40}$') "fixture: two commits on main (HEAD $head)"

    $r1 = Invoke-Driver $a @('-DryRun', '-SkipBuild')
    Write-Host ($r1.out.TrimEnd())
    Assert-True ($r1.code -eq 0) "dry-run: exit 0 on an untagged scratch (exit $($r1.code))"
    Assert-True ($r1.out.Contains('Target version: 1.0.0')) 'dry-run: prints Target version: 1.0.0'
    $dirty = (Invoke-Git $a @('status', '--porcelain')).Trim()
    Assert-True ($dirty -eq '') "dry-run: changelog diff reverted, tree clean (found: '$dirty')"

    $r2 = Invoke-Driver $a @('-DryRun', '-SkipBuild', '-Preview', '1')
    Assert-True ($r2.code -eq 0) "dry-run -Preview 1: exit 0 (exit $($r2.code))"
    Assert-True ($r2.out.Contains('Target version: 1.0.0-preview.1')) 'dry-run -Preview 1: prints Target version: 1.0.0-preview.1'

    # guard: tag-free path must stop when there is nothing after the last tag
    $null = Invoke-Git $a @('tag', 'v1.0.0')
    $r3 = Invoke-Driver $a @('-DryRun', '-SkipBuild')
    Write-Host ($r3.out.TrimEnd())
    Assert-True ($r3.code -ne 0) "guard: nonzero exit when no commits since the last tag (exit $($r3.code))"
    Assert-True ($r3.out.Contains('No commits since')) "guard: 'No commits since' fires on a tagged HEAD"

    # guard: git's -v:refname sort ranks v1.0.0-preview.1 above v1.0.0, so the
    # driver sees the preview tag, continues the 1.0.0 train — and must refuse
    # because v1.0.0 already exists (no double-tag; the train must not rewind).
    $null = Invoke-Git $a @('tag', 'v1.0.0-preview.1')
    $r4 = Invoke-Driver $a @('-DryRun', '-SkipBuild')
    Assert-True ($r4.code -ne 0) "guard: nonzero exit when the target tag exists (exit $($r4.code))"
    Assert-True ($r4.out.Contains("Tag 'v1.0.0' already exists")) "guard: 'already exists' fires via preview-train continuation to v1.0.0"

    # --- scenario 2: real release commit, abort at the origin guard -----------
    $b = New-Scratch 'commit'
    $r5 = Invoke-Driver $b @('-SkipBuild', '-Yes')
    Write-Host ($r5.out.TrimEnd())
    Assert-True ($r5.code -ne 0) "commit-path: nonzero exit without an origin remote (exit $($r5.code))"
    Assert-True ($r5.out.Contains('git fetch failed; aborting before tag.')) 'commit-path: aborts at the fetch guard before tagging'
    $subject = (Invoke-Git $b @('log', '-1', '--pretty=%s')).Trim()
    Assert-True ($subject -eq 'chore(release): 1.0.0') "commit-path: release commit uses the message format (subject: '$subject')"
    $tags = (Invoke-Git $b @('tag', '--list')).Trim()
    Assert-True ($tags -eq '') "commit-path: no tag was created before origin is verified (found: '$tags')"
    $files = (Invoke-Git $b @('show', '--name-only', '--pretty=', 'HEAD')).Trim() -split "`r?`n"
    Assert-True (@($files | Where-Object { $_ -ne 'CHANGELOG.md' }).Count -eq 0) "commit-path: release commit touches only the changelog (found: '$($files -join ', ')')"
    $dirtyB = (Invoke-Git $b @('status', '--porcelain')).Trim()
    Assert-True ($dirtyB -eq '') "commit-path: tree clean after the landed commit (found: '$dirtyB')"

    # header move: exactly one [Unreleased] heading, the new section below it
    # with the entry body, and the prior release section intact after it.
    $cl = @(Get-Content -LiteralPath (Join-Path $b 'CHANGELOG.md'))
    $today = Get-Date -Format 'yyyy-MM-dd'
    $idxU = @(0..($cl.Count - 1) | Where-Object { $cl[$_] -eq '## [Unreleased]' })
    $idxNew = @(0..($cl.Count - 1) | Where-Object { $cl[$_] -eq "## [1.0.0] - $today" })
    $idxOld = @(0..($cl.Count - 1) | Where-Object { $cl[$_] -eq '## [0.9.0] - 2026-01-01' })
    $idxEntry = @(0..($cl.Count - 1) | Where-Object { $cl[$_] -like '- Scratch entry*' })
    $idxPrior = @(0..($cl.Count - 1) | Where-Object { $cl[$_] -like '- A prior section*' })
    Assert-True ($idxU.Count -eq 1) "changelog move: exactly one [Unreleased] heading (found $($idxU.Count))"
    Assert-True ($idxNew.Count -eq 1 -and $idxU.Count -eq 1 -and $idxNew[0] -gt $idxU[0]) 'changelog move: dated 1.0.0 section directly below [Unreleased]'
    Assert-True ($idxEntry.Count -eq 1 -and $idxNew.Count -eq 1 -and $idxEntry[0] -gt $idxNew[0] -and $idxEntry[0] -lt $idxOld[0]) 'changelog move: the released entry sits inside the new section'
    Assert-True ($idxOld.Count -eq 1 -and $idxPrior.Count -eq 1 -and $idxPrior[0] -gt $idxOld[0]) 'changelog move: the prior release section survives untouched below'
}
finally {
    foreach ($dir in $scratches) {
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $dir) { Write-Host "[warn] scratch repo left behind: $dir" }
    }
}

Write-Host ''
if ($failures.Count -gt 0) {
    Write-Host "FAILED: $($failures.Count) assertion(s) failed, $passes passed."
    exit 1
}
Write-Host "PASSED: $passes assertions."
exit 0
