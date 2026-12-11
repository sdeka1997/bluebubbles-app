import 'dart:io';

import 'package:bluebubbles/app/layouts/conversation_details/widgets/history_recovery_preview.dart';
import 'package:bluebubbles/app/layouts/settings/widgets/settings_widgets.dart';
import 'package:bluebubbles/app/layouts/settings/widgets/content/next_button.dart';
import 'package:bluebubbles/app/wrappers/bb_app_bar.dart';
import 'package:bluebubbles/database/sqlite/chat_repo.dart';
import 'package:bluebubbles/database/sqlite/db.dart';
import 'package:bluebubbles/database/sqlite/message_repair_inventory.dart';
import 'package:bluebubbles/database/store/messaging_store.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/backend/check_pending_send_status.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/ui/message/send_status_projection.dart';
import 'package:dio/dio.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

Future<Map<String, String>> _readRepairTitles(DbReader db, List<RepairConversation> rows) async {
  try {
    final chats = await ChatRepo(db).byIds(rows.map((row) => row.chatId));
    final titles = <String, String>{};
    for (final row in rows) {
      final chat = chats[row.chatId];
      if (chat == null || chat.guid != row.chatGuid) continue;
      final hasName = chat.currentName?.trim().isNotEmpty ?? false;
      final identifier = chat.chatIdentifier;
      if (!hasName && chat.people.isEmpty &&
          (identifier == null || identifier.isEmpty || RegExp(r'^chat[0-9]+$').hasMatch(identifier))) {
        titles[row.chatGuid] = 'Unnamed conversation';
      } else {
        titles[row.chatGuid] = chat.getTitle();
      }
    }
    return titles;
  } catch (_) {
    // Titles are presentation-only. A failed lookup must not hide repair candidates.
    return const {};
  }
}


class MessageRepairPanel extends StatefulWidget {
  const MessageRepairPanel({super.key, this.store, this.api, this.backupDirectory});
  final MessagingStore? store;
  final MessageApi? api;
  final Directory? backupDirectory;

  @override
  State<MessageRepairPanel> createState() => _MessageRepairPanelState();
}

class _MessageRepairPanelState extends State<MessageRepairPanel> {
  late final _store = widget.store ?? MessagingStore.current;
  final _pageStarts = [0];
  RepairPage<RepairConversation>? _history;
  Map<String, String> _historyTitles = const {};
  int _statusCeiling = 0;
  int _pending = 0;
  int _excluded = 0;
  int _unknownOrigin = 0;
  bool _loading = false;
  String? _scanError;
  String? _checkError;
  CancelToken? _check;
  SendStatusCheckCounts? _counts;

  Future<Map<String, String>> _titlesFor(RepairPage<RepairConversation> page) =>
      _store.db.readOffIsolate(page.items, _readRepairTitles);

  Future<void> _scan() async {
    if (_loading || _check != null) return;
    setState(() {
      _loading = true;
      _history = null;
      _scanError = _checkError = null;
      _counts = null;
      _pageStarts.removeRange(1, _pageStarts.length);
    });
    try {
      final scan = await scanMessageRepair(_store.db);
      final titles = await _titlesFor(scan.history);
      if (!mounted) return;
      setState(() {
        _history = scan.history;
        _historyTitles = titles;
        _statusCeiling = scan.ceiling;
        _pending = scan.pending;
        _excluded = scan.excluded;
        _unknownOrigin = scan.unknownOrigin;
      });
    } catch (_) {
      if (mounted) setState(() => _scanError = 'Could not scan this device. No repair was run.');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _page(int afterId, {required bool forward}) async {
    if (_loading || _check != null) return;
    setState(() {
      _loading = true;
      _scanError = null;
    });
    try {
      final page = await pageRepairHistory(_store.db, afterId);
      final titles = await _titlesFor(page);
      if (!mounted) return;
      setState(() {
        _history = page;
        _historyTitles = titles;
        if (forward) {
          _pageStarts.add(afterId);
        } else {
          _pageStarts.removeLast();
        }
      });
    } catch (_) {
      if (mounted) setState(() => _scanError = 'Could not load the next results. Rescan to retry.');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _review(RepairConversation? conversation) async {
    Widget page(BuildContext _) => conversation == null
        ? HistoryRecoveryReviewPage.bulk(db: _store.db, backupDirectory: widget.backupDirectory)
        : HistoryRecoveryReviewPage(
            chatGuid: conversation.chatGuid,
            db: _store.db,
            backupDirectory: widget.backupDirectory,
          );
    await Navigator.of(
      context,
    ).push(context.iOS ? CupertinoPageRoute<void>(builder: page) : MaterialPageRoute<void>(builder: page));
    if (mounted) await _scan();
  }

  Future<void> _checkAll() async {
    if (_check != null || _loading || _pending == 0) return;
    final token = CancelToken();
    setState(() {
      _check = token;
      _checkError = null;
      _counts = const SendStatusCheckCounts();
    });
    try {
      final result = await checkPendingSendStatus(
        widget.api ?? HttpSvc.message,
        _store,
        _statusCeiling,
        cancelToken: token,
        applyToDisplay: projectRefreshedSendStatus,
        onProgress: (counts) {
          if (mounted) setState(() => _counts = counts);
        },
      );
      if (mounted) setState(() => _counts = result);
    } catch (_) {
      if (mounted) setState(() => _checkError = 'Check stopped early. Completed updates are kept.');
    } finally {
      if (mounted) setState(() => _check = null);
    }
  }

  @override
  void dispose() {
    _check?.cancel();
    super.dispose();
  }

  Widget _button(String label, VoidCallback? action) {
    if (!context.iOS) return TextButton(onPressed: action, child: Text(label));
    final colors = Theme.of(context).colorScheme;
    return CupertinoButton.filled(
      color: colors.primary,
      foregroundColor: action != null ? colors.onPrimary : colors.onSurfaceVariant,
      disabledColor: colors.surfaceContainerHighest,
      onPressed: action,
      child: Text(label),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final history = _history;
    final counts = _counts;
    final checking = _check != null;
    final busy = _loading || checking;
    return Scaffold(
      appBar: BBAppBar(titleText: 'Message Repair', backgroundColor: colors.surface, leading: buildBackButton(context)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const Text(
              'Scan messages already on this device. Scanning does not contact the server or change messages.',
            ),
            Align(alignment: Alignment.centerLeft, child: _button('Scan this device', busy ? null : _scan)),
            if (_loading) const LinearProgressIndicator(),
            if (_scanError != null) Text(_scanError!),
            if (history != null) ...[
              Text('Stuck on Sending', style: Theme.of(context).textTheme.titleLarge),
              Text(
                _pending == 0
                    ? 'No stuck sends found.'
                    : '$_pending outgoing ${_pending == 1 ? 'message' : 'messages'} to check.',
              ),
              if (_pending > 0)
                Align(alignment: Alignment.centerLeft, child: _button('Check all', busy ? null : _checkAll)),
              if (checking) ...[
                const LinearProgressIndicator(),
                Align(
                  alignment: Alignment.centerLeft,
                  child: _button(
                    'Stop checking',
                    _check!.isCancelled
                        ? null
                        : () {
                            setState(() => _check!.cancel());
                          },
                  ),
                ),
              ],
              if (_checkError != null) Text(_checkError!),
              if (counts != null) ...[
                Text(
                  checking
                      ? 'Checking… ${counts.checked} checked'
                      : '${counts.cancelled ? 'Stopped · ' : ''}${counts.checked} checked',
                ),
                Text('${counts.updated} updated'),
                Text('${counts.alreadyOnDevice} already up to date on this device'),
                Text('${counts.unchanged} without newer status'),
                Text('${counts.unavailable} unavailable'),
                if (counts.displayFailures > 0)
                  const Text('Some indicators could not refresh. Reopen those conversations.'),
              ],
              const Divider(),
              Text('Missing history', style: Theme.of(context).textTheme.titleLarge),
              if (history.items.isEmpty) const Text('No recoverable messages found.'),
              if (history.items.isNotEmpty)
                SettingsSection(
                  backgroundColor: colors.surfaceContainer,
                  children: [
                    SettingsTile(
                      title: 'Review across chats',
                      subtitle: 'Select messages and restore them together',
                      trailing: const NextButton(),
                      onTap: busy ? null : () => _review(null),
                    ),
                    for (final conversation in history.items) ...[
                      const SettingsDivider(),
                      SettingsTile(
                        title: _historyTitles[conversation.chatGuid] ?? conversation.label,
                        subtitle: '${conversation.count} possible ${conversation.count == 1 ? 'restore' : 'restores'}',
                        trailing: const NextButton(),
                        onTap: busy ? null : () => _review(conversation),
                      ),
                    ],
                  ],
                ),
              ExpansionTile(
                title: const Text('About these results'),
                children: [
                  const ListTile(title: Text('Only messages already downloaded to this device can be found.')),
                  if (_excluded > 0) ListTile(title: Text('$_excluded excluded from restoration.')),
                  if (_unknownOrigin > 0)
                    ListTile(title: Text('$_unknownOrigin cannot be matched to a live conversation.')),
                ],
              ),
              if (_pageStarts.length > 1 || history.nextAfterId != null)
                Wrap(
                  children: [
                    _button(
                      'Previous page',
                      busy || _pageStarts.length == 1
                          ? null
                          : () => _page(_pageStarts[_pageStarts.length - 2], forward: false),
                    ),
                    _button(
                      'Next page',
                      busy || history.nextAfterId == null ? null : () => _page(history.nextAfterId!, forward: true),
                    ),
                  ],
                ),
            ],
          ],
        ),
      ),
    );
  }
}
