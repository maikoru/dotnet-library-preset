# =============================================================================
#  Local verifier — the light CI tier as one command
# -----------------------------------------------------------------------------
#  Purpose:
#    Reproduces exactly what a pull request runs (the ci-light pipeline),
#    locally: the same gates in the same order, so "green here" and "green in
#    CI" mean the same thing and a failing check costs seconds instead of a
#    pipeline round-trip. One command per job, no parameters to tune wrong.
#
#  Usage:
#    ./verify.ps1        # run from anywhere; the repo root is resolved from
#                        # this script's own location, so a vendored copy at
#                        # the consumer repo root always verifies that repo
#
#  Reasons (why each gate runs, and in this order):
#    - tool restore first: the format gate is a local dotnet tool, and a
#      stale or missing tool manifest must fail before any expensive work
#    - format check second: a layout complaint is always answered the same
#      way — run the formatter — so it must not wait behind a built graph
#    - Release configuration: that is the configuration whose
#      warnings-as-errors gate decides whether the package gets built; a
#      warning may not survive to the release branch
#    - tests run with --no-build: against the exact binaries the build step
#      just produced, never a hidden second compile
#    - the solution is auto-detected — *.slnx before legacy *.sln, repo root
#      last — so the script needs no per-repo edits at the root of any
#      library repo in this family
#    - every gate propagates its exit code immediately: no later step can
#      mask an earlier failure
# =============================================================================
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
Set-Location $root

function Step($label) { Write-Host "`n=== $label ===" -ForegroundColor Yellow }
function Info($msg)   { Write-Host $msg -ForegroundColor Gray }
function Ok($msg)     { Write-Host $msg -ForegroundColor Green }
function Die($msg)    { Write-Host "Error: $msg" -ForegroundColor Red; exit 1 }

function Resolve-Solution {
    # *.slnx first: the current solution format; *.sln second: legacy repos.
    # Neither present means the repo is a single project at the root, and the
    # SDK discovers it there. Same discovery the release driver uses.
    $slnx = @(Get-ChildItem -LiteralPath $root -Filter '*.slnx' -File | Sort-Object Name)
    if ($slnx.Count -gt 0) { return $slnx[0].FullName }
    $sln = @(Get-ChildItem -LiteralPath $root -Filter '*.sln' -File |
        Where-Object { $_.Extension -eq '.sln' } | Sort-Object Name)
    if ($sln.Count -gt 0) { return $sln[0].FullName }
    return $root
}

if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) { Die "'dotnet' is not installed or not in PATH." }
$solution = Resolve-Solution
Info "Solution: $solution"

Step "Restore tools"
dotnet tool restore
if ($LASTEXITCODE -ne 0) { Die "dotnet tool restore failed. Commit the tool manifest (.config/dotnet-tools.json) and re-run." }

Step "Check formatting (csharpier, whole repo)"
dotnet csharpier check .
if ($LASTEXITCODE -ne 0) { Die "Formatting check failed. Run 'dotnet csharpier format .', commit the result, and re-run." }

Step "Build (Release)"
dotnet build -c Release --nologo $solution
if ($LASTEXITCODE -ne 0) { Die "Release build failed (analyzers + format gate included)." }

Step "Test (Release, no rebuild)"
dotnet test -c Release --no-build $solution
if ($LASTEXITCODE -ne 0) { Die "Tests failed." }

Ok "`nVerify passed: format, build and tests are green — the same gates ci-light runs."
exit 0
