import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Cupertino mini header keeps its appearance without a live backdrop blur', () {
    final source = File('lib/app/layouts/conversation_list/widgets/header/cupertino_header.dart').readAsStringSync();

    expect(source, contains('CupertinoMiniHeader'));
    expect(source, contains('FadeOnScroll('));
    expect(source, contains('surfaceContainerHighest.withValues(alpha: 0.5)'));
    expect(source, isNot(contains('BackdropFilter(')));
    expect(source, isNot(contains('ImageFilter.blur')));
  });
}
