# Contributing

<!-- Managed skeleton from the engineering preset. Setup, Formatting and
     analyzers, Tests, Releasing and Pull requests state conventions the
     preset's CI gates, so they change through a preset update, not a
     drive-by edit. Ground rules and Layout below are this repo's own
     voice. Docs state the project's own reasons for a choice, never where
     the practice came from. -->

Thanks for helping. Bug reports and fixes are all welcome.

## Ground rules

<!-- repo-specific — fill this in: what the library promises (its
     behavioral contract), which APIs are stable versus free to change, and
     any generated files no contributor may hand-edit. -->

## Layout

<!-- repo-specific — fill this in: the folders a contributor needs (source,
     tests, benchmarks, tools, docs), one line each. -->

## Setup

The .NET SDK version is pinned in `global.json`; tools are pinned in the
restored tool manifest. Run the entire pull-request gate with one command:

```sh
dotnet tool restore
pwsh -File verify.ps1
```

`verify.ps1` runs exactly what a pull request runs — format check, Release
build, the light test tier — so local green equals CI green and no one has
to guess which check a failure came from.

## Formatting and analyzers

[CSharpier](https://csharpier.com) owns layout: nothing else formats C# and
nothing is hand-tuned against it. Apply with `dotnet csharpier format .`;
Release and CI builds *check*, so unformatted code fails the gate instead of
arguing with it.

Analyzer packages run in every build with warnings-as-errors (versions in
central package management, wiring in the vendored build props). The policy
for a new finding: fix it in code, or add a line to `.editorconfig` with a
one-sentence reason. A suppression without a reason does not merge; a reason
that stops being true is a bug. Repo-local silences belong below the
`# --- repo rules ---` marker in `.editorconfig` — the shared head carries
only reasons that hold in every repo.

Build settings carry the same duty: each setting in the props files is
documented inline with why it is on. That part is enforced by review, not by
CI, and `docs/PRESET.md` says so; do not describe it as a gate.

## Tests

Which test tiers exist is this repo's own decision — the preset manages the
pipeline weights, not the test pyramid; list the tiers under Ground rules.
Whatever exists must stay green in CI: tests assert behavior verbatim and
double as its spec, so editing an assertion to fit a regression is not a fix.

## Releasing

Versions come from git tags through [MinVer](https://github.com/adamralph/minver):
no version number lives in the project files, and CI fails if one appears.
Publishing runs through the Release workflow on a `v*` tag: it builds, tests,
packs, pushes the packages and symbol packages to NuGet via OIDC (no stored
API key), and creates the GitHub release whose body is this version's
CHANGELOG section — the announcement draft — plus generated commit and
contributor lists. Use `release.ps1`: it computes the next version from the
commits, moves `[Unreleased]` under its heading, verifies the tree and tags;
untagged commits build as prereleases and never publish.

One-time setup for a new repo, in order:

1. Reserve the package IDs on nuget.org (first owner wins).
2. On each package ID: API Keys → owner → **GitHub OIDC**, bound to this
   repository and the release workflow. This is the only credential
   relationship NuGet needs.
3. In this repo: Settings → Environments → create the environment named in
   the release workflow's `environment:` line and add required reviewers, so
   a tag alone cannot publish; then set the repository variable that the
   workflow reads (its `NUGET_ACCOUNT_VAR` parameter) to the NuGet.org owner
   account.

## Pull requests

- One change per pull request, with tests.
- `pwsh -File verify.ps1` passes: Release build green with no warnings and
  untouched formatting.
- Describe what changed and why in the pull request description.
- The PR template mirrors the rule-to-gate table in `docs/PRESET.md`; tick
  only what you actually ran, and a review-only rule never claims a gate.

By contributing you agree that your contribution is licensed under the MIT
license in `LICENSE`.
