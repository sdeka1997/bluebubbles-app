import 'dart:io';
import 'package:bluebubbles/helpers/types/constants.dart';
// Native window chrome is unavailable in flutter_tester.
// ignore: depend_on_referenced_packages
import 'package:bitsdojo_window_platform_interface/bitsdojo_window_platform_interface.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/header/cupertino_header.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/header/header_widgets.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/target_message_capture.dart';
import 'package:bluebubbles/utils/target_message_export.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

class _WindowPlatform extends BitsdojoWindowPlatform {
  @override
  DesktopWindow get appWindow => _Window();
}

class _Window implements DesktopWindow {
  @override
  double get titleBarHeight => 0;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Exclude unrelated native keyboard subscriptions, not header build or capture.
class _Controller extends ConversationViewController {
  _Controller(super.chat);
  @override
  // Header-only fixture: deliberately exclude native keyboard initialization.
  // ignore: must_call_super
  void onInit() {}
  @override
  // Paired with the empty onInit: native subscriptions were never initialized.
  // ignore: must_call_super
  void onClose() {}
}

void main() {
  final original = BitsdojoWindowPlatform.instance;
  setUpAll(() => BitsdojoWindowPlatform.instance = _WindowPlatform());
  tearDownAll(() => BitsdojoWindowPlatform.instance = original);
  testWidgets('entire Cupertino header placement and real completion snackbar', (tester) async {
    Get.testMode = true;
    final dir = Directory.systemTemp.createTempSync('header-capture-');
    final db = Db.memory();
    MessagingStore.use(MessagingStore(db));
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    SettingsSvc.settings.skin.value = Skins.iOS;
    GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = dir);
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
    GetIt.I.registerSingleton<ChatsService>(ChatsService());
    GetIt.I.registerSingleton<ThemesService>(ThemesService());
    GetIt.I.registerSingleton<NavigatorService>(NavigatorService());
    GetIt.I.registerSingleton<HandleService>(HandleService());
    final chat = Chat(guid: 'merged-canonical', chatIdentifier: 'Fixture conversation');
    final state = ChatState(chat)..title.value = 'Fixture conversation';
    final controller = _Controller(chat);
    Get.put<ConversationViewController>(controller, tag: chat.guid);
    try {
      await tester.pumpWidget(
        GetMaterialApp(
          home: Scaffold(
            body: ChatStateScope(
              chatState: state,
              child: Align(
                alignment: Alignment.topCenter,
                child: SizedBox(height: 110, child: CupertinoHeader(controller: controller)),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(CupertinoHeader), findsOneWidget);
      expect(find.byType(ManualMark), findsOneWidget);
      if (TargetMessageExport.configured.isEmpty) {
        expect(find.byType(PopupMenuButton<int>), findsNothing);
      } else {
        final button = find.byType(PopupMenuButton<int>);
        expect(button, findsOneWidget);
        final headerRect = tester.getRect(find.byType(CupertinoHeader));
        final buttonRect = tester.getRect(button);
        expect(headerRect.contains(buttonRect.center), true);
        expect(buttonRect.center.dx, greaterThan(headerRect.center.dx));
        await tester.tap(button);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Capture message diagnostics'));
        await tester.runAsync(() async {
          for (var i = 0; i < 200 && TargetMessageCapture.busy.value; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('Capture saved (status 0). You can export logs now.'), findsOneWidget);
        expect(TargetMessageCapture.busy.value, false);
        expect(TargetMessageCapture.export(TargetMessageExport.configured)['captures'], hasLength(2));
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();
        Get.closeAllSnackbars();
        await tester.pumpAndSettle();
      }
      await tester.pumpWidget(const SizedBox());
    } finally {
      TargetMessageCapture.clear();
      state.dispose();
      controller.textController.dispose();
      controller.subjectTextController.dispose();
      controller.focusNode.dispose();
      controller.subjectFocusNode.dispose();
      controller.scrollController.dispose();
      controller.emojiScrollController.dispose();
      Get.reset();
      MessagingStore.use(null);
      await tester.runAsync(() async {
        await db.close();
        await GetIt.I.reset();
        dir.deleteSync(recursive: true);
      });
    }
  });
}
