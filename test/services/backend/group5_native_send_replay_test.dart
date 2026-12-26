import 'dart:convert';
import 'dart:io';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/database/sqlite/message_repo.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../database/store/store_fixture.dart';

// A frozen replay of native state transitions, not fabricated ideal server data.
// This expectation is acceptance evidence for this case; it is not permission
// to introduce a global direction/type priority or match messages by content.
void main() {
  final fixtureData =
      jsonDecode(File('test/services/backend/group5_native_send_replay.json').readAsStringSync())
          as Map<String, dynamic>;
  final snapshots = (fixtureData['snapshots'] as List).cast<Map<String, dynamic>>();
  final expected = (fixtureData['expectedServerFinalOrder'] as List).cast<String>();
  final epoch = DateTime.fromMillisecondsSinceEpoch(t0);
  DateTime? at(dynamic offset) => offset == null ? null : epoch.add(Duration(microseconds: offset as int));
  Message native(Map<String, dynamic> row) => Message(
    guid: row['role'] as String,
    originalROWID: row['nativeId'] as int,
    dateCreated: at(row['createdUs']),
    dateDelivered: at(row['deliveredUs']),
    dateRead: at(row['readUs']),
    isFromMe: row['isFromMe'] as bool,
    isSent: row['isSent'] as bool,
    error: row['error'] as int,
    balloonBundleId: row['balloon'] as String?,
    hasAttachments: (row['attachmentCount'] as int) > 0,
    text: (row['balloon'] == null) ? 'fixture body' : 'https://example.com/article',
  );

  storeTests((fixture) {
    for (final freshHistory in [false, true]) {
      test(
        'captured server order survives ${freshHistory ? 'final snapshots seeded into SQLite' : 'live status updates'}',
        () async {
          final f = fixture();
          final chat = await f.chat('iMessage;-;native-replay');
          final memory = <String, Message>{};
          final currentServer = <String, Map<String, dynamic>>{};
          final input = freshHistory
              ? <String, Map<String, dynamic>>{for (final row in snapshots) row['role'] as String: row}.values.toList()
              : snapshots;
          for (var index = 0; index < input.length; index++) {
            final row = input[index];
            final update = native(row);
            final role = update.guid!;
            currentServer[role] = row;
            if (!memory.containsKey(role)) {
              memory[role] = await f.message(
                role,
                chat,
                t0,
                rowId: update.originalROWID,
                edit: (m) {
                  m.dateCreated = update.dateCreated;
                  m.dateDelivered = update.dateDelivered;
                  m.dateRead = update.dateRead;
                  m.isFromMe = update.isFromMe;
                  m.isSent = update.isSent;
                  m.error = update.error;
                  m.balloonBundleId = update.balloonBundleId;
                  m.hasAttachments = update.hasAttachments;
                },
              );
            } else {
              await f.db.write((tx) => MessageRepo(tx).replace(tx, role, update));
              Message.merge(memory[role]!, update);
            }
            if (freshHistory) continue;
            final serverRows = currentServer.values.toList()
              ..sort((a, b) {
                final byDate = (a['createdUs'] as int).compareTo(b['createdUs'] as int);
                return byDate != 0 ? byDate : (a['nativeId'] as int).compareTo(b['nativeId'] as int);
              });
            final desired = serverRows.map((r) => r['role']).toList();
            final visible = memory.values.toList()..sort((a, b) => Message.sort(a, b, descending: false));
            expect(
              visible.map((m) => m.guid).toList(),
              desired,
              reason: 'native snapshot $index ($role) must match the server creation-date/Apple-row-ID ordering',
            );
          }
          final saved = await f.db.select('SELECT guid FROM messages ORDER BY sort_at_us ASC, id ASC');
          expect(
            saved.map((r) => r['guid']).toList(),
            expected,
            reason: 'persisted SQLite sort keys must match the captured server ordering',
          );
        },
      );
    }
  });
}
