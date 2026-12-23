# Phase 4C — mobile metric integrity

Companion to core Phase 4C. Based on mobile Phase 4B `b79ac61300145f2f002b2952fcd3f8884e7fff3a`, verified merged into main via #10. No platform permission/capture API or database schema changes.

## Contract

- Dart engine mirrors the TypeScript calculation: exactly one elapsed-time residue decay, fractional WM costs until output, measured activity end timestamps, only explicit qualifying breaks rewarded at their end, no elapsed-gap focus reward.
- Fresh phone uploads carry additive `cognitiveModelVersion: '4c.1'`. Queued legacy JSON retains its original absence of the field and retains its exact payload on retries. Agent schema version remains 2; read model formula version remains 4b.1.
- Break extraction no longer infers sleep/intentional breaks from idle markers or long duration. Explicit inactivity remains IDLE. Labels explain that the switch intensity index and inverse load coefficients are heuristics, not neural/recovery measurements. Missing hourly index renders unavailable rather than a numeric zero; historical inferred sleep is excluded from recorded break lists.
- Versioned real compiled server fixture, same SHA-256 as core: `a722a25ff1f03ba54ad4f42359ace764dd917d71e766978225515186b16dc735`. Live providers consume the same canonical stream and accept null/no-observation.

## Verification (23 December 2026)

- `flutter analyze --no-pub`: No issues found.
- `flutter test --no-pub --reporter expanded`: 125 passed, including six mirrored engine regressions, explicit inactive-span classification, real server fixture and absent coefficients, account isolation, Android channel/SQLite capture, and offline retry/version preservation.
- Tests ran with the existing cached Flutter SDK and a temporary local SQLite native-asset hook (download unavailable in sandbox). The hook is removed before commit; no dependency or lockfile changes.
- Fixture byte equality checked against generated server output. `git diff --check` passed.
- Native APK/IPA re-build and real device OS capture were not repeated in this arithmetic/read-model phase. iOS entitlement/physical-device ingestion constraints and Windows/macOS release validation remain. Core staging integration and CI are mandatory gates before release.

## Merge order

Core Phase 4B #21 must merge, and core Phase 4C must pass CI and be staged before mobile Phase 4C is released. No production deployment or user data migration performed.
