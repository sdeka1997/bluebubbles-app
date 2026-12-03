# Native diagnostic tests (standalone host harness)

ComposerEditorSnapshotTest.java is an API35 Robolectric test using the pinned
Flutter 3.47.4 flutter.jar, not an instrumented phone test. Run in the existing
`~/BlueBubbles-Alpha-Build/experiments/native-batch-harness` on Air:

1. Copy app/src/main/java/com/bluebubbles/messaging/ComposerEditorSnapshot.java
   into src/test/java/com/bluebubbles/messaging/.
2. Copy ComposerEditorSnapshotTest.java into src/test/java/io/flutter/plugin/editing/.
3. Run `bash run.sh test --tests io.flutter.plugin.editing.ComposerEditorSnapshotTest`.
   Do NOT use -Pbalanced: replacement test intentionally observes shipped leaked depth.

The existing harness build.gradle additionally needs extracted classes.jar from
androidx.window:window:1.2.0@aar and window-java:1.2.0@aar, and testImplementation
org.jetbrains.kotlin:kotlin-stdlib:1.9.22 (FlutterView reflection dependencies).
These were added to the isolated harness, not to production app dependencies.

Verified: 5 tests pass; snapshot reads real adapter/editable depths without
changing them, preserves editable generation across replacement, changes connection
generation, bounds traversal, and distinguishes missing view/plugin from depth zero.
No close/batch method interception is installed in the app.
