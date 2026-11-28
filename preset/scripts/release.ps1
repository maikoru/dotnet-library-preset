# =============================================================================
#  Release driver — Maikoru .NET libraries
# -----------------------------------------------------------------------------
#  Encodes the release flow documented in CONTRIBUTING.md so you don't hand-run
#  six steps each time. Its shape:
#    - the repo-owned choices (branch, tag prefix, changelog file, solution,
#      release-commit message) live in the config block right after the param
#      block — the single edit site when vendoring; the mechanics are shared
#    - the changelog is hand-written Keep-a-Changelog, so this script computes
#      the next version itself (conventional-commit scan) and only moves the
#      [Unreleased] section under a dated release header
#    - pack + publish are NOT here: pushing the tag triggers .github/workflows/
#      release.yml, which publishes via NuGet OIDC behind the `release`
#      environment approval
#
#  Usage:
#    ./release.ps1 -DryRun          # preview next version + changelog diff, no writes
#    ./release.ps1                  # stable bump (feat→minor, !/BREAKING→major, else patch)
#    ./release.ps1 -Version 2.0.0   # explicit version (overrides the bump scan)
#    ./release.ps1 -Preview 1       # vX.Y.Z-preview.1; no tags yet -> 1.0.0-preview.1
#    ./release.ps1 -Version 2.0.0 -Preview 1   # explicit preview base
#    ./release.ps1 -Preview 2 -SkipBuild
#    ./release.ps1 -Yes             # skip the confirm prompt
#
#  Guards:
#    - clean tree on the configured branch; that branch reachable on origin
#    - commits since the last tag, and a non-empty [Unreleased] changelog section
#    - first release (no tags yet) defaults to 1.0.0; -Version overrides that
#    - green: repo-wide csharpier check, Release build (analyzers + format gate
#      included), full test suite — and the build changed nothing but the
#      changelog file (unless -SkipBuild)
#    - release commit + tag only after origin/<branch> is verified un-advanced
# =============================================================================

[CmdletBinding()]
param(
    [switch]$DryRun,
    [string]$Version,
    [string]$Preview,
    [switch]$SkipBuild,
    [switch]$Yes
)

# --- repo configuration ------------------------------------------------------
# The five values each consumer repo owns. $Branch is the release branch the
# driver runs on and pushes to. $TagPrefix must equal MinVerTagPrefix in the
# build props, because tags are the version source. $ChangelogFile holds the
# [Unreleased] section this driver releases. $SolutionFile names the solution
# to build and test; $null auto-detects *.slnx then *.sln at the repo root,
# the same discovery verify.ps1 uses. $ReleaseMessageFormat is the release
# commit subject, with {version} replaced by the bare version number.
$Branch = 'main'
$TagPrefix = 'v'
$ChangelogFile = 'CHANGELOG.md'
$SolutionFile = $null
$ReleaseMessageFormat = 'chore(release): {version}'

$ErrorActionPreference = 'Stop'

$root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
Set-Location $root

function Step($label) { Write-Host "`n=== $label ===" -ForegroundColor Yellow }
function Info($msg)   { Write-Host $msg -ForegroundColor Gray }
function Ok($msg)     { Write-Host $msg -ForegroundColor Green }
function Die($msg)    { Write-Host "Error: $msg" -ForegroundColor Red; exit 1 }

function Resolve-Solution {
    # An explicit $SolutionFile wins (absolute, or relative to the repo root);
    # otherwise *.slnx first — the current solution format — then legacy *.sln,
    # then the root itself, where the SDK discovers the one project.
    if ($SolutionFile) {
        if ([IO.Path]::IsPathRooted($SolutionFile, $root)) { return $SolutionFile }
        return (Join-Path $root $SolutionFile)
    }
    $slnx = @(Get-ChildItem -LiteralPath $root -Filter '*.slnx' -File | Sort-Object Name)
    if ($slnx.Count -gt 0) { return $slnx[0].FullName }
    $sln = @(Get-ChildItem -LiteralPath $root -Filter '*.sln' -File |
        Where-Object { $_.Extension -eq '.sln' } | Sort-Object Name)
    if ($sln.Count -gt 0) { return $sln[0].FullName }
    return $root
}

# -----------------------------------------------------------------------------
# Preconditions
# -----------------------------------------------------------------------------
Step "Preconditions"

if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Die "'git' is not installed or not in PATH." }

$currentBranch = (git rev-parse --abbrev-ref HEAD).Trim()
if ($currentBranch -ne $Branch) { Die "Must be on '$Branch' (currently on '$currentBranch')." }

if ((git status --porcelain).Length -gt 0) { Die "Working tree is not clean. Commit or stash first." }

Info "Branch: $Branch (clean)"

$lastTag = (git tag --list "$TagPrefix*" --sort=-v:refname | Select-Object -First 1)
$commitCount = if ($lastTag) { [int](git rev-list "$lastTag..HEAD" --count) } else { [int](git rev-list HEAD --count) }

# -----------------------------------------------------------------------------
# Compute target version
# -----------------------------------------------------------------------------
Step "Compute target version"

function Test-SemVerTag($t) { $t -match "^$([regex]::Escape($TagPrefix))\d+\.\d+\.\d+(-preview\.\d+)?$" }

$base = $null
$stableNext = $null

if ($Version) {
    if ($Version -notmatch '^\d+\.\d+\.\d+$') { Die "-Version must look like 1.2.3 (got '$Version')." }
    $stableNext = $Version
    Info "Explicit -Version given; skipping the conventional-commit bump scan."
}
elseif (-not $lastTag) {
    $stableNext = '1.0.0'
    Info "No tags yet: first release defaults to 1.0.0. Use -Version to choose otherwise."
}
else {
    if (-not (Test-SemVerTag $lastTag)) { Die "Last tag '$lastTag' is not vX.Y.Z[-preview.N]; refusing to guess." }
    $parts = $lastTag.Substring($TagPrefix.Length) -split '[-.]'
    $major = [int]$parts[0]; $minor = [int]$parts[1]; $patch = [int]$parts[2]
    $wasPreview = $lastTag -match '-preview\.\d+$'

    if ($wasPreview) {
        # A preview tag is the base release in preparation: the stable is the base itself.
        $stableNext = "$major.$minor.$patch"
        Info "Last tag is a preview; stable release continues the $major.$minor.$patch train."
    }
    else {
        $subjects = git log "$lastTag..HEAD" --pretty=%s
        $bodies = git log "$lastTag..HEAD" --pretty=%B
        if (($bodies | Select-String -Pattern '^BREAKING[ -]CHANGE' -Quiet) -or ($subjects | Where-Object { $_ -match '^[a-z]+(\([^)]*\))?!:' })) {
            $major++; $minor = 0; $patch = 0
        }
        elseif ($subjects | Where-Object { $_ -match '^feat(\([^)]*\))?!?:' }) {
            $minor++; $patch = 0
        }
        else {
            $patch++
        }
        $stableNext = "$major.$minor.$patch"
    }
}

if ($Preview) {
    if ($Preview -notmatch '^\d+$') { Die "-Preview must be a positive integer (got '$Preview')." }
    $v = "$stableNext-preview.$Preview"
}
else {
    $v = $stableNext
}

$tag = "$TagPrefix$v"
Ok "Target version: $v"

if ((git tag --list $tag).Length -gt 0) {
    Die "Tag '$tag' already exists. Bump a commit type (feat/fix/!), use -Version, or pick another -Preview N."
}

if ($commitCount -eq 0) { Die "No commits since '$lastTag'. Nothing to release." }
Info "$commitCount commit(s) since $lastTag"

# -----------------------------------------------------------------------------
# Changelog: move [Unreleased] under a dated release header
# -----------------------------------------------------------------------------
Step "Update $ChangelogFile"

if (-not (Test-Path $ChangelogFile)) { Die "$ChangelogFile missing." }
$lines = Get-Content $ChangelogFile

$unreleasedIndex = [Array]::IndexOf($lines, ($lines | Where-Object { $_ -match '^## \[Unreleased\]' } | Select-Object -First 1))
if ($unreleasedIndex -lt 0) { Die "No '## [Unreleased]' heading in $ChangelogFile." }
$nextHeader = $lines | Select-Object -Skip ($unreleasedIndex + 1) | Select-String -Pattern '^## ' | Select-Object -First 1
# Select-String numbers the post-Skip slice from 1, so the next header's absolute
# index is $unreleasedIndex + $LineNumber; the section body ends above it.
$unreleasedEndIndex = if ($nextHeader) { $unreleasedIndex + $nextHeader.LineNumber - 1 } else { $lines.Count - 1 }
$body = $lines[($unreleasedIndex + 1)..$unreleasedEndIndex]

if (($body | Where-Object { $_.Trim() -ne '' -and $_ -notmatch '^_' }).Count -eq 0) {
    Die "The [Unreleased] section is empty: nothing to release. Add entries first."
}

$today = Get-Date -Format 'yyyy-MM-dd'
$new = @()
$new += $lines[0..$unreleasedIndex]
$new += ''
$new += "## [$v] - $today"
$new += $body

if ($unreleasedEndIndex + 1 -lt $lines.Count) {
    $new += $lines[($unreleasedEndIndex + 1)..($lines.Count - 1)]
}

Set-Content $ChangelogFile -Value $new

function Reset-Changelog { git checkout -- $ChangelogFile 2>$null | Out-Null }

Info "Diff:"
git --no-pager diff --stat $ChangelogFile
Write-Host ''
git --no-pager diff $ChangelogFile | Select-Object -First 60

if ($DryRun) {
    Ok "`nDryRun — no writes beyond the shown changelog diff; reverting it."
    Reset-Changelog
    exit 0
}

# -----------------------------------------------------------------------------
# Confirm
# -----------------------------------------------------------------------------
if (-not $Yes) {
    Write-Host ''
    $answer = Read-Host "Commit + tag + push '$tag'? [y/N]"
    if ($answer -notmatch '^(y|yes)$') {
        Info "Aborted. Reverting $ChangelogFile…"
        Reset-Changelog
        exit 1
    }
}

# -----------------------------------------------------------------------------
# Verify (before committing, so a failure leaves nothing to undo)
# -----------------------------------------------------------------------------
if (-not $SkipBuild) {
    Step "CSharpier check (whole repo)"
    dotnet tool restore | Out-Null
    dotnet csharpier check .
    if ($LASTEXITCODE -ne 0) {
        Reset-Changelog
        Die "Formatting check failed. Run 'dotnet csharpier format .', commit the result, and re-run. $ChangelogFile was reverted."
    }

    $solution = Resolve-Solution

    Step "Verify Release build (analyzers + format gate)"
    dotnet build $solution -c Release --nologo
    if ($LASTEXITCODE -ne 0) {
        Reset-Changelog
        Die "Release build failed. $ChangelogFile was reverted and nothing was committed. Fix the build on $Branch and re-run."
    }

    Step "Test suite"
    dotnet test $solution -c Release --no-build
    if ($LASTEXITCODE -ne 0) {
        Reset-Changelog
        Die "Tests failed. $ChangelogFile was reverted and nothing was committed."
    }

    # The build must not have rewritten anything: a file it reformatted or
    # regenerated would be missing from the release commit and its tag.
    $changedRx = '\s' + [regex]::Escape($ChangelogFile) + '$'
    $changed = @(git status --porcelain | Where-Object { $_ -notmatch $changedRx })
    if ($changed.Count -gt 0) {
        Reset-Changelog
        Die "The build changed files other than ${ChangelogFile}:`n$($changed -join "`n")`n$ChangelogFile was reverted and nothing was committed."
    }
}
else {
    Info "Skipping format check, build and tests (-SkipBuild)."
}

# -----------------------------------------------------------------------------
# Commit
# -----------------------------------------------------------------------------
Step "Commit"
$releaseMsg = $ReleaseMessageFormat.Replace('{version}', $v)
git add $ChangelogFile
git commit -m $releaseMsg
if ($LASTEXITCODE -ne 0) { Die "git commit failed." }

# -----------------------------------------------------------------------------
# Verify origin/<branch> hasn't advanced during the run
# -----------------------------------------------------------------------------
Step "Verify origin/$Branch not advanced"
git fetch origin $Branch --quiet
if ($LASTEXITCODE -ne 0) { Die "git fetch failed; aborting before tag." }

$behind = [int](git rev-list HEAD..origin/$Branch --count)
if ($behind -gt 0) {
    Die "origin/$Branch advanced by $behind commit(s) during this release run. The release commit ($releaseMsg) is in place but UNTAGGED. Either:`n  - git pull --rebase + re-run (preferred), or`n  - git reset --hard HEAD~1 + start over."
}
Info "origin/$Branch is still at HEAD (no concurrent push)."

# -----------------------------------------------------------------------------
# Tag + push — publishing happens in CI, not here
# -----------------------------------------------------------------------------
Step "Tag + push"
$msg = if ($Preview) { "Pre-release $v" } else { "Release $v" }
git tag -a $tag -m $msg
if ($LASTEXITCODE -ne 0) { Die "git tag failed." }

git push --follow-tags
if ($LASTEXITCODE -ne 0) {
    Write-Host ''
    Die "git push failed. If the commit landed but the tag didn't, reconcile with:  git push origin $tag"
}

Ok "`nReleased $v — release.yml now runs: build, test, pack, NuGet (OIDC), GitHub release."
Info "Watch it:  gh run watch  —  or Actions tab. The 'release' environment pauses for approval before publishing."
Info "Prerelease tags (…-preview.N) publish as NuGet prereleases; no config differs."
