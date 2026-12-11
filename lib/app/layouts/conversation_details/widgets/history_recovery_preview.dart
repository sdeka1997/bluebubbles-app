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

  void _movePage({int? nextAfterId}) => setState(() {
    if (nextAfterId == null) {
      _pageStarts.removeLast();
    } else {
      _pageStarts.add(nextAfterId);
    }
    // FutureBuilder displays this same future's error after the rebuild.
    _scan = _page(_pageStarts.last)..ignore();
  });

  Future<HistoryRecoveryInventory> _review() async {
    final epoch = ++_reviewEpoch;
    _completeSelections.clear();
    _pageStarts
      ..clear()
      ..add(0);
    _plan = null;
    final chat = widget.chatGuid;
    final plan = chat == null ? await _restore.reviewAll() : await _restore.review(chat);
    if (mounted && epoch == _reviewEpoch) _plan = plan;
    return plan.inventory;
  }

  final _completeSelections = <int, List<int>>{};

  Future<void> _selectConversation(int destinationId) async {
    final plan = _plan;
    if (_busy || plan == null) return;
    final known = _completeSelections[destinationId];
    if (known != null && known.every(_selected.contains)) {
      setState(() => _selected.removeAll(known));
      return;
    }
    setState(() => _busy = true);
    try {
      final ids = await _restore.eligibleIdsForDestination(plan, destinationId);
      if (!mounted || !identical(plan, _plan)) return;
      setState(() {
        final added = ids.where((id) => !_selected.contains(id)).length;
        if (_selected.length + added > HistoryRecoveryPreview.pageLimit) {
          _result = 'This conversation won’t fit within the 100-message limit. Select individual messages instead.';
          return;
        }
        _result = null;
        _completeSelections[destinationId] = ids;
        _selected.addAll(ids);
      });
    } catch (_) {
      if (mounted) setState(() => _result = 'Could not select this conversation. Rescan to review again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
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

  Future<void> _viewMessage(int id, {required bool isLink}) async {
    final plan = _plan;
    if (plan == null || _busy) return;
    // Read the exact reviewed row on demand. No link opening or metadata fetch.
    final fullText = _restore.readMessageDetail(plan, id)..ignore();
    Widget content() => FutureBuilder<String?>(
      future: fullText,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) return const Text('Loading message…');
        final text = snapshot.data;
        if (text == null) return const Text('Message unavailable. Rescan to update the review.');
        return SelectableText(text);
      },
    );
    final title = Text(isLink ? 'Original link' : 'Original message');
    if (context.iOS) {
      await showCupertinoDialog<void>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          title: title,
          content: content(),
          actions: [CupertinoDialogAction(onPressed: () => Navigator.pop(context), child: const Text('Done'))],
        ),
      );
    } else {
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: title,
          scrollable: true,
          content: content(),
          actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Done'))],
        ),
      );
    }
  }

  Widget _bulkReview(BuildContext context, HistoryRecoveryInventory inventory, int candidates) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    const limit = HistoryRecoveryPreview.pageLimit;
    final rows = inventory.rows;
    // Group only this page by canonical destination ID, never by display name.
    // The original ID-ordered inventory still owns paging and restore authority.
    final groups = <int, List<Map<String, Object?>>>{};
    for (final row in rows) {
      (groups[row['destination_id'] as int] ??= []).add(row);
    }
    final groupedRows = [for (final group in groups.values) ...group];
    final pageIds = rows.where(_candidate).map((row) => row['id'] as int).toSet();
    final deselectPage = _selected.containsAll(pageIds);
    final remaining = limit - _selected.length;
    final fits = pageIds.difference(_selected).length <= remaining;
    final canAct = !_busy && _plan != null;
    final canRestore = canAct && _selected.isNotEmpty;
    final pageCount = (candidates + limit - 1) ~/ limit;
    final disabledReason = remaining == 0
        ? '$limit-message limit reached. Deselect a message to add another.'
        : !fits
        ? 'Only $remaining ${remaining == 1 ? 'slot' : 'slots'} left. Select messages individually or deselect others.'
        : null;
    final header = Padding(
      padding: const EdgeInsets.only(top: 12, bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${candidates == 1 ? '1 possible restore' : '$candidates possible restores'}. '
            'These may have been intentionally deleted. Select only messages you want back.',
            style: TextStyle(color: colors.onSurfaceVariant),
          ),
          if (rows.isNotEmpty)
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (pageCount > 1) ...[
                  IconButton(
                    tooltip: 'Previous page',
                    onPressed: canAct && _pageStarts.length > 1 ? _movePage : null,
                    icon: const Icon(Icons.chevron_left),
                  ),
                  Text('Page ${_pageStarts.length} of $pageCount'),
                  IconButton(
                    tooltip: 'Next page',
                    onPressed: canAct && inventory.hasMore
                        ? () => _movePage(nextAfterId: inventory.nextAfterId!)
                        : null,
                    icon: const Icon(Icons.chevron_right),
                  ),
                ],
                TextButton(
                  onPressed: canAct && pageIds.isNotEmpty && (deselectPage || fits)
                      ? () => setState(() {
                          if (deselectPage) {
                            _selected.removeAll(pageIds);
                          } else {
                            _selected.addAll(pageIds);
                          }
                        })
                      : null,
                  child: Text(deselectPage ? 'Deselect this page' : 'Select this page'),
                ),
              ],
            ),
          if (pageCount > 1 && disabledReason == null)
            Text('Selections carry across pages. Up to $limit per restore.', style: theme.textTheme.bodySmall),
          if (disabledReason != null) Text(disabledReason, style: theme.textTheme.bodySmall),
          if (rows.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Text('No messages available to restore.'),
            ),
        ],
      ),
    );
    return SafeArea(
      top: false,
      bottom: false,
      child: Column(
        children: [
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              itemCount: groupedRows.length + 1,
              itemBuilder: (context, index) {
                if (index == 0) return header;
                final row = groupedRows[index - 1];
                final destinationId = row['destination_id'] as int;
                final title = row['destination_label'] as String? ?? 'Conversation';
                final allSelected = _completeSelections[destinationId]?.every(_selected.contains) ?? false;
                final groupStart = index == 1 || groupedRows[index - 2]['destination_id'] != destinationId;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (groupStart)
                      Padding(
                        padding: const EdgeInsets.only(top: 12, bottom: 6),
                        child: Row(
                          children: [
                            Expanded(child: Semantics(
                              header: true,
                              child: Text(title,
                                style: theme.textTheme.titleSmall?.copyWith(color: colors.onSurfaceVariant),
                                maxLines: 2, overflow: TextOverflow.ellipsis,
                              ),
                            )),
                            IconButton(
                              tooltip: allSelected ? 'Deselect messages in $title' : 'Select all eligible messages in $title',
                              onPressed: canAct ? () => _selectConversation(destinationId) : null,
                              icon: Icon(allSelected ? Icons.deselect : Icons.select_all),
                            ),
                          ],
                        ),
                      )
                    else
                      const Divider(height: 1, indent: 12, endIndent: 12),
                    Material(color: colors.surfaceContainerLow, child: _messageTile(context, row, bulk: true)),
                  ],
                );
              },
            ),
          ),
          if (rows.isNotEmpty || _result != null)
            Material(
              color: colors.surfaceContainer,
              child: SafeArea(
                top: false,
                minimum: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_result case final String result)
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          result,
                          style: theme.textTheme.bodySmall,
                          maxLines: 4,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    if (rows.isNotEmpty)
                      Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 12,
                        runSpacing: 4,
                        children: [
                          Text('${_selected.length} selected', style: theme.textTheme.titleMedium),
                          if (context.iOS)
                            CupertinoButton.filled(
                              color: colors.primary,
                              foregroundColor: canRestore ? colors.onPrimary : colors.onSurfaceVariant,
                              disabledColor: colors.surfaceContainerHighest,
                              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                              onPressed: canRestore ? _confirm : null,
                              child: const Text('Restore selected'),
                            )
                          else
                            FilledButton(
                              onPressed: canRestore ? _confirm : null,
                              child: const Text('Restore selected'),
                            ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _messageTile(BuildContext context, Map<String, Object?> row, {bool bulk = false}) {
    final id = row['id'] as int;
    final colors = Theme.of(context).colorScheme;
    final text = row['text'] as String?;
    final hasText = text?.trim().isNotEmpty == true;
    final linkHost = bulk ? row['link_host'] as String? : null;
    final label = Text(
      linkHost ?? (hasText ? text! : 'Message without text (local #$id)'),
      maxLines: bulk ? 2 : HistoryRecoveryPreview.excerptLimit,
      overflow: bulk ? TextOverflow.ellipsis : null,
      style: TextStyle(color: colors.onSurface),
    );
    final date = row['date_created_us'] as int?;
    final caption = [
      if (!bulk)
        if (row['destination_label'] case final String label) label,
      if (date != null)
        MaterialLocalizations.of(
          context,
        ).formatMediumDate(DateTime.fromMicrosecondsSinceEpoch(date, isUtc: true).toLocal()),
      if (bulk)
        if (row['link_path'] case final String path) path,
    ];
    final detail = caption.isEmpty
        ? null
        : Text(
            caption.join(' • '),
            style: TextStyle(color: colors.onSurfaceVariant),
            maxLines: bulk ? 1 : null,
            overflow: bulk ? TextOverflow.ellipsis : null,
          );
    final checked = _selected.contains(id);
    final enabled = !_busy && _candidate(row) && (checked || _selected.length < HistoryRecoveryPreview.pageLimit);
    void select(bool? value) => setState(() {
      if (value == true) {
        _selected.add(id);
      } else {
        _selected.remove(id);
      }
    });
    final Widget tile;
    if (context.iOS) {
      tile = Semantics(
        checked: checked,
        enabled: enabled,
        child: CupertinoListTile(
          title: label,
          subtitle: detail,
          padding: bulk ? const EdgeInsets.symmetric(horizontal: 12, vertical: 6) : null,
          trailing: Icon(
            checked ? CupertinoIcons.check_mark_circled_solid : CupertinoIcons.circle,
            color: checked ? colors.primary : colors.onSurfaceVariant,
          ),
          onTap: enabled ? () => select(!checked) : null,
        ),
      );
    } else {
      tile = CheckboxListTile(value: checked, onChanged: enabled ? select : null, title: label, subtitle: detail);
    }
    if (!bulk || (!hasText && linkHost == null)) return tile;
    final isLink = linkHost != null;
    return Row(
      children: [
        Expanded(child: tile),
        IconButton(
          tooltip: isLink ? 'View full link' : 'View message',
          icon: Icon(isLink ? Icons.link : Icons.subject),
          onPressed: _busy || _plan == null ? null : () => _viewMessage(id, isLink: isLink),
        ),
      ],
    );
  }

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
        final inventory = snapshot.data!;
        final rows = inventory.rows;
        final counts = snapshot.data!.counts;
        final candidates = (counts['ambiguousUnlinked'] ?? 0) + (counts['ambiguousMisfiled'] ?? 0);
        if (widget.chatGuid == null) return _bulkReview(context, inventory, candidates);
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
            if (snapshot.data!.hasMore || _pageStarts.length > 1)
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  TextButton(
                    onPressed: _busy || _plan == null || _pageStarts.length == 1 ? null : _movePage,
                    child: const Text('Previous page'),
                  ),
                  TextButton(
                    onPressed: _busy || _plan == null || !snapshot.data!.hasMore
                        ? null
                        : () => _movePage(nextAfterId: snapshot.data!.nextAfterId!),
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
                      itemBuilder: (context, index) => _messageTile(context, rows[index]),
                    ),
            ),
          ],
        );
      },
    ),
  );
}
