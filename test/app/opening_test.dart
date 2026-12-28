// Static native startup branding; readiness/focus contracts remain in startup_presentation_test.dart.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

final _res = Directory('android/app/src/main/res');
const _kotlin = 'android/app/src/main/kotlin/com/bluebubbles/messaging';
String _read(String path) => File(path).readAsStringSync();

void main() {
  test('system and app-owned startup covers use the existing static logo', () {
    final opening = _read('$_kotlin/Opening.kt');
    expect(opening, contains('R.drawable.ic_launcher_monochrome'));
    expect(opening, contains('R.color.opening_launch'));
    expect(opening, isNot(contains('SurfaceView')));
    expect(opening, isNot(contains('HandlerThread')));
    for (final file in _res.listSync(recursive: true).whereType<File>()) {
      if (file.path.endsWith('/launch_background.xml')) {
        expect(file.readAsStringSync(), contains('@drawable/ic_launcher_monochrome'));
        expect(file.readAsStringSync(), contains('@color/opening_launch'));
      }
    }
    for (final mode in ['values-v31', 'values-night-v31']) {
      final theme = _read('${_res.path}/$mode/styles.xml');
      expect(theme, contains('@drawable/ic_launcher_monochrome'));
      expect(theme, contains('icon_preferred'));
    }
  });

  test('usable first-batch content ends the opening after a frame and native acknowledgment', () {
    final main = _read('lib/main.dart');
    expect(main, contains('ever(ChatsSvc.loadedFirstChatBatch'));
    final presentation = _read('lib/utils/startup_presentation.dart');
    expect(presentation, contains('addPostFrameCallback'));
    expect(presentation, contains("invokeMethod<void>('opening-done')"));
    expect(_read('lib/services/ui/chat/chats_service.dart'), isNot(contains('actions.endOpening()')));
    expect(_read('$_kotlin/services/backend_ui_interop/MethodCallHandler.kt'),
        contains('"opening-done" -> {'));
    final activity = _read('$_kotlin/MainActivity.kt');
    expect(activity, contains('Opening('));
    // Only on a cold open after setup, as before: not while setting up, nor when Android recreates the screen.
    expect(activity, contains('getBoolean("finishedSetup", false)'));
    expect(activity, contains('savedInstanceState == null'));
  });
}
