# release — the tag-only publish pipeline: build, test, pack, push to NuGet
# through OIDC, then create the GitHub release whose body is the curated
# CHANGELOG section for the tag plus generated commit and contributor lists.
# Tags only: a version becomes real when it is tagged, and the tag hands off
# to human approval (the environment below) — no branch event may publish.
#
# Usage: materialize with update-preset.ps1, which substitutes the OS,
# RELEASE_ENV and NUGET_ACCOUNT_VAR placeholders below (the publish job's
# runner, the environment name in repo Settings and the repository variable
# holding the NuGet owner account). The preset-check drift gate pins the
# result; set the environment up first or every release waits on a reviewer
# that does not exist.

name: Release

on:
  push:
    tags: ['v*']

permissions:
  contents: write
  id-token: write # NuGet trusted publishing (OIDC): no long-lived API key.

jobs:
  release:
    # Set up this environment in repo Settings → Environments and add required
    # reviewers to make publishing a human approval step instead of just a tag.
    environment: '{{RELEASE_ENV}}'
    runs-on: '{{OS}}'
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0 # MinVer reads tags and commit counts; notes read the previous tag.

      - name: Set up .NET
        uses: actions/setup-dotnet@v4
        with:
          global-json-file: global.json

      - name: Restore
        run: dotnet restore

      - name: Build
        run: dotnet build -c Release --no-restore

      - name: Test
        run: dotnet test -c Release --no-build

      - name: Pack
        run: dotnet pack -c Release --no-build -o artifacts

      - name: Get NuGet token
        id: nugettoken
        uses: NuGet/login@v1
        with:
          user: ${{ vars.{{NUGET_ACCOUNT_VAR}} }}

      - name: Push packages
        run: dotnet nuget push "artifacts/*.nupkg" --api-key ${{ steps.nugettoken.outputs.token }} --source https://api.nuget.org/v3/index.json --skip-duplicate

      - name: Push symbols
        run: dotnet nuget push "artifacts/*.snupkg" --api-key ${{ steps.nugettoken.outputs.token }} --source https://api.nuget.org/v3/index.json --skip-duplicate

      - name: Assemble release notes
        shell: pwsh
        run: |
          # Body = the curated CHANGELOG section for this tag (the announcement:
          # overview, breaking-change story, migration notes are written there by
          # release.ps1's author before tagging) plus the automatic sections:
          # What's Changed, Full Changelog and Contributors.
          $tag = '${{ github.ref_name }}'
          $version = $tag.TrimStart('v')
          $changelog = git show "${tag}:CHANGELOG.md" | Out-String
          $pattern = "(?m)^## \[$([regex]::Escape($version))\].*?\r?\n(.*?)(?=^## \[|\z)"
          $section = [regex]::Match($changelog, $pattern, 'Singleline').Groups[1].Value.Trim()
          if (-not $section) { throw "CHANGELOG.md on $tag has no '## [$version]' section; write the release entry before tagging (release.ps1 does it)." }

          $prev = git describe --tags --abbrev=0 "$tag^" 2>$null
          $whatChanged = ''
          $contributors = ''
          if ($prev -and $prev -ne $tag) {
            $range = "$prev...$tag"
            $commits = gh api "repos/${{ github.repository }}/compare/$range" --jq '.commits[] | "- [`\(.sha[0:7])`] \(.commit.message | split("\n")[0]) (@\(.author.login // "unknown"))"'
            $authors = gh api "repos/${{ github.repository }}/compare/$range" --jq '[.commits[].author.login // empty] | map(select(. != "renovate[bot]" and . != "dependabot[bot]")) | unique | map("@" + .) | join(" ")'
            $bots = gh api "repos/${{ github.repository }}/compare/$range" --jq '[.commits[].author.login // empty] | map(select(. == "renovate[bot]" or . == "dependabot[bot]")) | unique | length'
            $whatChanged = "`n## What's Changed`n$($commits -join "`n")`n`n**Full Changelog**: https://github.com/${{ github.repository }}/compare/$range"
            if ($authors)  { $contributors = "`n## Contributors`nThanks to $authors." }
            if ([int]$bots -gt 0) { $contributors += "`n`nAutomated services that contributed: renovate/dependabot." }
          }

          $header = if ($version -like '*-preview.*') { "Pre-release $tag" } else { "$tag" }
          "# $header`n`n$section$whatChanged$contributors" | Set-Content release-notes.md -Encoding utf8
          Get-Content release-notes.md | Select-Object -First 40

      - name: Create GitHub release
        shell: pwsh
        run: |
          $tag = '${{ github.ref_name }}'
          $extra = if ($tag -like '*-preview.*') { @('--prerelease') } else { @() }
          gh release create $tag --verify-tag --title $tag -F release-notes.md $extra artifacts/*.nupkg artifacts/*.snupkg
        env:
          GH_TOKEN: ${{ github.token }}
