import 'package:bluebubbles/helpers/network/network_error_handler.dart';
import 'package:bluebubbles/services/network/api/base_api.dart';
import 'package:dio/dio.dart';
import 'package:universal_io/io.dart';

/// Safe to display or log; never retains request/response data.
class FcmRegistrationFailure implements Exception {
  const FcmRegistrationFailure(this.reason);

  final String reason;

  @override
  String toString() => reason;
}

class FcmRegistrationSuperseded implements Exception {
  const FcmRegistrationSuperseded();

  @override
  String toString() => 'FCM registration settings changed';
}

class FcmApi {
  final BaseApi _svc;

  FcmApi(this._svc);

  static const registrationAttempt = 'fcmRegistrationAttempt';
  static const privateRequest = 'privateFcmRequest';
  static const _retryDelay = Duration(seconds: 1);

  /// Refresh the same device registration at most twice, even on a tunnel.
  Future<Response> addDevice(
    String name,
    String identifier, {
    CancelToken? cancelToken,
    bool Function()? isCurrent,
  }) async {
    final apiRoot = _svc.apiRoot;
    final params = _svc.buildQueryParams();
    final headers = Map<String, dynamic>.of(_svc.dio.options.headers);
    var attempts = 0;
    int? observedStatus;

    bool sameValues(Map<String, dynamic> before, Map<String, dynamic> now) =>
        before.length == now.length && before.entries.every((entry) => now[entry.key] == entry.value);

    void checkCurrent() {
      if (cancelToken?.isCancelled == true ||
          !(isCurrent?.call() ?? true) ||
          _svc.apiRoot != apiRoot ||
          !sameValues(params, _svc.buildQueryParams()) ||
          !sameValues(headers, _svc.dio.options.headers)) {
        throw const FcmRegistrationSuperseded();
      }
    }

    Future<Response> post() async {
      checkCurrent();
      observedStatus = null;
      final response = await _svc.dio.post(
        '$apiRoot/fcm/device',
        data: {'name': name, 'identifier': identifier},
        queryParameters: Map.of(params),
        options: Options(
          extra: {registrationAttempt: ++attempts},
          // Dio sees the status before consuming the body, but a body read/decode
          // failure can throw without an attached Response. Never replay that POST.
          validateStatus: (status) {
            observedStatus = status;
            return status == 200;
          },
          // Rejections need only the status, including the guard's tunnel 502.
          receiveDataWhenStatusError: false,
        ),
        cancelToken: cancelToken,
      );
      checkCurrent();
      return _svc.returnSuccessOrError(response);
    }

    try {
      try {
        // Reuse the existing trycloudflare 502 retry. It spends the same budget.
        return await _svc.runApiGuarded(post);
      } catch (error) {
        checkCurrent();
        if (attempts != 1 || observedStatus != null || !_isTransient(error)) rethrow;
        await Future<void>.delayed(_retryDelay);
        // This attempt deliberately bypasses the guard so a 502 here cannot replay it.
        return await post();
      }
    } on FcmRegistrationSuperseded {
      rethrow;
    } catch (error) {
      checkCurrent();
      final status = httpStatusCodeOf(error) ?? observedStatus;
      throw FcmRegistrationFailure(
        status == 200
            ? 'device registration response failed after HTTP 200'
            : status != null
            ? 'server returned HTTP $status'
            : _isTransient(error)
            ? 'server connection failed without a response'
            : 'device registration request failed',
      );
    }
  }

  static bool _isTransient(Object error) {
    if (SendTransportFailure.isNoResponseTransport(error)) return true;
    if (error is! DioException || error.response != null || error.type != DioExceptionType.unknown) return false;
    // Dart IO can surface a connection abort/early close as an HttpException,
    // which Dio maps to unknown. Do not retry other unknown errors or TLS failures.
    final cause = error.error;
    return cause is HttpException &&
        const {
          'Software caused connection abort',
          'Connection closed before full header was received',
        }.contains(cause.message);
  }

  /// Get the current FCM data from the server
  Future<Response> getServiceAccount({CancelToken? cancelToken}) async {
    return _svc.runApiGuarded(() async {
      final response = await _svc.dio.get(
        "${_svc.apiRoot}/fcm/client",
        options: Options(extra: {privateRequest: true}),
        queryParameters: _svc.buildQueryParams(),
        cancelToken: cancelToken,
      );
      return _svc.returnSuccessOrError(response);
    });
  }
}
