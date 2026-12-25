import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bluebubbles/database/global/platform_file.dart';
import 'package:bluebubbles/database/global/settings.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/network/api/base_api.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

class _Capture implements HttpClientAdapter {
  RequestOptions? request;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    request = options;
    return ResponseBody.fromString(
      jsonEncode({'status': 200, 'data': {}}),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _Api implements BaseApi {
  _Api(this.dio);

  @override
  final Dio dio;
  @override
  String get origin => 'http://server';
  @override
  String get apiRoot => 'http://server/api/v1';
  @override
  Map<String, String> get headers => const {};
  @override
  Map<String, dynamic> buildQueryParams([Map<String, dynamic> params = const {}]) => params;
  @override
  Future<Response> runApiGuarded(Future<Response> Function() func, {bool checkOrigin = true}) => func();
  @override
  Future<Response> returnSuccessOrError(Response r) async => r;
}

void main() {
  test('private attachment form preserves explicit provisional-group lookup', () async {
    final settings = Settings()
      ..enablePrivateAPI.value = true
      ..privateAPIAttachmentSend.value = false;
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = settings);
    addTearDown(GetIt.I.reset);

    final adapter = _Capture();
    final dio = Dio(BaseOptions(sendTimeout: const Duration(seconds: 30)))..httpClientAdapter = adapter;
    final file = File('${Directory.systemTemp.path}/group5-lookup-fixture.txt')..writeAsStringSync('fixture');
    addTearDown(() => file.deleteSync());

    await MessageApi(_Api(dio)).sendAttachment(
      'new-group;-;fixture',
      'temp-fixture',
      PlatformFile(name: 'fixture.txt', path: file.path, size: file.lengthSync()),
      method: 'private-api',
      chatLookup: {
        'participants': ['alice@example.test', 'bob@example.test'],
        'service': 'iMessage',
        'createGroup': true,
      },
    );

    final fields = (adapter.request!.data as FormData).fields;
    expect(fields.any((field) => field.key == 'service' && field.value == 'iMessage'), isTrue);
    expect(fields.where((field) => field.key == 'participants').map((field) => field.value),
        ['alice@example.test', 'bob@example.test']);
    expect(fields.any((field) => field.key == 'createGroup' && field.value == 'true'), isTrue);
  });

  test('attachment form drops non-boolean group creation values', () async {
    final settings = Settings()
      ..enablePrivateAPI.value = true
      ..privateAPIAttachmentSend.value = true;
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = settings);
    addTearDown(GetIt.I.reset);

    final adapter = _Capture();
    final dio = Dio(BaseOptions(sendTimeout: const Duration(seconds: 30)))..httpClientAdapter = adapter;
    final file = File('${Directory.systemTemp.path}/group5-invalid-lookup-fixture.txt')..writeAsStringSync('fixture');
    addTearDown(() => file.deleteSync());

    await MessageApi(_Api(dio)).sendAttachment(
      'ordinary-chat',
      'temp-fixture',
      PlatformFile(name: 'fixture.txt', path: file.path, size: file.lengthSync()),
      method: 'private-api',
      chatLookup: {'createGroup': 'true'},
    );

    final fields = (adapter.request!.data as FormData).fields;
    expect(fields.where((field) => field.key == 'createGroup'), isEmpty);
  });
}
