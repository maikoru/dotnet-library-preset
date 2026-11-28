# preset-check — the drift gate for vendored engineering files: it fetches the
# exact preset commit this repo pinned in preset.json and fails when any
# managed file no longer matches its source, so "we follow the conventions"
# stays a mechanical fact instead of an intention. Declared forks are printed
# to the job summary, which keeps the exception list visible and shrinking.
#
# Usage: materialize with update-preset.ps1, which substitutes the OS
# placeholder below; the pin itself (repository + ref) lives entirely in
# preset.json, so this file carries no repo name. It runs on pull requests,
# where drift can still be fixed before merge, and on the main branch, so the
# gate cannot rot silently; never on tags, because publishing does not depend
# on it.
name: Preset check

on:
  pull_request:
  push:
    branches: [main]

permissions:
  contents: read

jobs:
  preset-check:
    # The gate compares bytes through pwsh, so it runs wherever the repo runs
    # its tiers — no second runner constant to keep honest.
    runs-on: '{{OS}}'
    steps:
      - uses: actions/checkout@v4

      - name: Read the preset pin
        id: pin
        shell: pwsh
        run: |
          $pin = Get-Content preset.json -Raw | ConvertFrom-Json
          if (-not $pin.repository -or -not $pin.ref) {
            throw 'preset.json must name both "repository" and "ref": the gate compares vendored files against a specific commit of a specific repo, and baking either into this workflow would fork it per consumer.'
          }
          "repository=$($pin.repository)" | Add-Content -Path $env:GITHUB_OUTPUT
          "ref=$($pin.ref)" | Add-Content -Path $env:GITHUB_OUTPUT

      # Public repo, no token: the gate reads the pin and writes nothing, so
      # a green run proves parity without needing any permission.
      - name: Check out the pinned preset commit
        uses: actions/checkout@v4
        with:
          repository: ${{ steps.pin.outputs.repository }}
          ref: ${{ steps.pin.outputs.ref }}
          path: .preset-pin

      - name: Compare vendored files with the pin
        run: pwsh -File .preset-pin/preset/scripts/update-preset.ps1 -Check -ConsumerDir . -PresetDir .preset-pin
