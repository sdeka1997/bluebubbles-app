import 'dart:io';
import 'package:bluebubbles/services/ui/message/history_recovery_refresh.dart';
import 'package:bluebubbles/database/sqlite/history_recovery_restore.dart';
import 'package:bluebubbles/services/backend/filesystem/filesystem_service.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/history_recovery_preview.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:flutter/material.dart';

/// Shared Details entry: Cupertino's actual header opens Details by tapping
/// its title/avatar; this does not assume a nonexistent overflow menu.
class HistoryRecoveryPreviewEntry extends StatelessWidget {
  const HistoryRecoveryPreviewEntry({super.key, required this.chatGuid, this.db, this.backupDirectory});
  final String chatGuid;
  final Db? db;
  final Directory? backupDirectory;
  @override
  Widget build(BuildContext context) => ListTile(
    leading: const Icon(Icons.history),
    title: const Text('Review missing history'),
    subtitle: const Text('Review first • restore only with confirmation'),
    onTap: () => Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            _PreviewPage(chatGuid: chatGuid, db: db ?? MessagingStore.current.db, backupDirectory: backupDirectory),
      ),
    ),
  );
}

class _PreviewPage extends StatefulWidget {
  const _PreviewPage({required this.chatGuid, required this.db, this.backupDirectory});
  final String chatGuid;
  final Db db;
  final Directory? backupDirectory;
  @override
  State<_PreviewPage> createState() => _PreviewPageState();
}

class _PreviewPageState extends State<_PreviewPage> {
  late Future<HistoryRecoveryInventory> _scan;
  final _selected = <int>{};
  RecoveryPlan? _plan;
  bool _busy = false;
  String? _result;
  late final HistoryRecoveryRestore _restore;

  int _reviewEpoch = 0;
  final _pageStarts = <int>[0];

  Future<HistoryRecoveryInventory> _page(int afterId) async {
    final epoch = _reviewEpoch;
    final plan = _plan!;
    _plan = null;
    final next = await _restore.page(plan, afterId);
    if (mounted && epoch == _reviewEpoch) _plan = next;
    return next.inventory;
  }

  Future<HistoryRecoveryInventory> _review() async {
    final epoch = ++_reviewEpoch;
    _pageStarts
      ..clear()
      ..add(0);
    _plan = null;
    final plan = await _restore.review(widget.chatGuid);
    if (mounted && epoch == _reviewEpoch) _plan = plan;
    return plan.inventory;
  }

  Future<void> _confirm() async {
    final plan = _plan;
    final ids = Set<int>.of(_selected);
    if (plan == null || ids.isEmpty || _busy) return;
    setState(() => _busy = true);
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Restore ${ids.length} selected messages?'),
        content: Text(
          'Destination: ${plan.guid}\n'
          'These messages may have been intentionally deleted. Confirm only if you want this selected history returned. '
          'Only local conversation associations change. No resend or send-status repair. '
          'A private backup and journal are retained; automatic Undo is not available.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Confirm restore')),
        ],
      ),
    );
    if (!mounted) return;
    if (accepted != true) {
      setState(() => _busy = false);
      return;
    }
    try {
      final committed = await _restore.restore(plan, ids, 'restore_${DateTime.now().microsecondsSinceEpoch}');
      // Commit belongs to the operation, not the route lifetime. Refresh even
      // when the review page was dismissed while the backup was being written.
      try {
        await refreshCommittedHistory(committed, store: MessagingStore(widget.db));
      } catch (error) {
        if (!mounted) return;
        setState(() {
          _result =
              'Selected associations restored. Display refresh failed ($error); reopen the conversation. Do not restore again.';
          _selected.clear();
          _plan = null;
        });
        return;
      }
      if (!mounted) return;
      setState(() {
        _result = 'Selected associations restored. Conversation history refreshed. Send status was not changed.';
        _selected.clear();
        _scan = _review();
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _result =
            'Restore could not complete. $error. Rescan and select again. A backup may have been retained; no automatic retry.';
        _selected.clear();
        _plan = null;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void initState() {
    super.initState();
    _restore = HistoryRecoveryRestore(
      widget.db,
      widget.backupDirectory ?? Directory('${FilesystemSvc.appDocDir.path}/history-recovery'),
    );
    _scan = _review();
  }

  static bool _candidate(Map<String, Object?> row) =>
      row['classification'] == 'ambiguousUnlinked' || row['classification'] == 'ambiguousMisfiled';

  static const _labels = {
    'ambiguousUnlinked': 'Unlinked • deletion intent unknown',
    'ambiguousMisfiled': 'Different filing • deletion intent unknown',
    'alreadyAssociated': 'Already associated • no repair proposed',
    'deletedSkipped': 'Deleted • skipped',
    'unknownOriginSkipped': 'No live exact origin • skipped',
    'otherConversationSkipped': 'Exact origin maps elsewhere • skipped',
    'missingIdentitySkipped': 'Missing message identity • skipped',
    'timelineExcludedSkipped': 'Not a visible timeline row • skipped',
  };

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Missing history preview'),
      actions: [
        IconButton(
          tooltip: 'Rescan (clears selection)',
          icon: const Icon(Icons.refresh),
          onPressed: _busy
              ? null
              : () => setState(() {
                  _selected.clear();
                  _scan = _review();
                }),
        ),
      ],
    ),
    body: FutureBuilder<HistoryRecoveryInventory>(
      future: _scan,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: Text('Preview unavailable. ${snapshot.error}. No data changed. Reopen or rescan this conversation.'),
          );
        }
        final rows = snapshot.data!.rows;
        final counts = snapshot.data!.counts;
        final candidates = (counts['ambiguousUnlinked'] ?? 0) + (counts['ambiguousMisfiled'] ?? 0);
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                '${snapshot.data!.totalCount} stored rows associated with or exactly mapped to this conversation; '
                '$candidates ambiguous candidates.\n'
                'These may have been intentionally deleted. Retained origin is not permission to restore. '
                '${snapshot.data!.unassignedUnlinkedCount} unlinked rows across the whole database have no live exact origin; they cannot be assigned to this conversation. Absent rows are not inventoried. '
                'Review does not restore history. Restore selected requires a separate confirmation; no messages are preselected.',
              ),
            ),
            Text('Selected for review: ${_selected.length}'),
            Text('${rows.length} rows on this page • select at most ${HistoryRecoveryPreview.pageLimit}'),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                TextButton(
                  onPressed: _busy || _plan == null || _pageStarts.length == 1
                      ? null
                      : () => setState(() {
                          _pageStarts.removeLast();
                          _scan = _page(_pageStarts.last)..ignore();
                        }),
                  child: const Text('Previous page'),
                ),
                TextButton(
                  onPressed: _busy || _plan == null || !snapshot.data!.hasMore
                      ? null
                      : () => setState(() {
                          final afterId = snapshot.data!.nextAfterId!;
                          _pageStarts.add(afterId);
                          // Attach an error listener immediately; FutureBuilder still receives
                          // the same failed future and renders its error after the rebuild.
                          _scan = _page(afterId)..ignore();
                        }),
                  child: const Text('Next page'),
                ),
              ],
            ),
            if (_result != null) Text(_result!),
            TextButton(
              onPressed: _busy || _selected.isEmpty || _plan == null ? null : _confirm,
              child: const Text('Restore selected'),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: rows.length,
                itemBuilder: (context, index) {
                  final row = rows[index];
                  final id = row['id'] as int;
                  return CheckboxListTile(
                    value: _selected.contains(id),
                    onChanged:
                        _busy ||
                            !_candidate(row) ||
                            (!_selected.contains(id) && _selected.length >= HistoryRecoveryPreview.pageLimit)
                        ? null
                        : (value) => setState(() {
                            if (value == true) {
                              _selected.add(id);
                            } else {
                              _selected.remove(id);
                            }
                          }),
                    title: Text(
                      (row['text'] as String?)?.isNotEmpty == true
                          ? row['text'] as String
                          : 'Stored message ${row['guid'] ?? id}',
                    ),
                    subtitle: Text(
                      '${_labels[row['classification']]}\n'
                      'Origin: ${row['apple_chat_guid'] ?? 'unknown'} • local destination: ${row['destination_id'] ?? 'unknown'}\n'
                      'Original ROWID: ${row['original_rowid'] ?? 'unknown'} • sent evidence: ${row['is_sent'] ?? 'unknown'}',
                    ),
                  );
                },
              ),
            ),
          ],
        );
      },
    ),
  );
}
