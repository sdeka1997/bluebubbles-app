import 'package:bluebubbles/database/global/attributed_body.dart';
import 'package:bluebubbles/database/global/message_part.dart';

// Edit projection understands the same marker-and-index tokens as the composer.
RegExp mentionTokenPattern(String marker) => RegExp('${RegExp.escape(marker)}([0-9]+)${RegExp.escape(marker)}');

AttributedBody projectMentionText(
  String encoded,
  String marker,
  int count,
  String Function(int index) labelFor,
  String Function(int index) addressFor,
  int part,
) {
  var text = '';
  var cursor = 0;
  final runs = <Run>[];
  void append(String fragment, [String? address]) {
    if (fragment.isEmpty) return;
    runs.add(Run(range: [text.length, fragment.length], attributes: Attributes(messagePart: part, mention: address)));
    text += fragment;
  }

  final matches = mentionTokenPattern(marker).allMatches(encoded);
  if (matches.isEmpty) return AttributedBody(string: encoded, runs: []);
  for (final match in matches) {
    final index = int.tryParse(match.group(1)!);
    if (index == null || index >= count) throw const FormatException('Unknown mention token');
    final label = labelFor(index);
    final address = addressFor(index);
    if (label.isEmpty || address.isEmpty) throw const FormatException('Invalid mention token');
    append(encoded.substring(cursor, match.start));
    append(label, address);
    cursor = match.end;
  }
  append(encoded.substring(cursor));
  return AttributedBody(string: text, runs: runs);
}

/// Stored spans use [start, end); outgoing runs use [location, length].
String seedMentionText(
  String text,
  List<Mention> mentions,
  String marker,
  int Function(String label, String address) register,
) {
  if (text.contains(marker)) throw const FormatException('Reserved mention marker');
  final encoded = StringBuffer();
  var cursor = 0;
  for (final mention in mentions) {
    final range = mention.range;
    final address = mention.mentionedAddress;
    if (range.length != 2 || address == null || address.isEmpty) {
      throw const FormatException('Invalid stored mention');
    }
    final start = range[0];
    final end = range[1];
    if (start < cursor || end <= start || end > text.length || _splitsSurrogate(text, start) || _splitsSurrogate(text, end)) {
      throw const FormatException('Invalid stored mention range');
    }
    encoded.write(text.substring(cursor, start));
    final index = register(text.substring(start, end), address);
    encoded.write('$marker$index$marker');
    cursor = end;
  }
  encoded.write(text.substring(cursor));
  return encoded.toString();
}

bool _splitsSurrogate(String text, int at) =>
    at > 0 && at < text.length && (text.codeUnitAt(at) & 0xFC00) == 0xDC00 && (text.codeUnitAt(at - 1) & 0xFC00) == 0xD800;

bool sameMentionText(AttributedBody a, AttributedBody b) {
  if (a.string != b.string) return false;
  final aMentions = a.runs.where((r) => r.hasMention).toList();
  final bMentions = b.runs.where((r) => r.hasMention).toList();
  if (aMentions.length != bMentions.length) return false;
  for (var i = 0; i < aMentions.length; i++) {
    final x = aMentions[i];
    final y = bMentions[i];
    if (x.range[0] != y.range[0] || x.range[1] != y.range[1] || x.attributes!.mention != y.attributes!.mention) {
      return false;
    }
  }
  return true;
}
