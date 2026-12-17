# BlueBubbles+ daily.23 build record — historical

> **HISTORICAL — DO NOT RUN OR INSTALL.** This records retired daily.23 packaging and is not a current build guide. Its old worktree path no longer exists. Current BubbleBeam pins and release instructions live in `~/GitHub/BubbleBeam/ops`; begin with that repository's `AGENTS.md`. The official Play Store package remains untouched.

## Installed build

- Package: `com.bluebubbles.messaging.alpha`
- App label: `BlueBubbles+`
- Version: `2.1.1-daily.23`
- Installed version code: `60006114`
- Build-number argument: `40004114`
- APK SHA-256: `df52ee94cf0ee9b6436cf99206547d238581b8db8b7097dbf65bb475892e73ca`
- Signing keystore: `~/.android/debug.keystore`
- Keystore SHA-256: `c831e6df330d6be1eaf6960f18de754b0b86d0f5cda02b8a055a9862dc2cc86c`
- Archived APK: `~/BlueBubbles-Alpha-Build/artifacts/daily.23/BlueBubbles-alpha-2.1.1-daily.23.apk`

## Functional source

- Rollback build: functionally identical to daily.21; higher version code only because Android blocks in-place downgrades without erasing app data.

- Find My UI behavior from app PR #3306, head `3ceb10c0cf80745d7211fc31d2c2438b4be3ec74`.
- Apple read/delete synchronization from app PR #3309, head `daa3af5d7cde0373e220047c0f08738bdc575a19`.
- Find My reconciliation: Apple favorites first in the normal list, exact accessory-group collapsing, conservative stale-component suppression, and `Locating…` while reverse geocoding catches up.
- Find My parity follow-up: zoom-dependent Devices/Items capsules that dissolve at detail zoom, equal-height singleton/capsule markers, and capsule taps that zoom instead of opening a popup.
- Selection is shared between map markers and drawer rows: it raises and enlarges the selected marker, expands and scrolls the corresponding row, and clears on map tap, tab change, or tab reset.
- AirPods and other Apple audio accessories appear under Devices while AirTags, wallets, luggage, and other Find My network trackers remain under Items; multipart accessories still collapse to one logical product.
- The map viewport follows the exposed area above the panel; touching or dragging the map leaves the drawer position unchanged.
- Local-only packaging: Alpha application ID/signing plus the `BlueBubbles+` label. Never include this branding in an upstream PR.
- Server dependency: custom server v8.12.7; active ASAR `85026341a6a8f93f64005444d983b0de63563a94b156086666b6dce1cfb72bcd`.

## Retired build and install procedure

The original daily.23 commands are intentionally omitted from the current-facing checkout because they targeted a removed `daily` worktree and an obsolete build line. Recover the exact historical commands from Git history only when investigating that retired artifact; do not use them to build or install current BubbleBeam.

## Generated files

Flutter/CocoaPods may modify macOS xcconfig files and create `ios/Flutter/ephemeral/` or `macos/Podfile`. Those files are unrelated to the Android artifact and are not part of the daily source snapshot.
