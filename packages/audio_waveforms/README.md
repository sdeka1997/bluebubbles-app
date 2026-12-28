# audio_waveforms 2.0.2, patched

A copy of [audio_waveforms](https://pub.dev/packages/audio_waveforms) 2.0.2
with the upstream codec fix [PR #515](https://github.com/SimformSolutionsPvtLtd/audio_waveforms/pull/515)
and the local sound-lifetime patch described below. The upstream fix
makes `WaveformExtractor.stop()` run once. Without it, disposing a
voice-message player after its waveform finished extracting throws
`IllegalStateException: codec is released already`
([issue #477](https://github.com/SimformSolutionsPvtLtd/audio_waveforms/issues/477)).

Wired in through `dependency_overrides` in the app's `pubspec.yaml`. Delete
this folder and the override only once a released version preserves both the
codec stop guard and the tested local lifetime contracts below.

# Local sound-lifetime patch

This vendored copy retains the existing waveform codec stop guard. The local
player-lifetime patch makes `PlayerController.dispose()` awaitable and
idempotent, attempts all teardown stages after an error, and unregisters only
the disposed player. `onPlaybackError` reports Android runtime errors for the
specific controller; preparation still reports through its original method
reply, exactly once. Native explicit release removes the keyed wrapper and
cancels its duration callbacks. A released key can be prepared again. Normal
waveform extraction and reusable pause-mode playback remain supported.
Players and recorders share their event channel; last-player cleanup preserves
recorder duration/bytes/amplitude listeners, and recorder disposal releases its
own subscriptions before shared-channel cleanup is considered.

Mobile one-shot send/receive sounds are owned by the app's
`lib/helpers/backend/short_sound.dart`: subscribe before start, disable unused
waveform extraction, release on completion/failure, and contain optional-audio
errors without delaying message dispatch. Host tests exercise the real Dart
controller/channel contract. `test/native/short_sound_native_test.py` at the app
root compiles the production Kotlin plugin/player against synthetic platform
edges; it does not verify actual device audio or OS audio focus.

## Local Android engine/activity ownership patch

Players, waveform extractors and recording use the engine's application context.
Activity detach removes the permission listener/binding without dropping live
media ownership. Reattachment registers that listener on the current activity.
Engine detach releases players, stops extractors and recording, clears registries
and removes the channel handler; one cleanup failure does not skip independent
resources. Late methods and extraction callbacks from a prior engine cannot
create or publish work into its successor. A new engine gets a fresh recorder
instance, so prior capture/encoding callbacks retain their own state.

The old unused `MediaRecorder` field was removed: cleanup now addresses the
actual `AudioRecorder`. The native lifecycle harness verifies these transitions
alongside the original short-sound cases. Activity reattachment does not change
playback/recording policy, and no microphone, codec, audio-focus or real-device
acceptance is implied by the synthetic harness.
