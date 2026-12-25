import 'dart:async';
import 'dart:math';

import 'package:bluebubbles/app/layouts/settings/pages/advanced/private_api_panel.dart';
import 'package:bluebubbles/app/layouts/settings/settings_page.dart';
import 'package:bluebubbles/app/wrappers/scrollbar_wrapper.dart';
import 'package:bluebubbles/app/wrappers/theme_switcher.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/interfaces/app_interface.dart';
import 'package:bluebubbles/services/backend/interfaces/server_interface.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_displaymode/flutter_displaymode.dart';
import 'package:get/get.dart';
import 'package:github/github.dart' hide Source;
import 'package:in_app_update/in_app_update.dart' as play;
import 'package:local_auth/local_auth.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' show basename, join;
import 'package:permission_handler/permission_handler.dart' as ph;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:store_checker/store_checker.dart';
import 'package:bluebubbles/models/models.dart' show ServerDetails, AppUpdateInfo, ServerUpdateInfo;
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:dio/dio.dart';
import 'package:universal_io/io.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:version/version.dart';
import 'package:get_it/get_it.dart';

// ignore: non_constant_identifier_names
SettingsService get SettingsSvc => GetIt.I<SettingsService>();

class SettingsService {
  late Settings settings;
  late FCMData fcmData;
  bool _canAuthenticate = false;
  bool _showingPapiPopup = false;
  Completer<void> initCompleted = Completer<void>();

  /// The release the chat list's banner offers, or null when the app is up to date.
  final Rxn<AppUpdateInfo> availableUpdate = Rxn<AppUpdateInfo>();

  /// Set when the banner is swiped away, until the app next comes to the foreground.
  final RxBool updateBannerDismissed = false.obs;

  /// From 0 to 1 while the update downloads, otherwise null.
  final Rxn<double> updateProgress = Rxn<double>();
  final RxBool updateFailed = false.obs;

  /// Cached server details. Populated from [PrefsSvc] on startup and refreshed
  /// in the background via [refreshServerDetails]. Access via the [serverDetails]
  /// getter; use [_serverDetails] within this class for reactive ([Obx]) access.
  final Rx<ServerDetails> _serverDetails = const ServerDetails.empty().obs;

  bool get canAuthenticate =>
      _canAuthenticate && (Platform.isWindows || (FilesystemSvc.androidInfo?.version.sdkInt ?? 0) > 28);

  Future<void> init({bool headless = false}) async {
    settings = Settings.getSettings();
    // Populate server details from prefs so sync getters are usable immediately.
    _serverDetails.value = ServerDetails(
      macOSVersion: PrefsSvc.server.getMacOSVersion() ?? 11,
      macOSMinorVersion: PrefsSvc.server.getMacOSMinorVersion() ?? 0,
      serverVersion: PrefsSvc.server.getServerVersion() ?? "0.0.0",
      serverVersionCode: PrefsSvc.server.getServerVersionCode() ?? 0,
    );

    if (!headless && !kIsWeb && !kIsDesktop) {
      // Parallelize independent operations
      try {
        await Future.wait([
          LocalAuthentication().isDeviceSupported().then((value) => _canAuthenticate = value),
          settings.getDisplayMode().then((mode) {
            if (mode != DisplayMode.auto) {
              FlutterDisplayMode.setPreferredMode(mode);
            }
          }),
        ]);
      } catch (e, s) {
        Logger.warn("Failed to apply display mode or biometric check at startup",
            error: e, trace: s, tag: 'SettingsService');
      }
      // system appearance
      if (settings.immersiveMode.value) {
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      }
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeRight,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.portraitUp,
        if (settings.allowUpsideDownRotation.value) DeviceOrientation.portraitDown,
      ]);
    }
    // launch at startup - defer this so it doesn't block startup
    if (kIsDesktop) {
      Future.microtask(() async {
        if (Platform.isWindows) {
          try {
            _canAuthenticate = await LocalAuthentication().isDeviceSupported();
          } catch (_) {}
        }
        settings.launchAtStartup.value =
            await setupLaunchAtStartup(settings.launchAtStartup.value, settings.launchAtStartupMinimized.value);
      });
    }

    initCompleted.complete();
  }

  /// Returns true if LaunchAtStartup is enabled and false if it is disabled
  Future<bool> setupLaunchAtStartup(bool launchAtStartup, bool minimized) async {
    // Can't use fs here because it hasn't been initialized yet
    LaunchAtStartup.setup((await PackageInfo.fromPlatform()).appName, minimized);
    try {
      if (launchAtStartup) {
        return await LaunchAtStartup.enable();
      }
      await LaunchAtStartup.disable();
    } catch (e, s) {
      Logger.error('Failed to set launch at startup', error: e, trace: s, tag: 'SettingsService');
    }
    return false;
  }

  void loadFcmData() {
    fcmData = FCMData.getFCM();
  }

  Future<void> updateDisplayMode() async {
    if (!kIsWeb && !kIsDesktop) {
      try {
        final mode = await settings.getDisplayMode();
        FlutterDisplayMode.setPreferredMode(mode);
      } catch (e, s) {
        Logger.warn("Failed to update display mode", error: e, trace: s, tag: 'SettingsService');
      }
    }
  }

  Future<void> saveFCMData(FCMData data) async {
    fcmData = data;
    await fcmData.save(wait: true);
  }

  Future<Map<String, dynamic>> getServerDetailsDict() async {
    final response = await HttpSvc.server.info();
    if (response.statusCode == 200) {
      final List<String> toSave = [];
      if (settings.iCloudAccount.isEmpty && response.data['data']['detected_icloud'] is String) {
        settings.iCloudAccount.value = response.data['data']['detected_icloud'];
        toSave.add('iCloudAccount');
      }

      if (response.data['data']['private_api'] is bool) {
        settings.serverPrivateAPI.value = response.data['data']['private_api'];
        toSave.add('serverPrivateAPI');
      }

      final version = int.tryParse(response.data['data']['os_version'].split(".")[0]);
      final minorVersion = int.tryParse(response.data['data']['os_version'].split(".")[1]);
      final serverVersion = response.data['data']['server_version'];
      final code = Version.parse(serverVersion ?? "0.0.0");
      final versionCode = code.major * 100 + code.minor * 21 + code.patch;
      await PrefsSvc.server.setServerDetails(
        macOSVersion: version,
        macOSMinorVersion: minorVersion,
        serverVersion: serverVersion,
        serverVersionCode: versionCode,
      );

      if (toSave.isNotEmpty) {
        await settings.saveManyAsync(toSave);
      }

      return {
        'macOSVersion': version ?? 11,
        'macOSMinorVersion': minorVersion ?? 0,
        'serverVersion': serverVersion ?? "0.0.0",
        'serverVersionCode': versionCode,
      };
    }

    return {
      'macOSVersion': 11,
      'macOSMinorVersion': 0,
      'serverVersion': "0.0.0",
      'serverVersionCode': 0,
    };
  }

  /// Fetches server details via HTTP (main isolate), updates [serverDetails],
  /// and persists values to [PrefsSvc]. Also handles [iCloudAccount] and
  /// [serverPrivateAPI] side effects.
  /// Used during the first-time setup flow.
  Future<ServerDetails> fetchServerDetails() async {
    final detailsDict = await getServerDetailsDict();
    final details = ServerDetails(
      macOSVersion: detailsDict['macOSVersion'] as int,
      macOSMinorVersion: detailsDict['macOSMinorVersion'] as int,
      serverVersion: detailsDict['serverVersion'] as String,
      serverVersionCode: detailsDict['serverVersionCode'] as int,
    );
    _serverDetails.value = details;
    return details;
  }

  /// Offers to turn on Private API features, once, when the server has them set up but the client doesn't.
  ///
  /// Called from the conversation list rather than during setup, because the popup needs a finished setup
  /// and a conversation list to navigate back from.
  Future<void> showPrivateApiTipIfNeeded() async {
    if (!settings.finishedSetup.value ||
        settings.enablePrivateAPI.value ||
        settings.serverPrivateAPI.value != true ||
        PrefsSvc.server.hasSeenPrivateApiEnableTip() ||
        _showingPapiPopup) {
      return;
    }
    await _showPapiPopup();
  }

  /// Refreshes [serverDetails] in the background via [ServerInterface]
  /// (routes through the GlobalIsolate on all platforms). Updates [serverDetails]
  /// and persists the new values to [PrefsSvc]. Safe to call fire-and-forget.
  Future<void> refreshServerDetails() async {
    try {
      final details = await ServerInterface.getServerDetails();
      _serverDetails.value = details;

      await PrefsSvc.server.setServerDetails(
        macOSVersion: details.macOSVersion,
        macOSMinorVersion: details.macOSMinorVersion,
        serverVersion: details.serverVersion,
        serverVersionCode: details.serverVersionCode,
      );
    } catch (e, s) {
      Logger.warn("Failed to refresh server details", error: e, trace: s, tag: 'SettingsService');
    }
  }

  /// Returns the current cached [ServerDetails].
  ServerDetails getServerDetails() => _serverDetails.value;

  Future<void> _showPapiPopup() async {
    final ScrollController controller = ScrollController();
    if (_showingPapiPopup) Navigator.of(Get.context!).pop();
    _showingPapiPopup = true;
    await showBBDialog(
      context: Get.context!,
      barrierDismissible: false,
      title: "Private API Features",
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: min(Get.context!.height / 3, Get.context!.height - 300)),
            child: ScrollbarWrapper(
              controller: controller,
              showScrollbar: true,
              child: SingleChildScrollView(
                controller: controller,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text("You've enabled Private API Features on your server!"),
                    const SizedBox(height: 10),
                    const Text("Private API features give you the ability to:"),
                    const Text(" - Send & Receive typing indicators"),
                    const Text(" - Send tapbacks, effects, and mentions"),
                    const Text(" - Send messages with subject lines"),
                    if (_serverDetails.value.isMinBigSur) const Text(" - Send replies"),
                    if (_serverDetails.value.isMinVentura) const Text(" - Edit & Unsend messages"),
                    const SizedBox(height: 10),
                    const Text(" - Mark chats read on the Mac server"),
                    if (_serverDetails.value.isMinVentura) const Text(" - Mark chats as unread on the Mac server"),
                    const SizedBox(height: 10),
                    const Text(" - Rename group chats"),
                    const Text(" - Add & remove people from group chats"),
                    if (_serverDetails.value.isMinBigSur) const Text(" - Change the group chat photo"),
                    if (_serverDetails.value.isMinBigSur) const SizedBox(height: 10),
                    if (_serverDetails.value.isMinMonterey) const Text(" - View Focus statuses"),
                    if (_serverDetails.value.isMinBigSur) const Text(" - Use Find My Friends"),
                    if (_serverDetails.value.isMinBigSur) const Text(" - Be notified of incoming FaceTime calls"),
                    if (_serverDetails.value.isMinVentura) const Text(" - Answer FaceTime calls (experimental)"),
                    const SizedBox(height: 10),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 20),
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Align(
                alignment: Alignment.center,
                child: ElevatedButton(
                  onPressed: () async {
                    await PrefsSvc.server.markPrivateApiEnableTipShown();
                    if (Get.context == null) return;
                    Navigator.of(Get.context!, rootNavigator: true).pop();
                    NavigationSvc.closeSettings(Get.context!);
                    NavigationSvc.closeAllConversationView(Get.context!);
                    await ChatsSvc.setAllInactive();
                    await Navigator.of(Get.context!).push(
                      ThemeSwitcher.buildPageRoute(
                        builder: (BuildContext context) {
                          return SettingsPage(
                            initialPage: PrivateAPIPanel(
                              enablePrivateAPIonInit: true,
                            ),
                          );
                        },
                      ),
                    );
                  },
                  child: const Padding(
                    padding: EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      "Enable Private API Features",
                      textScaler: TextScaler.linear(1.2),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.center,
                child: TextButton(
                  onPressed: () async {
                    await PrefsSvc.server.markPrivateApiEnableTipShown();
                    if (Get.context == null) return;
                    Navigator.of(Get.context!, rootNavigator: true).pop();
                  },
                  child: const Text("Don't ask again"),
                ),
              )
            ],
          ),
        ],
      ),
    );
    _showingPapiPopup = false;
  }

  /// Returns the current cached [ServerDetails].
  ServerDetails get serverDetails => _serverDetails.value;

  bool get canSendAttachmentsTogether =>
      serverDetails.supportsMultiAttachmentSend &&
      settings.enablePrivateAPI.value &&
      settings.privateAPIAttachmentSend.value;

  /// Group chats can be created on macOS <= Catalina or
  /// if the Private API is enabled, and the server supports it (v1.8.0).
  bool canCreateGroupChat() {
    return canCreateGroupChatSync();
  }

  /// Group chats can be created on macOS <= Catalina or
  /// if the Private API is enabled, and the server supports it (v1.8.0).
  bool canCreateGroupChatSync() {
    bool papiEnabled = settings.enablePrivateAPI.value;
    return (_serverDetails.value.supportsCreateGroupChat && papiEnabled) || !_serverDetails.value.isMinBigSur;
  }

  Future<Map<String, dynamic>> getServerUpdateDict() async {
    final response = await HttpSvc.server.checkUpdate();
    if (response.statusCode == 200) {
      bool available = response.data['data']['available'] ?? false;
      Map<String, dynamic> metadata = response.data['data']['metadata'] ?? {};

      return {
        'available': available,
        'metadata': metadata,
      };
    }

    return {
      'available': false,
      'metadata': <String, dynamic>{},
    };
  }

  Future<ServerUpdateInfo> checkForServerUpdate() async {
    final updateDict = await getServerUpdateDict();
    final metadata = updateDict['metadata'] as Map<String, dynamic>;

    return ServerUpdateInfo(
      available: updateDict['available'] as bool,
      version: metadata['version'] as String?,
      releaseDate: metadata['release_date'] as String?,
      releaseName: metadata['release_name'] as String?,
    );
  }

  Future<void> checkServerUpdate() async {
    late ServerUpdateInfo updateInfo;
    if (Platform.isAndroid) {
      updateInfo = await ServerInterface.checkForServerUpdate();
    } else {
      updateInfo = await checkForServerUpdate();
    }

    if (!updateInfo.available ||
        (updateInfo.version != null && PrefsSvc.server.getServerUpdateCheckVersion() == updateInfo.version)) {
      return;
    }

    showBBDialog(
      context: Get.context!,
      title: "Server Update Check",
      content: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const SizedBox(height: 15.0),
          Text(updateInfo.available ? "Updates available:" : "Your server is up-to-date!"),
          const SizedBox(height: 15.0),
          if (updateInfo.version != null)
            Text(
              "Version: ${updateInfo.version ?? "Unknown"}\nRelease Date: ${updateInfo.releaseDate ?? "Unknown"}\nRelease Name: ${updateInfo.releaseName ?? "Unknown"}\n\nWarning: Installing the update will briefly disconnect you.",
            )
        ],
      ),
      actions: [
        BBDialogAction(
          text: "OK",
          onPressed: () async {
            if (updateInfo.version != null) {
              await PrefsSvc.server.setServerUpdateCheckVersion(updateInfo.version!);
            }
            Navigator.of(Get.context!, rootNavigator: true).pop();
          },
        ),
        BBDialogAction(
          text: "Install",
          isDefault: true,
          onPressed: () async {
            if (updateInfo.version != null) {
              await PrefsSvc.server.setServerUpdateCheckVersion(updateInfo.version!);
            }
            HttpSvc.server.installUpdate();
            Navigator.of(Get.context!, rootNavigator: true).pop();
          },
        ),
      ],
    );
  }

  Future<Map<String, dynamic>> getAppUpdateDict() async {
    // Play installs update through Play (checkClientUpdate); any other install checks our releases.
    bool available = false;

    final github = GitHub();
    Release? release;
    await for (final element in github.repositories.listReleases(updateRepository)) {
      if (!(element.isDraft ?? false) &&
          !(element.isPrerelease ?? false) &&
          element.tagName != null &&
          ReleaseTag.parse(element.tagName!).isFor(desktop: kIsDesktop)) {
        release = element;
        break;
      }
    }
    if (release == null) {
      return {
        'available': false,
        'latestRelease': Release(),
        'isDesktopRelease': false,
        'parsedVersion': {'version': '', 'code': '', 'build': ''},
      };
    }
    final tag = ReleaseTag.parse(release.tagName!);
    final version = tag.version;
    final code = '${tag.code ?? ''}';
    final isDesktopRelease = tag.platform == 'desktop';

    String buildNumber = "";
    if (Platform.isAndroid) {
      // Android's version code, the number it compares when installing over the app.
      buildNumber = FilesystemSvc.packageInfo.buildNumber;
      available = offersAndroidUpdate(tag, installedCode: int.tryParse(buildNumber) ?? 0);
    } else {
      final latestRelease = Version(
        int.parse(version.split(".")[0]),
        int.parse(version.split(".")[1]),
        int.parse(version.split(".")[2]),
      );
      final current = Version(
        int.parse(FilesystemSvc.packageInfo.version.split(".")[0]),
        int.parse(FilesystemSvc.packageInfo.version.split(".")[1]),
        int.parse(FilesystemSvc.packageInfo.version.split(".")[2]),
      );
      if (current.compareTo(latestRelease) < 0 && await _isReleaseInStore(latestRelease)) {
        available = true;
      }
    }

    return {
      'available': available,
      'latestRelease': release,
      'isDesktopRelease': isDesktopRelease,
      'parsedVersion': {
        'version': version,
        'code': code,
        'build': buildNumber,
      }
    };
  }

  /// Store listings lag behind GitHub releases, so only report an update once the install's store has it.
  Future<bool> _isReleaseInStore(Version release) async {
    if (!isStoreMsix && !isSnap && !isFlatpak) return true;
    try {
      final dio = Dio();
      String? storeVersion;
      if (isStoreMsix) {
        final res = await dio.get(
            "https://displaycatalog.mp.microsoft.com/v7.0/products?bigIds=9P3XF8KJ0LSM&market=US&languages=en-US");
        final skus = res.data['Products'][0]['DisplaySkuAvailabilities'] as List;
        final name = skus.first['Sku']['Properties']['Packages'][0]['PackageFullName'] as String;
        storeVersion = name.split('_')[1];
      } else if (isSnap) {
        final res = await dio.get("https://api.snapcraft.io/v2/snaps/info/bluebubbles?fields=version",
            options: Options(headers: {'Snap-Device-Series': '16'}));
        storeVersion = (res.data['channel-map'] as List)
            .firstWhere((e) => e['channel']['name'] == 'stable')['version'] as String;
      } else {
        final res = await dio.get("https://flathub.org/api/v2/appstream/app.bluebubbles.BlueBubbles");
        storeVersion = res.data['releases'][0]['version'] as String;
      }
      final parts = storeVersion.split('.').map(int.parse).toList();
      return Version(parts[0], parts[1], parts[2]) >= release;
    } catch (e, s) {
      Logger.warn("Failed to check store version", error: e, trace: s);
      return false;
    }
  }

  /// Play installs can't use GitHub releases, so let Play download the update in the background instead.
  Future<void> _checkPlayUpdate() async {
    try {
      final info = await play.InAppUpdate.checkForUpdate();
      final code = info.availableVersionCode?.toString();
      if (info.updateAvailability != play.UpdateAvailability.updateAvailable ||
          !info.flexibleUpdateAllowed ||
          code == null ||
          PrefsSvc.server.getClientUpdateCheckCode() == code) {
        return;
      }
      // Only prompt once per version.
      await PrefsSvc.server.setClientUpdateCheckCode(code);
      if (await play.InAppUpdate.startFlexibleUpdate() != play.AppUpdateResult.success) return;
      showSnackbar(
        "Update Downloaded",
        "Restart BubbleBeam to finish updating",
        durationMs: 10000,
        actionLabel: "Restart",
        onAction: () => play.InAppUpdate.completeFlexibleUpdate(),
      );
    } catch (e, s) {
      Logger.warn("Failed to check Play Store for updates", error: e, trace: s);
    }
  }

  Future<AppUpdateInfo> checkForUpdate() async {
    final updateDict = await getAppUpdateDict();
    return AppUpdateInfo(
      available: updateDict['available'] as bool,
      latestRelease: updateDict['latestRelease'] as Release,
      isDesktopRelease: updateDict['isDesktopRelease'] as bool,
      version: (updateDict['parsedVersion'] as Map<String, String>)['version']!,
      code: (updateDict['parsedVersion'] as Map<String, String>)['code']!,
      buildNumber: (updateDict['parsedVersion'] as Map<String, String>)['build']!,
    );
  }

  Future<void> checkClientUpdate() async {
    if (Platform.isAndroid && await StoreChecker.getSource == Source.IS_INSTALLED_FROM_PLAY_STORE) {
      return _checkPlayUpdate();
    }
    late AppUpdateInfo updateInfo;
    if (Platform.isAndroid) {
      updateInfo = await AppInterface.checkForUpdate();
    } else {
      updateInfo = await checkForUpdate();
    }
    if (Platform.isAndroid) await cleanupDownloadedUpdates();
    availableUpdate.value = updateInfo.available ? updateInfo : null;
  }

  /// Brings back a banner that was swiped away; called whenever the app returns to the foreground.
  void showUpdateBannerAgain() => updateBannerDismissed.value = false;

  /// Downloads the update and hands it to Android's installer. Android asks once for permission to
  /// install apps from BubbleBeam. Desktop installs open the download in the browser or their store.
  Future<void> installAppUpdate() async {
    final update = availableUpdate.value;
    if (update == null || updateProgress.value != null) return;
    if (!Platform.isAndroid) {
      final url = isStoreMsix
          ? "ms-windows-store://pdp/?productid=9P3XF8KJ0LSM"
          : isSnap
              ? "https://snapcraft.io/bluebubbles"
              : isFlatpak
                  ? "https://flathub.org/apps/app.bluebubbles.BlueBubbles"
                  : downloadUrl(update.latestRelease);
      if (url != null) await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
      return;
    }

    await installAndroidUpdate(update, install: (path) async {
      if (!await ph.Permission.requestInstallPackages.isGranted) {
        await ph.Permission.requestInstallPackages.request();
      }
      final result = await OpenFilex.open(path, type: "application/vnd.android.package-archive");
      if (result.type != ResultType.done) throw Exception(result.message);
    });
  }

  @visibleForTesting
  Future<void> installAndroidUpdate(
    AppUpdateInfo update, {
    required Future<void> Function(String) install,
    Duration receiveTimeout = const Duration(seconds: 30),
  }) async {
    if (_androidUpdateInFlight) return;
    _androidUpdateInFlight = true;
    _updateCleanupGeneration++;
    updateProgress.value = 0;
    updateFailed.value = false;
    Directory? attempt;
    try {
      final asset = apkAsset(update.latestRelease);
      if (asset == null) throw StateError("Release ${update.version} has no APK");
      await _deleteDownloadedUpdates(beforeDownload: true);
      final temp = await FilesystemSvc.appTemp.create(recursive: true);
      attempt = await temp.createTemp(_updateAttemptPrefix);
      final path = join(attempt.path, "update.apk");
      final partial = File("$path.part");
      await _downloadUpdate(asset, partial, receiveTimeout);
      final apk = await partial.rename(path);
      await install(path);
      // Start retention at handoff, even if the permission prompt kept the download waiting.
      try {
        await apk.setLastModified(DateTime.now());
      } catch (e, s) {
        Logger.warn("Failed to refresh the handed-off update timestamp", error: e, trace: s);
      }
    } catch (e, s) {
      Logger.warn("Failed to download the app update", error: e, trace: s);
      if (attempt != null) await _deleteDownloadedUpdate(attempt);
      updateFailed.value = true;
    } finally {
      _androidUpdateInFlight = false;
      updateProgress.value = null;
    }
  }

  Future<void> _downloadUpdate(ReleaseAsset asset, File partial, Duration receiveTimeout) async {
    final dio = Dio(BaseOptions(connectTimeout: const Duration(seconds: 15), receiveTimeout: receiveTimeout));
    try {
      final response = await dio.get<ResponseBody>(
        asset.browserDownloadUrl!,
        options: Options(
          responseType: ResponseType.stream,
          validateStatus: (status) => status == HttpStatus.ok,
          receiveDataWhenStatusError: false,
        ),
      );
      final body = response.data!;
      final size = asset.size ?? 0;
      final total = size > 0 ? size : body.contentLength;
      final output = await partial.open(mode: FileMode.write);
      int received = 0;
      try {
        // Dio bounds the wait for headers, but its body clock starts only at the first chunk.
        // This timeout also covers headers followed by silence, without capping a steady transfer.
        await for (final chunk in body.stream.timeout(receiveTimeout)) {
          received += chunk.length;
          if (size > 0 && received > size) throw StateError("Update download exceeds the release asset size");
          await output.writeFrom(chunk);
          if (total > 0) updateProgress.value = (received / total).clamp(0, 1).toDouble();
        }
      } finally {
        await output.close();
      }
      if (received == 0 || (size > 0 && received != size)) {
        throw StateError("Update download is empty or does not match the release asset size");
      }
    } finally {
      dio.close(force: true);
    }
  }

  static const _updateApkPrefix = "BubbleBeam-update-";
  static const _updateAttemptPrefix = "${_updateApkPrefix}attempt-";
  // OpenFilex only launches the installer. Android may still need the APK after a resume
  // check or process restart; leave completed downloads available for at least a day.
  static const _updateApkRetention = Duration(days: 1);
  bool _androidUpdateInFlight = false;
  int _updateCleanupGeneration = 0;

  @visibleForTesting
  Future<void> cleanupDownloadedUpdates() => _deleteDownloadedUpdates();

  /// Sweep abandoned partials and old APKs, but never let a scan outlive a newer attempt.
  Future<void> _deleteDownloadedUpdates({bool beforeDownload = false}) async {
    if (!beforeDownload && _androidUpdateInFlight) return;
    final generation = _updateCleanupGeneration;
    final cutoff = DateTime.now().subtract(_updateApkRetention);
    try {
      final dir = FilesystemSvc.appTemp;
      if (!await dir.exists()) return;
      await for (final entity in dir.list(followLinks: false)) {
        if (generation != _updateCleanupGeneration) return;
        final name = basename(entity.path);
        final File apk;
        if (entity is Directory && name.startsWith(_updateAttemptPrefix)) {
          apk = File(join(entity.path, 'update.apk'));
        } else if (entity is File && name.startsWith(_updateApkPrefix) && name.endsWith('.apk')) {
          apk = entity;
        } else {
          continue;
        }
        if (await apk.exists() && !(await apk.lastModified()).isBefore(cutoff)) continue;
        // The metadata lookup can suspend too. Already-issued deletes target only unique old paths.
        if (generation != _updateCleanupGeneration) return;
        await _deleteDownloadedUpdate(entity);
      }
    } catch (e, s) {
      Logger.warn("Failed to list downloaded updates", error: e, trace: s);
    }
  }

  Future<void> _deleteDownloadedUpdate(FileSystemEntity entity) async {
    try {
      await entity.delete(recursive: entity is Directory);
    } catch (e, s) {
      Logger.warn("Failed to delete a downloaded update", error: e, trace: s);
    }
  }
}

/// Where the app looks for new releases: BubbleBeam's own, not upstream BlueBubbles'.
final updateRepository = RepositorySlug('sdeka1997', 'bluebubbles-app');

/// Whether an Android install should be offered [tag]: a mobile release whose version code is above
/// the installed one.
bool offersAndroidUpdate(ReleaseTag tag, {required int installedCode}) =>
    tag.isFor(desktop: false) && tag.code != null && tag.code! > installedCode;

/// The release's APK, the file the banner downloads and installs.
ReleaseAsset? apkAsset(Release release) =>
    release.assets?.firstWhereOrNull((asset) => (asset.name?.endsWith('.apk') ?? false) && asset.browserDownloadUrl != null);

/// How often update checks may repeat when the app comes back to the foreground.
const updateCheckInterval = Duration(hours: 1);

/// Whether update checks are due. They run at startup, but push and location services can keep the
/// app alive for days, so they also run again on resume once [updateCheckInterval] has passed.
bool updateCheckDue(DateTime? lastCheck, DateTime now) =>
    lastCheck == null || now.difference(lastCheck) >= updateCheckInterval;

/// The release's APK, so Download starts it straight away; its page when it has none.
String? downloadUrl(Release release) => apkAsset(release)?.browserDownloadUrl ?? release.htmlUrl;

/// A release tag such as `v2.1.6+desktop.96`, `v2.1.5+android.95` or `v2.1.2+92`.
class ReleaseTag {
  ReleaseTag(this.version, this.code, this.platform);

  final String version;
  final int? code;

  /// `desktop` or `android`, or null for a release shared by every platform.
  final String? platform;

  static ReleaseTag parse(String tag) {
    final parts = tag.split("+");
    final build = parts.length > 1 ? parts.last.split('-').first : '';
    return ReleaseTag(
      parts.first.replaceAll("v", ""),
      int.tryParse(RegExp(r'(\d+)$').firstMatch(build)?.group(1) ?? ''),
      RegExp(r'^([a-z]+)\.').firstMatch(build)?.group(1),
    );
  }

  /// Whether this release is meant for a desktop or a mobile install.
  bool isFor({required bool desktop}) => platform == null || platform == (desktop ? 'desktop' : 'android');
}
