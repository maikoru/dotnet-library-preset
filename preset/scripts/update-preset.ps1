# =============================================================================
#  update-preset — vendoring refresh and the drift gate
# -----------------------------------------------------------------------------
#  Purpose:
#    Keeps a consumer repo honest about the preset commit it pinned in
#    preset.json. With -Check this IS the gate preset-check.yml runs in CI:
#    every managed file must still match its source at the pin, under the
#    mode its entry declares (exact / prefix / import-and-keep-identity /
#    forked). Without -Check it is the update path: re-vendor every managed
#    file from -PresetDir, bump the ref, print the consumer diff — and stage
#    nothing, so a human reviews the full change and commits it as one
#    reviewed preset update.
#
#  Usage:
#    # the CI drift gate (exactly what preset-check.yml invokes):
#    pwsh -File .preset-pin/preset/scripts/update-preset.ps1 -Check -ConsumerDir . -PresetDir .preset-pin
#
#    # local refresh against a preset checkout at the commit to adopt:
#    pwsh -File update-preset.ps1 -ConsumerDir . -PresetDir <preset checkout> -Ref <preset commit sha>
#
#    Modes and their contracts (also documented in docs/PRESET.md):
#      exact                       consumer bytes equal the preset source after
#                                  substituting {{token}} from the entry's
#                                  params; a materialized file with tokens
#                                  left is corruption, not configuration
#      prefix                      bytes up to (exclusive) the marker line
#                                  (default "# --- repo rules ---") must match
#                                  the preset; below the marker the repo owns
#      import-and-keep-identity    the consumer file must exist and import a
#                                  vendored file under preset/; that vendored
#                                  copy must be byte-equal to the pin — the
#                                  consumer file's own bytes (repo identity)
#                                  are never compared
#      forked                      comparison is skipped ONLY with a non-empty
#                                  reason; every fork prints a FORK line to
#                                  stdout and the job summary, so the list
#                                  stays visible and can only shrink
#
#  Reasons (why each rule holds):
#    - byte-for-byte, not normalized, comparison: a vendored file must BE the
#      pin's file; anything a tool could quietly rewrite is exactly the drift
#      this gate exists to catch (the .gitattributes LF pin makes byte
#      equality trustworthy across platforms)
#    - token substitution skips occurrences glued to '$' (`${{KEY}}`), so
#      GitHub's own expressions survive materialization untouched while a
#      template may embed a token inside an expression (`vars.{{K}}`)
#    - an unexplained fork, a missing "repository" or a missing "ref" fails
#      the same way as drift: the gate proves parity against a specific
#      commit of a specific repo, or it proves nothing (a reasonless
#      exception cannot be reviewed, so it does not merge)
#    - -Check also runs the hygiene floor PRESET.md's table promises (LICENSE,
#      THIRD-PARTY-NOTICES.md, a CHANGELOG.md with an [Unreleased] heading):
#      presence checks over the consumer root, each failure its own DRIFT line
#    - update mode refuses -Ref values that are not the -PresetDir checkout's
#      HEAD: a bumped ref vouches for the vendored bytes, and stamping a
#      commit the checkout never produced would record an unverifiable pin
#    - a checkout that disagrees with the pin prints a WARN rather than
#      hiding it: the gate says what it actually compared
# =============================================================================
[CmdletBinding()]
param(
    [string]$ConsumerDir = '.',
    [string]$PresetDir,
    [string]$Ref,
    [switch]$Check
)

$ErrorActionPreference = 'Stop'
$utf8 = [System.Text.UTF8Encoding]::new($false)
$latin1 = [System.Text.Encoding]::GetEncoding(28591)   # 1 char == 1 byte: byte-exact text search

if (-not $PSScriptRoot) { Write-Host 'Error: run this as a script file (it locates the preset checkout from its own path).'; exit 1 }
if (-not $PresetDir) {
    # Default to the repo this script lives in (preset/scripts is two levels
    # under a preset checkout), so a local run needs no -PresetDir.
    $cand = Join-Path $PSScriptRoot '../..'
    if (Test-Path -LiteralPath (Join-Path $cand 'preset')) { $PresetDir = $cand }
    else { Write-Host 'Error: no -PresetDir given and this script is not inside a preset checkout.'; exit 1 }
}
if (-not (Test-Path -LiteralPath $ConsumerDir)) { Write-Host "Error: consumer dir not found: $ConsumerDir"; exit 1 }
if (-not (Test-Path -LiteralPath (Join-Path $PresetDir 'preset'))) { Write-Host "Error: -PresetDir has no preset/ subtree: $PresetDir"; exit 1 }
$ConsumerDir = (Resolve-Path $ConsumerDir).Path
$PresetDir = (Resolve-Path $PresetDir).Path

$drifts = New-Object System.Collections.Generic.List[string]
$forks = New-Object System.Collections.Generic.List[string]

function Get-ConsumerPath { param([string]$Rel) Join-Path $ConsumerDir ($Rel -replace '/', [IO.Path]::DirectorySeparatorChar) }
function Get-PresetPath { param([string]$Rel) Join-Path $PresetDir ($Rel -replace '/', [IO.Path]::DirectorySeparatorChar) }
function Get-Bytes { param([string]$P) [System.IO.File]::ReadAllBytes($P) }
function Get-Text { param([string]$P) $utf8.GetString((Get-Bytes $P)) }
function Same-Bytes {
    param([byte[]]$A, [byte[]]$B)
    if ($A.Length -ne $B.Length) { return $false }
    return [System.Linq.Enumerable]::SequenceEqual($A, $B)
}
function Write-ConsumerBytes {
    param([string]$Rel, [byte[]]$Bytes)
    $p = Get-ConsumerPath $Rel
    $parent = Split-Path -Parent $p
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [System.IO.File]::WriteAllBytes($p, [byte[]]$Bytes)
}

function Add-Drift {
    param([string]$Path, [string]$Why)
    $line = "DRIFT ${Path}: $Why"
    $script:drifts.Add($line)
    Write-Host $line
}
function Add-Fork {
    param([string]$Path, [string]$Reason)
    $line = "FORK ${Path}: $Reason"
    $script:forks.Add($line)
    Write-Host $line
}

function Get-EntryMode {
    param($Entry)
    # The canonical schema names the key "mode"; pins written against the
    # first documentation pass may spell the identity entries' key "action".
    # Both read; neither guesses.
    if ($Entry.PSObject.Properties['mode']) { return [string]$Entry.mode }
    if ($Entry.PSObject.Properties['action']) { return [string]$Entry.action }
    return ''
}

function Get-EntryParams {
    param($Entry)
    $h = @{}
    if ($Entry.PSObject.Properties['params']) {
        foreach ($kv in $Entry.params.PSObject.Properties) { $h[$kv.Name] = [string]$kv.Value }
    }
    return $h
}

function Expand-PresetTokens {
    # Replace ONLY literal {{key}} occurrences from the params map; a token
    # glued to '$' (`${{KEY}}`) is GitHub's own syntax and stays untouched.
    # The MatchEvaluator keeps '$' inside param values literal.
    param([string]$Text, [hashtable]$Params)
    $out = $Text
    foreach ($k in $Params.Keys) {
        $rx = [regex]('(?<!\$)\{\{' + [regex]::Escape($k) + '\}\}')
        $v = $Params[$k]
        $out = $rx.Replace($out, { param($m) $v })
    }
    return $out
}

function Get-ResidualTokens {
    param([string]$Text)
    return @([regex]::Matches($Text, '\{\{[A-Za-z0-9_]+\}\}') | ForEach-Object { $_.Value } | Select-Object -Unique)
}

function Resolve-PresetSource {
    # Map a managed consumer path to its file inside the preset checkout:
    # an explicit "source" wins; otherwise try the mirrored path, the
    # workflows template, the files/ and scripts/ subtrees, then a basename
    # match anywhere under preset/ — preferring the shortest (shallowest)
    # hit when several files share the name. A managed file with no honest
    # source has nothing to be vendored against, which is itself drift.
    param($Entry, [string]$Path)
    if ($Entry.PSObject.Properties['source'] -and [string]$Entry.source) {
        $rel = [string]$Entry.source
        $abs = Get-PresetPath $rel
        if (Test-Path -LiteralPath $abs -PathType Leaf) { return @{ rel = $rel; abs = $abs } }
        return $null
    }
    $base = Split-Path -Leaf ($Path -replace '/', [IO.Path]::DirectorySeparatorChar)
    foreach ($try in @("preset/$Path", "preset/workflows/$base.tpl", "preset/files/$Path", "preset/scripts/$Path", "preset/docs/$Path", "preset/scripts/$base")) {
        $abs = Get-PresetPath $try
        if (Test-Path -LiteralPath $abs -PathType Leaf) { return @{ rel = $try; abs = $abs } }
    }
    $hits = @(Get-ChildItem -LiteralPath (Get-PresetPath 'preset') -Recurse -File |
        Where-Object { $_.Name -eq $base -or $_.Name -eq ($base + '.tpl') })
    if ($hits.Count -ge 1) {
        $abs = @($hits | Sort-Object { $_.FullName.Length })[0].FullName
        return @{ rel = ($abs.Substring($PresetDir.Length + 1) -replace '\\', '/'); abs = $abs }
    }
    return $null
}

function Split-PresetMarker {
    # Byte-exact split around the marker LINE (a full line whose trimmed text
    # equals the marker). The marker line itself belongs to neither side:
    # head = bytes before the marker line, tail = bytes after that line.
    param([byte[]]$Bytes, [string]$Marker)
    $view = $latin1.GetString($Bytes)
    $pat = $latin1.GetString($utf8.GetBytes($Marker))
    $start = 0
    while ($true) {
        $i = $view.IndexOf($pat, $start, [StringComparison]::Ordinal)
        if ($i -lt 0) { return @{ found = $false } }
        $lineStart = $i
        while ($lineStart -gt 0 -and $view[$lineStart - 1] -ne "`n") { $lineStart-- }
        $lineEnd = $view.IndexOf("`n", $i)
        $line = if ($lineEnd -lt 0) { $view.Substring($lineStart) } else { $view.Substring($lineStart, $lineEnd - $lineStart) }
        if ($line.TrimEnd("`r") -ceq $pat) {
            $head = if ($lineStart -gt 0) { [byte[]]$Bytes[0..($lineStart - 1)] } else { [byte[]]@() }
            $tailFrom = if ($lineEnd -lt 0) { $Bytes.Length } else { $lineEnd + 1 }
            $tail = if ($tailFrom -lt $Bytes.Length) { [byte[]]$Bytes[$tailFrom..($Bytes.Length - 1)] } else { [byte[]]@() }
            return @{ found = $true; head = $head; tail = $tail; markerLine = $utf8.GetBytes($Marker + "`n") }
        }
        $start = $i + $pat.Length
    }
}

function Get-VendoredImports {
    # Import lines that resolve inside the consumer's vendored preset/ folder,
    # as preset-repo-relative paths (MSBuild resolves a relative Project
    # against the importing file, which is where that mapping comes from).
    param([string]$Text, [string]$FileDir)
    $rels = New-Object System.Collections.Generic.List[string]
    foreach ($m in [regex]::Matches($Text, '(?is)<Import\b[^>]*\bProject\s*=\s*"([^"]+)"')) {
        $raw = $m.Groups[1].Value -replace '\\', '/'
        if ([IO.Path]::IsPathRooted($raw)) { continue }
        $abs = [IO.Path]::GetFullPath([IO.Path]::Combine($FileDir, ($raw -replace '/', [IO.Path]::DirectorySeparatorChar)))
        if (-not $abs.StartsWith($ConsumerDir + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $rel = $abs.Substring($ConsumerDir.Length + 1) -replace '\\', '/'
        if ($rel.StartsWith('preset/', [StringComparison]::OrdinalIgnoreCase)) { $rels.Add($rel) }
    }
    return $rels
}

# --- read and validate the pin -------------------------------------------------
$pinFile = Get-ConsumerPath 'preset.json'
if (-not (Test-Path -LiteralPath $pinFile -PathType Leaf)) {
    Write-Host "DRIFT preset.json: not found at the consumer root — without the pin there is nothing to compare against (adopt the preset first: bootstrap.ps1 for a new repo, a vendoring commit for an existing one)"
    exit 1
}
$pin = $null
try { $pin = ConvertFrom-Json (Get-Text $pinFile) } catch { $pin = $null }
if ($null -eq $pin) { Write-Host 'DRIFT preset.json: unreadable JSON — the drift gate needs the pin'; exit 1 }
if (-not [string]$pin.repository) {
    Write-Host 'DRIFT preset.json: missing "repository" — the gate must know which repo the vendored files came from; hardcoding it anywhere else would fork the workflow per consumer'
    exit 1
}
if ($Check -and -not [string]$pin.ref) {
    Write-Host 'DRIFT preset.json: missing "ref" — parity is only provable against a specific commit of the preset'
    exit 1
}
$entries = @($pin.managed)
if ($entries.Count -eq 0) {
    Write-Host 'DRIFT preset.json: no managed entries — a drift gate over nothing would prove nothing'
    exit 1
}

# A checkout that disagrees with the pin: CI checks out at the pin, so this
# only ever fires locally — a WARN states what was compared, it cannot hide.
$presetHead = ''
if (Get-Command git -ErrorAction SilentlyContinue) {
    $maybe = (& git -C $PresetDir rev-parse HEAD 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -eq 0 -and $maybe -match '^[0-9a-f]{40}$') { $presetHead = $maybe }
}
if ($Check -and $presetHead -and [string]$pin.ref -and $presetHead -ne [string]$pin.ref) {
    Write-Host "WARN the checkout at -PresetDir is at $presetHead but the pin says $([string]$pin.ref): the comparison below used the checkout's bytes, not the pin's"
}
# Update mode is stricter than the WARN: writing a ref is vouching that the
# recorded commit produced exactly the bytes vendored here, so -Ref must be
# the commit -PresetDir is actually on. Refuse BEFORE copying anything.
if (-not $Check -and $Ref) {
    $wantRef = ([string]$Ref).Trim().ToLowerInvariant()
    if ($presetHead) {
        $min = [Math]::Min($wantRef.Length, $presetHead.Length)
        if ($min -lt 7 -or $presetHead.Substring(0, $min) -ne $wantRef.Substring(0, $min)) {
            Write-Host "Error: refusing to update: -Ref $Ref is not the HEAD of -PresetDir ($presetHead). Bumping the ref to bytes this checkout never produced would record a pin nothing here vouches for; check out (or fetch) the commit to adopt and re-run."
            exit 1
        }
    }
    else {
        Write-Host "WARN -PresetDir has no git history: -Ref $Ref cannot be verified against the copied tree; the bump records it as given"
    }
}

# --- per-entry compare / refresh -----------------------------------------------
foreach ($e in $entries) {
    $path = ([string]$e.path) -replace '\\', '/'
    if (-not $path) { Add-Drift 'preset.json' 'managed entry without a "path" — the gate cannot locate it'; continue }
    $mode = Get-EntryMode $e

    switch ($mode) {
        'exact' {
            $src = Resolve-PresetSource $e $path
            if (-not $src) { Add-Drift $path 'no preset source could be resolved for this path under the pinned checkout — an entry that cannot be compared is drift, not a skip'; continue }
            $expected = Expand-PresetTokens (Get-Text $src.abs) (Get-EntryParams $e)
            if ($src.rel -like '*.tpl') {
                # The residue gate is for MATERIALIZED files: a workflow copy
                # carrying {{tokens}} is corruption, not configuration.
                # Verbatim vendored files — docs that DOCUMENT these tokens in
                # prose — stay byte-for-byte comparisons only.
                $residual = Get-ResidualTokens $expected
                if ($residual.Count -gt 0) {
                    Add-Drift $path "unsubstituted token(s) $($residual -join ', ') — the entry's params are incomplete; materialized files may not carry residue"
                    continue
                }
            }
            $expBytes = $utf8.GetBytes($expected)
            $cf = Get-ConsumerPath $path
            if (-not (Test-Path -LiteralPath $cf -PathType Leaf)) {
                if ($Check) { Add-Drift $path 'the vendored file is missing'; continue }
            }
            elseif ($Check) {
                if (-not (Same-Bytes (Get-Bytes $cf) $expBytes)) { Add-Drift $path "does not match $($src.rel) after parameter substitution" }
                continue
            }
            Write-ConsumerBytes $path $expBytes
            Write-Host "re-vendored   : $path"
        }
        'prefix' {
            $marker = '# --- repo rules ---'
            if ($e.PSObject.Properties['repoSectionMarker'] -and [string]$e.repoSectionMarker) { $marker = [string]$e.repoSectionMarker }
            $src = Resolve-PresetSource $e $path
            if (-not $src) { Add-Drift $path 'no preset source could be resolved for this path under the pinned checkout'; continue }
            $sp = Split-PresetMarker (Get-Bytes $src.abs) $marker
            if (-not $sp.found) { Add-Drift $path "the preset source $($src.rel) has no marker line '$marker' to split on — a prefix file must end its managed head at a real boundary"; continue }
            $cf = Get-ConsumerPath $path
            if (-not (Test-Path -LiteralPath $cf -PathType Leaf)) {
                if ($Check) { Add-Drift $path 'the managed file is missing'; continue }
                # Absent entirely: nothing of the repo's lives below a marker
                # that is not there yet — write the pure managed file.
                Write-ConsumerBytes $path ([byte[]]($sp.head + $sp.markerLine))
                Write-Host "re-vendored   : $path (created)"
                continue
            }
            $cp = Split-PresetMarker (Get-Bytes $cf) $marker
            if (-not $cp.found) {
                Add-Drift $path "the marker line '$marker' is gone — below it the repo owns its rules, above it the preset does, and without the split neither side can be checked or refreshed safely"
                continue
            }
            if ($Check) {
                if (-not (Same-Bytes $cp.head $sp.head)) { Add-Drift $path "the managed head above '$marker' does not match the preset" }
            }
            else {
                Write-ConsumerBytes $path ([byte[]]($sp.head + $sp.markerLine + $cp.tail))
                Write-Host "re-vendored   : $path (repo zone below the marker preserved)"
            }
        }
        'import-and-keep-identity' {
            $cf = Get-ConsumerPath $path
            if (-not (Test-Path -LiteralPath $cf -PathType Leaf)) {
                Add-Drift $path 'the consumer file is missing — repo identity lives here, and the preset imports it beside that identity'
                continue
            }
            $imports = Get-VendoredImports (Get-Text $cf) (Split-Path -Parent $cf)
            if ($imports.Count -eq 0) {
                Add-Drift $path 'no <Import Project="preset/..."> line — the shared settings are not in effect, so a vendored copy could rot unnoticed'
                continue
            }
            foreach ($imp in $imports) {
                $vend = Get-ConsumerPath $imp
                $srcp = Get-PresetPath $imp
                if (-not (Test-Path -LiteralPath $srcp -PathType Leaf)) { Add-Drift $path "imports $imp, which the pinned preset does not have"; continue }
                if (-not (Test-Path -LiteralPath $vend -PathType Leaf)) { Add-Drift $path "the vendored copy $imp is missing"; continue }
                if ($Check) {
                    if (-not (Same-Bytes (Get-Bytes $vend) (Get-Bytes $srcp))) { Add-Drift $path "the vendored copy $imp is not byte-equal to the pinned preset" }
                }
                else {
                    Write-ConsumerBytes $imp (Get-Bytes $srcp)
                    Write-Host "re-vendored   : $imp"
                }
            }
        }
        'forked' {
            $reason = ''
            if ($e.PSObject.Properties['reason']) { $reason = ([string]$e.reason).Trim() }
            if ([string]::IsNullOrWhiteSpace($reason)) {
                Add-Drift $path 'FORK-missing-reason — a forked file must state a non-empty reason; an exception nobody can read the cause of cannot be reviewed, so it counts as drift'
            }
            else { Add-Fork $path $reason }
        }
        default {
            Add-Drift $path "unknown mode '$mode' — the check refuses to guess how to compare this file"
        }
    }
}

# --- hygiene floor: the file-existence gates PRESET.md's table promises ---------
# LICENSE, THIRD-PARTY-NOTICES.md and a CHANGELOG.md with an [Unreleased]
# heading are repo-owned, so they are not managed entries; their presence is
# what the rule-to-gate row "hygiene files present | preset-check
# file-existence + heading checks" names as the gate. SECURITY.md and
# CODE_OF_CONDUCT.md existence is already implied by their exact-mode
# vendoring, so it is not duplicated here. Checks run case-insensitively:
# "license" vs "LICENSE" is a naming bug to surface, not a missing file.
if ($Check) {
    $rootFiles = @(Get-ChildItem -LiteralPath $ConsumerDir -File)
    if (-not @($rootFiles | Where-Object { $_.Name -ieq 'LICENSE' }).Count) {
        Add-Drift 'LICENSE' 'no license file at the repo root — publishing and the contribution docs declare a license, and with no file that claim is review-only with no gate'
    }
    if (-not @($rootFiles | Where-Object { $_.Name -ieq 'THIRD-PARTY-NOTICES.md' }).Count) {
        Add-Drift 'THIRD-PARTY-NOTICES.md' 'no third-party notices file — the build ships analyzer and tool packages, and their notices need one named home from the first commit'
    }
    $changelog = @($rootFiles | Where-Object { $_.Name -ieq 'CHANGELOG.md' } | Select-Object -First 1)
    if (-not $changelog) {
        Add-Drift 'CHANGELOG.md' 'no changelog at the repo root — release.ps1 moves [Unreleased] under a dated header, so there is nothing to release from'
    }
    elseif (-not ((Get-Text $changelog[0].FullName) -match '(?m)^## \[Unreleased\]')) {
        Add-Drift 'CHANGELOG.md' 'no "## [Unreleased]" heading — release.ps1 releases exactly that section, and a changelog without it is not the changelog the gate promises'
    }
}

# --- job summary: the fork list stays visible ------------------------------------
if ($env:GITHUB_STEP_SUMMARY) {
    $summaryLines = New-Object System.Collections.Generic.List[string]
    $summaryLines.Add('## Vendored preset files')
    $summaryLines.Add('')
    $summaryLines.Add('Forks declared against the pinned preset (this list can only shrink):')
    $summaryLines.Add('')
    if ($forks.Count -gt 0) { foreach ($f in $forks) { $summaryLines.Add("- ``$f``") } }
    else { $summaryLines.Add('_No declared forks: every managed file matches its pin._') }
    if ($drifts.Count -gt 0) {
        $summaryLines.Add('')
        $summaryLines.Add('Drift to resolve before merge:')
        $summaryLines.Add('')
        foreach ($d in $drifts) { $summaryLines.Add("- ``$d``") }
    }
    [System.IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, (($summaryLines -join "`n") + "`n"), $utf8)
}

if ($Check) {
    if ($drifts.Count -gt 0) {
        Write-Host "preset-check: $($drifts.Count) drift(s) across $($entries.Count) managed file(s) — re-vendor with update-preset.ps1, or declare a fork WITH a reason"
        exit 1
    }
    $shortRef = ([string]$pin.ref).Substring(0, [Math]::Min(7, ([string]$pin.ref).Length))
    Write-Host "preset-check: all $($entries.Count) managed file(s) match the pin ($([string]$pin.repository)@$shortRef), $($forks.Count) fork(s) declared"
    exit 0
}

# --- update mode: re-vendored, bump the ref, show the diff, stage nothing ---------
if ($drifts.Count -gt 0) {
    Write-Host "update aborted: $($drifts.Count) managed entr$($(if ($drifts.Count -eq 1) { 'y' } else { 'ies' })) could not be re-vendored; the ref was NOT bumped — fix the pin or the entries, then re-run"
    exit 1
}
$newRef = $Ref
if (-not $newRef) {
    if ($presetHead) { $newRef = $presetHead }
}
if (-not $newRef) {
    Write-Host 'Error: no -Ref given and -PresetDir is not a git checkout; pass -Ref <preset commit sha> so the bump is recorded.'
    exit 1
}
if ($pin.PSObject.Properties['ref']) { $pin.ref = $newRef }
else { $pin | Add-Member -NotePropertyName ref -NotePropertyValue $newRef }
$json = (($pin | ConvertTo-Json -Depth 16) -replace "`r`n", "`n")
if (-not $json.EndsWith("`n")) { $json += "`n" }
[System.IO.File]::WriteAllBytes($pinFile, $utf8.GetBytes($json))
Write-Host "ref bumped    : $newRef (repository '$([string]$pin.repository)' unchanged)"

Write-Host ''
Write-Host '=== consumer diff (git diff --stat) ==='
if (Get-Command git -ErrorAction SilentlyContinue) {
    Push-Location $ConsumerDir
    try {
        $null = & git rev-parse --git-dir 2>$null
        if ($LASTEXITCODE -eq 0) { & git --no-pager diff --stat }
        else { Write-Host 'The consumer dir is not a git repository yet — nothing to diff; commit the vendored state first.' }
    }
    finally { Pop-Location }
}
else { Write-Host 'git is not available — inspect the changes with your own diff tool.' }

Write-Host ''
Write-Host "Re-vendored $($entries.Count) managed entr$($(if ($entries.Count -eq 1) { 'y' } else { 'ies' })) from the preset checkout; nothing is staged."
Write-Host 'Review the diff, then commit the whole set as one preset update.'
exit 0
