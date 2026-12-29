import 'dart:convert';
import 'dart:io';

import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/picked_attachment.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

void main() {
  late Directory directory;
  final png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMImf4AAAMOAcytk7ydAAAAAElFTkSuQmCC',
  );

  setUp(() {
    directory = Directory.systemTemp.createTempSync('picked-gallery-preview-');
    isIsolateOverride = true;
    Get.testMode = true;
    GetIt.I.registerSingleton<SettingsService>(
      SettingsService()..settings = Settings(),
    );
    GetIt.I.registerSingleton<FilesystemService>(
      FilesystemService()..appDocDir = directory,
    );
    GetIt.I.registerSingleton<ThemesService>(ThemesService());
    GetIt.I.registerSingleton<BaseLogger>(BaseLogger());
    AttachmentsSvc = AttachmentsService();
  });
  tearDown(() async {
    isIsolateOverride = false;
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    Get.reset();
    await GetIt.I.reset();
    directory.deleteSync(recursive: true);
  });

  for (final extension in ['heic', 'heif', 'tif', 'tiff', 'png']) {
    testWidgets(
      'a selected .$extension gallery file displays its existing compatible preview',
      (tester) async {
        final source = File('${directory.path}/gallery/source.$extension')
          ..parent.createSync(recursive: true);
        // The grid has already converted HEIC/TIFF. Exercise its real on-disk
        // conversion-cache contract, not native codec support in a host test.
        source.writeAsBytesSync(extension == 'png' ? png : [0, 1, 2, 3]);
        final expected =
            extension == 'png'
                  ? source
                  : File(
                      '${source.path}.${extension.startsWith('tif') ? 'png' : 'jpg'}',
                    )
              ..writeAsBytesSync(png);
        final picked = PlatformFile(
          name: 'source.$extension',
          path: source.path,
          size: source.lengthSync(),
        );
        var removed = false;
        await tester.pumpWidget(
          GetMaterialApp(
            home: Scaffold(
              body: Center(
                child: PickedAttachment(
                  data: picked,
                  controller: null,
                  pickedAttachmentIndex: 0,
                  onRemove: (_) => removed = true,
                ),
              ),
            ),
          ),
        );
        // Real filesystem futures can settle across several widget frames.
        // Wait for the preview condition, rather than assuming one frame has
        // completed every exists/read operation in the conversion cache.
        for (
          var attempt = 0;
          attempt < 100 && find.byType(Image).evaluate().isEmpty;
          attempt++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        expect(
          find.byType(Image),
          findsOneWidget,
          reason: 'A picked file must have a visible draft preview',
        );
        ImageProvider provider = tester.widget<Image>(find.byType(Image)).image;
        if (provider is ResizeImage) provider = provider.imageProvider;
        expect(provider, isA<FileImage>());
        expect(
          (provider as FileImage).file.path,
          expected.path,
          reason: 'The draft must reuse the real gallery file/conversion, not a message-cache path',
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(removed, isFalse);
        expect(
          picked.path,
          source.path,
          reason: 'Previewing must retain the original send source',
        );
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
}
