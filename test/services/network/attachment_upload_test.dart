import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bluebubbles/services/network/api/attachment_api.dart';
import 'package:bluebubbles/services/network/api/base_api.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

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
      jsonEncode({
        'status': 200,
        'data': {'path': 'upload-id/server-photo.jpg'},
      }),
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
  test('multipart attachment upload uses the existing protected upload contract', () async {
    final adapter = _Capture();
    final dio = Dio(BaseOptions(sendTimeout: const Duration(seconds: 30)))..httpClientAdapter = adapter;
    final file = File('${Directory.systemTemp.path}/multipart-upload-fixture.bin')..writeAsBytesSync([1, 2, 3]);
    addTearDown(() => file.deleteSync());

    final response = await AttachmentApi(_Api(dio)).upload(file.path, 'photo.jpg');

    expect(adapter.request!.path, 'http://server/api/v1/attachment/upload');
    final form = adapter.request!.data as FormData;
    expect(form.files, hasLength(1));
    expect(form.files.single.key, 'attachment');
    expect(form.files.single.value.filename, 'photo.jpg');
    expect(response.data['data']['path'], 'upload-id/server-photo.jpg');
  });
}
