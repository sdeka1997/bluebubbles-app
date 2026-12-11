import 'package:bluebubbles/app/components/mention_text_projection.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const marker = '\uFFFC';
  final labels = ['李', '李'];
  final addresses = ['first@example.test', 'second@example.test'];
  AttributedBody project(String text, int part) => projectMentionText(
        text, marker, labels.length, (index) => labels[index], (index) => addresses[index], part,
      );

  test('literal @name remains plain', () {
    final draft = project('👋 @Lee', 0);
    expect(draft.string, '👋 @Lee');
    expect(draft.runs, isEmpty);
  });

  test('confirmed tokens use UTF-16 offsets and the actual part', () {
    final draft = project('👋 ${marker}0$marker @plain ${marker}1$marker', 4);
    expect(draft.string, '👋 李 @plain 李');
    final mentions = draft.runs.where((run) => run.hasMention).toList();
    expect(mentions.map((run) => run.range), [[3, 1], [12, 1]]);
    expect(mentions.map((run) => run.attributes!.messagePart), [4, 4]);
    expect(mentions.map((run) => run.attributes!.mention), addresses);
  });

  test('same label for a different address is a real edit', () {
    expect(sameMentionText(project('${marker}0$marker', 4), project('${marker}1$marker', 4)), isFalse);
    expect(sameMentionText(project('${marker}0$marker', 4), project('李', 4)), isFalse);
    expect(sameMentionText(project('${marker}0$marker', 4), project('${marker}0$marker', 4)), isTrue);
  });

  test('unknown token must fail closed instead of returning a plain replacement', () {
    expect(() => project('${marker}9$marker', 0), throwsFormatException);
  });

  test('stored mentions with different labels round-trip independently', () {
    final text = '👋 Li / 李';
    final seeds = [
      Mention(range: [3, 5], mentionedAddress: addresses.first),
      Mention(range: [8, 9], mentionedAddress: addresses.first),
    ];
    final seeded = <(String, String)>[];
    final encoded = seedMentionText(text, seeds, marker, (label, address) {
      seeded.add((label, address));
      return seeded.length - 1;
    });
    final actual = projectMentionText(encoded, marker, seeded.length, (i) => seeded[i].$1, (i) => seeded[i].$2, 4);
    expect(actual.string, text);
    expect(actual.runs.where((r) => r.hasMention).map((r) => r.range), [[3, 2], [8, 1]]);
  });
}
