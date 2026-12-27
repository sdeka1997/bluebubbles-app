import 'package:bluebubbles/helpers/types/helpers/date_helpers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:intl/intl.dart';

void main() {
  String header(DateTime date, DateTime now) => Intl.withLocale('en_US', () => buildSeparatorDateIOS(date, now: now));

  test('same day keeps Today', () {
    expect(header(DateTime(2027, 1, 10, 1), DateTime(2027, 1, 10, 23)), 'Today');
  });

  test('previous calendar day keeps Yesterday', () {
    expect(header(DateTime(2027, 1, 9, 23), DateTime(2027, 1, 10, 1)), 'Yesterday');
  });

  test('ordinary dates have abbreviated weekday and month', () {
    expect(header(DateTime(2027, 1, 7), DateTime(2027, 1, 10)), 'Thu, Jan 7');
  });

  test('another year remains explicit', () {
    expect(header(DateTime(2026, 12, 30), DateTime(2027, 1, 10)), 'Wed, Dec 30, 2026');
    expect(header(DateTime(2028, 1, 1), DateTime(2027, 1, 10)), 'Sat, Jan 1, 2028');
  });

  test('Yesterday crosses a year boundary', () {
    expect(header(DateTime(2026, 12, 31), DateTime(2027, 1, 1)), 'Yesterday');
  });

  test('Yesterday follows the calendar on leap day', () {
    expect(header(DateTime(2028, 2, 29), DateTime(2028, 3, 1)), 'Yesterday');
  });

  test('weekday and month follow the active locale', () async {
    await initializeDateFormatting('de_DE');
    final result = Intl.withLocale(
      'de_DE',
      () => buildSeparatorDateIOS(DateTime(2027, 1, 7), now: DateTime(2027, 1, 10)),
    );
    expect(result, contains('Do.'));
    expect(result, contains('Jan.'));
    expect(result, isNot(contains('Thu')));
  });
}
