# Preset: rules and the gates that hold them

This file is the contract of `Maikoru/dotnet-library-preset`: every convention
the preset vendors names the layer that enforces it, and any rule enforced
lighter than CI says so here. It is vendored verbatim into each consumer's
`docs/PRESET.md` — the copy a contributor reads is the copy the gate claims,
so a rule cannot quietly lose its enforcement in one repo while keeping the
prose in another.

## Rule-to-gate map

| Playbook rule | Gate |
|---|---|
| 3.11 analyzer packs every build, reasons inline | `Preset.Build.props` + warnings-as-errors; Release build fails |
| 3.12 formatter owns, checked first, line endings pinned | `ci-light` step 1: `dotnet csharpier check`; `.gitattributes` vendored |
| 12.6 versions from tags, changelog discipline, tag only after green | MinVer vendored; `release.ps1` computes/verifies/tags; a `preset-check` grep fails on `<Version>` in any csproj/props |
| 12.5 light PR / full tag / nothing on branch pushes | `ci-light` (PR) == `verify.ps1`; `ci-full` on `main` push and tags; no trigger on other branches |
| 12.3 one script per job, banner with purpose/usage/reasons | templates carry the banner format; `verify.ps1` is the sanctioned local entry |
| 12.4 settings documented inline | `preset-check` cannot see this; PR template checkbox + review-only, honestly marked (decision-framework: layered enforcement) |
| 1.2/1.3 every rule names its gate | this table, vendored into each repo's `docs/` as `PRESET.md` |
| hygiene files present (SECURITY, CODE_OF_CONDUCT, LICENSE MIT, THIRD-PARTY-NOTICES, CHANGELOG `[Unreleased]` heading) | `preset-check` file-existence + heading checks |

A row marked *review-only* claims no job: 12.4 holds through the PR template
checkbox and reviewer attention, and no repo document may upgrade it to a
gate it does not have. Test tiers (playbook section 11) are deliberately
absent from the table: they belong to each repo's own suites, and a shared
file cannot gate them honestly.

## Workflow templates

`preset/workflows/` holds four templates. A consumer's `.github/workflows`
files are materialized copies; the tokens below are the entire per-repo
surface — substitution replaces literal `{{TOKEN}}` occurrences and touches
nothing else, so real GitHub expressions (`${{ ... }}`) survive untouched, and
a materialized file with any `{{TOKEN}}` left in it is treated as corruption
by the drift check, not as a configuration choice.

| Template | Triggers | Tokens |
|---|---|---|
| `ci-light.yml.tpl` | pull requests | `{{OS}}`, `{{TEST_CMD}}` |
| `ci-full.yml.tpl` | `main` pushes, `v*` tags | `{{OS}}`, `{{TEST_CMD}}`, `{{PACK_CMD}}` |
| `release.yml.tpl` | `v*` tags | `{{OS}}`, `{{RELEASE_ENV}}`, `{{NUGET_ACCOUNT_VAR}}` |
| `preset-check.yml.tpl` | pull requests, `main` pushes | `{{OS}}` — the pin itself lives in `preset.json` |

`{{OS}}` is a parameter in every tier: which runner a repo tests on is that
repo's own call, and a preset update re-weights pipelines without ever moving
a repo between platforms.

`preset-check` is a gate, not a build: it runs where drift can still be fixed
(a pull request) and on the branch everyone clones (main), never on tags,
because publishing must not depend on it. `PACK_CMD` is expected to place
`.nupkg`/`.snupkg` files under `artifacts/`, the path `ci-full` uploads and
`release.yml` publishes.

## Pin and drift gate

`bootstrap.ps1` scaffolds a new library repo from the preset; an existing repo
adopts by vendoring the files and recording the pin. The pin lives in
`preset.json` at the consumer root, and `preset-check.yml` reads **both**
fields before fetching anything — the workflow hardcodes no repo name:

```json
{
  "repository": "Maikoru/dotnet-library-preset",
  "ref": "<preset commit sha>",
  "managed": [
    { "path": "Directory.Build.props", "mode": "import-and-keep-identity" },
    { "path": ".editorconfig", "mode": "prefix", "repoSectionMarker": "# --- repo rules ---" },
    { "path": ".github/workflows/ci-light.yml", "mode": "exact",
      "params": { "OS": "windows-latest", "TEST_CMD": "dotnet test -c Release --no-build" } }
  ]
}
```

The check (`update-preset.ps1 -Check`, which is what CI runs) compares each
managed file by its mode:

- `exact` — byte-for-byte equal after the `{{TOKEN}}` substitutions from its
  `params`;
- `prefix` — the managed head must match up to the marker line
  `# --- repo rules ---`, below which the repo appends its own rules freely;
- `import-and-keep-identity` — the preset file must be byte-equal at its
  vendored location and the consumer file must contain the import line, so
  shared settings stay shared and repo identity stays in the repo;
- `forked` — comparison is skipped only with a non-empty `reason`; the job
  summary prints every fork, so the exception list stays visible and can only shrink
  (a stale reason is a bug on review, and the check treats a missing one
  as drift).

Updates flow through `update-preset.ps1`: it re-vendors the managed files from
a new pin, prints the diff, and bumps `ref` — one reviewed commit per preset
update, with the full change visible in that diff.

## Pre-1.0

The preset is pre-1.0. Breaking changes ship freely before 1.0 of anything
adopting it, and each one carries a migration note in the update commit, so a
preset bump is never a silent rebuild of convention.

## The vendored contract

This file is vendored byte-identical into every consumer, so the table above
is a promise each repo makes as its own: every managed file maps to a gate
that runs against the pin, the hygiene floor (LICENSE, THIRD-PARTY-NOTICES.md,
a CHANGELOG.md with an `[Unreleased]` heading) is existence-checked by the
same `-Check` pass, and anything enforced lighter than CI says so in place
rather than quietly downgrading. A rule that cannot hold where it was written
is not ready to be imposed elsewhere; adoption proof lives in each consumer's
own vendoring commit, not here.
