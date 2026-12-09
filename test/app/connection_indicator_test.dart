import 'package:bluebubbles/app/layouts/conversation_view/widgets/header/header_widgets.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

void main() {
  testWidgets('a new connection attempt replaces red, and only success turns green', (tester) async {
    final socket = SocketService();
    final settings = Settings()..finishedSetup.value = true;
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = settings);
    GetIt.I.registerSingleton<SocketService>(socket);
    addTearDown(() async => GetIt.I.reset(dispose: false));
    socket.state.value = SocketState.connected;
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: Stack(children: [ConnectionIndicator()])),
      ),
    );
    Future<AnimatedContainer> show(SocketState state) async {
      socket.state.value = state;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 301));
      return tester.widget<AnimatedContainer>(
        find.descendant(of: find.byType(ConnectionIndicator), matching: find.byType(AnimatedContainer)),
      );
    }

    Color? color(AnimatedContainer bar) => (bar.decoration as BoxDecoration?)?.color;
    expect(color(await show(SocketState.error))?.toARGB32(), 0xffdc143c);
    expect(color(await show(SocketState.disconnected))?.toARGB32(), 0xffdc143c);
    expect(color(await show(SocketState.connecting))?.toARGB32(), 0xffffd500);
    expect(color(await show(SocketState.error))?.toARGB32(), 0xffdc143c);
    expect(color(await show(SocketState.reconnecting))?.toARGB32(), 0xffffd500);
    expect(color(await show(SocketState.connected))?.toARGB32(), 0xff32cd32);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpWidget(const SizedBox());
  });
}
