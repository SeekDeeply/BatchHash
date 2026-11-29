import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../l10n/app_strings_scope.dart';
import '../models/models.dart';
import '../util/formatting.dart';
import '../util/platform_pickers.dart';
import '../widgets/empty_state.dart';
import '../widgets/path_input_dialog.dart';
import '../widgets/summary_card.dart';

/// Report export page. Formats are chosen with checkboxes and exported on
/// demand; the page stays read only until the user taps Export.
///
/// All copy, including the export result and error messages, is resolved from
/// the active locale with `context.strings`. The destination comes from the
/// system folder picker, with the in-app path chooser as the fallback when the
/// plugin is unavailable; every exported file can be copied to the clipboard or
/// revealed in the desktop file manager.
class ReportPage extends StatefulWidget {
  const ReportPage({super.key, required this.state});

  final BatchHashAppState state;

  @override
  State<ReportPage> createState() => _ReportPageState();
}

class _ReportPageState extends State<ReportPage> {
  final Set<ReportFormat> _formats = <ReportFormat>{
    ReportFormat.json,
    ReportFormat.csv,
  };
  bool _exporting = false;
  String? _error;
  String? _message;
  List<ExportedReport> _exported = const <ExportedReport>[];

  /// True on desktop platforms where a file manager can be launched.
  static bool get _canOpenFolder =>
      Platform.isLinux || Platform.isMacOS || Platform.isWindows;

  /// Ask for an export destination, preferring the native folder picker.
  ///
  /// The in-app dialog is only the fallback when the system picker cannot run.
  /// A cancelled pick returns null and must leave the stored destination alone.
  Future<void> _chooseDirectory() async {
    final BatchHashAppState app = widget.state;
    final String? picked = await PlatformPickers.directory(
      () async {
        if (!mounted) {
          return null;
        }
        return PathInputDialog.show(
          context,
          title: context.strings('report.destination'),
          hintText: context.strings('path.hint.destination'),
          helperText: context.strings('path.destinationHelper'),
          initialValue: app.exportDirectory.value,
          allowEmpty: true,
          suggestions: app.recentPaths.value,
        );
      },
    );
    if (!mounted) {
      return;
    }
    if (picked == null) {
      return;
    }
    final String trimmed = picked.trim();
    app.exportDirectory.value = trimmed;
    if (trimmed.isNotEmpty) {
      app.rememberPath(trimmed);
    }
  }

  Future<void> _export(ReportModel report) async {
    // Ask for the destination first when none was chosen. Exporting silently
    // into the app support directory was the complaint: the file lands in a
    // path nobody can find, so the export looks like it did nothing.
    String directory = widget.state.exportDirectory.value.trim();
    // Android never uses a chosen directory: the export goes through the system
    // document provider, which asks for the destination itself. Forcing the
    // picker first made the user choose a folder that was then discarded.
    if (directory.isEmpty && !Platform.isAndroid) {
      await _chooseDirectory();
      if (!mounted) {
        return;
      }
      directory = widget.state.exportDirectory.value.trim();
      if (directory.isEmpty) {
        // The user cancelled the picker. Say so instead of exporting elsewhere.
        setState(() {
          _message = null;
          _error = context.strings('report.pickBeforeExport');
        });
        return;
      }
    }

    setState(() {
      _exporting = true;
      _error = null;
      _message = null;
    });
    try {
      final String locale = Localizations.localeOf(context).languageCode;
      // Android cannot write into a folder picked from shared storage: the app
      // holds no write grant there, so the same export that works on desktop
      // fails with errno 1. Render each format in memory and hand the bytes to
      // the system document provider instead.
      final List<ExportedReport> files;
      if (Platform.isAndroid) {
        files = <ExportedReport>[];
        for (final ReportFormat format in _formats) {
          final String text = await widget.state.service.renderReport(
            report: report,
            format: format,
            locale: locale,
          );
          // The format name is part of the file name because two formats share
          // an extension: `txt` and `tree` both write `.txt`, so an extension-only
          // name would silently overwrite the first file with the second.
          final String name = 'batchhash-report-${format.name}.${format.fileExtension}';
          final String? saved = await PlatformPickers.saveBytes(
            suggestedName: name,
            bytes: utf8.encode(text),
          );
          if (saved == null) {
            // The user backed out of one file; keep what was already written
            // instead of pretending the whole export failed.
            break;
          }
          files.add(ExportedReport(format: format, path: saved));
        }
      } else {
        files = await widget.state.service.exportReport(
          report: report,
          formats: Set<ReportFormat>.of(_formats),
          directory: directory,
          // The human-readable formats follow the UI language; the machine
          // formats ignore it, so passing the active code is always correct.
          locale: locale,
        );
      }
      if (!mounted) {
        return;
      }
      final String exportedMessage = context.strings(
        'report.exportedCount',
        args: <String, String>{'count': '${files.length}'},
      );
      setState(() {
        _exporting = false;
        _exported = files;
        _message = exportedMessage;
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      final String failure = context.strings(
        'report.exportFailed',
        args: <String, String>{'error': '$error'},
      );
      setState(() {
        _exporting = false;
        _error = failure;
      });
    }
  }

  Future<void> _copyPath(String path) async {
    await Clipboard.setData(ClipboardData(text: path));
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(context.strings('report.pathCopied'))),
    );
  }

  Future<void> _openContainingFolder(String path) async {
    final String directory = _parentDirectory(path);
    try {
      final ProcessResult result;
      if (Platform.isMacOS) {
        result = await Process.run('open', <String>[directory]);
      } else if (Platform.isWindows) {
        result = await Process.run('explorer', <String>[directory]);
      } else {
        result = await Process.run('xdg-open', <String>[directory]);
      }
      // A non-zero exit means the opener refused (no file manager, a path that
      // vanished). Reporting success there leaves the user clicking a button
      // that does nothing.
      if (result.exitCode != 0) {
        throw StateError(
          'opener exited with ${result.exitCode}: ${result.stderr}',
        );
      }
    } catch (error) {
      if (!mounted) {
        return;
      }
      final String failure = context.strings(
        'report.openFolderFailed',
        args: <String, String>{'error': '$error'},
      );
      setState(() {
        _error = failure;
      });
    }
  }

  String _parentDirectory(String path) {
    final int separator = path.lastIndexOf(RegExp(r'[/\\]'));
    if (separator < 0) {
      return path;
    }
    if (separator == 0) {
      // `/report.json` lives in the filesystem root; its parent is `/`, not the
      // empty string, which would make the opener fail on a relative path.
      return path.substring(0, 1);
    }
    return path.substring(0, separator);
  }

  void _toggleFormat(ReportFormat format, bool selected) {
    setState(() {
      if (selected) {
        _formats.add(format);
      } else {
        _formats.remove(format);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    return ValueListenableBuilder<ReportModel?>(
      valueListenable: widget.state.report,
      builder: (BuildContext context, ReportModel? report, Widget? child) {
        final String? error = _error;
        final String? message = _message;
        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                context.strings('report.title'),
                style: theme.textTheme.headlineSmall,
              ),
              const SizedBox(height: 4),
              Text(
                context.strings('report.subtitle'),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              if (report == null) ...<Widget>[
                const SizedBox(height: 48),
                EmptyState(
                  icon: Icons.description_outlined,
                  title: context.strings('report.noReport'),
                  message: context.strings('report.noReportHint'),
                ),
              ] else ...<Widget>[
                const SizedBox(height: 16),
                SummaryCard(
                  title: context.strings('report.section'),
                  metrics: <SummaryMetric>[
                    SummaryMetric(
                      label: context.strings('report.schemaVersion'),
                      value: '${report.schemaVersion}',
                    ),
                    SummaryMetric(
                      label: context.strings('metric.files'),
                      value: '${report.entries.length}',
                    ),
                    SummaryMetric(
                      label: context.strings('hash.algorithms'),
                      value: report.algorithms.isEmpty
                          ? context.strings('common.notAvailable')
                          : report.algorithms.join(', '),
                    ),
                    SummaryMetric(
                      label: context.strings('report.generated'),
                      value: formatTimestamp(
                        report.generatedAt,
                        fallback: context.strings('common.unknown'),
                      ),
                    ),
                    SummaryMetric(
                      label: context.strings('report.root'),
                      value: report.root,
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                Text(
                  context.strings('report.formats'),
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                for (final ReportFormat format in ReportFormat.values)
                  CheckboxListTile(
                    key: ValueKey<String>('report-format-${format.name}'),
                    value: _formats.contains(format),
                    onChanged: _exporting
                        ? null
                        : (bool? selected) =>
                              _toggleFormat(format, selected ?? false),
                    title: Text(format.label),
                    subtitle: Text(
                      context.strings('report.format.${format.name}'),
                    ),
                    secondary: Icon(_iconFor(format)),
                    controlAffinity: ListTileControlAffinity.leading,
                    contentPadding: EdgeInsets.zero,
                  ),
                const SizedBox(height: 16),
                _buildDestination(theme),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    FilledButton.icon(
                      key: const ValueKey<String>('report-export-button'),
                      onPressed: _formats.isEmpty || _exporting
                          ? null
                          : () => _export(report),
                      icon: const Icon(Icons.download),
                      label: Text(
                        _exporting
                            ? context.strings('report.exporting')
                            : context.strings('report.export'),
                      ),
                    ),
                    if (_formats.isNotEmpty)
                      Text(
                        context.strings(
                          'report.selectedFormats',
                          args: <String, String>{
                            'count': '${_formats.length}',
                          },
                        ),
                        style: theme.textTheme.bodySmall,
                      ),
                  ],
                ),
                if (error != null) ...<Widget>[
                  const SizedBox(height: 12),
                  _InlineMessage(message: error, isError: true),
                ],
                if (message != null) ...<Widget>[
                  const SizedBox(height: 12),
                  _InlineMessage(message: message, isError: false),
                ],
                if (_exported.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 16),
                  Card(
                    child: Column(
                      children: <Widget>[
                        for (final ExportedReport exported in _exported)
                          ListTile(
                            key: ValueKey<String>(
                              'report-exported-${exported.path}',
                            ),
                            dense: true,
                            leading: Icon(
                              exported.format == null
                                  ? Icons.storage
                                  : _iconFor(exported.format!),
                            ),
                            title: Text(
                              exported.path,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            // A companion file has no report format; naming it
                            // "json" for a SQLite database was a lie the user
                            // could act on and be misled by.
                            subtitle: Text(
                              exported.format?.label ??
                                  context.strings('report.companionFile'),
                            ),
                            onTap: () => _copyPath(exported.path),
                            trailing: _canOpenFolder
                                ? IconButton(
                                    key: ValueKey<String>(
                                      'report-open-folder-${exported.path}',
                                    ),
                                    tooltip: context.strings(
                                      'report.openFolder',
                                    ),
                                    icon: const Icon(Icons.folder_open),
                                    onPressed: () =>
                                        _openContainingFolder(exported.path),
                                  )
                                : null,
                          ),
                      ],
                    ),
                  ),
                ],
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildDestination(ThemeData theme) {
    // The card listens to the notifier, so it always shows the effective
    // destination of the next export: the chosen folder verbatim, or the app
    // default label while the user has not chosen one.
    return ValueListenableBuilder<String>(
      valueListenable: widget.state.exportDirectory,
      builder: (BuildContext context, String directory, Widget? child) {
        final String trimmed = directory.trim();
        final String value = trimmed.isEmpty
            ? context.strings('report.destinationDefault')
            : trimmed;
        return Card(
          key: const ValueKey<String>('report-destination'),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  context.strings('report.destination'),
                  style: theme.textTheme.labelLarge,
                ),
                const SizedBox(height: 4),
                Text(value, maxLines: 1, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(
                    key: const ValueKey<String>('report-choose-destination'),
                    onPressed: _exporting ? null : _chooseDirectory,
                    icon: const Icon(Icons.folder_open_outlined),
                    label: Text(context.strings('report.chooseDestination')),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  IconData _iconFor(ReportFormat format) => switch (format) {
    ReportFormat.json => Icons.data_object,
    ReportFormat.csv => Icons.table_chart,
    ReportFormat.markdown => Icons.notes,
    ReportFormat.txt => Icons.text_snippet,
    ReportFormat.md5sum => Icons.tag,
    ReportFormat.bsd => Icons.checklist,
    ReportFormat.tree => Icons.account_tree_outlined,
  };
}

class _InlineMessage extends StatelessWidget {
  const _InlineMessage({required this.message, required this.isError});

  final String message;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Color background = isError
        ? scheme.errorContainer
        : scheme.secondaryContainer;
    final Color foreground = isError
        ? scheme.onErrorContainer
        : scheme.onSecondaryContainer;
    return Card(
      color: background,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Text(
          message,
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: foreground),
        ),
      ),
    );
  }
}
