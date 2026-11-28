# ADR-0001: Vendor the preset; gate drift in CI

Date: 2026-11-28
Status: Accepted

## Context

MaiKoru .NET libraries share a cross-cutting engineering core: an analyzer
pack with per-rule triaged severities, a formatter gate, MinVer-driven
versioning, documented build settings, and light/full pipeline weighting.
The convention only holds if it is enforced mechanically — a rule that lives
as prose is review-only, and review-only rules drift.

That drift is not hypothetical. A second library, built before the toolchain
converged, ended up with a hardcoded version, no analyzers, no formatter or
editorconfig gate, and heavy CI on every pull request — the same decisions
re-derived (differently) in a second repo. Every future library would repeat
this, so the shared decisions need one canonical, versioned home that repos
adopt with a visible diff and cannot silently diverge from.

## Decision

Keep a dedicated preset repository (`MaiKoru/dotnet-library-preset`) holding
the canonical files. Consumer repos **vendor** the files they need, pinned to
a preset commit in `preset.json`, and a CI job (`preset-check`) fails when a
vendored file drifts from its pin:

- `exact` files must match byte-for-byte after parameter substitution;
- `prefix` files (`.editorconfig`) must match the managed head up to the
  marker line `# --- repo rules ---`, below which a repo appends its own rules;
- a file may be declared `forked` only with a non-empty `reason`, and the job
  summary prints every fork so the list is visible and can only shrink.

Updates flow through `update-preset.ps1`, which re-vendors, prints the diff,
and bumps the pin — one reviewed commit per preset update.

## Alternatives considered

1. **Docs-only** — link a conventions document from each repo's contributing
   guide. Cheapest, but it is review-only enforcement, which is exactly how
   the divergence above happened. Rejected.
2. **Vendoring + drift gate** — chosen. Every setting lives in the repo that
   uses it (reviewable, grep-able), adoption is one commit, drift fails CI,
   and the pin gives a full diff per update. Works offline; no package
   infrastructure.
3. **Org-level machinery** — GitHub reusable workflows plus a shared
   `*.Build.Props` NuGet package. Strongest CI parity, but the package must
   be published and versioned (a private feed for two repos is real overhead)
   and imported MSBuild props are less reviewable than files that sit in the
   repo. Rejected before 1.0 scale; revisit if the consumer count makes
   per-repo copies the bigger cost.

## Consequences

- Vendored copies duplicate bytes across repos; the drift gate plus the
  update script are what make that safe rather than stale. The failure mode
  this design must not produce is a preset so heavy that repos route around
  it — additions to the managed set need the same rule-to-gate justification
  as everything else.
- Adoption updates become two-step (preset commit, then consumer bump), which
  is the price of per-repo reviewability.
- The `.editorconfig` prefix mode requires the marker line to survive in every
  consumer; the drift gate checks it.
- The preset base ships only org-generic content: no rule silence whose reason belongs
  to one codebase, and no path-scoped section naming one repo's files. Anything
  repo-specific lives in that repo's zone below the `.editorconfig` marker, so every
  rule's stated reason holds in every repo it applies to.
