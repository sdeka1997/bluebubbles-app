import 'dart:ui' as ui;
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/misc/tail_clipper.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

void main() {
  testWidgets('a mounted quoted-tail stroke repaints when only its color changes', (tester) async {
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    addTearDown(GetIt.I.reset);
    final color = ValueNotifier<Color>(Colors.black);
    addTearDown(color.dispose);
    final key = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: RepaintBoundary(
            key: key,
            child: ValueListenableBuilder<Color>(
              valueListenable: color,
              builder: (_, value, _) => CustomPaint(
                painter: TailPainter(isFromMe: true, showTail: false, color: value),
                child: const SizedBox(width: 80, height: 40),
              ),
            ),
          ),
        ),
      ),
    );
    Future<int> pixels(Color expected) async {
      final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = (await tester.runAsync(() => boundary.toImage()))!;
      final bytes = (await tester.runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
      var matches = 0;
      final argb = expected.toARGB32();
      for (var i = 0; i < bytes.lengthInBytes; i += 4) {
        if (bytes.getUint8(i) == ((argb >> 16) & 255) &&
            bytes.getUint8(i + 1) == ((argb >> 8) & 255) &&
            bytes.getUint8(i + 2) == (argb & 255) &&
            bytes.getUint8(i + 3) == 255) {
          matches++;
        }
      }
      image.dispose();
      return matches;
    }

    expect(await pixels(Colors.black), greaterThan(0));
    color.value = Colors.blue;
    await tester.pump();
    expect(await pixels(Colors.blue), greaterThan(0));
    expect(await pixels(Colors.black), 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
