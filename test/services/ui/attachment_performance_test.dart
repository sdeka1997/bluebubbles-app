import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/attachment/image_viewer.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

class _CompletionAttachments extends AttachmentsService {
  Function(PlatformFile)? complete;
  @override
  dynamic getContentForRendering(Attachment attachment, {
    String? path, bool? autoDownload, Function(PlatformFile)? onComplete,
  }) {
    complete = onComplete;
    return null;
  }
}

class _DownloadMessages extends MessagesService {
  _DownloadMessages() : super('download-test');
  @override
  void notifyAttachmentDownloadComplete(String messageGuid, String attachmentGuid) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() {
    root = Directory.systemTemp.createTempSync('attachment-performance-');
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    GetIt.I.registerSingleton<FilesystemService>(FilesystemService()..appDocDir = root);
    GetIt.I.registerSingleton<OutgoingMessageHandler>(OutgoingMessageHandler());
  });
  tearDown(() async {
    await GetIt.I.reset();
    await root.delete(recursive: true);
  });

  test('async temp fallback yields, respects byte count, and preserves immediate lookup', () async {
    final attachments = Directory('${root.path}/attachments')..createSync();
    final wrong = Directory('${attachments.path}/wrong')..createSync();
    File('${wrong.path}/sample.png').writeAsBytesSync([1]);
    final correct = Directory('${attachments.path}/correct')..createSync();
    final target = File('${correct.path}/sample.png')..writeAsBytesSync([1, 2, 3]);
    final attachment = Attachment(guid: 'temp-missing', transferName: 'sample.png', totalBytes: 3);
    final service = AttachmentsService();
    var completed = false;
    final result = service.getContentForRendering(attachment).then((value) {
      completed = true;
      return value;
    });
    await Future<void>.delayed(Duration.zero);
    expect(completed, false, reason: 'directory search must yield to the event queue');
    final file = await result as PlatformFile;
    expect(file.path, target.path);
    expect(file.size, 3);
    expect((service.getContent(attachment) as PlatformFile).path, target.path);
  });

  test('async missing-directory and no-match cases preserve the attachment', () async {
    final attachment = Attachment(guid: 'temp-missing', transferName: 'missing.png', totalBytes: 3);
    final service = AttachmentsService();
    expect(await service.getContentForRendering(attachment), same(attachment));
    Directory('${root.path}/attachments/other').createSync(recursive: true);
    expect(await service.getContentForRendering(attachment), same(attachment));
  });

  test('async fast path keeps an existing temp file and does not need a scan', () async {
    final attachment = Attachment(guid: 'temp-present', transferName: 'sample.png', totalBytes: 3);
    final target = File(attachment.path)
      ..createSync(recursive: true)
      ..writeAsBytesSync([1, 2, 3]);
    final service = AttachmentsService();
    final content = service.getContentForRendering(attachment);
    expect(content, isNot(isA<Future>()), reason: 'existing files stay immediate');
    expect((content as PlatformFile).path, target.path);
  });

  for (final change in ['none', 'replace-message', 'new-view', 'promote-attachment']) {
    test('message rendering accepts only current fallback results: $change', () async {
      final attachment = Attachment(guid: 'temp-missing', transferName: 'sample.png', totalBytes: 3);
      final target = File('${root.path}/attachments/real/sample.png')
        ..createSync(recursive: true)
        ..writeAsBytesSync([1, 2, 3]);
      final state = MessageState(Message(guid: 'message', isFromMe: true));
      final attachmentState = state.getOrCreateAttachmentState(attachment.guid!, attachment: attachment);
      final service = MessagesService('chat')..messageStates['message'] = state;
      final loading = service.loadAttachmentContent('message', attachment);
      if (change == 'replace-message') {
        service.messageStates['message'] = MessageState(Message(guid: 'message', isFromMe: true));
      } else if (change == 'new-view') {
        service.attachView(Object(), () {});
      } else if (change == 'promote-attachment') {
        attachmentState.updateGuidInternal('real-guid');
      }
      await loading;
      if (change == 'none') {
        expect(attachmentState.resolvedFile.value?.path, target.path);
      } else {
        expect(attachmentState.resolvedFile.value, isNull);
      }
      service.onClose();
      if (change == 'replace-message') state.onClose();
    });
  }

  test('service-owned download completes across a view change', () async {
    final original = AttachmentsSvc;
    final resolver = _CompletionAttachments();
    AttachmentsSvc = resolver;
    final service = _DownloadMessages();
    try {
      final attachment = Attachment(guid: 'real-file', transferName: 'sample.png');
      final state = MessageState(Message(guid: 'message', isFromMe: true));
      final attachmentState = state.getOrCreateAttachmentState(attachment.guid!, attachment: attachment);
      service.messageStates['message'] = state;
      await service.loadAttachmentContent('message', attachment);
      service.attachView(Object(), () {});
      final file = PlatformFile(name: 'sample.png', path: '${root.path}/sample.png', size: 3);
      resolver.complete!(file);
      expect(attachmentState.resolvedFile.value, same(file));
    } finally {
      AttachmentsSvc = original;
      service.onClose();
    }
  });

  for (final fromFile in [false, true]) {
    for (final dpr in [1.0, 3.0]) {
      testWidgets('compact photo reply bounds actual decode file=$fromFile dpr=$dpr', (tester) async {
        // Generate an original synthetic 1200x900 raster, not a copied photo.
        final bytes = (await tester.runAsync(() async {
          final recorder = ui.PictureRecorder();
          Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 1200, 900), Paint()..color = Colors.blue);
          final picture = recorder.endRecording();
          final original = await picture.toImage(1200, 900);
          final data = (await original.toByteData(format: ui.ImageByteFormat.png))!;
          final bytes = Uint8List.view(data.buffer);
          original.dispose();
          picture.dispose();
          return bytes;
        }))!;
        final source = File('${root.path}/image.png')..writeAsBytesSync(bytes);
        final attachment = Attachment(
          guid: 'photo',
          transferName: 'image.png',
          mimeType: 'image/png',
          width: 1200,
          height: 900,
          metadata: {'_orientation_processed': true},
        );
        await tester.pumpWidget(
          MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(devicePixelRatio: dpr),
              child: Center(
                child: ImageViewer(
                  file: PlatformFile(
                    name: 'image.png',
                    size: bytes.length,
                    path: fromFile ? source.path : null,
                    bytes: fromFile ? null : bytes,
                  ),
                  attachment: attachment,
                  isFromMe: false,
                  isInReply: true,
                ),
              ),
            ),
          ),
        );
        final image = tester.widget<Image>(find.byType(Image));
        expect(image.fit, BoxFit.contain);
        expect(image.image, isA<ResizeImage>());
        final provider = image.image as ResizeImage;
        expect(provider.width, (100 * dpr).ceil());
        final raster = await tester.runAsync(() async {
          await provider.evict();
          final decoded = Completer<ui.Image>();
          final stream = provider.resolve(ImageConfiguration(devicePixelRatio: dpr));
          final listener = ImageStreamListener(
            (info, _) {
              if (!decoded.isCompleted) decoded.complete(info.image.clone());
            },
            onError: (Object error, StackTrace? stack) {
              if (!decoded.isCompleted) decoded.completeError(error, stack);
            },
          );
          stream.addListener(listener);
          try {
            return await decoded.future.timeout(const Duration(seconds: 5));
          } finally {
            stream.removeListener(listener);
          }
        });
        expect(raster!.width, (100 * dpr).ceil());
        expect(raster.height, (75 * dpr).ceil());
        raster.dispose();
        expect(tester.getSize(find.byType(ImageViewer)), const Size(100, 75));
        await tester.pumpWidget(const SizedBox.shrink());
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
      });
    }
  }
}
