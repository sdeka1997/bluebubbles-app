import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

const _guid = 'fixture-message';
const _auth = 'fixture-auth';
const _legacy = '/api/v1/message/$_guid/edit';
const _confirmed = '/api/v1/message/$_guid/edit-with-mentions-v1';
const _capability = '/api/v1/message/edit-with-mentions-v1/capability';
const _redirectTarget = '/api/v1/message/redirect-target/edit';
const _text = '👋 李 @plain 李';
const _compat = 'Edited to "$_text"';
const _ranges = [
  {'location': 3, 'length': 1, 'mention': 'first@example.test'},
  {'location': 12, 'length': 1, 'mention': 'second@example.test'},
];

Future<Response<dynamic>> _edit(HttpService http, {required bool confirmed}) => http.message.edit(
  _guid,
  _text,
  _compat,
  partIndex: 4,
  editRuns: confirmed
      ? [
          Run(range: [0, 3], attributes: Attributes(messagePart: 4)),
          Run(range: [3, 1], attributes: Attributes(mention: 'first@example.test')),
          Run(range: [4, 8], attributes: Attributes(messagePart: 4)),
          Run(range: [12, 1], attributes: Attributes(mention: 'second@example.test')),
        ]
      : [Run(range: [0, _text.length], attributes: Attributes(messagePart: 4))],
).timeout(const Duration(seconds: 5));

HttpService _service(String origin, HttpClientAdapter adapter) {
  final dio = Dio(BaseOptions(connectTimeout: const Duration(seconds: 2)))
    ..httpClientAdapter = adapter
    ..interceptors.add(ApiInterceptor());
  final http = HttpService()..originOverride = origin;
  http.dio = dio;
  http.message = MessageApi(http);
  GetIt.I.registerSingleton<HttpService>(http, dispose: (service) => service.dio.close(force: true));
  return http;
}

class _Loopback {
  _Loopback(this.server);

  final HttpServer server;
  final calls = <({String method, Uri uri, Object? body})>[];

  static Future<_Loopback> start({int? status = 200, Object? capabilityVersion = 1}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final fixture = _Loopback(server);
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      fixture.calls.add((method: request.method, uri: request.uri, body: body.isEmpty ? null : jsonDecode(body)));
      if (request.uri.path != _redirectTarget && status == null) {
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.destroy();
        return;
      }
      final response = request.response;
      final code = request.uri.path == _redirectTarget ? 200 : status!;
      response.statusCode = code;
      if (code == 307 || code == 303) response.headers.set(HttpHeaders.locationHeader, _redirectTarget);
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode({
        'status': code,
        if (request.uri.path == _capability) 'data': {'editMentionsVersion': capabilityVersion},
      }));
      await response.close();
    });
    return fixture;
  }

  HttpService connect() => _service(
    'http://127.0.0.1:${server.port}',
    IOHttpClientAdapter(createHttpClient: () => HttpClient()..findProxy = (_) => 'DIRECT'),
  );
}

class _RetryAdapter implements HttpClientAdapter {
  final calls = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (requestStream != null) await requestStream.drain<void>();
    calls.add(options);
    final status = calls.length == 1 ? 502 : 200;
    return ResponseBody.fromString(
      jsonEncode({'status': status}),
      status,
      headers: {Headers.contentTypeHeader: [Headers.jsonContentType]},
    );
  }

  @override
  void close({bool force = false}) {}
}

Matcher _status(int code) => isA<Response<dynamic>>().having((r) => r.statusCode, 'status', code);

void _expectOnWire(_Loopback fixture, {required bool confirmed}) {
  expect(fixture.calls.map((c) => c.uri.path).toList(), [confirmed ? _confirmed : _legacy]);
  final call = fixture.calls.single;
  expect(call.method, 'POST');
  expect(call.uri.queryParameters, {'guid': _auth});
  expect(call.body, {
    'editedMessage': _text,
    'backwardsCompatibilityMessage': _compat,
    'partIndex': 4,
    if (confirmed) 'mentionRanges': _ranges,
  });
}

void main() {
  setUp(() {
    final settings = Settings()..guidAuthKey.value = _auth;
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = settings);
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger(), dispose: (logger) => logger.logStream.close());
  });
  tearDown(() => GetIt.I.reset());

  for (final (label, status, version, supported) in <(String, int?, Object?, bool)>[
    ('v1', 200, 1, true),
    ('disabled', 200, 0, false),
    ('string', 200, '1', false),
    ('double', 200, 1.0, false),
    ('missing version', 200, null, false),
    ('redirect', 303, 1, false),
    ('old server', 404, 1, false),
    ('proxy error', 502, 1, false),
    ('disconnect', null, 1, false),
  ]) {
    test('capability probe uses one authenticated GET: $label', () async {
      final fixture = await _Loopback.start(status: status, capabilityVersion: version);
      final admission = await fixture.connect().message.probeMentionEditCapability();
      expect(admission?.isCurrent, supported ? isTrue : isNull);
      final call = fixture.calls.single;
      expect(call.method, 'GET');
      expect(call.uri.path, _capability);
      expect(call.uri.queryParameters, {'guid': _auth});
      expect(call.body, isNull);
    });
  }

  test('ordinary edit keeps the legacy JSON, query and receive timeout', () async {
    final fixture = await _Loopback.start();
    final response = await _edit(fixture.connect(), confirmed: false);
    expect(response.statusCode, 200);
    expect(response.requestOptions.receiveTimeout, MessageApi.awaitsIMessageTimeout);
    _expectOnWire(fixture, confirmed: false);
  });

  test('confirmed edit posts only part-relative UTF-16 mention ranges', () async {
    final fixture = await _Loopback.start();
    final response = await _edit(fixture.connect(), confirmed: true);
    expect(response.statusCode, 200);
    expect(response.requestOptions.followRedirects, isFalse);
    _expectOnWire(fixture, confirmed: true);
  });

  // Dart's HTTP client may decline POST/307 even with followRedirects enabled.
  // POST/303 also exercises a redirect it *will* follow (as GET) by default.
  test('ordinary POST follows 303 on the same loopback transport (positive control)', () async {
    final fixture = await _Loopback.start(status: 303);
    expect((await _edit(fixture.connect(), confirmed: false)).statusCode, 200);
    expect(fixture.calls.map((c) => (c.method, c.uri.path)).toList(), [
      ('POST', _legacy),
      ('GET', _redirectTarget),
    ]);
  });

  for (final status in [307, 303, 404, 502]) {
    test('confirmed edit surfaces $status without redirect, fallback or duplicate', () async {
      final fixture = await _Loopback.start(status: status);
      await expectLater(_edit(fixture.connect(), confirmed: true), throwsA(_status(status)));
      _expectOnWire(fixture, confirmed: true);
    });
  }

  test('confirmed edit does not resubmit after the peer receives the POST and disconnects', () async {
    final fixture = await _Loopback.start(status: null);
    await expectLater(
      _edit(fixture.connect(), confirmed: true),
      throwsA(isA<DioException>().having((e) => e.response, 'HTTP response', isNull)),
    );
    _expectOnWire(fixture, confirmed: true);
  });

  for (final confirmed in [false, true]) {
    test('Cloudflare guard: ${confirmed ? 'confirmed fails once' : 'ordinary retries then succeeds'}', () async {
      final adapter = _RetryAdapter();
      // Entirely adapter-only: the fake tunnel host is never resolved or visited.
      final http = _service('https://fixture.trycloudflare.test', adapter);
      if (confirmed) {
        await expectLater(_edit(http, confirmed: true), throwsA(_status(502)));
        expect(adapter.calls.map((c) => c.uri.path).toList(), [_confirmed]);
      } else {
        expect((await _edit(http, confirmed: false)).statusCode, 200);
        expect(adapter.calls.map((c) => c.uri.path).toList(), [_legacy, _legacy]);
      }
    });
  }
}
