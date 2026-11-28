# Security policy

## Supported versions

| Version | Supported |
| ------- | --------- |
| 1.x (current) | ✅ |

Only the latest release receives fixes. Pre-release (`0.0.0-alpha.*`, built from untagged
commits) is best-effort.

## Reporting a vulnerability

Please do not open a public issue. Report it privately through
[GitHub private vulnerability reporting](https://docs.github.com/en/code-security/security-advisories/guidance-on-reporting-and-writing-information-about-vulnerabilities/privately-reporting-a-security-bug)
on this repository (Security tab → "Report a vulnerability"). Expect a first reply within a week.

## What counts

`Tailor` parses class strings that in Blazor Server and WebAssembly apps routinely come from
end users through `Class` parameters, so treat it as parsing untrusted input. Report, for
example:

- a crafted class string that makes `Merge`/`MergeOver` throw, hang, or consume excessive
  CPU or memory (the validators' generated regexes carry explicit timeouts that degrade to
  "not a match"; a value that defeats that is worth knowing);
- anything where a merger instance shared across circuits leaks or mixes state between
  requests (mergers are designed to be immutable after construction and thread-safe).

Style mismatches with upstream tailwind-merge are bugs, not vulnerabilities; file a normal
issue for those.
