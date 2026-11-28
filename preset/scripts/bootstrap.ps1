# =============================================================================
#  bootstrap — scaffold a new library repo from the preset
# -----------------------------------------------------------------------------
#  Purpose:
#    Turns the preset repo into a fresh consumer in one step: the pin file,
#    the identity props that import the vendored preset, the CPM props that
#    inherit the shared tool versions, materialized CI workflows, verbatim
#    copies of every vendored file, and the local verifier. What it writes
#    must pass `update-preset.ps1 -Check` on the spot — a scaffold that
#    drifts from its own pin the moment it lands would teach people to
#    distrust the gate.
#
#  Usage:
#    pwsh -File preset/scripts/bootstrap.ps1 -Name my-lib -Dir ../my-lib `
#         -PresetDir . -Ref <preset commit sha> `
#         -Params @{ OS = 'windows-latest'
#                    TEST_CMD = 'dotnet test -c Release --no-build'
#                    PACK_CMD = 'dotnet pack -c Release -o artifacts'
#                    RELEASE_ENV = 'release'
#                    NUGET_ACCOUNT_VAR = 'NUGET_ACCOUNT' }
#
#    Params keys are the template token names (braces off); they are stored
#    per workflow entry in preset.json so the drift gate re-substitutes the
#    exact same values. The result is files only — git init, the first
#    commit, LICENSE and remote setup stay with the human, because those
#    choices are the repo's, not the preset's.
#
#  Reasons (why each artifact is shaped like this):
#    - preset.json carries "repository" + "ref" + the managed template:
#      preset-check.yml reads both pin fields before fetching anything, and
#      the managed list is the contract the drift gate enforces (docs/PRESET.md)
#    - identity props import preset/build/* and stay small: shared settings
#      are never hand-copied, repo facts never leak into the vendored side
#    - workflows are materialized copies ({{token}} substituted, GitHub
#      expressions untouched); vendored files are byte copies so exact-mode
#      drift is visible in any diff tool
#    - a non-empty target dir or a missing token value aborts the whole run:
#      half-scaffolded repos are worse than none
# =============================================================================
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Name,
    [Parameter(Mandatory = $true)][string]$Dir,
    [Parameter(Mandatory = $true)][string]$PresetDir,
    [Parameter(Mandatory = $true)][string]$Ref,
    [Parameter(Mandatory = $true)][hashtable]$Params,
    # This repo's canonical GitHub home; a consumer fork of the preset moves
    # it with its own -Repository.
    [string]$Repository = 'Maikoru/dotnet-library-preset'
)

$ErrorActionPreference = 'Stop'
$utf8 = [System.Text.UTF8Encoding]::new($false)

function Die($msg) { Write-Host "Error: $msg" -ForegroundColor Red; exit 1 }
function Info($msg) { Write-Host $msg -ForegroundColor Gray }

if (-not $PSScriptRoot) { Die 'run this as a script file, not a block.' }
if (-not $PresetDir) { $PresetDir = (Join-Path $PSScriptRoot '../..') }
if (-not (Test-Path -LiteralPath $PresetDir)) { Die "preset dir not found: $PresetDir" }
$PresetDir = (Resolve-Path $PresetDir).Path

# --- validate the preset checkout, the ref and the params ----------------------
$needed = @(
    'preset/build/Preset.Build.props'
    'preset/build/Preset.PackageVersions.props'
    'preset/files/.editorconfig'
    'preset/files/.csharpierrc.json'
    'preset/files/.config/dotnet-tools.json'
    'preset/files/.gitattributes'
    'preset/docs/SECURITY.md'
    'preset/docs/CODE_OF_CONDUCT.md'
    'preset/docs/PRESET.md'
    'preset/docs/CONTRIBUTING.md.tpl'
    'preset/workflows/ci-light.yml.tpl'
    'preset/workflows/ci-full.yml.tpl'
    'preset/workflows/release.yml.tpl'
    'preset/workflows/preset-check.yml.tpl'
    'preset/scripts/verify.ps1'
)
foreach ($rel in $needed) {
    $p = Join-Path $PresetDir ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { Die "-PresetDir is not a preset checkout (missing $rel): $PresetDir" }
}
if ($Ref -notmatch '^[0-9a-fA-F]{7,40}$') { Die "-Ref must be a preset commit sha (got '$Ref')." }
$tokenNames = @('OS', 'TEST_CMD', 'PACK_CMD', 'RELEASE_ENV', 'NUGET_ACCOUNT_VAR')
$missingTokens = @($tokenNames | Where-Object { -not $Params.ContainsKey($_) -or [string]::IsNullOrWhiteSpace([string]$Params[$_]) })
if ($missingTokens.Count -gt 0) {
    Die "-Params is missing token value(s): $($missingTokens -join ', ') — workflows must not materialize with unsubstituted {{tokens}}."
}
if (Test-Path -LiteralPath $Dir) {
    $existing = @(Get-ChildItem -LiteralPath $Dir -Force)
    if ($existing.Count -gt 0) { Die "-Dir exists and is not empty: $Dir — refusing to overwrite an existing repo; adopt preset changes there with update-preset.ps1 instead." }
}
New-Item -ItemType Directory -Force -Path $Dir | Out-Null
$Dir = (Resolve-Path $Dir).Path

function Get-PresetText { param([string]$Rel) $utf8.GetString([IO.File]::ReadAllBytes((Join-Path $PresetDir ($Rel -replace '/', [IO.Path]::DirectorySeparatorChar)))) }
function Copy-PresetFile {
    # Verbatim byte copy: the vendored file must BE the pin's file.
    param([string]$Rel, [string]$OutRel)
    $src = Join-Path $PresetDir ($Rel -replace '/', [IO.Path]::DirectorySeparatorChar)
    $dst = Join-Path $Dir ($OutRel -replace '/', [IO.Path]::DirectorySeparatorChar)
    $parent = Split-Path -Parent $dst
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [IO.File]::Copy($src, $dst, $true)
}
function Set-ConsumerText {
    param([string]$Rel, [string]$Text)
    $dst = Join-Path $Dir ($Rel -replace '/', [IO.Path]::DirectorySeparatorChar)
    $parent = Split-Path -Parent $dst
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [IO.File]::WriteAllBytes($dst, $utf8.GetBytes(($Text -replace "`r`n", "`n")))
}
function Expand-Tokens {
    # Replace ONLY literal {{key}} occurrences; '${{KEY}}' GitHub expressions
    # stay untouched, and any residue is a hard error, never a written file.
    param([string]$Text, [string[]]$Keys)
    $out = $Text
    foreach ($k in $Keys) {
        $rx = [regex]('(?<!\$)\{\{' + [regex]::Escape($k) + '\}\}')
        $v = [string]$Params[$k]
        $out = $rx.Replace($out, { param($m) $v })
    }
    $residual = @([regex]::Matches($out, '\{\{[A-Za-z0-9_]+\}\}') | ForEach-Object { $_.Value })
    if ($residual.Count -gt 0) { Die "a template carries token(s) this preset has no param for: $($residual -join ', ')" }
    return $out
}

# --- materialize the workflows (tokens per the PRESET.md table) -----------------
$workflowSpecs = @(
    @{ tpl = 'ci-light'; yml = '.github/workflows/ci-light.yml'; tokens = @('OS', 'TEST_CMD') }
    @{ tpl = 'ci-full'; yml = '.github/workflows/ci-full.yml'; tokens = @('OS', 'TEST_CMD', 'PACK_CMD') }
    @{ tpl = 'release'; yml = '.github/workflows/release.yml'; tokens = @('OS', 'RELEASE_ENV', 'NUGET_ACCOUNT_VAR') }
    @{ tpl = 'preset-check'; yml = '.github/workflows/preset-check.yml'; tokens = @('OS') }
)
foreach ($spec in $workflowSpecs) {
    $text = Expand-Tokens (Get-PresetText "preset/workflows/$($spec.tpl).yml.tpl") $spec.tokens
    Set-ConsumerText $spec.yml $text
    Info "materialized $($spec.yml)"
}

# --- vendored files, byte-for-byte ----------------------------------------------
Copy-PresetFile 'preset/files/.editorconfig' '.editorconfig'
Copy-PresetFile 'preset/files/.csharpierrc.json' '.csharpierrc.json'
Copy-PresetFile 'preset/files/.gitattributes' '.gitattributes'
Copy-PresetFile 'preset/files/.config/dotnet-tools.json' '.config/dotnet-tools.json'
Copy-PresetFile 'preset/docs/SECURITY.md' 'docs/SECURITY.md'
Copy-PresetFile 'preset/docs/CODE_OF_CONDUCT.md' 'docs/CODE_OF_CONDUCT.md'
Copy-PresetFile 'preset/docs/PRESET.md' 'docs/PRESET.md'
Copy-PresetFile 'preset/build/Preset.Build.props' 'preset/build/Preset.Build.props'
Copy-PresetFile 'preset/build/Preset.PackageVersions.props' 'preset/build/Preset.PackageVersions.props'
Copy-PresetFile 'preset/scripts/verify.ps1' 'verify.ps1'
# The contributing skeleton is a starting point a human completes, so it is
# scaffolded (not .tpl-verbatim) and deliberately NOT a managed entry.
Copy-PresetFile 'preset/docs/CONTRIBUTING.md.tpl' 'docs/CONTRIBUTING.md'

# --- identity files the repo owns (managed via import-and-keep-identity) ---------
$identity = @"
<Project>
  <!-- Repo identity: the facts only this library can state. Everything the
       shared preset owns (analyzers, versioning, formatting, packaging) is
       imported from the vendored copy below; bump it with update-preset.ps1,
       never by hand. The import comes first so identity properties — and any
       deliberate override of a preset default — win by being defined later. -->
  <Import Project="preset/build/Preset.Build.props" />

  <PropertyGroup>
    <Authors>Maikoru</Authors>
    <Company>Maikoru</Company>
    <Description>TODO: one-line description of what $Name does.</Description>
    <PackageProjectUrl>https://github.com/Maikoru/$Name</PackageProjectUrl>
    <RepositoryUrl>https://github.com/Maikoru/$Name.git</RepositoryUrl>
  </PropertyGroup>
</Project>
"@
Set-ConsumerText 'Directory.Build.props' $identity

$cpm = @"
<Project>
  <!-- Central Package Management. The shared analyzer/tool versions are
       imported at the top, so one preset update bumps every library's
       toolchain from one place; this repo's own dependencies get their
       PackageVersion items below, where each change stays reviewable.
       Versions come from tags at build time (MinVer), never from here. -->
  <Import Project="preset/build/Preset.PackageVersions.props" />

  <ItemGroup>
    <!-- TODO: this repo's runtime and test dependencies:
         <PackageVersion Include="Example.Package" Version="1.2.3" /> -->
  </ItemGroup>
</Project>
"@
Set-ConsumerText 'Directory.Packages.props' $cpm

# The CI tiers pin the SDK through global.json (setup-dotnet reads it); this
# default is the SDK the preset's own gates were verified with — a repo on a
# different SDK edits this one file.
Set-ConsumerText 'global.json' (@'
{
  "sdk": {
    "version": "11.0.100",
    "rollForward": "latestFeature"
  }
}
'@ + "`n")

# Keep-a-Changelog skeleton: release.ps1 moves [Unreleased] under a dated
# header, so the heading must exist from the first commit.
Set-ConsumerText 'CHANGELOG.md' (@'
# Changelog

All notable changes to this library are documented in this file; the format
follows Keep a Changelog and versions come from git tags.

## [Unreleased]
'@ + "`n")

# The hygiene floor update-preset -Check enforces: a license and a notices
# file must exist from the first commit, because both are claims the release
# pipeline and the contribution docs already make. The holder name and the
# notices content are the repo's to complete.
$year = (Get-Date).Year
$license = @"
MIT License

Copyright (c) $year Maikoru

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
"@
Set-ConsumerText 'LICENSE' $license

Set-ConsumerText 'THIRD-PARTY-NOTICES.md' (@'
# Third-party notices

This library ships or builds upon third-party works. Entries land here as
dependencies are added and are curated per release; the shared analyzer and
tool set this repo imports is pinned in
`preset/build/Preset.PackageVersions.props`.
'@ + "`n")

# --- preset.json: the pin + the managed template (docs/PRESET.md) ----------------
function New-ParamsEntry {
    param([string[]]$Tokens)
    $o = [ordered]@{}
    foreach ($t in $Tokens) { $o[$t] = [string]$Params[$t] }
    return $o
}
$managed = @(
    [ordered]@{ path = 'Directory.Build.props'; mode = 'import-and-keep-identity' }
    [ordered]@{ path = 'Directory.Packages.props'; mode = 'import-and-keep-identity' }
    [ordered]@{ path = '.editorconfig'; mode = 'prefix'; repoSectionMarker = '# --- repo rules ---' }
    [ordered]@{ path = '.gitattributes'; mode = 'exact' }
    [ordered]@{ path = '.csharpierrc.json'; mode = 'exact' }
    [ordered]@{ path = '.config/dotnet-tools.json'; mode = 'exact' }
    [ordered]@{ path = 'docs/SECURITY.md'; mode = 'exact' }
    [ordered]@{ path = 'docs/CODE_OF_CONDUCT.md'; mode = 'exact' }
    [ordered]@{ path = 'docs/PRESET.md'; mode = 'exact' }
    [ordered]@{ path = 'verify.ps1'; mode = 'exact' }
    [ordered]@{ path = '.github/workflows/ci-light.yml'; mode = 'exact'; params = (New-ParamsEntry @('OS', 'TEST_CMD')) }
    [ordered]@{ path = '.github/workflows/ci-full.yml'; mode = 'exact'; params = (New-ParamsEntry @('OS', 'TEST_CMD', 'PACK_CMD')) }
    [ordered]@{ path = '.github/workflows/release.yml'; mode = 'exact'; params = (New-ParamsEntry @('OS', 'RELEASE_ENV', 'NUGET_ACCOUNT_VAR')) }
    [ordered]@{ path = '.github/workflows/preset-check.yml'; mode = 'exact'; params = (New-ParamsEntry @('OS')) }
)
$pin = [ordered]@{ repository = $Repository; ref = $Ref; managed = $managed }
$json = (($pin | ConvertTo-Json -Depth 16) -replace "`r`n", "`n")
if (-not $json.EndsWith("`n")) { $json += "`n" }
Set-ConsumerText 'preset.json' $json

Info "preset.json: pinned $Repository@$Ref with $($managed.Count) managed entries"

Write-Host ''
Write-Host "Bootstrapped $Name at $Dir"
Write-Host 'Next steps (the human-owned ones):'
Write-Host '  1. git init + first commit, so preset updates diff against a baseline'
Write-Host '  2. fill the blank repo zones in docs/CONTRIBUTING.md, add a README'
Write-Host '  3. set the real LICENSE holder if not the org name, and fill THIRD-PARTY-NOTICES.md as deps land'
Write-Host '  4. complete the identity placeholders in Directory.Build.props'
Write-Host '  5. pwsh -File <preset>/preset/scripts/update-preset.ps1 -Check -ConsumerDir . -PresetDir <preset>   # prove the pin green'
exit 0
