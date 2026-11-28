# ci-full — the heavy tier: everything the review tier skipped, run on the two
# states that matter as artifacts — the main branch, which people clone, and
# release tags, which people install. Feature-branch pushes trigger nothing
# here on purpose: compute belongs after merge, not before review.
#
# Usage: materialize with update-preset.ps1, which substitutes the OS, TEST_CMD
# and PACK_CMD placeholders below; PACK_CMD is expected to emit the .nupkg and
# .snupkg files under artifacts/, which the upload step drops as a reviewable
# per-run artifact. The release workflow is what publishes.
name: CI (full)

on:
  push:
    branches: [main]
    tags: ['v*']

permissions:
  contents: read

jobs:
  build:
    # A parameter, not a constant: the full tier is where platform-bound
    # suites live, so each repo names the OS its heavy tests actually need.
    runs-on: '{{OS}}'
    steps:
      - uses: actions/checkout@v4

      - name: Set up .NET
        uses: actions/setup-dotnet@v4
        with:
          global-json-file: global.json

      - name: Restore
        run: dotnet restore

      - name: Build
        run: dotnet build -c Release --no-restore

      # The repo's full tier: every suite it defines — oracle-grade,
      # corpus-scale and end-to-end checks included — not just the subset a
      # review gate can afford to wait on.
      - name: Test
        run: '{{TEST_CMD}}'

      - name: Pack
        run: '{{PACK_CMD}}'

      # Reviewable per-run drops; the release workflow is what publishes.
      - name: Upload packages
        uses: actions/upload-artifact@v4
        with:
          name: packages
          path: |
            artifacts/*.nupkg
            artifacts/*.snupkg
