import 'dart:async';

import '../models/models.dart';
import '../models/operation_log.dart';
import 'batch_hash_service.dart';
import 'operation_log_store.dart';

/// Decorator that records every service call to [OperationLogStore].
///
/// Wrapping the service instead of logging at each call site means a page
/// cannot forget to record an operation, and the recorded result is the real
/// outcome: a thrown error is logged as a failure before it propagates.
class LoggingBatchHashService implements BatchHashService {
  LoggingBatchHashService({required this.inner, required this.store});

  /// Real service performing the work.
  final BatchHashService inner;

  /// Destination for the audit trail.
  final OperationLogStore store;

  /// Run [body], record the outcome, and rethrow failures unchanged.
  /// [succeeded] decides the recorded status when the operation can fail
  /// without throwing. `undoBatch` returns `false` for "the undo was refused",
  /// which is a failed operation even though the future completed normally;
  /// recording it as success made the history claim a rollback that never ran.
  Future<T> _record<T>(
    String kind,
    Future<T> Function() body, {
    String? Function(T value)? detail,
    List<HashDigestRecord> Function(T value)? digests,
    bool Function(T value)? succeeded,
  }) async {
    final DateTime startedAt = DateTime.now();
    final Stopwatch watch = Stopwatch()..start();
    try {
      final T value = await body();
      watch.stop();
      final bool ok = succeeded?.call(value) ?? true;
      await store.append(
        OperationLogEntry(
          kind: kind,
          status: ok,
          startedAt: startedAt,
          detail: ok ? detail?.call(value) : '$kind was refused',
          durationMs: watch.elapsedMilliseconds,
          hashes: digests?.call(value) ?? const <HashDigestRecord>[],
        ),
      );
      return value;
    } catch (error) {
      watch.stop();
      await store.append(
        OperationLogEntry(
          kind: kind,
          status: false,
          startedAt: startedAt,
          detail: '$error',
          durationMs: watch.elapsedMilliseconds,
        ),
      );
      rethrow;
    }
  }

  @override
  Future<HardwareInfoModel> probeHardware() =>
      _record('op.probe', inner.probeHardware);

  @override
  Future<RenderingHardwareModel> probeRenderingHardware() =>
      _record('op.probeRendering', inner.probeRenderingHardware);

  @override
  Future<List<AlgorithmInfo>> listAlgorithms() =>
      _record('op.listAlgorithms', inner.listAlgorithms);

  @override
  Future<List<BatchEntry>> scanDirectory(String path, {bool recursive = false}) {
    return _record(
      'op.scan',
      () => inner.scanDirectory(path, recursive: recursive),
      detail: (List<BatchEntry> entries) => '$path · ${entries.length}',
    );
  }

  @override
  Future<List<BatchEntry>> scanFiles(List<String> paths) {
    return _record(
      'op.scanFiles',
      () => inner.scanFiles(paths),
      detail: (List<BatchEntry> entries) => '${entries.length}',
    );
  }

  @override
  String get lastScannedRoot => inner.lastScannedRoot;

  @override
  Future<List<BatchEntry>?> scanSafTree({
    required String treeUri,
    int maxDepth = 8,
  }) {
    return _record(
      'op.scanSafTree',
      () => inner.scanSafTree(treeUri: treeUri, maxDepth: maxDepth),
      detail: (List<BatchEntry>? entries) =>
          entries == null ? 'unavailable' : '${entries.length} entries',
    );
  }

  @override
  Future<List<BatchEntry>> hashSafEntries({
    required String treeUri,
    required List<BatchEntry> entries,
    required List<String> algorithms,
  }) {
    return _record(
      'op.hashSafEntries',
      () => inner.hashSafEntries(
        treeUri: treeUri,
        entries: entries,
        algorithms: algorithms,
      ),
      detail: (List<BatchEntry> hashed) => '${hashed.length} entries',
    );
  }
  @override
  Stream<HashProgress> computeHashes({
    required List<BatchEntry> entries,
    required List<String> algorithms,
    bool forceSoftware = false,
  }) {
    // Digests only exist once the run finishes, so the samples are watched and
    // the log entry is written at the end rather than when the call starts.
    final DateTime startedAt = DateTime.now();
    final Stopwatch watch = Stopwatch()..start();
    // Keyed by path so a re-reported entry replaces its earlier sample instead
    // of duplicating it; a batch reports each file once per algorithm set.
    final Map<String, BatchEntry> latestByPath = <String, BatchEntry>{};

    /// Returns the write, so the stream can stay open until it lands.
    ///
    /// Closing the stream first would let a caller read the log before the
    /// entry exists, which is a real race: a hash run that finishes and is
    /// followed immediately by a history refresh would show nothing.
    Future<void> record({required bool ok, Object? error}) {
      watch.stop();
      final List<BatchEntry> finished = latestByPath.values.toList(growable: false);
      final ({List<HashDigestRecord> records, int truncated}) collected =
          collectDigests(finished);
      return store.append(
        OperationLogEntry(
          kind: 'op.hash',
          status: ok,
          startedAt: startedAt,
          detail: error == null ? '${finished.length} files' : '$error',
          durationMs: watch.elapsedMilliseconds,
          hashes: collected.records,
          hashesTruncated: collected.truncated,
        ),
      );
    }

    return inner
        .computeHashes(
          entries: entries,
          algorithms: algorithms,
          forceSoftware: forceSoftware,
        )
        .transform(
          StreamTransformer<HashProgress, HashProgress>.fromHandlers(
            handleData: (HashProgress progress, EventSink<HashProgress> sink) {
              for (final BatchEntry entry in progress.entries) {
                if (entry.hashes.isNotEmpty) {
                  latestByPath[entry.path] = entry;
                }
              }
              sink.add(progress);
            },
            handleDone: (EventSink<HashProgress> sink) async {
              // Await the write, then close: the listener's onDone is the
              // earliest point a caller can reasonably read the log back.
              await record(ok: true);
              sink.close();
            },
            handleError: (
              Object error,
              StackTrace stack,
              EventSink<HashProgress> sink,
            ) async {
              await record(ok: false, error: error);
              sink.addError(error, stack);
            },
          ),
        );
  }

  /// Record a stream operation once it completes or fails.
  ///
  /// The write is awaited before the stream closes. Waiting on disk I/O between
  /// samples would stall the listener, but waiting at the very end costs nothing
  /// and removes a real race: a caller that refreshes right after `onDone` must
  /// see the entry it just caused.
  ///
  /// [OperationLogStore.append] swallows its own errors, so this cannot turn a
  /// completed operation into a failure.
  ///
  /// [detail] and [digests] turn the last samples into a log line, which is
  /// what lets a streamed operation record its *outcome* rather than just that
  /// it ran. [collect] decides whether a sample is worth keeping, since
  /// progress events can be empty and the final one carries the result.
  Stream<T> _recordStream<T>(
    String kind,
    Stream<T> source, {
    bool Function(T sample)? collect,
    String Function(List<T> samples)? detail,
    List<HashDigestRecord> Function(List<T> samples)? digests,
  }) {
    final DateTime startedAt = DateTime.now();
    final Stopwatch watch = Stopwatch()..start();
    final List<T> samples = <T>[];

    Future<void> record({required bool ok, Object? error}) {
      watch.stop();
      return store.append(
        OperationLogEntry(
          kind: kind,
          status: ok,
          startedAt: startedAt,
          detail: ok
              ? (detail == null ? null : detail(samples))
              : '$error',
          durationMs: watch.elapsedMilliseconds,
          hashes: ok && digests != null
              ? digests(samples)
              : const <HashDigestRecord>[],
        ),
      );
    }

    // `StreamTransformer.fromHandlers` invokes its callbacks synchronously and
    // ignores the future an `async` callback returns. Awaiting the log write
    // inside `handleDone` therefore never actually delayed `sink.close()`, and a
    // stream that both completes and errors could record the operation twice.
    // Driving the source by hand keeps exactly one terminal record and lets the
    // write finish before the listener sees the end of the stream.
    bool recorded = false;
    Future<void> recordOnce({required bool ok, Object? error}) async {
      if (recorded) {
        return;
      }
      recorded = true;
      await record(ok: ok, error: error);
    }

    late final StreamController<T> controller;
    StreamSubscription<T>? subscription;
    bool finished = false;

    Future<void> finish({required bool ok, Object? error}) async {
      if (finished) {
        return;
      }
      finished = true;
      await recordOnce(ok: ok, error: error);
      await subscription?.cancel();
      await controller.close();
    }

    controller = StreamController<T>(
      onListen: () {
        subscription = source.listen(
          (T sample) {
            if (collect == null || collect(sample)) {
              samples
                ..clear()
                ..add(sample);
            }
            if (!controller.isClosed) {
              controller.add(sample);
            }
          },
          onError: (Object error, StackTrace stack) {
            if (!controller.isClosed) {
              controller.addError(error, stack);
            }
            // The log entry is written before the stream reports the error, so
            // a listener that refreshes on error sees the record it caused.
            unawaited(finish(ok: false, error: error));
          },
          onDone: () {
            unawaited(finish(ok: true));
          },
          cancelOnError: false,
        );
      },
      onPause: () => subscription?.pause(),
      onResume: () => subscription?.resume(),
      onCancel: () async {
        // A listener that walks away still leaves a record: the operation ran.
        await finish(ok: true);
      },
    );
    return controller.stream;
  }

  @override
  Future<RenamePlanModel> planRenames({
    required List<BatchEntry> entries,
    required List<String> algorithms,
    required int length,
    bool uppercase = true,
    bool strict = true,
    bool clearSuffix = false,
    bool includeAlgorithmName = false,
  }) {
    return _record(
      'op.planRenames',
      () => inner.planRenames(
        entries: entries,
        algorithms: algorithms,
        length: length,
        uppercase: uppercase,
        strict: strict,
        clearSuffix: clearSuffix,
        includeAlgorithmName: includeAlgorithmName,
      ),
      // The log line names every algorithm written, not just the first: a
      // suffix carrying two digests is a different operation from one carrying
      // one, and an operator reading the log needs to see that.
      detail: (RenamePlanModel plan) =>
          '${algorithms.join("+")} · ${plan.rows.length}',
    );
  }

  @override
  Future<RenameExecuteResult> executeRenames(
    RenamePlanModel plan, {
    bool? recursive,
    List<String>? restrictPaths,
  }) {
    return _record(
      'op.executeRenames',
      () => inner.executeRenames(
        plan,
        recursive: recursive,
        restrictPaths: restrictPaths,
      ),
      detail: (RenameExecuteResult result) => '${result.applied}',
    );
  }

  @override
  Future<List<TextHashResult>> hashText({
    required String text,
    required List<String> algorithms,
  }) {
    // The pasted text itself is not recorded: history may be exported or read
    // by someone else, and the digest is the verifiable part anyway.
    return _record(
      'op.hashText',
      () => inner.hashText(text: text, algorithms: algorithms),
      detail: (List<TextHashResult> results) =>
          '${text.length} chars · ${results.length}',
      digests: (List<TextHashResult> results) => <HashDigestRecord>[
        for (final TextHashResult result in results)
          HashDigestRecord(
            path: 'text',
            algorithm: result.algorithmId,
            digest: result.digest,
          ),
      ],
    );
  }

  @override
  Future<String> renderReport({
    required ReportModel report,
    required ReportFormat format,
    String? locale,
  }) {
    return _record(
      'op.renderReport',
      () => inner.renderReport(
        report: report,
        format: format,
        locale: locale,
      ),
      detail: (String text) => '${format.name} · ${text.length}',
    );
  }

  @override
  Future<List<ExportedReport>> exportReport({
    required ReportModel report,
    required Set<ReportFormat> formats,
    String? directory,
    String? locale,
    bool includeLog = false,
  }) {
    return _record(
      'op.export',
      () => inner.exportReport(
        report: report,
        formats: formats,
        directory: directory,
        locale: locale,
        includeLog: includeLog,
      ),
      detail: (List<ExportedReport> files) => '${files.length}',
    );
  }

  @override
  Future<ReportModel> importReport(String path) =>
      _record('op.import', () => inner.importReport(path), detail: (_) => path);

  @override
  Future<List<DiffRowModel>> diffReports({
    required ReportModel left,
    required ReportModel right,
  }) => _record('op.diffReports', () => inner.diffReports(left: left, right: right));

  @override
  Future<void> cancelCurrentOperation() =>
      _record('op.cancel', inner.cancelCurrentOperation);

  @override
  bool get supportsCancellation => inner.supportsCancellation;

  @override
  Stream<DiffProgress> compareReportWithDirectory({
    required ReportModel report,
    required String directory,
    bool recursive = false,
  }) {
    // A verification is only useful in the log if it says what it found. The
    // previous record named the directory and nothing else, so history showed
    // "compared" without ever answering "did it match?".
    return _recordStream<DiffProgress>(
      'op.compareDirectory',
      inner.compareReportWithDirectory(
        report: report,
        directory: directory,
        recursive: recursive,
      ),
      // Only the last sample has the complete row set; earlier ones are
      // partial and would understate the match count.
      collect: (DiffProgress progress) => progress.rows.isNotEmpty,
      detail: (List<DiffProgress> samples) {
        final List<DiffRowModel> rows =
            samples.isEmpty ? const <DiffRowModel>[] : samples.last.rows;
        final String verdict = describeVerification(rows, directory: directory);
        final int truncated = digestsFromDiff(rows).truncated;
        // Say how many digests were withheld. A log line that shows a digest
        // sample without mentioning the cap reads as if it were complete.
        return truncated > 0
            ? '$verdict · $truncated digests not recorded'
            : verdict;
      },
      digests: (List<DiffProgress> samples) => digestsFromDiff(
        samples.isEmpty ? const <DiffRowModel>[] : samples.last.rows,
      ).records,
    );
  }
  /// One-line verdict for a verification run.
  ///
  /// The wording is derived from the row statuses rather than from the report
  /// alone: `unchanged` is a match, everything else means the file differs or
  /// could not be judged, and lumping those together would report a corrupt row
  /// as a plain mismatch.
  String describeVerification(
    List<DiffRowModel> rows, {
    required String directory,
  }) {
    if (rows.isEmpty) {
      return '$directory · 0';
    }
    int matched = 0;
    int mismatched = 0;
    int unresolved = 0;
    for (final DiffRowModel row in rows) {
      switch (row.status) {
        case DiffStatus.unchanged:
          matched += 1;
        case DiffStatus.changed:
        case DiffStatus.added:
        case DiffStatus.removed:
          mismatched += 1;
        case DiffStatus.unknown:
        case DiffStatus.ambiguous:
        case DiffStatus.duplicateKey:
        case DiffStatus.outOfRoot:
        case DiffStatus.corrupt:
        case DiffStatus.unstable:
          unresolved += 1;
      }
    }
    final List<String> parts = <String>[directory];
    parts.add('match $matched');
    if (mismatched > 0) {
      parts.add('mismatch $mismatched');
    }
    if (unresolved > 0) {
      parts.add('unresolved $unresolved');
    }
    return parts.join(' · ');
  }

  /// Digests of the rows that actually matched.
  ///
  /// Only matching rows are kept: recording every compared file would bury the
  /// log under the contents of the report, while the matching digests are what a
  /// later reader wants to see to believe the verification.
  /// Digests of the rows that actually matched, plus how many were withheld.
  ///
  /// Returning the withheld count matters: the previous version stopped at the
  /// cap and said nothing, so a log entry looked like it had recorded every
  /// matching digest when it had silently dropped the rest.
  ({List<HashDigestRecord> records, int truncated}) digestsFromDiff(
    List<DiffRowModel> rows,
  ) {
    final List<HashDigestRecord> records = <HashDigestRecord>[];
    int withheld = 0;
    for (final DiffRowModel row in rows) {
      if (row.status != DiffStatus.unchanged) {
        continue;
      }
      final Map<String, String> hashes =
          row.right?.hashes ?? row.left?.hashes ?? const <String, String>{};
      for (final MapEntry<String, String> hash in hashes.entries) {
        if (hash.value.isEmpty) {
          continue;
        }
        if (records.length >= kMaxRecordedDigests) {
          withheld += 1;
          continue;
        }
        records.add(
          HashDigestRecord(
            path: row.path,
            algorithm: hash.key,
            digest: hash.value,
          ),
        );
      }
    }
    return (records: records, truncated: withheld);
  }

  @override
  Future<List<DiffRowModel>> diffReportAgainstDirectory({
    required ReportModel report,
    required String directory,
    bool recursive = false,
  }) {
    return _record(
      'op.diffDirectory',
      () => inner.diffReportAgainstDirectory(
        report: report,
        directory: directory,
        recursive: recursive,
      ),
      detail: (List<DiffRowModel> rows) => '$directory · ${rows.length}',
    );
  }

  @override
  Future<List<HistoryBatchModel>> loadHistory() => inner.loadHistory();

  @override
  Future<String?> exportLogTo(String directory) {
    return _record('op.exportLogTo', () => inner.exportLogTo(directory));
  }

  @override
  Future<String?> exportRenameLog({Set<String>? batchIds}) {
    return _record(
      'op.exportRenameLog',
      () => inner.exportRenameLog(batchIds: batchIds),
      detail: (String? json) => json == null ? 'none' : '${json.length} bytes',
    );
  }

  @override
  Future<bool> deleteRenameBatch(String batchId) {
    return _record(
      'op.deleteRenameBatch',
      () => inner.deleteRenameBatch(batchId),
    );
  }

@override
  Future<RenameLogImportResult> importRenameLog(String json) {
    return _record(
      'op.importRenameLog',
      () => inner.importRenameLog(json),
      detail: (RenameLogImportResult result) =>
          '${result.batches} batches, ${result.skipped} skipped',
    );
  }

  @override
  Future<bool> undoBatch(String batchId) {
    return _record(
      'op.undo',
      () => inner.undoBatch(batchId),
      detail: (_) => batchId,
      succeeded: (bool undone) => undone,
    );
  }
}