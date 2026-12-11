import 'dart:async';

import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/network/api/fcm_api.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:universal_io/io.dart';
import 'package:get_it/get_it.dart';

/// Get an instance of our [CloudMessagingService]
// ignore: non_constant_identifier_names
CloudMessagingService get FirebaseSvc => GetIt.I<CloudMessagingService>();

/// Manager for registering the client with the server FCM client (used for notifications)
///
/// This pertains to Android only, Desktop and Web only subscribe to the Firebase
/// Database using the `firebase_dart` package
class CloudMessagingService {
  String? token;

  Future<void>? _registration;

  bool get _registrationEnabled {
    final settings = SettingsSvc.settings;
    return settings.finishedSetup.value &&
        !settings.keepAppAlive.value &&
        (kIsDesktop || kIsWeb || settings.enableFcm.value);
  }

  /// Register this device with FCM, sharing the same result with concurrent callers.
  Future<void> registerDevice() async {
    if (!_registrationEnabled) return;
    await (_registration ??= _registerDevice().whenComplete(() => _registration = null));
  }

  Future<void> _registerDevice() async {
    final http = HttpSvc;
    final settings = SettingsSvc.settings;
    final address = settings.serverAddress.value;
    final authKey = settings.guidAuthKey.value;
    final apiRoot = http.apiRoot;
    final startingToken = token;

    bool isCurrent(String? expectedToken) =>
        _registrationEnabled &&
        identical(HttpSvc, http) &&
        settings.serverAddress.value == address &&
        settings.guidAuthKey.value == authKey &&
        http.apiRoot == apiRoot &&
        token == expectedToken;

    Future<void> postToken(String registrationToken) async {
      final name = (await getDeviceName()).trim();
      await http.fcm.addDevice(name, registrationToken.trim(), isCurrent: () => isCurrent(registrationToken));
      Logger.info('Device registration successful!', tag: 'FCM-Auth');
    }

    bool skipAuth = false;

    // Make sure FCM data is available
    if (SettingsSvc.fcmData.isNull) {
      Logger.warn("No FCM Auth data found. Skipping FCM authentication", tag: 'FCM-Auth');
      skipAuth = true;
    }

    // A cached native token avoids reauth, not the server's inactivity refresh.
    if (!isNullOrEmpty(startingToken)) {
      await postToken(startingToken!);
      skipAuth = true;
    }

    // Don't do anything if on web or desktop
    if (kIsWeb || kIsDesktop) {
      await getOrCreateUniqueId();
      Logger.debug("Platform ${kIsWeb ? "web" : Platform.operatingSystem} detected, not authing with FCM!",
          tag: 'FCM-Auth');
      skipAuth = true;
    }

    // Do not request a new token when the cached/platform path handled registration.
    if (skipAuth) {
      return;
    }

    String? result;

    try {
      // First, try to auth with FCM with the current data
      Logger.info('Authenticating with FCM', tag: 'FCM-Auth');
      result = await MethodChannelSvc.actions.firebaseAuth(fcmData: SettingsSvc.fcmData.toMap());
    } on PlatformException catch (ex) {
      if (!isCurrent(startingToken)) throw const FcmRegistrationSuperseded();
      // Don't try to re-auth if device is de-Googled
      if (ex.toString().contains("Google Play Services is not available")) return;
      Logger.error('Failed to perform initial FCM authentication!', tag: 'FCM-Auth');

      // If the first try fails, let's try again with new FCM data from the server
      Logger.info('Fetching FCM data from the server...', tag: 'FCM-Auth');
      if (!isCurrent(startingToken)) throw const FcmRegistrationSuperseded();
      final response = await http.fcm.getServiceAccount().catchError((err) {
        if (err is Response) {
          return err;
        } else {
          return Response(requestOptions: RequestOptions(), statusCode: 500);
        }
      });

      if (!isCurrent(startingToken)) throw const FcmRegistrationSuperseded();

      // If we get valid FCM data, redo the FCM auth, otherwise error out
      if (response.statusCode == 200 && response.data['data'] is Map<String, dynamic>) {
        Map<String, dynamic> fcmMeta = response.data['data'];
        Logger.info('Received FCM data from the server. Attempting to re-authenticate', tag: 'FCM-Auth');

        try {
          // Parse and save new FCM data, then retry auth with FCM
          FCMData fcmData = FCMData.fromMap(fcmMeta);
          await SettingsSvc.saveFCMData(fcmData);
          if (!isCurrent(startingToken)) throw const FcmRegistrationSuperseded();
          result = await MethodChannelSvc.actions.firebaseAuth(fcmData: fcmData.toMap());
        } on PlatformException {
          // A fallback can reject after a reconnect supersedes its settings.
          if (!isCurrent(startingToken)) throw const FcmRegistrationSuperseded();
          throw const FcmRegistrationFailure('Firebase authentication failed');
        }
      } else {
        Logger.error('Failed to register with FCM - API error ${response.statusCode}', tag: 'FCM-Auth');
        throw Exception("API Error ${response.statusCode}");
      }
    }

    if (!isCurrent(startingToken)) throw const FcmRegistrationSuperseded();

    // Make sure we got a valid response back from the FCM auth
    if (isNullOrEmpty(result)) {
      Logger.warn("Empty results, not registering device with the server.", tag: 'FCM-Auth');
      throw Exception(
          "Failed to get an FCM token from Firebase (empty result). This can happen if Firebase was "
          "already initialized with stale credentials in this app session. Try fully closing and "
          "reopening the app.");
    }

    token = result;
    await postToken(result!);
  }
}
