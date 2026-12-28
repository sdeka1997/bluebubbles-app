import 'package:bluebubbles/app/layouts/chat_creator/chat_creator_controller.dart';
import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/app/layouts/conversation_view/mixins/messages_service_mixin.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart' hide EventDispatcher;
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

// The empty-message owner harness never asks for controller state. All service
// registration, callback binding, ownership and disposal code is production code.
class _Controller implements ConversationViewController {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Owner extends StatefulWidget {
  const _Owner({required super.key, required this.service, this.borrowed = false});
  final MessagesService service;
  final bool borrowed;
  @override
  State<_Owner> createState() => _OwnerState();
}

class _OwnerState extends State<_Owner> with MessagesServiceMixin {
  int updates = 0;
  @override
  void initState() {
    super.initState();
    initializeMessagesService(
      widget.service.chat,
      [],
      _Controller(),
      customService: widget.service,
      onNewMessage: (_) => updates++,
    );
  }

  @override
  void dispose() {
    disposeMessagesService(force: true, onlyDetach: widget.borrowed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox();
}

void main() {
  late MessagesService service;
  setUp(() {
    Get.testMode = true;
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
    service = registerMessagesSvc(MessagesService('SMS;-;owners'));
    service.init(Chat(guid: service.tag), (_) {}, (_, {String? oldGuid}) {}, (_) {}, (_) {}, []);
  });
  tearDown(() async {
    Get.reset();
    await GetIt.I.reset();
  });
  Widget app(List<Widget> views) => MaterialApp(home: Column(children: views));

  ChatCreatorController composer() {
    final result = ChatCreatorController();
    // This fixture exercises the real owner setter and onClose, without starting
    // contact/network initialization. Initialize the text field it normally creates.
    result.textController = MentionTextEditingController(text: '', focusNode: result.messageNode);
    result.messagesService = service;
    return result;
  }

  testWidgets('canceling a composer releases its service after the borrowed preview closes', (tester) async {
    final creator = composer();
    await tester.pumpWidget(app([_Owner(key: const ValueKey(1), service: service, borrowed: true)]));
    await tester.pumpWidget(app([]));
    expect(maybeFindMessagesSvc(service.tag), same(service));
    creator.onDelete();
    expect(maybeFindMessagesSvc(service.tag), isNull);
  });

  test('changing recipients releases only the previous service', () {
    final creator = composer();
    final replacement = registerMessagesSvc(MessagesService('SMS;-;next'));
    creator.messagesService = replacement;
    expect(maybeFindMessagesSvc(service.tag), isNull);
    expect(maybeFindMessagesSvc(replacement.tag), same(replacement));
    creator.onDelete();
    expect(maybeFindMessagesSvc(replacement.tag), isNull);
  });

  testWidgets('producer disposal and preview disposal preserve the transfer reservation until its receiver', (
    tester,
  ) async {
    final creator = composer();
    await tester.pumpWidget(app([_Owner(key: const ValueKey(1), service: service, borrowed: true)]));
    final cancel = service.prepareTransfer(creator);
    creator.onDelete();
    await tester.pumpWidget(app([]));
    expect(maybeFindMessagesSvc(service.tag), same(service));
    expect(service.owner, isNull);
    await tester.pumpWidget(app([_Owner(key: const ValueKey(2), service: service)]));
    cancel(); // A late error from an already-consumed reservation cannot close the receiver.
    expect(maybeFindMessagesSvc(service.tag), same(service));
    await tester.pumpWidget(const SizedBox());
    expect(maybeFindMessagesSvc(service.tag), isNull);
  });

  test('a failed navigation releases an unused transfer reservation', () {
    final creator = composer();
    final cancel = service.prepareTransfer(creator);
    creator.onDelete();
    expect(maybeFindMessagesSvc(service.tag), same(service));
    cancel();
    expect(maybeFindMessagesSvc(service.tag), isNull);
    cancel();
  });

  test('one composer ending cannot release a service still owned by another composer', () {
    final first = composer();
    final second = composer();
    first.onDelete();
    expect(maybeFindMessagesSvc(service.tag), same(service));
    second.onDelete();
    expect(maybeFindMessagesSvc(service.tag), isNull);
  });

  testWidgets('a closed composer cannot acquire a new service client from a late result', (tester) async {
    final creator = composer();
    creator.messagesService = null;
    final replacement = registerMessagesSvc(MessagesService(service.tag)..chat = Chat(guid: service.tag));
    creator.onDelete();
    creator.messagesService = replacement;
    expect(creator.messagesService, isNull);
    await tester.pumpWidget(app([_Owner(key: const ValueKey(2), service: replacement)]));
    await tester.pumpWidget(const SizedBox());
    expect(maybeFindMessagesSvc(replacement.tag), isNull);
  });

  testWidgets('closing a newer view restores the surviving owner and its callbacks', (tester) async {
    final first = GlobalKey<_OwnerState>();
    final second = GlobalKey<_OwnerState>();
    final a = _Owner(key: first, service: service);
    final b = _Owner(key: second, service: service);
    await tester.pumpWidget(app([a]));
    await tester.pumpWidget(app([a, b]));
    expect(service.owner, same(second.currentState));
    await tester.pumpWidget(app([a]));
    expect(maybeFindMessagesSvc(service.tag), same(service));
    expect(service.owner, same(first.currentState));
    service.newFunc(Message(guid: 'synthetic'));
    expect(first.currentState!.updates, 1);
    await tester.pumpWidget(const SizedBox());
    expect(maybeFindMessagesSvc(service.tag), isNull);
  });

  testWidgets('closing a superseded owner preserves the newer view then closes on its final release', (tester) async {
    final first = GlobalKey<_OwnerState>();
    final second = GlobalKey<_OwnerState>();
    final a = _Owner(key: first, service: service);
    final b = _Owner(key: second, service: service);
    await tester.pumpWidget(app([a, b]));
    await tester.pumpWidget(app([b]));
    expect(service.owner, same(second.currentState));
    expect(maybeFindMessagesSvc(service.tag), same(service));
    await tester.pumpWidget(const SizedBox());
    expect(maybeFindMessagesSvc(service.tag), isNull);
  });

  testWidgets('content reload preserves live view bindings and registry identity', (tester) async {
    final first = GlobalKey<_OwnerState>();
    final second = GlobalKey<_OwnerState>();
    final a = _Owner(key: first, service: service);
    final b = _Owner(key: second, service: service);
    await tester.pumpWidget(app([a, b]));
    service.reload();
    expect(maybeFindMessagesSvc(service.tag), same(service));
    expect(service.owner, same(second.currentState));
    await tester.pumpWidget(app([a]));
    expect(service.owner, same(first.currentState));
    service.newFunc(Message(guid: 'after-reload'));
    expect(first.currentState!.updates, 1);
    await tester.pumpWidget(const SizedBox());
    expect(maybeFindMessagesSvc(service.tag), isNull);
  });

  testWidgets('a borrowed composer detaches callbacks across the handoff gap without deleting its service', (
    tester,
  ) async {
    await tester.pumpWidget(app([_Owner(key: const ValueKey(1), service: service, borrowed: true)]));
    await tester.pumpWidget(app([]));
    expect(maybeFindMessagesSvc(service.tag), same(service));
    expect(service.owner, isNull);
    await tester.pumpWidget(app([_Owner(key: const ValueKey(2), service: service)]));
    expect(service.owner, isNotNull);
    await tester.pumpWidget(const SizedBox());
    expect(maybeFindMessagesSvc(service.tag), isNull);
  });

  testWidgets('a final borrower releases a service after its owning view left earlier', (tester) async {
    final a = _Owner(key: const ValueKey(1), service: service);
    final b = _Owner(key: const ValueKey(2), service: service, borrowed: true);
    await tester.pumpWidget(app([a, b]));
    await tester.pumpWidget(app([b]));
    expect(maybeFindMessagesSvc(service.tag), same(service));
    await tester.pumpWidget(const SizedBox());
    expect(maybeFindMessagesSvc(service.tag), isNull);
  });
}
