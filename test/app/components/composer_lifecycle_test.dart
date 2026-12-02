import 'dart:async';

// Native window chrome is unavailable in flutter_tester.
// ignore: depend_on_referenced_packages
import 'package:bitsdojo_window_platform_interface/bitsdojo_window_platform_interface.dart';

import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/conversation_text_field.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Response;
import 'package:get_it/get_it.dart';

// Keep production initState/dispose, focus/text listeners, timers and sendMessage.
// Only the visual tree is reduced to an editable field: no camera/recording UI.
class _MountedComposer extends ConversationTextField {
  const _MountedComposer({super.key, required super.parentController});
  @override
  ConversationTextFieldState createState() => _MountedComposerState();
}

class _MountedComposerState extends ConversationTextFieldState {
  @override
  Widget build(BuildContext context) =>
      TextField(controller: controller.textController, focusNode: controller.focusNode);
}

class _Drafts extends ChatsService {
  String? saved;
  List<String>? paths;
  @override
  Future<void> setChatTextFieldText(Chat chat, String? value) async {
    saved = value;
    chat.textFieldText = value;
  }

  @override
  Future<void> setChatTextFieldAttachments(Chat chat, List<String> value) async {
    paths = value;
    chat.textFieldAttachments = value;
  }
}

class _Scheduling extends MessageApi {
  _Scheduling(super.service);
  Completer<Response> response = Completer<Response>();
  final List<String> texts = [];
  @override
  Future<Response> createScheduled(
    String guid,
    String message,
    DateTime date,
    Map<String, dynamic> schedule, {
    CancelToken? cancelToken,
  }) {
    texts.add(message);
    return response.future;
  }

  void answer(int status) => response.complete(
    Response(
      requestOptions: RequestOptions(path: '/schedule'),
      statusCode: status,
      data: {
        'data': {'id': 1},
      },
    ),
  );
}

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

void main() {
  final originalWindowPlatform = BitsdojoWindowPlatform.instance;
  setUpAll(() => BitsdojoWindowPlatform.instance = _WindowPlatform());
  tearDownAll(() => BitsdojoWindowPlatform.instance = originalWindowPlatform);
  late ConversationViewController c;
  late _Drafts drafts;
  late _Scheduling schedule;
  late GlobalKey<ConversationTextFieldState> key;
  final host = ValueNotifier<bool>(true);

  Future<void> mount(WidgetTester tester) async {
    // Create the response in the widget test fake-async zone, not setUp.
    schedule.response = Completer<Response>();
    await tester.pumpWidget(
      GetMaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<bool>(
            valueListenable: host,
            builder: (_, visible, child) =>
                visible ? _MountedComposer(key: key, parentController: c) : const SizedBox(),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> finish(WidgetTester tester) async {
    host.value = false;
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    // Retry tests can queue a success notice behind the error notice.
    Get.closeAllSnackbars();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    // Test-only leak assertions on the controllers retained across remounts.
    // ignore: invalid_use_of_protected_member
    expect(c.textController.hasListeners, isFalse);
    // ignore: invalid_use_of_protected_member
    expect(c.subjectTextController.hasListeners, isFalse);
    expect(tester.takeException(), isNull);
  }

  setUp(() {
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    SettingsSvc.settings.spellcheck.value = false;
    SettingsSvc.settings.enablePrivateAPI.value = false;
    SettingsSvc.settings.privateSendTypingIndicators.value = false;
    SettingsSvc.settings.autoOpenKeyboard.value = false;
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
    GetIt.I.registerSingleton<FilesystemService>(FilesystemService());
    drafts = _Drafts();
    GetIt.I.registerSingleton<ChatsService>(drafts);
    final http = HttpService();
    schedule = _Scheduling(http);
    http.message = schedule;
    GetIt.I.registerSingleton<HttpService>(http);
    c = ConversationViewController(Chat(guid: 'lifecycle-chat'));
    key = GlobalKey<ConversationTextFieldState>();
    host.value = true;
  });
  tearDown(() async {
    c.textController.dispose();
    c.subjectTextController.dispose();
    c.focusNode.dispose();
    c.subjectFocusNode.dispose();
    c.scrollController.dispose();
    c.emojiScrollController.dispose();
    Get.reset();
    await GetIt.I.reset();
  });

  testWidgets('mounted editor preserves TextField typing and real debounced draft save during send', (tester) async {
    final pending = Completer<void>();
    c.sendFunc = (_) => pending.future;
    await mount(tester);
    await tester.enterText(find.byType(TextField), 'first');
    final sending = key.currentState!.sendMessage();
    await tester.enterText(find.byType(TextField), 'first plus more');
    pending.complete();
    await tester.pump();
    await sending;
    await tester.pump(const Duration(milliseconds: 600));
    expect(c.textController.text, 'first plus more');
    expect(drafts.saved, 'first plus more');
    await finish(tester);
  });

  testWidgets('real disposal and remount prevent stale send completion from clearing replacement draft', (
    tester,
  ) async {
    final pending = Completer<void>();
    c.sendFunc = (_) => pending.future;
    await mount(tester);
    await tester.enterText(find.byType(TextField), 'first');
    final oldState = key.currentState!;
    final sending = oldState.sendMessage();
    host.value = false;
    await tester.pump();
    expect(oldState.mounted, isFalse);
    expect(drafts.saved, 'first');
    key = GlobalKey<ConversationTextFieldState>();
    host.value = true;
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'replacement draft');
    pending.complete();
    await tester.pump();
    await sending;
    await tester.pump(const Duration(milliseconds: 600));
    expect(c.textController.text, 'replacement draft');
    expect(drafts.saved, 'replacement draft');
    await finish(tester);
  });

  testWidgets('successful scheduling clears only sent text, retaining unsent subject and attachments', (tester) async {
    await mount(tester);
    await tester.enterText(find.byType(TextField), 'scheduled text');
    c.subjectTextController.text = 'not scheduled';
    final file = PlatformFile(name: 'photo.jpg', size: 1, path: '/photo.jpg');
    c.pickedAttachments.add(file);
    c.scheduledDate.value = DateTime.now().add(const Duration(days: 1));
    final sending = key.currentState!.sendMessage();
    await tester.pump();
    expect(find.text('Scheduling message...'), findsOneWidget);
    schedule.answer(200);
    await tester.pump();
    await sending;
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Scheduling message...'), findsNothing);
    expect(schedule.texts, ['scheduled text']);
    expect(c.textController.text, isEmpty);
    expect(c.subjectTextController.text, 'not scheduled');
    expect(c.pickedAttachments, [file]);
    expect(drafts.paths, ['/photo.jpg']);
    expect(c.scheduledDate.value, isNull);
    await finish(tester);
  });

  testWidgets('non-200 scheduling response preserves draft and closes progress', (tester) async {
    await mount(tester);
    await tester.enterText(find.byType(TextField), 'retry me');
    final date = DateTime.now().add(const Duration(days: 1));
    c.scheduledDate.value = date;
    final sending = key.currentState!.sendMessage();
    await tester.pump();
    schedule.answer(503);
    await tester.pump();
    await sending;
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Scheduling message...'), findsNothing);
    expect(c.textController.text, 'retry me');
    expect(c.scheduledDate.value, date);
    await finish(tester);
  });

  testWidgets('thrown scheduling request closes progress and leaves a retryable draft', (tester) async {
    await mount(tester);
    await tester.enterText(find.byType(TextField), 'retry me');
    c.scheduledDate.value = DateTime.now().add(const Duration(days: 1));
    Object? error;
    final sending = key.currentState!.sendMessage().catchError((Object e) {
      error = e;
    });
    await tester.pump();
    schedule.response.completeError(StateError('offline'));
    await tester.pump();
    await sending;
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Scheduling message...'), findsNothing);
    expect(error, isNull, reason: 'button callback has no error consumer');
    expect(c.textController.text, 'retry me');
    schedule.response = Completer<Response>();
    final retry = key.currentState!.sendMessage();
    await tester.pump();
    schedule.answer(200);
    await tester.pump();
    await retry;
    expect(schedule.texts, ['retry me', 'retry me']);
    await finish(tester);
  });

  testWidgets('scheduled response preserves text edited while request waits', (tester) async {
    await mount(tester);
    await tester.enterText(find.byType(TextField), 'scheduled text');
    c.scheduledDate.value = DateTime.now().add(const Duration(days: 1));
    final sending = key.currentState!.sendMessage();
    await tester.pump();
    c.textController.text = 'new draft';
    schedule.answer(200);
    await tester.pump();
    await sending;
    expect(schedule.texts, ['scheduled text']);
    expect(c.textController.text, 'new draft');
    expect(drafts.saved, 'new draft');
    await finish(tester);
  });

  testWidgets('scheduled response after actual disposal removes only its progress route', (tester) async {
    await mount(tester);
    await tester.enterText(find.byType(TextField), 'keep draft');
    c.scheduledDate.value = DateTime.now().add(const Duration(days: 1));
    final oldState = key.currentState!;
    final sending = oldState.sendMessage();
    await tester.pump();
    host.value = false;
    await tester.pump();
    expect(oldState.mounted, isFalse);
    schedule.answer(200);
    await tester.pump();
    await sending;
    expect(find.text('Scheduling message...'), findsNothing);
    expect(drafts.saved, 'keep draft');
    await finish(tester);
  });

  testWidgets('dismissed progress cannot cause a late response to pop a newer route', (tester) async {
    await mount(tester);
    await tester.enterText(find.byType(TextField), 'scheduled text');
    c.scheduledDate.value = DateTime.now().add(const Duration(days: 1));
    final sending = key.currentState!.sendMessage();
    await tester.pump();
    final navigator = Get.key.currentState!;
    navigator.pop();
    await tester.pumpAndSettle();
    final next = DialogRoute<void>(
      context: key.currentContext!,
      builder: (_) => const AlertDialog(content: Text('newer route')),
    );
    unawaited(navigator.push(next));
    await tester.pumpAndSettle();
    schedule.answer(200);
    await tester.pump();
    await sending;
    expect(find.text('newer route'), findsOneWidget);
    navigator.removeRoute(next);
    await tester.pump();
    await finish(tester);
  });
}
