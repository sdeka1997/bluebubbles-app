import 'dart:async';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/services/backend/action_handler.dart';
import 'package:bluebubbles/services/network/socket_service.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/network/http_service.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:bluebubbles/services/ui/chat/conversation_view_controller.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

// Real ActionHandler + real controller state and gate. Only lookup timing,
// listed-chat lookup and unrelated controller plugin lifecycle are substituted.
class ControlledStore implements MessagingStore {
  final pending = <Completer<Chat?>>[];
  @override
  Future<Chat?> shownChatByGuid(String guid) {
    final result = Completer<Chat?>();
    pending.add(result);
    return result.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class ListedChats extends ChatsService {
  ListedChats(this.chat);
  final Chat chat;
  final extra = <String, Chat>{};
  @override
  Chat? findChatByGuid(String guid) => guid == chat.guid ? chat : extra[guid];
}

class TestController extends ConversationViewController {
  TestController(super.chat);
  @override
  // ignore: must_call_super
  void onInit() {} // No keyboard plugin or unrelated listeners.
  @override
  // Intentionally bypass unrelated production plugin cleanup.
  // ignore: must_call_super
  void onClose() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ControlledStore store;
  late Chat chat;
  late TestController controller;
  late ActionHandler handler;
  Future<void> event(bool value) =>
      handler.handleEvent('typing-indicator', {'guid': chat.guid, 'display': value}, 'audit');
  setUp(() {
    Get.testMode = true;
    store = ControlledStore();
    MessagingStore.use(store);
    chat = Chat(guid: 'iMessage;-;typing-audit');
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
    GetIt.I.registerSingleton<ChatsService>(ListedChats(chat));
    controller = TestController(chat);
    Get.put<ConversationViewController>(controller, tag: chat.guid);
    handler = ActionHandler();
    MessageHandlerSvc = handler;
  });
  tearDown(() async {
    controller.messageListGate.dispose();
    controller.focusNode.dispose();
    controller.subjectFocusNode.dispose();
    controller.scrollController.dispose();
    controller.emojiScrollController.dispose();
    Get.reset();
    MessagingStore.use(null);
    await GetIt.I.reset();
  });
  test('normal start then stop leaves typing false', () async {
    final start = event(true);
    store.pending[0].complete(chat);
    await start;
    expect(controller.showTypingIndicator.value, isTrue);
    final stop = event(false);
    store.pending[1].complete(chat);
    await stop;
    expect(controller.showTypingIndicator.value, isFalse);
  });
  test('reversed lookup completion cannot resurrect stale start', () async {
    final start = event(true);
    final stop = event(false);
    expect(store.pending, hasLength(2));
    store.pending[1].complete(chat);
    await stop;
    expect(controller.showTypingIndicator.value, isFalse);
    store.pending[0].complete(chat);
    await start;
    expect(controller.showTypingIndicator.value, isFalse);
  });
  test('socket teardown clears typing even without a stop', () async {
    final start = event(true);
    store.pending[0].complete(chat);
    await start;
    SocketService().closeSocket();
    expect(controller.showTypingIndicator.value, isFalse);
  });
  test('lookup started before teardown cannot restore typing afterwards', () async {
    final start = event(true);
    SocketService().closeSocket();
    store.pending[0].complete(chat);
    await start;
    expect(controller.showTypingIndicator.value, isFalse);
  });
  test('teardown invalidates typing updates waiting behind send animation', () async {
    final changes = <bool>[];
    final watcher = ever(controller.showTypingIndicator, changes.add);
    final hold = Object();
    controller.messageListGate.hold(hold);
    final start = event(true);
    store.pending[0].complete(chat);
    await start;
    SocketService().closeSocket();
    controller.messageListGate.release(hold);
    watcher.dispose();
    expect(changes, isNot(contains(true)));
    expect(controller.showTypingIndicator.value, isFalse);
  });
  test('background disconnect clears typing even with no socket instance', () async {
    final start = event(true);
    store.pending[0].complete(chat);
    await start;
    SocketService().disconnect();
    expect(controller.showTypingIndicator.value, isFalse);
  });
  test('unexpected socket disconnect clears typing', () async {
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    GetIt.I.registerSingleton<HttpService>(HttpService());
    final start = event(true);
    store.pending[0].complete(chat);
    await start;
    final socket = SocketService();
    socket.state.value = SocketState.connected;
    socket.handleStatusUpdate(SocketState.disconnected, 'transport close');
    expect(controller.showTypingIndicator.value, isFalse);
  });
  for (final status in [SocketState.error, SocketState.reconnecting, SocketState.connecting]) {
    test('leaving connected state for $status invalidates typing', () async {
      GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
      GetIt.I.registerSingleton<HttpService>(HttpService());
      final start = event(true);
      store.pending[0].complete(chat);
      await start;
      final socket = SocketService();
      socket.state.value = SocketState.connected;
      socket.handleStatusUpdate(status, 'connection interrupted');
      expect(controller.showTypingIndicator.value, isFalse);
    });
  }
  test('different Apple copies share ordering in their shown conversation', () async {
    final start = handler.handleEvent('typing-indicator', {'guid': 'copy-A', 'display': true}, 'audit');
    final stop = handler.handleEvent('typing-indicator', {'guid': 'copy-B', 'display': false}, 'audit');
    store.pending[1].complete(chat);
    await stop;
    store.pending[0].complete(chat);
    await start;
    expect(controller.showTypingIndicator.value, isFalse);
  });
  test('reversed stop then start resolution preserves the newer start', () async {
    final stop = event(false);
    final start = event(true);
    store.pending[1].complete(chat);
    await start;
    store.pending[0].complete(chat);
    await stop;
    expect(controller.showTypingIndicator.value, isTrue);
  });
  test('new session typing survives completion of old session lookup', () async {
    final old = event(false);
    SocketService().closeSocket();
    final fresh = event(true);
    store.pending[1].complete(chat);
    await fresh;
    store.pending[0].complete(chat);
    await old;
    expect(controller.showTypingIndicator.value, isTrue);
    final stop = event(false);
    store.pending[2].complete(chat);
    await stop;
    expect(controller.showTypingIndicator.value, isFalse);
  });
  test('newer gated stop suppresses stale gated start without a flash', () async {
    final changes = <bool>[];
    final watcher = ever(controller.showTypingIndicator, changes.add);
    final hold = Object();
    controller.messageListGate.hold(hold);
    final start = event(true);
    store.pending[0].complete(chat);
    await start;
    final stop = event(false);
    store.pending[1].complete(chat);
    await stop;
    controller.messageListGate.release(hold);
    watcher.dispose();
    expect(changes, isNot(contains(true)));
    expect(controller.showTypingIndicator.value, isFalse);
  });
  test('an unmapped event cannot suppress another conversation', () async {
    final start = event(true);
    final unrelated = handler.handleEvent('typing-indicator', {'guid': 'unknown', 'display': false}, 'audit');
    store.pending[1].complete(null);
    await unrelated;
    store.pending[0].complete(chat);
    await start;
    expect(controller.showTypingIndicator.value, isTrue);
  });
  test('ordering is independent between two listed conversations', () async {
    final other = Chat(guid: 'iMessage;-;other');
    final otherController = TestController(other);
    (GetIt.I<ChatsService>() as ListedChats).extra[other.guid] = other;
    Get.put<ConversationViewController>(otherController, tag: other.guid);
    try {
      final first = event(true);
      final second = handler.handleEvent('typing-indicator', {'guid': other.guid, 'display': true}, 'audit');
      store.pending[1].complete(other);
      await second;
      store.pending[0].complete(chat);
      await first;
      expect(controller.showTypingIndicator.value, isTrue);
      expect(otherController.showTypingIndicator.value, isTrue);
      SocketService().closeSocket();
      expect(controller.showTypingIndicator.value, isFalse);
      expect(otherController.showTypingIndicator.value, isFalse);
    } finally {
      otherController.messageListGate.dispose();
      otherController.focusNode.dispose();
      otherController.subjectFocusNode.dispose();
      otherController.scrollController.dispose();
      otherController.emojiScrollController.dispose();
    }
  });
  test('a failed mapping does not poison subsequent typing events', () async {
    final failed = event(true);
    final expectation = expectLater(failed, throwsStateError);
    store.pending[0].completeError(StateError('lookup failed'));
    await expectation;
    final start = event(true);
    store.pending[1].complete(chat);
    await start;
    expect(controller.showTypingIndicator.value, isTrue);
  });
  // No protocol refresh/lease guarantee: a continuous start must not time out.
  testWidgets('continuous typing is not cut off by an arbitrary expiry', (tester) async {
    final start = event(true);
    store.pending[0].complete(chat);
    await tester.pump();
    await start;
    expect(controller.showTypingIndicator.value, isTrue);
    await tester.pump(const Duration(hours: 1));
    expect(controller.showTypingIndicator.value, isTrue);
  });
}
