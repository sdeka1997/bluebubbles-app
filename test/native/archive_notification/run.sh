#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
HARNESS="$(mktemp -d "${TMPDIR:-/tmp}/bb-archive-target.XXXXXX")"
cp -R "$ROOT/test/native/archive_notification/." "$HARNESS/"
for source in services/notifications/DeleteNotificationHandler.kt services/notifications/CreateIncomingFaceTimeNotification.kt models/MethodCallHandlerImpl.kt Constants.kt; do
  target="$HARNESS/src/main/kotlin/com/bluebubbles/messaging/$source"
  mkdir -p "$(dirname "$target")"
  cp "$ROOT/android/app/src/main/kotlin/com/bluebubbles/messaging/$source" "$target"
done
export JAVA_HOME="$HOME/BlueBubbles-Alpha-Build/toolchain/jdk21/Contents/Home"
export PATH="$JAVA_HOME/bin:$PATH"
cd "$HARNESS"
printf 'Harness and test results: %s\n' "$HARNESS"
exec perl -e 'alarm shift; exec @ARGV' 120 "$HOME/BlueBubbles-Alpha-Build/toolchain/gradle-8.14/bin/gradle" --offline --no-daemon --max-workers=2 -Dorg.gradle.jvmargs=-Xmx4608m test
