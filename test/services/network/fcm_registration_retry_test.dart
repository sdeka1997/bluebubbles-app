import 'dart:io';
import 'dart:typed_data';

import 'package:bluebubbles/database/global/settings.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/network/api/fcm_api.dart';
import 'package:bluebubbles/services/network/http_service.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

class _RegistrationTransport implements HttpClientAdapter {
  _RegistrationTransport(this.replies);

  final List<Object> replies;
  final requests = <RequestOptions>[];
  void Function()? onFailure;

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? stream, Future<void>? cancelFuture) async {
    requests.add(options);
    final reply = replies[requests.length - 1];
    if (reply is int) {
      return ResponseBody.fromString(
        '{"error":{"type":"timeout"}}',
        reply,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    onFailure?.call();
    if (reply == 'timeout') {
      throw DioException.receiveTimeout(timeout: const Duration(milliseconds: 1), requestOptions: options);
    }
    throw const HttpException('Software caused connection abort');
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  late HttpService http;
  late Settings settings;

  setUp(() {
    settings = Settings()
      ..guidAuthKey.value = 'test-guid'
      ..serverAddress.value = 'https://test.invalid';
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = settings);
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
    http = HttpService()..dio = Dio();
    http.dio.interceptors.add(ApiInterceptor());
    http.fcm = FcmApi(http);
    GetIt.I.registerSingleton<HttpService>(http);
  });

  tearDown(() async {
    http.dio.close(force: true);
    await GetIt.I.reset();
  });

  for (final transportError in ['timeout', 'abort']) {
    test('a no-response $transportError retries the same registration', () async {
      final transport = _RegistrationTransport([transportError, 200]);
      http.dio.httpClientAdapter = transport;

      expect((await http.fcm.addDevice('test-device', 'test-identifier')).statusCode, 200);
      expect(transport.requests, hasLength(2));
      for (final request in transport.requests) {
        expect(request.method, 'POST');
        expect(request.uri, Uri.parse('https://test.invalid/api/v1/fcm/device?guid=test-guid'));
        expect(request.data, {'name': 'test-device', 'identifier': 'test-identifier'});
      }
    });
  }

  for (final status in [401, 500]) {
    test('HTTP $status is reported without replay even with a timeout-shaped body', () async {
      final transport = _RegistrationTransport([status]);
      http.dio.httpClientAdapter = transport;
      await expectLater(
        http.fcm.addDevice('test-device', 'test-identifier'),
        throwsA(
          predicate<Object>((error) {
            return error is FcmRegistrationFailure && error.toString() == 'server returned HTTP $status';
          }),
        ),
      );
      expect(transport.requests, hasLength(1));
    });
  }

  for (final steps in <List<Object>>[
    [502, 'abort'],
    ['abort', 502],
  ]) {
    test('Cloudflare $steps shares one retry budget', () async {
      final transport = _RegistrationTransport(steps);
      http.originOverride = 'https://test.trycloudflare.invalid';
      http.dio.httpClientAdapter = transport;
      await expectLater(http.fcm.addDevice('test-device', 'test-identifier'), throwsA(isA<FcmRegistrationFailure>()));
      expect(transport.requests, hasLength(2));
    });
  }

  test('an auth key change abandons the request without replay', () async {
    final transport = _RegistrationTransport(['abort'])..onFailure = () => settings.guidAuthKey.value = 'new-test-guid';
    http.dio.httpClientAdapter = transport;
    await expectLater(http.fcm.addDevice('test-device', 'test-identifier'), throwsA(isA<FcmRegistrationSuperseded>()));
    expect(transport.requests, hasLength(1));
  });

  for (final status in [401, 200]) {
    test('HTTP $status headers with a stalled body do not replay registration', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <String>[];
      server.listen((request) async {
        requests.add(request.method);
        await request.drain<void>();
        final response = request.response;
        response.statusCode = requests.length == 1 ? status : 200;
        response.headers.contentType = ContentType.json;
        if (requests.length == 1) {
          // Flush complete headers and one body chunk, but not the rest of the body.
          response.bufferOutput = false;
          response.contentLength = 100;
          response.write('{');
          await response.flush();
        } else {
          response.write('{"status":200}');
          await response.close();
        }
      });
      http.originOverride = 'http://127.0.0.1:${server.port}';
      http.dio.options.receiveTimeout = const Duration(milliseconds: 300);
      Object? failure;
      try {
        await http.fcm.addDevice('test-device', 'test-identifier').timeout(const Duration(seconds: 5));
      } catch (error) {
        failure = error;
      }
      expect(requests, ['POST'], reason: 'HTTP $status headers already arrived before the body stalled');
      expect(failure, isA<FcmRegistrationFailure>());
      expect(failure.toString(), contains('HTTP $status'));
    });
  }

  test('other API routes still receive a synthesized timeout envelope', () async {
    final transport = _RegistrationTransport(['timeout']);
    http.dio.httpClientAdapter = transport;
    final reply = await http.dio.get('https://test.invalid/api/v1/example');
    expect(reply.statusCode, 500);
    expect(reply.data['error']['type'], 'timeout');
    expect(transport.requests, hasLength(1));
  });
}
