import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../l10n/app_strings_scope.dart';
import '../models/models.dart';
import '../services/batch_hash_service.dart';
import '../util/formatting.dart';
import '../util/platform_pickers.dart';
import '../widgets/empty_state.dart';
import '../widgets/status_chip.dart';

/// Lists recorded rename batches and offers undo.
///
/// Opened from the rename page rather than the bottom navigation: recording only
/// matters after a rename, so it lives next to the action that creates records.
class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key, required this.service});

  final BatchHashService service;

  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> {
  late Future<List<HistoryBatchModel>> _future;
  bool _busy = false;
  String? _message;

  /// Batches ticked for a selective export or delete.
  ///
  /// Empty means "everything", which is what the plain export and the undo
  /// buttons already act on. A non-empty set narrows both actions to it.
  final Set<String> _selected = <String>{};

  @override
  void initState() {
    super.initState();
    _future = widget.service.loadHistory();
  }

  /// The last path segment of [root], for use as a title.
  ///
  /// A full path is long and the trailing segment is the part that names the
  /// folder. A SAF tree URI is handled the same way: its last segment is the
  /// document id, whose part after the colon is the folder name.
  static String _folderLabel(String root) {
    final String trimmed = root.trim();
    if (trimmed.isEmpty) {
      return root;
    }
    final String withoutTrailing = trimmed.endsWith('/')
        ? trimmed.substring(0, trimmed.length - 1)
        : trimmed;
    final String last = withoutTrailing.split(RegExp(r'[/\\]')).last;
    // A local directory name is not a URI component. `100% done` or `a%zz`
    // would throw ArgumentError here and take the whole history page down, so
    // decoding is attempted and simply skipped when the name is not encoded.
    String decoded = last;
    try {
      decoded = Uri.decodeComponent(last);
    } on ArgumentError {
      decoded = last;
    } on FormatException {
      decoded = last;
    }
    final int colon = decoded.lastIndexOf(':');
    final String name = colon >= 0 ? decoded.substring(colon + 1) : decoded;
    return name.isEmpty ? root : name;
  }

  Future<void> _undo(HistoryBatchModel batch) async {
    final String id = batch.id;
    final String undoneMessage = context.strings(
      'history.undoneBatch',
      args: <String, String>{'id': id},
    );
    final String rejectedMessage = context.strings(
      'history.undoRejected',
      args: <String, String>{'id': id},
    );
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final bool undone = await widget.service.undoBatch(batch.id);
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _message = undone ? undoneMessage : rejectedMessage;
        _future = widget.service.loadHistory();
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _message = context.strings(
          'history.undoFailed',
          args: <String, String>{'error': '$error'},
        );
      });
    }
  }

  /// Delete one batch after confirming.
  ///
  /// The files are not touched, but the record holds the only copy of the
  /// original names, so the batch can never be undone afterwards. That is worth
  /// one confirmation.
  Future<void> _delete(HistoryBatchModel batch) async {
    final bool confirmed =
        await showDialog<bool>(
          context: context,
          builder: (BuildContext context) => AlertDialog(
            title: Text(context.strings('history.deleteTitle')),
            content: Text(context.strings('history.deleteBody')),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: Text(context.strings('common.cancel')),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: Text(context.strings('history.delete')),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed || !mounted) {
      return;
    }
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final bool deleted = await widget.service.deleteRenameBatch(batch.id);
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _selected.remove(batch.id);
        _message = deleted
            ? context.strings('history.deleteDone')
            : context.strings('history.deleteFailed');
        if (deleted) {
          _future = widget.service.loadHistory();
        }
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _message = context.strings('history.deleteFailed');
      });
    }
  }

  /// Write the log to a JSON file the user picks.
  ///
  /// The export is the payload a future import reads back, so it is written as
  /// plain JSON with no app-specific envelope: a user can inspect or diff it.
  Future<void> _exportLog() async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      // A non-empty selection narrows the document to those batches; an empty
      // one means everything, which is what the button did before.
      final String? json = await widget.service.exportRenameLog(
        batchIds: _selected.isEmpty ? null : _selected,
      );
      if (!mounted) {
        return;
      }
      if (json == null) {
        // A null export means there is no log to write, and saying nothing at
        // all is what made the button look broken: the tap cleared the spinner
        // and the page stayed exactly as it was.
        setState(() {
          _busy = false;
          _message = context.strings('rename.logExportEmpty');
        });
        return;
      }
      // Saved through the platform dialog, not a folder plus File.write: on
      // Android the app has no write grant for a folder picked from shared
      // storage, so that path fails with errno 1.
      final String? saved = await PlatformPickers.saveBytes(
        suggestedName: 'batchhash-rename-log.json',
        bytes: utf8.encode(json),
      );
      if (!mounted) {
        return;
      }
      if (saved == null) {
        // The user cancelled, or the platform refused to write. Either way the
        // tap must leave a trace, otherwise "nothing happened" is the only
        // thing they can conclude.
        setState(() {
          _busy = false;
          _message = context.strings('rename.logExportCancelled');
        });
        return;
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _message = context.strings('rename.logExported');
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _message = context.strings(
          'rename.importFailed',
          args: <String, String>{'error': '$error'},
        );
      });
    }
  }

  /// Read a log document and hand it to the service.
  Future<void> _importLog() async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final List<String> picked = await PlatformPickers.files(
        () async => const <String>[],
      );
      if (!mounted) {
        return;
      }
      if (picked.isEmpty) {
        setState(() {
          _busy = false;
        });
        return;
      }
      final String json = await File(picked.first).readAsString();
      final RenameLogImportResult result = await widget.service
          .importRenameLog(json);
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        // The counts are the whole point: "imported" with no numbers cannot
        // tell a real restore from a file that was already there.
        _message = context.strings(
          'rename.logImported',
          args: <String, String>{
            'batches': '${result.batches}',
            'skipped': '${result.skipped}',
          },
        );
        _future = widget.service.loadHistory();
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _message = context.strings(
          'rename.importFailed',
          args: <String, String>{'error': '$error'},
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final String? message = _message;
    return Scaffold(
      appBar: AppBar(
        title: Text(context.strings('history.title')),
        actions: <Widget>[
          IconButton(
            key: const ValueKey<String>('history-export-log'),
            onPressed: _busy ? null : _exportLog,
            icon: const Icon(Icons.upload_file_outlined),
            tooltip: context.strings('rename.exportLog'),
          ),
          IconButton(
            key: const ValueKey<String>('history-import-log'),
            onPressed: _busy ? null : _importLog,
            icon: const Icon(Icons.download_outlined),
            tooltip: context.strings('rename.importLog'),
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              context.strings('history.subtitle'),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            if (message != null) ...<Widget>[
              const SizedBox(height: 12),
              Card(
                color: scheme.secondaryContainer,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    message,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSecondaryContainer,
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 12),
            Expanded(
              child: FutureBuilder<List<HistoryBatchModel>>(
                future: _future,
                builder:
                    (
                      BuildContext context,
                      AsyncSnapshot<List<HistoryBatchModel>> snapshot,
                    ) {
                      if (snapshot.connectionState != ConnectionState.done) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      final Object? error = snapshot.error;
                      if (error != null) {
                        return Center(
                          child: Text(
                            context.strings(
                              'history.loadFailed',
                              args: <String, String>{'error': '$error'},
                            ),
                          ),
                        );
                      }
                      final List<HistoryBatchModel> batches =
                          snapshot.data ?? const <HistoryBatchModel>[];
                      if (batches.isEmpty) {
                        return EmptyState(
                          icon: Icons.history,
                          title: context.strings('history.noBatches'),
                          message: context.strings('history.noBatchesHint'),
                        );
                      }
                      return ListView.separated(
                        itemCount: batches.length,
                        separatorBuilder: (BuildContext context, int index) =>
                            const SizedBox(height: 8),
                        itemBuilder: (BuildContext context, int index) {
                          final HistoryBatchModel batch = batches[index];
                          final String fileCountLabel = context.strings(
                            'history.fileCount',
                            args: <String, String>{
                              'count': '${batch.fileCount}',
                            },
                          );
                          final String renamedLabel = context.strings(
                            'history.renamedCount',
                            args: <String, String>{
                              'count': '${batch.appliedCount}',
                            },
                          );
                          final String createdLabel = formatTimestamp(
                            batch.createdAt,
                            fallback: context.strings('common.unknown'),
                          );
                          return Card(
                            child: ListTile(
                              leading: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  Checkbox(
                                    key: ValueKey<String>(
                                      'history-select-${batch.id}',
                                    ),
                                    value: _selected.contains(batch.id),
                                    onChanged: (bool? checked) {
                                      setState(() {
                                        if (checked == true) {
                                          _selected.add(batch.id);
                                        } else {
                                          _selected.remove(batch.id);
                                        }
                                      });
                                    },
                                  ),
                                  Icon(
                                    batch.undone
                                        ? Icons.undo
                                        : Icons.history,
                                    color: batch.undone
                                        ? scheme.outline
                                        : scheme.tertiary,
                                  ),
                                ],
                              ),
                              // The folder is what the user remembers; the
                              // batch id is a UUID they never saw. Only a log
                              // written before the root column existed has no
                              // folder to show, and that falls back to the id.
                              title: Text(
                                batch.root.isEmpty
                                    ? context.strings(
                                        'history.batch',
                                        args: <String, String>{
                                          'id': batch.id,
                                        },
                                      )
                                    : _folderLabel(batch.root),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                '$fileCountLabel · $renamedLabel · $createdLabel',
                              ),
                              trailing: batch.undone
                                  ? StatusChip(
                                      label: context.strings('history.undone'),
                                      color: scheme.outline,
                                    )
                                  : Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: <Widget>[
                                        TextButton(
                                          onPressed: _busy
                                              ? null
                                              : () => _undo(batch),
                                          child: Text(
                                            context.strings('history.undo'),
                                          ),
                                        ),
                                        IconButton(
                                          key: ValueKey<String>(
                                            'history-delete-${batch.id}',
                                          ),
                                          tooltip: context.strings(
                                            'history.delete',
                                          ),
                                          icon: const Icon(
                                            Icons.delete_outline,
                                            size: 20,
                                          ),
                                          onPressed: _busy
                                              ? null
                                              : () => _delete(batch),
                                        ),
                                      ],
                                    ),
                            ),
                          );
                        },
                      );
                    },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
