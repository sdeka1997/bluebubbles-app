import 'package:flutter_test/flutter_test.dart';

/// Alternate host I/O and fake-async continuations until the operation's
/// observable terminal state, not a guessed number of filesystem steps.
Future<void> pumpRecoveryUntil(WidgetTester tester, bool Function() completed) async {
  final deadline = Stopwatch()..start();
  while (!completed()) {
    if (deadline.elapsed > const Duration(seconds: 30)) {
      fail('Recovery did not reach its terminal state within 30 seconds');
    }
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}
