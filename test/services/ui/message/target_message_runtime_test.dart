import 'dart:convert';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:get_it/get_it.dart';
import 'package:flutter/material.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/ui/message/messages_service.dart';
import 'package:bluebubbles/utils/target_message_runtime.dart';
import 'package:flutter_test/flutter_test.dart';

class CountingThreads extends ChatMessages {
  int copies = 0;
  @override
  List<Message> threads(String guid, int part, {bool returnOriginator = true}) {
    copies++;
    return super.threads(guid, part, returnOriginator: returnOriginator);
  }
}

class DiagnosticService extends MessagesService {
  DiagnosticService() : super('private-chat');
  final CountingThreads _diagnosticStruct = CountingThreads();
  @override
  CountingThreads get struct => _diagnosticStruct;
}

void main() {
  test('diagnostic does not copy the existing thread bucket', () {
    final service = DiagnosticService()..chat = Chat(id: 7, guid: 'private-chat');
    final parent = Message(guid: 'target', isFromMe: true);
    service.struct.addThreadOriginator(parent);
    expect(targetMessageRuntime('target', service)['thread_parent_present'], 1);
    expect(service.struct.copies, 0);
    expect(service.messageStates, isEmpty);
  });
  test('thread-only parent is distinct from timeline and preserves send evidence', () {
    final service = MessagesService('private-chat')..chat = Chat(id: 7, guid: 'private-chat');
    final parent = Message(guid: 'target', text: 'PRIVATE', isFromMe: true, isSent: false);
    service.struct.addThreadOriginator(parent);
    service.messagesRef = [];
    final result = targetMessageRuntime('target', service);
    expect(result['thread_parent_present'], 1);
    expect(result['thread_parent_is_sent'], 0);
    expect(result['struct_contains'], 0);
    expect(result['view_contains'], 0);
    expect(service.struct.messages, isEmpty);
    expect(service.messageStates, isEmpty);
  });
  test('existing empty parts and cached size are not recomputed or repaired', () {
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    addTearDown(() => GetIt.I.unregister<SettingsService>());
    final service = MessagesService('private-chat')..chat = Chat(id: 7, guid: 'private-chat');
    final m = Message(guid: 'target', text: 'PRIVATE URL PASSWORD', isFromMe: true);
    final state = MessageState(m);
    service.messageStates['target'] = state;
    MessagesService.cachedBubbleSizes['target'] = const Size(12, 0);
    addTearDown(() => MessagesService.cachedBubbleSizes.clear());
    final result = targetMessageRuntime('target', service);
    expect(result['parts_count'], 0);
    expect(result['cached_height'], 0);
    expect(result['cached_text_length'], 20);
    expect(state.parts, isEmpty);
    state.parts.addAll(List.generate(40, (i) => MessagePart(part: i, text: 'PRIVATE')));
    final bounded = targetMessageRuntime('target', service);
    expect((bounded['parts'] as List), hasLength(16));
    expect(bounded['parts_count'], 40);
    expect(bounded['parts_truncated'], 1);
    expect(state.parts, hasLength(40));
    expect(jsonEncode(bounded), isNot(contains('PRIVATE')));
    expect(identical(state.message, m), isTrue);
    expect(jsonEncode(result), isNot(contains('PRIVATE')));
  });
  test('reads existing service list without creating message states', () {
    final service = MessagesService('private-chat')..chat = Chat(id: 7, guid: 'private-chat');
    final m = Message(guid: 'target', text: 'PRIVATE URL PASSWORD', isFromMe: true);
    service.struct.addMessages([m]);
    final result = targetMessageRuntime('target', service);
    expect(result['service_present'], 1);
    expect(result['selected_chat_ids'], [7]);
    expect(result['struct_contains'], 1);
    expect(result['state_present'], 0);
    expect(service.messageStates, isEmpty);
    expect(identical(service.struct.getMessage('target'), m), isTrue);
    expect(jsonEncode(result), isNot(contains('PRIVATE')));
    expect(targetMessageRuntime('target', null)['service_present'], 0);
  });
}
