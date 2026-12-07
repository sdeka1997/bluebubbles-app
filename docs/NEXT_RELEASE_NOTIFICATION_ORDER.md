# Queued for next release: notification action order

Status: user approved publication of the shorter label in seq80 through the normal updater workflow. No phone installation or server changes.

Approved order: **Reply · Mark read · Archive** (left to right).

## Shorter read label (seq80)

- Changed the shared drawer/wearable action title from `Mark As Read` to `Mark read` and matched the settings description. Order, bubble metadata/shortcut, grouping and action semantics are unchanged.
- Air baseline: `bd58c7758f6eb043d981ace52d4598d1ec5cced5`; release candidate scope is limited to this label, matching settings copy, regression assertions, and this record.
- RED: the focused drawer/wearable source-contract test failed on the missing `Mark read` action builder before production edits.
- GREEN: `flutter test --no-pub test/services/backend/java_dart_interop/archive_notification_test.dart test/services/backend/java_dart_interop/notification_delete_callers_test.dart --reporter expanded` passed all 7 tests on Air. `git diff --check` passed.
- Regression checks the exact shared label, both action sequences, settings copy, bubble metadata and shortcut attachment. This is source-contract coverage, not proof of SystemUI spacing or device rendering; no native build or phone/server operations were performed.
- First test attempt was blocked by the missing ignored `.env` asset; an empty test asset enabled the actual RED/GREEN runs.

## Earlier order-only change (historical verification)
- Reordered Android notification drawer and wearable action additions only.
- Updated Notification Actions settings text to match.
- No action semantics, seq77 editor diagnostics, version, or release configuration changes.

Base on Air: `877b82aa70` (seq78 Archive implementation). Halo already had the seq78 mirror changes; those and unrelated audit files were preserved.

Verification on Air (`~/BlueBubbles-Alpha-Build/experiments/seq1`):
- RED: updated order source-contract test failed as expected: expected 2 matching action sequences, actual 0.
- GREEN: `flutter test --no-pub test/services/backend/java_dart_interop/archive_notification_test.dart test/services/backend/java_dart_interop/notification_delete_callers_test.dart --reporter expanded` — 7 tests passed.
- `git diff --check` passed.

The order regression checks Kotlin source and settings copy, not Android device rendering. No phone/server actions, APK build, release build, publication, or installation performed. Full suite and native/device validation not run for this bounded order-only change.
