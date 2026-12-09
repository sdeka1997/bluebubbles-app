import 'dart:async';
import 'dart:io';
import 'package:bluebubbles/app/components/m3e/m3e.dart';
import 'package:bluebubbles/app/layouts/settings/widgets/content/settings_leading_icon.dart';
import 'package:flutter/cupertino.dart';
import 'package:bluebubbles/app/layouts/settings/widgets/content/settings_tile.dart';
import 'package:bluebubbles/app/layouts/settings/widgets/content/next_button.dart';
import 'package:bluebubbles/app/wrappers/bb_app_bar.dart';
import 'package:bluebubbles/helpers/helpers.dart';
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
  Widget build(BuildContext context) {
    Widget page(BuildContext _) => HistoryRecoveryReviewPage(
      chatGuid: chatGuid,
      db: db ?? MessagingStore.current.db,
      backupDirectory: backupDirectory,
    );
    void open() => Navigator.of(
      context,
    ).push(context.iOS ? CupertinoPageRoute<void>(builder: page) : MaterialPageRoute<void>(builder: page));
    const title = 'Review missing history';
    const subtitle = 'Review messages that might be missing from this conversation';
    return context.iOS
        ? SettingsTile(
            leading: const SettingsLeadingIcon(
              iosIcon: CupertinoIcons.time,
              materialIcon: Icons.history,
              containerColor: Colors.indigo,
            ),
            title: title,
            subtitle: subtitle,
            trailing: const NextButton(),
            onTap: open,
          )
        : M3EListTile(icon: Icons.history, title: title, supportingText: subtitle, onTap: open);
  }
}

class HistoryRecoveryReviewPage extends StatefulWidget {
  const HistoryRecoveryReviewPage({super.key, required this.chatGuid, required this.db, this.backupDirectory});
  const HistoryRecoveryReviewPage.bulk({super.key, required this.db, this.backupDirectory}) : chatGuid = null;
  final String? chatGuid;
  final Db db;
  final Directory? backupDirectory;
  @override
  State<HistoryRecoveryReviewPage> createState() => _PreviewPageState();
}

class _PreviewPageState extends State<HistoryRecoveryReviewPage> {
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
    final chat = widget.chatGuid;
    final plan = chat == null ? await _restore.reviewAll() : await _restore.review(chat);
    if (mounted && epoch == _reviewEpoch) _plan = plan;
    return plan.inventory;
  }

  Future<void> _confirm() async {
    final plan = _plan;
    final ids = Set<int>.of(_selected);
    if (plan == null || ids.isEmpty || _busy) return;
    setState(() => _busy = true);
    final title = Text('Restore ${ids.length} selected messages?');
    const content = Text(
      'Confirm only if you recognize and want these messages back. '
      'Nothing is resent and send status does not change. There is no automatic Undo.',
    );
    final accepted = context.iOS
        ? await showCupertinoDialog<bool>(
            context: context,
            builder: (context) => CupertinoAlertDialog(
              title: title,
              content: content,
              actions: [
                CupertinoDialogAction(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
                CupertinoDialogAction(
                  onPressed: () => Navigator.pop(context, true),
                  child: const Text('Confirm restore'),
                ),
              ],
            ),
          )
        : await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: title,
              content: content,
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
    final ios = context.iOS;
    final navigator = Navigator.of(context, rootNavigator: true);
    Widget progressDialog(BuildContext context) => PopScope(
      canPop: false,
      child: ios
          ? const CupertinoAlertDialog(
              title: Text('Restoring messages…'),
              content: Padding(padding: EdgeInsets.only(top: 16), child: CupertinoActivityIndicator()),
            )
          : const AlertDialog(
              title: Text('Restoring messages…'),
              content: SizedBox(height: 48, child: Center(child: CircularProgressIndicator())),
            ),
    );
    final progress = ios
        ? CupertinoDialogRoute<void>(context: context, builder: progressDialog, barrierDismissible: false)
        : DialogRoute<void>(
            context: context,
            builder: progressDialog,
            barrierDismissible: false,
            themes: InheritedTheme.capture(from: context, to: navigator.context),
          );
    unawaited(navigator.push(progress));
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
      // The progress route can outlive the review page. Remove only this route,
      // even if another route is now above it.
      if (navigator.mounted && progress.isActive) navigator.removeRoute(progress);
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

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: BBAppBar(
      titleText: widget.chatGuid == null ? 'Review across chats' : 'Missing history preview',
      backgroundColor: Theme.of(context).colorScheme.surface,
      leading: buildBackButton(context),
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
                '${candidates == 1 ? '1 possible restore' : '$candidates possible restores'}.\n'
                'These may have been intentionally deleted. Select only messages you want back.',
              ),
            ),
            Text('Selected for review: ${_selected.length}'),
            if (widget.chatGuid == null && rows.isNotEmpty)
              TextButton(
                onPressed: _busy || _plan == null
                    ? null
                    : () => setState(() {
                        final ids = rows.where(_candidate).map((row) => row['id'] as int).toSet();
                        final combined = {..._selected, ...ids};
                        if (_selected.containsAll(ids)) {
                          _selected.removeAll(ids);
                        } else if (combined.length <= HistoryRecoveryPreview.pageLimit) {
                          _selected.addAll(ids);
                        }
                      }),
                child: Text(
                  _selected.containsAll(rows.map((row) => row['id'] as int)) ? 'Deselect page' : 'Select this page',
                ),
              ),
            if (widget.chatGuid == null) const Text('Review the list first. Up to 100 messages per restore.'),
            if (snapshot.data!.hasMore || _pageStarts.length > 1)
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
              child: rows.isEmpty
                  ? const Center(child: Text('No messages available to restore.'))
                  : ListView.builder(
                      itemCount: rows.length,
                      itemBuilder: (context, index) {
                        final row = rows[index];
                        final id = row['id'] as int;
                        final colors = Theme.of(context).colorScheme;
                        final label = Text(
                          (row['text'] as String?)?.trim().isNotEmpty == true
                              ? row['text'] as String
                              : 'Message without text (local #$id)',
                          maxLines: HistoryRecoveryPreview.excerptLimit,
                          style: TextStyle(color: colors.onSurface),
                        );
                        final date = row['date_created_us'] as int?;
                        final caption = [
                          if (row['destination_label'] case final String label) label,
                          if (date != null)
                            MaterialLocalizations.of(
                              context,
                            ).formatMediumDate(DateTime.fromMicrosecondsSinceEpoch(date, isUtc: true).toLocal()),
                        ];
                        final detail = caption.isEmpty
                            ? null
                            : Text(caption.join(' • '), style: TextStyle(color: colors.onSurfaceVariant));
                        final checked = _selected.contains(id);
                        final enabled =
                            !_busy &&
                            _candidate(row) &&
                            (checked || _selected.length < HistoryRecoveryPreview.pageLimit);
                        void select(bool? value) => setState(() {
                          if (value == true) {
                            _selected.add(id);
                          } else {
                            _selected.remove(id);
                          }
                        });
                        if (context.iOS) {
                          return Semantics(
                            checked: checked,
                            enabled: enabled,
                            child: CupertinoListTile(
                              title: label,
                              subtitle: detail,
                              trailing: Icon(
                                checked ? CupertinoIcons.check_mark_circled_solid : CupertinoIcons.circle,
                                color: checked ? colors.primary : colors.onSurfaceVariant,
                              ),
                              onTap: enabled ? () => select(!checked) : null,
                            ),
                          );
                        }
                        return CheckboxListTile(
                          value: checked,
                          onChanged: enabled ? select : null,
                          title: label,
                          subtitle: detail,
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
