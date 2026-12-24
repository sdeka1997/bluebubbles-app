import 'package:bluebubbles/app/layouts/conversation_view/pages/handlers/message_animation_orchestrator.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('outgoing insertion keeps the persistent row visible throughout', (tester) async {
    final orchestrator = MessageAnimationOrchestrator();
    const childKey = ValueKey('persistent-message-row');

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: orchestrator.buildSentMessageAnimation(
          child: const SizedBox(key: childKey),
          animation: const AlwaysStoppedAnimation<double>(0.5),
        ),
      ),
    );

    expect(find.byType(SlideTransition), findsOneWidget);
    expect(find.byType(SizeTransition), findsOneWidget);
    expect(find.byType(FadeTransition), findsNothing);
    expect(find.byKey(childKey), findsOneWidget);
  });
}
