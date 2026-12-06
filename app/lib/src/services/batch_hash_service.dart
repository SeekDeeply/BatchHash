import '../models/models.dart';

/// Boundary between the Flutter UI and the Rust core.
///
/// The app ships with a deterministic fake implementation so every page and
/// widget test runs without native code. On a real build the contract is
/// satisfied by `RustBatchHashService`, which calls the Rust core through the
/// JSON C ABI + `dart:ffi` bridge (see docs/bridge.md). No page may depend on
/// which implementation it received.
abstract class BatchHashService {
  Future<HardwareInfoModel> probeHardware();

  Future<RenderingHardwareModel> probeRenderingHardware();

  /// Every algorithm this build can compute, in the core's canonical order.
  ///
  /// The UI builds its picker from this list, including
  /// [AlgorithmInfo.displayName] and [AlgorithmInfo.category]; it must not
  /// hardcode algorithm IDs. The returned list is never empty: an
  /// implementation
  /// without a native core falls back to [kAlgorithmCatalogue].
  Future<List<AlgorithmInfo>> listAlgorithms();

  /// List the files under [path].
  ///
  /// [recursive] must be honoured: a folder the user picked as "only this
  /// folder" may not silently grow into its whole subtree. Implementations that
  /// cannot honour it must fail loudly rather than return a superset.
  Future<List<BatchEntry>> scanDirectory(String path, {bool recursive = false});

  /// Picked files are kept as an explicit set; implementations must not
  /// rescan only the last selected file when hashing them.
  Future<List<BatchEntry>> scanFiles(List<String> paths);

  /// Directory the most recent scan or explicit selection is rooted at.
  ///
  /// Always a directory, so it can be used as a report root; empty before the
  /// first scan.
  String get lastScannedRoot;

  /// Compute [algorithms] for [entries].
  ///
  /// Entries come from either [scanDirectory] or [scanFiles]; implementations
  /// must hash exactly the entries they were given and never widen the set to
  /// a whole folder behind the caller's back.
  Stream<HashProgress> computeHashes({
    required List<BatchEntry> entries,
    required List<String> algorithms,
    bool forceSoftware = false,
  });

  /// Plan suffix writes for [entries].
  ///
  /// [algorithms] is a list rather than a single id so one filename can carry
  /// several truncated digests; the first entry is the primary one and keeps
  /// the historical single-algorithm output identical.
  ///
  /// [strict] refuses any entry whose digest in [entries] does not match what
  /// the planner is told the file should contain, so a file changed behind the
  /// app's back is never renamed. [clearSuffix] is the opposite mode: strip an
  /// existing digest from the name instead of writing one.
  Future<RenamePlanModel> planRenames({
    required List<BatchEntry> entries,
    required List<String> algorithms,
    required int length,
    bool uppercase = true,
    bool strict = true,
    bool clearSuffix = false,
    /// Whether a single-algorithm suffix still names its algorithm.
    bool includeAlgorithmName = false,
  });

  /// Apply [plan].
  ///
  /// [restrictPaths] narrows the run to exactly these root-relative paths; when
  /// null, the implementation derives them from the plan's ready rows. Passing
  /// an empty list is an error, never "no restriction": applying a preview must
  /// not touch a file the preview did not show. [recursive] overrides the
  /// retained scan mode when the caller knows better.
  Future<RenameExecuteResult> executeRenames(
    RenamePlanModel plan, {
    bool? recursive,
    List<String>? restrictPaths,
  });

  /// Scan a folder the user granted through Android's Storage Access Framework.
  ///
  /// Returns null on any other platform, where a plain path is always available.
  /// [treeUri] is the granted tree and [maxDepth] bounds how far below it the
  /// walk descends.
  ///
  /// The entries carry their tree-relative path, which is the key the caller
  /// uses to open a descriptor for each one later.
  Future<List<BatchEntry>?> scanSafTree({
    required String treeUri,
    int maxDepth = 8,
  });

  /// Hash [entries] that live inside a granted SAF tree.
  ///
  /// Descriptors are opened and released in bounded groups rather than all at
  /// once: a folder with a few thousand files cannot have them all open
  /// simultaneously, and the fd limit turns that into a failure that looks like
  /// a corrupt file.
  ///
  /// Entries whose descriptor could not be come back unchanged rather than
  /// dropped, so the caller can report them as failed instead of silently
  /// hashing a subset.
  Future<List<BatchEntry>> hashSafEntries({
    required String treeUri,
    required List<BatchEntry> entries,
    required List<String> algorithms,
  });
  /// Hash in-memory [text] with [algorithms].
  ///
  /// Used by the text comparison view to show each side's digest, so a user
  /// can tell whether two pasted blobs really match without trusting the diff
  /// alone. Implementations must hash exactly the bytes given: no newline
  /// normalisation, no trailing-newline trimming, since either would make the
  /// digest disagree with hashing the same text as a file.
  Future<List<TextHashResult>> hashText({
    required String text,
    required List<String> algorithms,
  });
  /// Write [report] in [formats].
  ///
  /// Without [directory], the implementation picks a stable per-user location
  /// (never the system temp directory, which the OS may clear).
  ///
  /// [locale] selects the language of the human readable formats (Markdown,
  /// TXT, Tree). The machine readable formats (JSON, CSV, md5sum, BSD) never
  /// translate their keys or columns, because those are a parsing contract.
  /// Omit it to keep the historical English output.
  /// Render one format to text without touching the filesystem.
  ///
  /// Android cannot write into a folder picked from shared storage, so the
  /// export path has to hand bytes to the system document provider. Rendering
  /// in memory keeps that path from round-tripping through a temp file.
  Future<String> renderReport({
    required ReportModel report,
    required ReportFormat format,
    String? locale,
  });

  /// Export [report] in each of [formats].
  ///
  /// [includeLog] also copies the rename log database beside the report: it is
  /// what makes a later undo or import possible, and copying it is how a batch
  /// moves to another machine.
  Future<List<ExportedReport>> exportReport({
    required ReportModel report,
    required Set<ReportFormat> formats,
    String? directory,
    String? locale,
    bool includeLog = false,
  });

  Future<ReportModel> importReport(String path);

  Future<List<DiffRowModel>> diffReports({
    required ReportModel left,
    required ReportModel right,
  });

  /// Ask the running operation to stop.
  ///
  /// Implementations that cannot cancel must still complete the future; the
  /// UI hides the cancel affordance when [supportsCancellation] is false.
  Future<void> cancelCurrentOperation();

  /// Whether [cancelCurrentOperation] can actually stop a run.
  bool get supportsCancellation => false;

  /// Compare [report] against a live [directory], streaming progress.
  ///
  /// A directory comparison hashes every file it scans, so it takes as long as
  /// a batch of the same size; the stream exists so the UI can show that work
  /// instead of freezing until it finishes.
  Stream<DiffProgress> compareReportWithDirectory({
    required ReportModel report,
    required String directory,
    bool recursive = false,
  });
  Future<List<DiffRowModel>> diffReportAgainstDirectory({
    required ReportModel report,
    required String directory,
    bool recursive = false,
  });

  /// Every batch this app has produced, newest first.
  ///
  /// A fresh launch has no in-memory state, so implementations must consult
  /// persisted roots and not only the root of the current session.
  Future<List<HistoryBatchModel>> loadHistory();

  /// Undo [batchId].
  ///
  /// A successful undo invalidates any cached report: serializing the pre-undo
  /// state afterwards would be a lie.
  Future<bool> undoBatch(String batchId);

  /// Export the rename log as portable JSON.
  ///
  /// Returns the encoded document rather than writing it: the caller decides
  /// where it lands, so the same payload can be shown, copied or saved.
  ///
  /// Optional on the interface: a service that has no log (the demo one, or a
  /// build without persistence) returns null and the UI hides the action
  /// instead of offering a button that cannot work.
  /// Export the rename log as portable JSON.
  ///
  /// [batchIds] narrows the document to those batches; omitting it exports the
  /// whole log.
  Future<String?> exportRenameLog({Set<String>? batchIds});

  /// Copy the rename log into [directory], returning the written path.
  ///
  /// Null when there is no log yet. Used to drop the record beside the
  /// renamed files so it travels with them.
  Future<String?> exportLogTo(String directory);

  /// Import a previously exported rename log.
  ///
  /// Returns what was restored. Throws when [json] is not a log document,
  /// because silently importing nothing would look like success.
  Future<RenameLogImportResult> importRenameLog(String json);

  /// Delete one batch from the rename log.
  ///
  /// The files are untouched; only the record goes. Returns whether a batch was
  /// removed.
  Future<bool> deleteRenameBatch(String batchId);
}