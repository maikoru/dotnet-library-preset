# ci-light — the pull-request tier of CI: the gate every change must pass
# before it can reach main. It is deliberately the same sequence as
# verify.ps1, so one local command reproduces exactly what reviewers see, and
# it is deliberately the only tier a feature branch can trigger: the heavy
# suites belong to main and to tags (ci-full), not to review traffic.
#
# Usage: materialize with update-preset.ps1, which substitutes the OS and
# TEST_CMD placeholders below with this repo's runner and light-tier test
# command; the preset-check drift gate then pins the result to the commit
# recorded in preset.json.
name: CI (light)

on:
  pull_request:

permissions:
  contents: read

jobs:
  build:
    # Even the cheapest tier keeps its runner a parameter: which OS a repo's
    # tests honestly pass on is that repo's own call, and adopting a preset
    # re-weights pipelines — it must not also move a repo between platforms.
    runs-on: '{{OS}}'
    steps:
      - uses: actions/checkout@v4

      - name: Set up .NET
        uses: actions/setup-dotnet@v4
        with:
          global-json-file: global.json

      - name: Restore tools
        run: dotnet tool restore

      # Format first: a layout complaint should cost seconds, not a built
      # graph, and the answer is always "run the formatter" — never argue.
      - name: Check formatting
        run: dotnet csharpier check .

      - name: Restore
        run: dotnet restore

      # Release configuration, because that is the configuration whose
      # warnings-as-errors gate decides whether the package gets built; a
      # warning may not survive to main.
      - name: Build
        run: dotnet build -c Release --no-restore

      # This repo's own light test invocation (its fast tier, all suites the
      # review weight may bear); a parameter so the pipeline shape stays
      # shared while the tier contents stay local.
      - name: Test
        run: '{{TEST_CMD}}'
