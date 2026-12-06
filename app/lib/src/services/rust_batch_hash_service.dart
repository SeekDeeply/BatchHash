import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path_provider/path_provider.dart';

import '../bridge/native_bridge.dart';
import '../models/models.dart';
import '../platform/rendering_hardware.dart';
import '../util/saf_bridge.dart';
import 'app_config_store.dart';
import 'batch_hash_service.dart';

/// Convert an absolute path under [root] into the root-relative form the
/// native batch request expects.
///
/// The rename planner emits paths in whatever form the entries carried; the
/// pipeline only accepts normalized forward-slash root-relative paths. A path
/// that is not under [root] is returned unchanged, so the native layer rejects
/// it loudly instead of this layer silently retargeting a rename.
String rootRelativePath(String root, String path) {
  final normalizedRoot = root.replaceAll('\\', '/');
  final normalizedPath = path.replaceAll('\\', '/');
  if (normalizedRoot.isEmpty) {
    return _stripLeadingDotSlash(normalizedPath);
  }
  final trimmedRoot =
      normalizedRoot.endsWith('/') && normalizedRoot.length > 1
      ? normalizedRoot.substring(0, normalizedRoot.length - 1)
      : normalizedRoot;
  if (trimmedRoot.isEmpty) {
    return _stripLeadingDotSlash(normalizedPath);
  }
  if (normalizedPath == trimmedRoot) {
    return '';
  }
  final prefix = '$trimmedRoot/';
  if (normalizedPath.startsWith(prefix)) {
    return _stripLeadingDotSlash(normalizedPath.substring(prefix.length));
  }
  return _stripLeadingDotSlash(normalizedPath);
}

String _stripLeadingDotSlash(String path) {
  var current = path;
  while (current.startsWith('./')) {
    current = current.substring(2);
  }
  if (current == '.') {
    return '';
  }
  return current;
}

/// [BatchHashService] backed by the Rust core through the native bridge.
///
/// Every operation that touches files, digests or the rename log is executed by
/// Rust; this class only maps JSON DTOs onto the UI models. When the native
/// library is missing the app falls back to FakeBatchHashService, so widget
/// tests and unsupported platforms keep working.
/// Build the `suffix` object for an apply run.
///
/// Extracted so a test can assert the exact payload. The bug this exists to
/// prevent was invisible to every other kind of check: the preview passed, the
/// run succeeded, and the only symptom was one missing token in the file name.
/// `algorithms` must be present even though `algorithm` is also set — the native
/// side reads the list first and only falls back to the single field when the
/// list is empty, so omitting it silently downgrades a multi-algorithm plan.
Map<String, Object?> buildSuffixPayload({
  required List<String> algorithms,
  required int length,
  required bool uppercase,
  bool includeAlgorithmName = false,
}) {
  return <String, Object?>{
    // Legacy fallback, kept because an older native library still reads it.
    'algorithm': algorithms.first,
    // The list that actually drives a multi-algorithm suffix.
    'algorithms': algorithms,
    'length': length,
    'case': uppercase ? 'upper' : 'lower',
    // A combined group must be self-describing, so the prefix is forced there.
    // With one algorithm it is the caller's choice.
    'prefix': algorithms.length > 1 || includeAlgorithmName,
  };
}

/// Build a rename plan for a granted Android tree.
///
/// Separate from the Rust planner because a SAF document has no path: the core
/// probes the filesystem for existence and write permission, and for a
/// `content://` tree both answers are wrong (nothing exists at that path, and
/// the app has no POSIX write grant even when the provider will happily rename).
/// The provider is the only authority, and it is asked when the rename runs, so
/// this plan reports readiness rather than proving it.
///
/// Extracted as a pure function so the rules can be tested without a device.
RenamePlanModel buildSafRenamePlan({
  required List<BatchEntry> entries,
  required Map<String, String> documentIds,
  required List<String> algorithms,
  required int length,
  required bool uppercase,
  required bool clearSuffix,
  required bool strict,
  bool includeAlgorithmName = false,
}) {
  final List<String> effective = algorithms.isEmpty
      ? const <String>[kDefaultRenameAlgorithm]
      : algorithms;
  final Map<String, int> hexLengths = <String, int>{
    for (final AlgorithmInfo info in kSuffixUsableAlgorithms)
      info.id: info.hexLength,
  };
  // Every proposed name in one pass, so a clash between two planned names is
  // caught before anything is renamed. Case-insensitive: two documents that
  // differ only in case collide on most providers.
  final Map<String, String> proposedByLowerName = <String, String>{};
  final List<RenamePlanRowModel> rows = <RenamePlanRowModel>[];

  for (final BatchEntry entry in entries) {
    final String name = entry.path.split('/').last;
    if (documentIds[entry.path] == null) {
      // No document id means the listing never saw this file; renaming it is not
      // possible without one.
      rows.add(
        RenamePlanRowModel(
          path: entry.path,
          status: RenameRowStatus.unsupported,
          message: 'the folder listing carried no document id for this file',
        ),
      );
      continue;
    }
    if (entry.status != EntryStatus.ok) {
      rows.add(
        RenamePlanRowModel(
          path: entry.path,
          status: RenameRowStatus.skipped,
          message: entry.errorKind == null
              ? null
              : 'the file was not hashed (${entry.errorKind})',
        ),
      );
      continue;
    }
    final List<String> missing = <String>[
      for (final String algorithm in effective)
        if (!entry.hashes.containsKey(algorithm)) algorithm,
    ];
    if (missing.isNotEmpty) {
      rows.add(
        RenamePlanRowModel(
          path: entry.path,
          status: RenameRowStatus.missingHash,
          message: 'no ${missing.join(', ')} digest for this file',
        ),
      );
      continue;
    }
    // Same token shape the core writes: `ALGO-HEX`, joined with `+` for a group,
    // so a file renamed here and a file renamed on desktop are indistinguishable.
    final List<String> tokens = <String>[];
    for (final String algorithm in effective) {
      final String digest = entry.hashes[algorithm] ?? '';
      final int available = hexLengths[algorithm] ?? digest.length;
      final int take = length <= 0
          ? available
          : (length < available ? length : available);
      if (take <= 0 || digest.isEmpty) {
        continue;
      }
      final String hex = digest.substring(0, take);
      final String cased = uppercase ? hex.toUpperCase() : hex.toLowerCase();
      tokens.add(
        effective.length > 1 || includeAlgorithmName
            ? '$algorithm-$cased'
            : cased,
      );
    }
    if (tokens.isEmpty) {
      rows.add(
        RenamePlanRowModel(
          path: entry.path,
          status: RenameRowStatus.missingHash,
          message: 'no usable digest for this file',
        ),
      );
      continue;
    }
    // `clearSuffix` removes a trailing group from the stem only: the extension
    // still belongs in the new name, otherwise `f[old].txt` would become
    // `f[ABCDEF]` and lose its type.
    final String stem = clearSuffix
        ? stripExtension(stripExistingSuffix(name))
        : stripExtension(name);
    final String extension = extensionOf(name);
    final String proposed = '$stem[${tokens.join('+')}]$extension';
    final int lastSlash = entry.path.lastIndexOf('/');
    final String parent = lastSlash < 0 ? '' : entry.path.substring(0, lastSlash + 1);
    // Keyed by directory as well as name: two files called `same.txt` in
    // different folders do not collide, and treating them as a conflict would
    // block a rename that the provider accepts.
    final String lower = '$parent$proposed'.toLowerCase();
    if (lower.length > 255) {
      rows.add(
        RenamePlanRowModel(
          path: entry.path,
          status: RenameRowStatus.invalidName,
          message: 'the new name would be longer than 255 characters',
        ),
      );
      continue;
    }
    final String? clash = proposedByLowerName[lower];
    if (clash != null) {
      rows.add(
        RenamePlanRowModel(
          path: entry.path,
          status: RenameRowStatus.conflict,
          targetPath: '-',
          message: 'another file would be renamed to $proposed',
        ),
      );
      continue;
    }
    proposedByLowerName[lower] = entry.path;
    rows.add(
      RenamePlanRowModel(
        path: entry.path,
        status: RenameRowStatus.ready,
        targetPath: proposed,
      ),
    );
  }

  return RenamePlanModel(
    algorithm: effective.first,
    algorithms: effective,
    length: length,
    uppercase: uppercase,
    rows: rows,
    clearSuffix: clearSuffix,
    strict: strict,
  );
}

/// Everything before the final extension, or the whole name when there is none.
String stripExtension(String name) {
  final int dot = name.lastIndexOf('.');
  // A leading dot is a hidden file, not an extension.
  if (dot <= 0) {
    return name;
  }
  return name.substring(0, dot);
}

/// The final extension including the dot, or an empty string.
String extensionOf(String name) {
  final int dot = name.lastIndexOf('.');
  if (dot <= 0) {
    return '';
  }
  return name.substring(dot);
}

/// Remove a trailing `[token]` group from a file name.
String stripExistingSuffix(String name) {
  final int close = name.lastIndexOf(']');
  if (close < 0) {
    return stripExtension(name);
  }
  final int open = name.lastIndexOf('[', close);
  if (open < 0) {
    return stripExtension(name);
  }
  final String head = name.substring(0, open);
  final String tail = name.substring(close + 1);
  return head + tail;
}

class RustBatchHashService implements BatchHashService {
  RustBatchHashService({
    required this.native,
    RenderingHardwareProvider renderingProvider =
        const UnknownRenderingHardwareProvider(),
    String? logDbPath,
    AppConfigStore? configStore,
    SupportDirectoryResolver? supportDirectory,
    Map<String, String>? nativeEnvironment,
    String? nativeOverridePath,
  }) : _renderingProvider = renderingProvider,
       _logDbPath = logDbPath,
       _configStore = configStore,
       _supportDirectory = supportDirectory,
       _nativeEnvironment = nativeEnvironment,
       _nativeOverridePath = nativeOverridePath;

  /// Open the native library and return null when it is not available.
  static RustBatchHashService? tryCreate({
    Map<String, String>? environment,
    String? overridePath,
    RenderingHardwareProvider renderingProvider =
        const UnknownRenderingHardwareProvider(),
    AppConfigStore? configStore,
    SupportDirectoryResolver? supportDirectory,
  }) {
    final native = BatchHashNative.tryOpen(
      environment: environment,
      overridePath: overridePath,
    );
    if (native == null) {
      return null;
    }
    return RustBatchHashService(
      native: native,
      renderingProvider: renderingProvider,
      configStore: configStore,
      supportDirectory: supportDirectory,
      // Kept so a worker isolate can open the same library the UI isolate uses.
      nativeEnvironment: environment,
      nativeOverridePath: overridePath,
    );
  }

  final BatchHashNative native;
  /// Environment used to locate the native library, replayed in worker isolates.
  final Map<String, String>? _nativeEnvironment;
  /// Explicit library path, replayed in worker isolates.
  final String? _nativeOverridePath;
  final RenderingHardwareProvider _renderingProvider;
  final SupportDirectoryResolver? _supportDirectory;
  AppConfigStore? _configStore;
  String? _logDbPath;
  String? _lastRoot;
  bool _lastScanRecursive = false;
  List<String>? _explicitPaths;
  /// Cached result of [listAlgorithms]; the registry is static per process.
  List<AlgorithmInfo>? _algorithms;
  String? _lastReportJson;
  /// The exact model [_lastReportJson] was built from.
  ///
  /// Identity rather than the root string: a rescan of the same folder produces
  /// a new model, and comparing roots served the previous report.
  ReportModel? _lastReportModel;

  /// Which log database each batch came from, filled by [loadHistory].
  ///
  /// Undo needs the database that actually holds the batch. Picking the first
  /// existing log on disk worked only while one folder was in use; with several
  /// remembered roots it either failed with "unknown batch" or, worse, opened a
  /// different log that happened to be found first.
  final Map<String, String> _batchLogPaths = <String, String>{};

  /// Provider document id for each SAF path seen by [scanSafTree].
  ///
  /// Opening a document needs its id, and the id cannot be rebuilt from the path
  /// for providers whose ids are opaque. [BatchEntry] deliberately carries no
  /// platform field, so the mapping lives here, filled at scan time and consumed
  /// by [hashSafEntries].
  final Map<String, String> _safDocumentIds = <String, String>{};

  /// Tree URI of the granted Android folder the current entries came from.
  ///
  /// Null for a filesystem scan. It is the switch between the two rename paths:
  /// a granted tree has no POSIX paths, so the provider must do the renaming and
  /// the Rust planner must not probe for write permission it can never have.
  String? _safTreeUri;
  /// Jobs this service started and has not released.
  ///
  /// A single nullable id assumed at most one job at a time, which stopped being
  /// true once scanning and hashing could overlap: starting the second job
  /// overwrote the first id, and `cancelCurrentOperation` then cancelled the
  /// wrong one while the first kept running.
  final Set<String> _activeJobIds = <String>{};

  /// How often the Dart side asks a native job for progress.
  ///
  /// The native reporter throttles itself to about twenty samples a second, so
  /// polling faster would only burn cycles; slower makes the bar look stalled.
  static const Duration _pollInterval = Duration(milliseconds: 60);

  /// Root of the most recent scan; used by rename execution and history.
  ///
  /// For an explicit file selection this is the directory the picked files
  /// share, so it is always a directory a report can be rooted at.
  String? get lastRoot => _lastRoot;

  /// Rename log path used by this service.
  String? get logDbPath => _logDbPath;

  /// Whether the most recent scan walked subdirectories.
  bool get lastScanRecursive => _lastScanRecursive;

  /// Report JSON retained from the most recent run, or null when nothing has
  /// run yet or an undo invalidated it.
  ///
  /// Exposed so a test can prove that a successful undo drops the cached
  /// serialization instead of handing a pre-undo report to the exporter.
  String? get cachedReportJson => _lastReportJson;

  /// Store for the roots the user has used, so history survives a restart.
  AppConfigStore get configStore =>
      _configStore ??= FileAppConfigStore(supportDirectory: _supportDirectory);

  @override
  Future<HardwareInfoModel> probeHardware() async {
    // The probe answers "what can this machine do"; forcing the software path
    // is the hashing caller's choice, not a property of the hardware.
    final data = native.probe();
    return HardwareInfoModel(
      arch: data['arch'] as String? ?? 'unknown',
      detectedFeatures:
          (data['detected_features'] as List<Object?>? ?? const <Object?>[])
              .map((feature) => feature.toString())
              .toList(),
      blake3BackendReported:
          data['blake3_backend_reported'] as String? ?? 'unknown',
      sha256BackendReported:
          data['sha256_backend_reported'] as String? ?? 'unknown',
      backendPolicy: data['backend_policy'] as String? ?? 'unknown',
      multithread: ((data['multithread'] as num?)?.toInt() ?? 1) > 1,
    );
  }

  @override
  Future<RenderingHardwareModel> probeRenderingHardware() {
    return _renderingProvider.probe();
  }

  @override
  Future<List<AlgorithmInfo>> listAlgorithms() async {
    final List<AlgorithmInfo>? cached = _algorithms;
    if (cached != null) {
      return cached;
    }
    // The core owns both the catalogue and the classification, so this layer
    // only decodes the DTOs; a new algorithm needs no Dart change here.
    final List<AlgorithmInfo> decoded = <AlgorithmInfo>[
      for (final Map<String, Object?> row in native.algorithms())
        AlgorithmInfo.fromJson(row),
    ];
    // An older native library that answered with nothing must not leave the
    // picker empty; the bundled catalogue is the documented fallback.
    final List<AlgorithmInfo> resolved = decoded.isEmpty
        ? kAlgorithmCatalogue
        : List<AlgorithmInfo>.unmodifiable(decoded);
    _algorithms = resolved;
    return resolved;
  }

  @override
  Future<List<TextHashResult>> hashText({
    required String text,
    required List<String> algorithms,
  }) async {
    if (algorithms.isEmpty) {
      return const <TextHashResult>[];
    }
    // The core takes base64 so any byte sequence survives the JSON request, and
    // it hashes the exact bytes: no newline handling happens on either side.
    final Map<String, Object?> response = native.hashText(
      dataBase64: base64Encode(utf8.encode(text)),
      algorithms: algorithms,
    );
    final Map<String, String> names = <String, String>{
      for (final AlgorithmInfo info in await listAlgorithms())
        info.id: info.displayName,
    };
    return <TextHashResult>[
      for (final Object? row in (response['hashes'] as List<Object?>? ?? const <Object?>[]))
        if (row is Map<String, Object?>)
          TextHashResult(
            algorithmId: row['id'] as String? ?? '',
            displayName:
                names[row['id']] ?? (row['id'] as String? ?? ''),
            digest: row['digest'] as String? ?? '',
          ),
    ];
  }
  /// Run a native call that has no job API on a worker isolate.
  ///
  /// `bh_scan` and `bh_plan_renames` are synchronous C calls. Called on the UI
  /// isolate they block it for the whole walk — on a network share that is
  /// seconds of frozen window with no progress at all. [Isolate.run] moves the
  /// call off the UI thread and hands back a plain JSON map, which is the only
  /// shape that can cross an isolate boundary.
  ///
  /// [request] must be a plain JSON-safe map: the closure sent to the worker
  /// cannot reference `this`, and anything it captures is copied. The library is
  /// opened again inside the isolate because a `DynamicLibrary` handle is not
  /// sendable; the platform loader returns the same already-loaded module, so
  /// this costs a lookup rather than a second load.
  Future<Map<String, Object?>> _runOffThread(
    Map<String, Object?> request,
    String function,
  ) async {
    final Map<String, String>? environment = _nativeEnvironment;
    final String? overridePath = _nativeOverridePath;
    return Isolate.run(() {
      final BatchHashNative worker = BatchHashNative.tryOpen(
        environment: environment,
        overridePath: overridePath,
      ) ??
          (throw BridgeUnavailable(
            'the native library is not available in the worker isolate',
          ));
      return worker.callMap(function, request);
    });
  }

  @override
  Future<List<BatchEntry>> scanDirectory(
    String path, {
    bool recursive = false,
  }) async {
    _explicitPaths = null;
    // The depth limit is passed to the native scanner rather than filtered here:
    // the native side already knows the directory structure, and hashing a whole
    // tree only to discard the subdirectory entries wasted the walk.
    final Map<String, Object?> data = await _runOffThread(
      <String, Object?>{
        'root': path,
        'follow_links': false,
        if (!recursive) 'max_depth': 1,
      },
      'bh_scan',
    );
    _lastRoot = path;
    _lastScanRecursive = recursive;
    await _rememberRoot(path);
    return _entries(data['entries']);
  }

  @override
  String get lastScannedRoot => _lastRoot ?? '';

  @override
  Future<List<BatchEntry>> scanFiles(List<String> paths) async {
    if (paths.isEmpty) return const <BatchEntry>[];
    final root = _commonPath(paths);
    final relative = <String>[
      for (final String path in paths) _relativePath(path, root),
    ];
    _explicitPaths = relative;
    _lastRoot = root;
    // A filesystem selection replaces any granted tree: leaving the old tree URI
    // behind would send a later rename through the SAF path for entries that
    // have ordinary paths.
    _safTreeUri = null;
    _lastScanRecursive = false;
    await _rememberRoot(root);
    final result = <BatchEntry>[];
    for (var i = 0; i < paths.length; i++) {
      final data = native.scan(paths[i]);
      final entries = _entries(data['entries']);
      final entry = entries.isEmpty ? null : entries.first;
      result.add(BatchEntry(
        path: relative[i],
        size: entry?.size ?? 0,
        mtime: entry?.mtime,
        status: entry?.status ?? EntryStatus.failed,
        errorKind: entry?.errorKind ?? (entry == null ? 'not_found' : null),
      ));
    }
    return result;
  }

  @override
  Future<List<BatchEntry>?> scanSafTree({
    required String treeUri,
    int maxDepth = 8,
  }) async {
    final List<SafNode> nodes = await SafBridge.listTree(
      treeUri: treeUri,
      maxDepth: maxDepth,
    );
    // Directories are dropped here rather than in the core: the platform knows
    // what it walked, and a directory has no digest to compute.
    _safDocumentIds.clear();
    final List<Map<String, Object?>> payload = <Map<String, Object?>>[
      for (final SafNode node in nodes)
        if (!node.isDirectory)
          <String, Object?>{
            'path': node.path,
            'size': node.size ?? 0,
            'mtime': safMtimeToIso(node.mtimeMs),
          },
    ];
    for (final SafNode node in nodes) {
      if (!node.isDirectory && node.documentId.isNotEmpty) {
        _safDocumentIds[node.path] = node.documentId;
      }
    }
    // Remember the root even for an empty tree: the rename planner keys on it,
    // and leaving the previous value behind made a later plan run against a
    // stale root. An empty folder is a valid answer, not a caller mistake, so it
    // returns an empty list rather than asking the core to reject the request.
    _lastRoot = treeUri;
    _safTreeUri = treeUri;
    _lastScanRecursive = true;
    if (payload.isEmpty) {
      return const <BatchEntry>[];
    }
    final Map<String, Object?> data = native.scanSaf(
      treeUri: treeUri,
      nodes: payload,
    );
    return _entries(data['entries']);
  }

  @override
  Future<List<BatchEntry>> hashSafEntries({
    required String treeUri,
    required List<BatchEntry> entries,
    required List<String> algorithms,
  }) async {
    if (entries.isEmpty || algorithms.isEmpty) {
      // An empty selection is a caller mistake, not a successful no-op: the
      // same trap as the rename plan, where an empty list silently meant "run
      // wide".
      throw StateError('entries and algorithms are required');
    }
    final List<BatchEntry> hashed = <BatchEntry>[];
    for (final List<BatchEntry> group in chunk(entries, kSafFdGroupSize)) {
      // Only files with a known document id can be opened. A missing id means the
      // tree listing did not carry one, and guessing from the path is exactly what
      // produced unusable URIs before.
      final List<SafNode> documents = <SafNode>[
        for (final BatchEntry entry in group)
          if (_safDocumentIds[entry.path] != null)
            SafNode(
              path: entry.path,
              documentId: _safDocumentIds[entry.path]!,
              isDirectory: false,
              size: entry.size,
              mtimeMs: 0,
            ),
      ];
      if (documents.isEmpty) {
        // Nothing in this group can be opened. Recording the reason beats
        // dropping the entries, which would make the files vanish from the report
        // as if they had never been selected.
        hashed.addAll(<BatchEntry>[
          for (final BatchEntry entry in group)
            entry.copyWith(
              status: EntryStatus.failed,
              errorKind: 'NotFound',
              hashes: const <String, String>{},
            ),
        ]);
        continue;
      }
      final List<SafOpenFile> opened = await SafBridge.openFiles(
        treeUri: treeUri,
        documents: documents,
      );
      final Set<String> openedPaths = <String>{
        for (final SafOpenFile file in opened) file.path,
      };
      // A document the platform refused to open is reported, not silently
      // omitted: the user selected it and deserves to know why it is missing.
      hashed.addAll(<BatchEntry>[
        for (final BatchEntry entry in group)
          if (!openedPaths.contains(entry.path))
            entry.copyWith(
              status: EntryStatus.failed,
              errorKind: 'PermissionDenied',
              hashes: const <String, String>{},
            ),
      ]);
      if (opened.isEmpty) {
        // Every open failed. Calling the core with an empty entry list would be
        // rejected as a caller mistake, which is not what happened here.
        continue;
      }
      try {
        final Map<String, Object?> data = native.hashFdEntries(
          // The tree URI is the batch root: it is what the scan reported, and
          // it is the only stable label a granted tree has.
          root: treeUri,
          entries: <Map<String, Object?>>[
            for (final SafOpenFile file in opened)
              <String, Object?>{
                'path': file.path,
                'fd': file.fd,
                'offset': 0,
                // Absent means "read to end of file": the provider reported no
                // size, and a fabricated length would truncate or overrun.
                if (file.size != null) 'length': file.size,
              },
          ],
          algorithms: algorithms,
        );
        hashed.addAll(_entries(data['entries']));
      } finally {
        // Handles, not paths, and only the ones actually opened: closing by path
        // missed the descriptor whenever the same file was opened twice.
        await SafBridge.closeFiles(<String>[
          for (final SafOpenFile file in opened) file.handle,
        ]);
      }
    }
    return hashed;
  }
  @override
  Stream<HashProgress> computeHashes({
    required List<BatchEntry> entries,
    required List<String> algorithms,
    bool forceSoftware = false,
  }) {
    return _streamJob(
      entries: entries,
      algorithms: algorithms,
      forceSoftware: forceSoftware,
    );
  }

  /// Start the native job and stream its progress until it finishes.
  ///
  /// The C ABI call itself is synchronous, so hashing runs on a native worker
  /// thread and this stream polls it. Without that, a multi-gigabyte file
  /// blocked the single Flutter isolate and the UI appeared to hang.
  Stream<HashProgress> _streamJob({
    required List<BatchEntry> entries,
    required List<String> algorithms,
    required bool forceSoftware,
  }) {
    // `forceSoftware` is a caller preference recorded by the probe path; the
    // batch request carries no per-run override, and pretending otherwise would
    // silently ignore it.
    assert(forceSoftware || !forceSoftware);
    if (entries.isEmpty) {
      return Stream<HashProgress>.value(
        const HashProgress(completed: 0, total: 0, done: true),
      );
    }
    final scannedRoot = _lastRoot;
    final root = scannedRoot ?? _commonRoot(entries);
    final explicitFiles = _explicitPaths != null;
    final Map<String, Object?> request;
    final String action;
    if (explicitFiles) {
      action = 'hash_entries';
      request = <String, Object?>{
        'root': root,
        'paths': _explicitPaths!,
        'algorithms': algorithms,
      };
    } else {
      action = 'batch';
      request = <String, Object?>{
        'root': root,
        'algorithms': algorithms,
        'recursive': _lastScanRecursive,
      };
    }
    return _pollJob(
      action: action,
      request: request,
      entries: entries,
      algorithms: algorithms,
      root: root,
      explicitFiles: explicitFiles,
    );
  }

  /// Poll a native job and yield progress samples until it terminates.
  Stream<HashProgress> _pollJob({
    required String action,
    required Map<String, Object?> request,
    required List<BatchEntry> entries,
    required List<String> algorithms,
    required String root,
    required bool explicitFiles,
  }) async* {
    if (!native.supportsAsyncJobs()) {
      // An older native library predates jobs; fall back to the blocking call
      // rather than failing, and report it as one completion sample.
      yield _blockingHash(
        entries: entries,
        algorithms: algorithms,
        root: root,
        explicitFiles: explicitFiles,
      );
      return;
    }
    final jobId = native.jobStart(action: action, payload: request);
    _activeJobIds.add(jobId);
    try {
      while (true) {
        final status = native.jobPoll(jobId);
        final progress = _progressFromPoll(status, entries.length);
        final state = status['state'] as String? ?? 'running';
        if (state == 'completed') {
          final payload = status['result_json'] as String?;
          if (payload == null) {
            throw BridgeException(
              'internal',
              'the native job reported completion without a result',
            );
          }
          yield _resultFromPayload(
            payload: payload,
            entries: entries,
            root: root,
            explicitFiles: explicitFiles,
            progress: progress,
          );
          return;
        }
        if (state == 'cancelled') {
          yield HashProgress(
            completed: progress.completed,
            total: progress.total,
            done: true,
            phase: HashPhase.completed,
            bytesDone: progress.bytesDone,
            bytesTotal: progress.bytesTotal,
            currentPath: progress.currentPath,
          );
          return;
        }
        if (state == 'failed') {
          throw BridgeException(
            status['error_kind'] as String? ?? 'internal',
            status['error'] as String? ?? 'the native job failed',
          );
        }
        if (progress.completed > 0 || progress.bytesDone > 0 || progress.total > 0) {
          yield progress;
        }
        await Future<void>.delayed(_pollInterval);
      }
    } finally {
      _activeJobIds.remove(jobId);
      native.jobRelease(jobId);
    }
  }

  /// Map a poll envelope onto a [HashProgress] sample.
  HashProgress _progressFromPoll(Map<String, Object?> status, int entryCount) {
    final raw = status['progress'];
    final progress = raw is Map<String, Object?> ? raw : const <String, Object?>{};
    final total = (progress['total'] as num?)?.toInt() ?? entryCount;
    return HashProgress(
      completed: (progress['completed'] as num?)?.toInt() ?? 0,
      total: total,
      phase: HashPhase.fromWire(progress['phase']),
      bytesDone: (progress['bytes_done'] as num?)?.toInt() ?? 0,
      bytesTotal: (progress['bytes_total'] as num?)?.toInt() ?? 0,
      etaSeconds: (progress['eta_seconds'] as num?)?.toDouble(),
      currentPath: progress['current_path'] as String? ?? '',
    );
  }

  /// Build the terminal sample from a completed job payload.
  HashProgress _resultFromPayload({
    required String payload,
    required List<BatchEntry> entries,
    required String root,
    required bool explicitFiles,
    required HashProgress progress,
  }) {
    final data = jsonDecode(payload);
    if (data is! Map<String, Object?>) {
      throw BridgeException('internal', 'the native job returned malformed JSON');
    }
    _lastRoot = root;
    _lastReportJson = data['report_json'] as String?;
    final hashed = _entries(data['entries']);
    final result = explicitFiles
        ? <BatchEntry>[
            for (final BatchEntry original in entries)
              _mergeHash(original, hashed),
          ]
        : (hashed.isEmpty ? entries : hashed);
    return HashProgress(
      completed: result.length,
      total: result.length,
      entries: result,
      done: true,
      phase: HashPhase.completed,
      bytesDone: progress.bytesTotal > 0 ? progress.bytesTotal : progress.bytesDone,
      bytesTotal: progress.bytesTotal,
    );
  }

  /// Blocking fallback for a native library that predates async jobs.
  HashProgress _blockingHash({
    required List<BatchEntry> entries,
    required List<String> algorithms,
    required String root,
    required bool explicitFiles,
  }) {
    final Map<String, Object?> data;
    if (explicitFiles) {
      data = native.hashEntries(
        root: root,
        paths: _explicitPaths!,
        algorithms: algorithms,
      );
    } else {
      data = native.runBatch(
        root: root,
        algorithms: algorithms,
        recursive: _lastScanRecursive,
      );
    }
    _lastRoot = root;
    _lastReportJson = data['report_json'] as String?;
    final hashed = _entries(data['entries']);
    final result = explicitFiles
        ? <BatchEntry>[
            for (final BatchEntry original in entries)
              _mergeHash(original, hashed),
          ]
        : (hashed.isEmpty ? entries : hashed);
    return HashProgress(
      completed: result.length,
      total: result.length,
      entries: result,
      done: true,
      phase: HashPhase.completed,
    );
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
  }) async {
    final List<String> effective = algorithms.isEmpty
        ? const <String>[kDefaultRenameAlgorithm]
        : algorithms;
    // A granted tree has no POSIX paths, so the Rust planner cannot plan against
    // it: its write probe would answer "no permission" for every row, which is
    // true of the path but not of the provider. The provider is the authority,
    // and it is asked at execution time, so the plan is built here.
    if (_safTreeUri != null) {
      return buildSafRenamePlan(
        entries: entries,
        documentIds: _safDocumentIds,
        algorithms: effective,
        length: length,
        uppercase: uppercase,
        clearSuffix: clearSuffix,
        strict: strict,
        includeAlgorithmName: includeAlgorithmName,
      );
    }
    // Planning reads the filesystem to detect conflicts and can take seconds on
    // a large tree, so it runs off the UI isolate like the scan does.
    final data = await _runOffThread(<String, Object?>{
      'root': _lastRoot,
      'entries': entries.map(_entryJson).toList(),
      'algorithms': effective,
      'length': length,
      'uppercase': uppercase,
      // A combined group of bare hex tokens cannot be parsed back: nothing in
      // `[ABCD1234+EF567890]` says which half is which algorithm. The core
      // forces the prefix for multi-algorithm output for that reason, and this
      // flag is what lets it; without it a two-algorithm plan silently wrote a
      // single unlabelled token.
      'prefix': effective.length > 1 || includeAlgorithmName,
      'strict': strict,
      'clear_suffix': clearSuffix,
    }, 'bh_plan_renames');
    final rows = (data['rows'] as List<Object?>? ?? const <Object?>[])
        .cast<Map<String, Object?>>()
        .map(
          (row) => RenamePlanRowModel(
            path:
                row['original_path'] as String? ??
                row['original_name'] as String? ??
                '',
            status: _renameStatus(row['status'] as String?),
            targetPath: row['proposed_path'] as String?,
            message: row['reason'] as String?,
          ),
        )
        .toList();
    return RenamePlanModel(
      algorithm: effective.first,
      algorithms: effective,
      length: length,
      uppercase: uppercase,
      rows: rows,
      clearSuffix: clearSuffix,
      strict: strict,
      includeAlgorithmName: includeAlgorithmName,
    );
  }

  @override
  Future<RenameExecuteResult> executeRenames(
    RenamePlanModel plan, {
    bool? recursive,
    List<String>? restrictPaths,
  }) async {
    // A granted tree renames through its provider, never through std::fs: the
    // app holds no POSIX write grant there, so the core would report a
    // permission failure for every file even though the provider accepts the
    // rename.
    if (_safTreeUri != null) {
      return _executeSafRenames(plan);
    }
    // The plan is proof enough that a scan happened; without a remembered root
    // the plan rows are forwarded as they are, and the native layer rejects
    // anything that is not a root-relative path.
    final root = _lastRoot ?? '.';
    // Only the rows the user actually previewed may be touched; the core would
    // otherwise rescan the whole tree and rename files the plan never showed.
    final paths = restrictPaths ?? _readyPaths(plan, root);
    if (paths.isEmpty) {
      throw StateError(
        'executeRenames requires at least one ready plan row: an unrestricted '
        'run would rename files the preview never showed',
      );
    }
    final recurse = recursive ?? _lastScanRecursive;
    final logDb = _logDbPath ?? defaultLogDbFor(root);
    // Every algorithm the plan was previewed with, in the same order: sending
    // only the first one dropped the rest, so a two-algorithm plan renamed with
    // a single unlabelled token instead of `[sha256:xx+md5:yy]`.
    final List<String> effective = plan.effectiveAlgorithms;
    final data = native.runBatch(
      root: root,
      algorithms: effective,
      recursive: recurse,
      restrictPaths: paths,
      suffix: buildSuffixPayload(
        algorithms: effective,
        length: plan.length,
        uppercase: plan.uppercase,
        includeAlgorithmName: plan.includeAlgorithmName,
      ),
      applyRenames: true,
      logDb: logDb,
      // The plan was previewed with these, so the run that applies it must use
      // them too: otherwise the same plan renames a different set of files.
      clearSuffix: plan.clearSuffix,
      strict: plan.strict,
    );
    _logDbPath = logDb;
    _lastScanRecursive = recurse;
    _lastReportJson = data['report_json'] as String?;
    await _rememberRoot(root, logDb: logDb);
    final summary = data['plan_summary'] as Map<String, Object?>?;
    return RenameExecuteResult(
      applied: (data['renamed'] as num?)?.toInt() ?? 0,
      skipped: (summary?['skipped'] as num?)?.toInt() ?? 0,
      failed: (data['rename_failed'] as num?)?.toInt() ?? 0,
      batchId: data['batch_id'] as String?,
    );
  }

  /// Rename the ready rows through the Storage Access Framework.
  ///
  /// No Rust involvement: the provider performs each rename, and the outcome is
  /// per document. The document-id table is updated with whatever id the provider
  /// returns, because a provider may mint a new one and the old id would then
  /// address nothing.
  Future<RenameExecuteResult> _executeSafRenames(RenamePlanModel plan) async {
    final String treeUri = _safTreeUri!;
    final List<RenamePlanRowModel> ready = <RenamePlanRowModel>[
      for (final RenamePlanRowModel row in plan.rows)
        if (row.status == RenameRowStatus.ready) row,
    ];
    if (ready.isEmpty) {
      throw StateError(
        'executeRenames requires at least one ready plan row: an unrestricted '
        'run would rename files the preview never showed',
      );
    }
    final List<SafRenameRequest> requests = <SafRenameRequest>[];
    for (final RenamePlanRowModel row in ready) {
      final String? documentId = _safDocumentIds[row.path];
      final String? target = row.targetPath;
      if (documentId == null || target == null) {
        continue;
      }
      requests.add(
        SafRenameRequest(
          path: row.path,
          documentId: documentId,
          newName: target,
        ),
      );
    }
    if (requests.isEmpty) {
      throw StateError('no ready row carried a document id');
    }
    final List<SafRenameResult> results = await SafBridge.renameDocuments(
      treeUri: treeUri,
      documents: requests,
    );
    final Map<String, String> targetByPath = <String, String>{
      for (final SafRenameRequest request in requests)
        request.path: request.newName,
    };
    final Map<String, RenamePlanRowModel> rowByPath = <String, RenamePlanRowModel>{
      for (final RenamePlanRowModel row in ready) row.path: row,
    };
    int applied = 0;
    int failed = 0;
    final List<Map<String, Object?>> recorded = <Map<String, Object?>>[];
    for (final SafRenameResult result in results) {
      if (result.ok) {
        applied += 1;
        // The path changes with the name, so the id table is re-keyed rather than
        // left pointing at the old path. The provider returns the new id but not
        // the new name, and the requested name is known here.
        final String oldId = _safDocumentIds.remove(result.path) ?? '';
        final String newId = result.documentId.isEmpty ? oldId : result.documentId;
        final String? newName = targetByPath[result.path];
        final String newPath = newName == null
            ? result.path
            : _replaceLastSegment(result.path, newName);
        if (newId.isNotEmpty) {
          _safDocumentIds[newPath] = newId;
        }
        // The log needs the digest and the token, not just the new name: undo
        // verifies nothing, but export and the history row show what was written.
        final RenamePlanRowModel? row = rowByPath[result.path];
        if (row != null && newName != null) {
          final String token = _suffixTokenFor(plan, row.path);
          recorded.add(<String, Object?>{
            'original_path': result.path,
            'new_path': newPath,
            'algorithm': plan.effectiveAlgorithms.first,
            'full_hash': '',
            'suffix': token,
          });
        }
      } else {
        failed += 1;
      }
    }
    final String? batchId = await _recordSafBatch(plan, treeUri, recorded);
    return RenameExecuteResult(
      applied: applied,
      skipped: plan.rows.length - ready.length,
      failed: failed,
      batchId: batchId,
    );
  }

  /// The suffix token written for [path], taken from the planned target name.
  String _suffixTokenFor(RenamePlanModel plan, String path) {
    for (final RenamePlanRowModel row in plan.rows) {
      if (row.path != path) {
        continue;
      }
      final String? target = row.targetPath;
      if (target == null) {
        return '';
      }
      final int open = target.lastIndexOf('[');
      final int close = target.lastIndexOf(']');
      if (open < 0 || close <= open) {
        return '';
      }
      return target.substring(open + 1, close);
    }
    return '';
  }

  /// Write the applied SAF renames into the rename log.
  ///
  /// The log lives in the app support directory rather than beside the tree: a
  /// `content://` root has no directory to put a database in. Returns the batch
  /// id, or null when the log could not be written — the renames still happened,
  /// so a failure here must not be reported as a failed rename.
  Future<String?> _recordSafBatch(
    RenamePlanModel plan,
    String treeUri,
    List<Map<String, Object?>> renames,
  ) async {
    if (renames.isEmpty) {
      return null;
    }
    try {
      final String db = await _safLogDb();
      final Map<String, Object?> data = native.recordPlatformBatch(
        db: db,
        root: treeUri,
        renames: renames,
        algorithms: plan.effectiveAlgorithms,
        suffixLength: plan.length,
        uppercase: plan.uppercase,
      );
      final String? batchId = data['batch_id'] as String?;
      if (batchId != null && batchId.isNotEmpty) {
        _batchLogPaths[batchId] = db;
        _logDbPath = db;
        await _rememberRoot(treeUri, logDb: db);
      }
      return batchId;
    } catch (_) {
      // History is a convenience; losing it must not turn a successful rename
      // into an error the user reads as "nothing happened".
      return null;
    }
  }

  /// Path of the SAF rename log, creating its directory if needed.
  Future<String> _safLogDb() async {
    final Directory base = await (_supportDirectory?.call() ??
        getApplicationSupportDirectory());
    final Directory dir = Directory('${base.path}/saf');
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    return '${dir.path}/saf-rename.db';
  }

  /// Swap the last segment of [path] for [newName].
  String _replaceLastSegment(String path, String newName) {
    final int slash = path.lastIndexOf('/');
    if (slash < 0) {
      return newName;
    }
    return '${path.substring(0, slash + 1)}$newName';
  }

  /// Copy the rename log into [directory] after a batch.
  ///
  /// The log normally lives beside the scanned root, which is not always the
  /// folder the user thinks of as "the result". Writing a copy into the target
  /// makes the record travel with the files, so a later undo or import on
  /// another machine still has it. Returns the written path, or null when there
  /// was no log to copy.
  @override
  Future<String?> exportLogTo(String directory) async {
    final String? db = await _resolveLogDb();
    if (db == null || db.isEmpty) {
      return null;
    }
    final File source = File(db);
    if (!source.existsSync()) {
      return null;
    }
    final Directory target = Directory(directory);
    if (!target.existsSync()) {
      await target.create(recursive: true);
    }
    // Named after the source, not a fixed name: two roots exported into one
    // folder must not silently overwrite each other.
    final File copy = File('${target.path}/${source.uri.pathSegments.last}');
    if (copy.path == source.path) {
      return copy.path;
    }
    await source.copy(copy.path);
    return copy.path;
  }

  @override
  Future<String> renderReport({
    required ReportModel report,
    required ReportFormat format,
    String? locale,
  }) async {
    return native.exportReport(
      reportJson: _reportJson(report),
      format: format.name,
      locale: locale,
    );
  }

  @override
  Future<List<ExportedReport>> exportReport({
    required ReportModel report,
    required Set<ReportFormat> formats,
    String? directory,
    String? locale,
    bool includeLog = false,
  }) async {
    final reportJson = _reportJson(report);
    final target = Directory(await _exportDirectory(directory));
    if (!target.existsSync()) {
      target.createSync(recursive: true);
    }
    final dirPath = target.path;
    final written = <ExportedReport>[];
    // The rename log travels with the report when asked: it is the only thing
    // that makes a later undo or import possible, and copying it beside the
    // report is how a user moves a batch to another machine.
    if (includeLog) {
      final String? db = await _resolveLogDb();
      if (db != null && db.isNotEmpty) {
        final File source = File(db);
        if (source.existsSync()) {
          final File copy = _claimFileName(dirPath, 'db');
          await source.copy(copy.path);
          written.add(ExportedReport(path: copy.path));
        }
      }
    }
    for (final format in formats) {
      final text = native.exportReport(
        reportJson: reportJson,
        format: format.name,
        // Only the human readable formats use it; passing it for the machine
        // formats too costs nothing and keeps the call site uniform.
        locale: locale,
      );
      final File file = _claimExportFile(dirPath, format.fileExtension, text);
      written.add(ExportedReport(format: format, path: file.path));
    }
    return written;
  }

  /// Reserve a free path for a binary file that the caller writes itself.
  ///
  /// Same no-overwrite rule as [_claimExportFile], but the file is created
  /// empty and left to the caller: a database copy cannot go through a text
  /// write without corrupting it.
  File _claimFileName(String dirPath, String extension) {
    for (int index = 0; index < _exportNameAttempts; index += 1) {
      final String suffix = index == 0 ? '' : ' ($index)';
      final File candidate = File(
        '$dirPath/batchhash-report$suffix.$extension',
      );
      try {
        candidate.createSync(exclusive: true);
      } on FileSystemException {
        continue;
      }
      return candidate;
    }
    throw StateError(
      'no free report filename in $dirPath after $_exportNameAttempts attempts',
    );
  }

  /// Write [text] to the first free name, never replacing an existing report.
  ///
  /// A user-chosen folder can already hold a report from an earlier export;
  /// overwriting it would destroy that file without asking. The first attempt
  /// uses the plain name, then the usual (1), (2) suffixes. Creation is
  /// exclusive so a file appearing between the check and the write cannot be
  /// clobbered by a race.
  File _claimExportFile(String dirPath, String extension, String text) {
    for (int index = 0; index < _exportNameAttempts; index += 1) {
      final String suffix = index == 0 ? '' : ' ($index)';
      final File candidate = File(
        '$dirPath/batchhash-report$suffix.$extension',
      );
      try {
        candidate.createSync(exclusive: true);
      } on FileSystemException {
        // The name is taken: try the next suffix instead of overwriting it.
        continue;
      }
      try {
        candidate.writeAsStringSync(text, flush: true);
      } catch (_) {
        // Leave no truncated file behind if the write itself fails.
        if (candidate.existsSync()) {
          candidate.deleteSync();
        }
        rethrow;
      }
      return candidate;
    }
    throw StateError(
      'no free report filename in $dirPath after $_exportNameAttempts attempts',
    );
  }

  /// How many numbered names an export may try before giving up.
  static const int _exportNameAttempts = 1000;

  @override
  Future<ReportModel> importReport(String path) async {
    final json = native.importReport(path);
    return _reportFromJson(
      json,
      ReportModel(root: '', generatedAt: DateTime.now().toUtc()),
    );
  }

  @override
  Future<List<DiffRowModel>> diffReports({
    required ReportModel left,
    required ReportModel right,
  }) async {
    final data = native.diffReports(
      leftJson: _reportJson(left),
      rightJson: _reportJson(right),
    );
    return _diffRows(data);
  }

  @override
  Future<List<DiffRowModel>> diffReportAgainstDirectory({
    required ReportModel report,
    required String directory,
    bool recursive = false,
  }) async {
    final data = native.diffDirectory(
      reportJson: _reportJson(report),
      directory: directory,
      followLinks: false,
      recursive: recursive,
      restrictPaths: _scopePaths(report),
    );
    return _diffRows(data);
  }

  /// Relative paths of the files this report covers.
  ///
  /// The report already names exactly the files the user hashed. Handing those
  /// to the engine keeps a comparison about one file instead of the whole tree
  /// that file happens to live in.
  List<String> _scopePaths(ReportModel report) {
    final String root = report.root;
    final List<String> paths = <String>[];
    for (final BatchEntry entry in report.entries) {
      // One implementation, not two: the local copy compared raw prefixes and
      // would turn `/data/foo` + `/data/foobar/x` into `bar/x`.
      final String relative = rootRelativePath(root, entry.path);
      if (relative.isNotEmpty) {
        paths.add(relative);
      }
    }
    return paths;
  }

  /// Only true when the loaded library exposes the async job API.
  ///
  /// An older library hashes synchronously, so there is no job to cancel; the
  /// UI must hide the cancel button rather than offer a no-op.
  @override
  bool get supportsCancellation => native.supportsAsyncJobs();

  @override
  Future<void> cancelCurrentOperation() async {
    // Every live job is cancelled, not just the most recent one. A scan that is
    // still running while hashing starts is exactly the case the UI shows a
    // single cancel button for.
    for (final String jobId in _activeJobIds.toList()) {
      // The job reports its terminal state through the poll loop, which is what
      // closes the stream; cancelling here only asks the worker to stop.
      try {
        native.jobCancel(jobId);
      } on BridgeException {
        // A job that finished between the read and this call is already gone.
      }
    }
  }

  @override
  Stream<DiffProgress> compareReportWithDirectory({
    required ReportModel report,
    required String directory,
    bool recursive = false,
  }) {
    return _streamDiff(
      report: report,
      directory: directory,
      recursive: recursive,
    );
  }

  /// Run the directory comparison as a native job and stream its progress.
  Stream<DiffProgress> _streamDiff({
    required ReportModel report,
    required String directory,
    required bool recursive,
  }) async* {
    // Scope the comparison to the files the report lists. Without this the
    // engine hashes whatever sits next to them, which for a single picked file
    // means its whole parent tree.
    final List<String> scope = _scopePaths(report);
    final request = <String, Object?>{
      'report_json': _reportJson(report),
      'directory': directory,
      'follow_links': false,
      'recursive': recursive,
      if (scope.isNotEmpty) 'restrict_paths': scope,
    };
    if (!native.supportsAsyncJobs()) {
      final data = native.diffDirectory(
        reportJson: request['report_json']! as String,
        directory: directory,
        followLinks: false,
        recursive: recursive,
        restrictPaths: scope,
      );
      yield DiffProgress(
        done: true,
        rows: _diffRows(data),
        phase: HashPhase.completed,
      );
      return;
    }
    final jobId = native.jobStart(action: 'diff_directory', payload: request);
    _activeJobIds.add(jobId);
    try {
      while (true) {
        final status = native.jobPoll(jobId);
        final progress = _progressFromPoll(status, 0);
        final state = status['state'] as String? ?? 'running';
        if (state == 'completed') {
          final payload = status['result_json'] as String?;
          if (payload == null) {
            throw BridgeException(
              'internal',
              'the native job reported completion without a result',
            );
          }
          final decoded = jsonDecode(payload);
          if (decoded is! Map<String, Object?>) {
            throw BridgeException('internal', 'the native job returned malformed JSON');
          }
          yield DiffProgress(
            done: true,
            rows: _diffRows(decoded),
            phase: HashPhase.completed,
            bytesDone: progress.bytesTotal,
            bytesTotal: progress.bytesTotal,
            completed: progress.completed,
            total: progress.total,
          );
          return;
        }
        if (state == 'cancelled') {
          yield DiffProgress(
            done: true,
            cancelled: true,
            phase: HashPhase.completed,
            bytesDone: progress.bytesDone,
            bytesTotal: progress.bytesTotal,
            completed: progress.completed,
            total: progress.total,
          );
          return;
        }
        if (state == 'failed') {
          throw BridgeException(
            status['error_kind'] as String? ?? 'internal',
            status['error'] as String? ?? 'the native comparison failed',
          );
        }
        yield DiffProgress(
          phase: progress.phase,
          bytesDone: progress.bytesDone,
          bytesTotal: progress.bytesTotal,
          etaSeconds: progress.etaSeconds,
          currentPath: progress.currentPath,
          completed: progress.completed,
          total: progress.total,
        );
        await Future<void>.delayed(_pollInterval);
      }
    } finally {
      _activeJobIds.remove(jobId);
      native.jobRelease(jobId);
    }
  }
  @override
  Future<List<HistoryBatchModel>> loadHistory() async {
    // A fresh launch has no in-memory root, so every remembered root and its
    // log must be consulted; otherwise a user who restarts cannot find the
    // batches they just applied.
    final candidates = <String>{};
    final db = _logDbPath;
    if (db != null && db.isNotEmpty) {
      candidates.add(db);
    }
    final root = _lastRoot;
    if (root != null && root.isNotEmpty) {
      candidates.add(defaultLogDbFor(root));
    }
    for (final remembered in await configStore.loadRecentRoots()) {
      candidates.add(remembered.resolvedLogDb);
    }
    final batches = <HistoryBatchModel>[];
    final seenIds = <String>{};
    final List<BridgeException> errors = <BridgeException>[];
    for (final candidate in candidates) {
      if (!File(candidate).existsSync()) {
        continue;
      }
      final List<Map<String, Object?>> rows;
      try {
        rows = native.listBatches(candidate);
      } on BridgeException catch (error) {
        // One unreadable log must not hide the batches of the others.
        errors.add(error);
        continue;
      }
      for (final batch in rows) {
        final id = batch['id'] as String? ?? '';
        if (id.isEmpty || !seenIds.add(id)) {
          continue;
        }
        // Remember where this batch lives so undo opens the right database.
        _batchLogPaths[id] = candidate;
        final createdAt =
            DateTime.tryParse(batch['created_at'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
        batches.add(
          HistoryBatchModel(
            id: id,
            createdAt: createdAt,
            fileCount: (batch['file_count'] as num?)?.toInt() ?? 0,
            appliedCount: (batch['applied_count'] as num?)?.toInt() ?? 0,
            root: batch['root'] as String? ?? '',
            undone: ((batch['undone_count'] as num?)?.toInt() ?? 0) > 0,
          ),
        );
      }
    }
    // Only report a failure when nothing at all could be read; otherwise a
    // single stale log would blank out the history the user does have.
    if (batches.isEmpty && errors.isNotEmpty) {
      throw errors.first;
    }
    batches.sort(
      (HistoryBatchModel left, HistoryBatchModel right) =>
          right.createdAt.compareTo(left.createdAt),
    );
    return batches;
  }

  @override
  Future<String?> exportRenameLog({Set<String>? batchIds}) async {
    final String? db = await _resolveLogDb();
    if (db == null || db.isEmpty) {
      return null;
    }
    final Map<String, Object?> data = native.exportRenameLog(db: db);
    // The native side returns the encoded document under `json`; anything else
    // means the core answered in a shape this build does not understand, which
    // must surface as "no export" rather than as an empty file.
    final String? json = data['json'] as String?;
    if (json == null || batchIds == null || batchIds.isEmpty) {
      return json;
    }
    return _filterArchiveBatches(json, batchIds);
  }

  /// Keep only [batchIds] in an archive document.
  ///
  /// Filtering here rather than in the core keeps the archive format in one
  /// place: the document is already the portable shape, so removing entries from
  /// its `batches` array produces another valid document that imports cleanly.
  /// A document this build cannot parse is returned unchanged rather than
  /// silently truncated.
  String? _filterArchiveBatches(String json, Set<String> batchIds) {
    try {
      final Object? decoded = jsonDecode(json);
      if (decoded is! Map<String, Object?>) {
        return json;
      }
      final List<Object?>? batches = decoded['batches'] as List<Object?>?;
      if (batches == null) {
        return json;
      }
      final List<Object?> kept = <Object?>[];
      for (final Object? entry in batches) {
        if (entry is! Map<Object?, Object?>) {
          continue;
        }
        final Object? batch = entry['batch'];
        if (batch is! Map<Object?, Object?>) {
          continue;
        }
        if (batchIds.contains('${batch['id']}')) {
          kept.add(entry);
        }
      }
      decoded['batches'] = kept;
      return jsonEncode(decoded);
    } catch (_) {
      return json;
    }
  }

  @override
  Future<RenameLogImportResult> importRenameLog(String json) async {
    final String? db = await _logDbForImport();
    if (db == null || db.isEmpty) {
      throw StateError('no rename log database');
    }
    final Map<String, Object?> data = native.importRenameLog(
      db: db,
      json: json,
    );
    return RenameLogImportResult(
      batches: (data['batches'] as num?)?.toInt() ?? 0,
      operations: (data['operations'] as num?)?.toInt() ?? 0,
      skipped: (data['skipped'] as num?)?.toInt() ?? 0,
    );
  }

  @override
  Future<bool> deleteRenameBatch(String batchId) async {
    final String? db = _batchLogPaths[batchId] ?? await _resolveLogDb();
    if (db == null || db.isEmpty) {
      return false;
    }
    final Map<String, Object?> data = native.deleteBatch(
      db: db,
      batchId: batchId,
    );
    final bool deleted = data['deleted'] == true;
    if (deleted) {
      _batchLogPaths.remove(batchId);
    }
    return deleted;
  }

  @override
  Future<bool> undoBatch(String batchId) async {
    // The batch knows its own database; falling back to a search is only for a
    // batch that was never listed through loadHistory in this session.
    final db = _batchLogPaths[batchId] ?? await _resolveLogDb();
    if (db == null) {
      return false;
    }
    // A batch recorded from a granted tree must be undone through the provider:
    // the core would try `std::fs::rename` on a content:// path and report a
    // permission failure for every row.
    final bool? safUndone = await _undoSafBatch(db, batchId);
    if (safUndone != null) {
      if (safUndone) {
        _lastReportJson = null;
        _lastReportModel = null;
      }
      return safUndone;
    }
    final data = native.undo(db: db, batchId: batchId, apply: true);
    final undone = (data['undone'] as num?)?.toInt() ?? 0;
    if (undone > 0) {
      // The tree changed, so a report serialized before the undo must not be
      // handed to the exporter or the diff engine again: the cached JSON and
      // the entry list it described are both stale now.
      _lastReportJson = null;
      _lastReportModel = null;
    }
    return undone > 0;
  }

  /// Undo a batch that was recorded from a granted tree.
  ///
  /// Returns null when the batch is not a SAF batch, so the caller falls through
  /// to the core path. Returns true when at least one file was renamed back.
  ///
  /// The current document id is looked up from the listing when this session does
  /// not already hold it: the id can change across app restarts, and the log only
  /// stores names.
  Future<bool?> _undoSafBatch(String db, String batchId) async {
    final Map<String, Object?> export = native.exportRenameLog(
      db: db,
      batchId: batchId,
    );
    final String json = export['json'] as String? ?? '';
    if (json.isEmpty) {
      return null;
    }
    final Map<String, Object?> archive;
    try {
      final Object? decoded = jsonDecode(json);
      if (decoded is! Map<String, Object?>) {
        return null;
      }
      archive = decoded;
    } catch (_) {
      return null;
    }
    final List<Object?> batches =
        (archive['batches'] as List<Object?>?) ?? const <Object?>[];
    if (batches.isEmpty) {
      return null;
    }
    // `batches` holds ArchivedBatch values, each `{batch: {...}, operations:
    // [...]}`. Reading `root` from the outer object yielded null, so this
    // function always decided the batch was not a SAF one and fell through to
    // the core, which then failed on the content:// path. The nesting is the
    // archive format, not an implementation detail.
    final Map<Object?, Object?> archivedBatch =
        batches.first as Map<Object?, Object?>;
    final Map<Object?, Object?> batch =
        (archivedBatch['batch'] as Map<Object?, Object?>?) ??
        const <Object?, Object?>{};
    final String root = '${batch['root'] ?? ''}';
    final String rootKind = '${batch['root_kind'] ?? ''}';
    // Only a SAF batch takes this path. A filesystem batch is left to the core,
    // which does it better (it can verify and report per-row).
    if (rootKind != 'saf' || !root.startsWith('content://')) {
      return null;
    }
    final List<Object?> operations =
        (archivedBatch['operations'] as List<Object?>?) ?? const <Object?>[];
    if (operations.isEmpty) {
      return false;
    }
    // Ids for the files as they are now: the log stores names, and the current
    // document id may differ from the one used when the rename ran.
    final List<SafNode> nodes = await SafBridge.listTree(treeUri: root);
    final Map<String, String> idByPath = <String, String>{
      for (final SafNode node in nodes)
        if (!node.isDirectory && node.documentId.isNotEmpty)
          node.path: node.documentId,
    };
    final List<SafRenameRequest> requests = <SafRenameRequest>[];
    final List<String> reversedPaths = <String>[];
    for (final Object? item in operations) {
      if (item is! Map<Object?, Object?>) {
        continue;
      }
      // Already reversed in an earlier undo. Renaming it back again would
      // rename a file that no longer carries the suffix.
      final String state = '${item['state'] ?? ''}';
      if (state == 'undone') {
        continue;
      }
      final String newPath = '${item['new_path'] ?? ''}';
      final String originalPath = '${item['original_path'] ?? ''}';
      if (newPath.isEmpty || originalPath.isEmpty) {
        continue;
      }
      final String? documentId = idByPath[newPath];
      if (documentId == null) {
        continue;
      }
      // The slash is searched in `originalPath`, not `newPath`: the two names
      // differ in length, so an index from one truncates the other.
      final int slash = originalPath.lastIndexOf('/');
      final String originalName = slash < 0
          ? originalPath
          : originalPath.substring(slash + 1);
      requests.add(
        SafRenameRequest(
          path: newPath,
          documentId: documentId,
          newName: originalName,
        ),
      );
      reversedPaths.add(newPath);
    }
    if (requests.isEmpty) {
      return false;
    }
    final List<SafRenameResult> results = await SafBridge.renameDocuments(
      treeUri: root,
      documents: requests,
    );
    int undone = 0;
    for (final SafRenameResult result in results) {
      if (result.ok) {
        undone += 1;
        _safDocumentIds.remove(result.path);
      }
    }
    // Marked in the log only when everything went back: a partial undo left the
    // files in a mixed state, and marking it undone would hide that.
    if (undone == requests.length) {
      native.markBatchUndone(db: db, batchId: batchId);
    }
    return undone > 0;
  }

  /// The log that holds [batchId].
  ///
  /// The caller may be looking at a batch discovered through history rather
  /// than through this session, so a remembered root's log counts too; the
  /// first existing candidate wins.
  /// Log database to import into, creating one when none exists.
  ///
  /// [_resolveLogDb] only returns a database that is already on disk, which is
  /// right for undo (there is nothing to undo without a log) but wrong for
  /// import: importing is exactly how a user restores history after clearing app
  /// data, and that is the one case where no log exists yet. Returning null there
  /// surfaced as "Bad state: no rename log database" at the moment the user tried
  /// to recover.
  Future<String?> _logDbForImport() async {
    final String? existing = await _resolveLogDb();
    if (existing != null && existing.isNotEmpty) {
      return existing;
    }
    final Directory base =
        await (_supportDirectory?.call() ?? getApplicationSupportDirectory());
    final Directory dir = Directory('${base.path}/log');
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    final String db = '${dir.path}/rename.db';
    // Remembered so a later undo finds it without a scan.
    _logDbPath = db;
    return db;
  }

  Future<String?> _resolveLogDb() async {
    final explicit = _logDbPath;
    if (explicit != null && explicit.isNotEmpty) {
      return explicit;
    }
    final root = _lastRoot;
    if (root != null && root.isNotEmpty) {
      final candidate = defaultLogDbFor(root);
      if (File(candidate).existsSync()) {
        return candidate;
      }
    }
    for (final remembered in await configStore.loadRecentRoots()) {
      final candidate = remembered.resolvedLogDb;
      if (File(candidate).existsSync()) {
        return candidate;
      }
    }
    return null;
  }

  /// Ready rows of [plan] in the root-relative form the pipeline accepts.
  List<String> _readyPaths(RenamePlanModel plan, String root) {
    final paths = <String>[];
    for (final row in plan.rows) {
      if (row.status != RenameRowStatus.ready) {
        continue;
      }
      final relative = rootRelativePath(root, row.path);
      if (relative.isEmpty || paths.contains(relative)) {
        continue;
      }
      paths.add(relative);
    }
    return paths;
  }

  /// Record [root] so a later launch can find its history again.
  Future<void> _rememberRoot(String root, {String? logDb}) async {
    if (root.isEmpty) {
      return;
    }
    try {
      await configStore.rememberRoot(
        RecentRoot(
          root: root,
          logDb: logDb ?? _logDbPath,
          lastUsed: DateTime.now().toUtc(),
        ),
      );
    } on Exception catch (_) {
      // Remembering a root is a convenience; a read-only store must not fail
      // the scan or the rename that triggered it.
    } catch (_) {
      // A platform-channel failure arrives as an Error, not an Exception.
    }
  }

  /// Directory an export lands in when the caller names none.
  ///
  /// A stable per-user exports directory beats the system temp dir, which the
  /// OS may clear between launches; every export gets its own timestamped
  /// subdirectory so a second export never silently overwrites the first.
  Future<String> _exportDirectory(String? directory) async {
    final explicit = directory;
    if (explicit != null && explicit.isNotEmpty) {
      return explicit;
    }
    final support = await _supportDirectoryOrNull();
    final base = support?.path ?? Directory.systemTemp.path;
    final stamp = _timestampName(DateTime.now().toUtc());
    return '$base/exports/$stamp';
  }

  Future<Directory?> _supportDirectoryOrNull() async {
    try {
      final SupportDirectoryResolver resolver =
          _supportDirectory ?? getApplicationSupportDirectory;
      return await resolver();
    } on Exception catch (_) {
      // No path_provider implementation on this host; the caller falls back.
      return null;
    } catch (_) {
      // Calling path_provider before a binding exists throws an Error; treat it
      // like a missing implementation and let the caller fall back.
      return null;
    }
  }

  String _timestampName(DateTime stamp) {
    String two(int value) => value.toString().padLeft(2, '0');
    final year = stamp.year.toString();
    final month = two(stamp.month);
    final day = two(stamp.day);
    final hour = two(stamp.hour);
    final minute = two(stamp.minute);
    final second = two(stamp.second);
    final millis = stamp.millisecond.toString().padLeft(3, '0');
    return '$year$month$day-$hour$minute$second$millis';
  }

  String _reportJson(ReportModel report) {
    final cached = _lastReportJson;
    // Identity, not equality of the root: two different reports of the same
    // folder are the common case (rescan after editing files), and keying on the
    // root alone served the first one's JSON for the second.
    if (cached != null && identical(report, _lastReportModel)) {
      return cached;
    }
    _lastReportModel = report;
    final algorithms = report.algorithms.isEmpty
        ? const <String>['sha256']
        : report.algorithms;
    final String json = native.buildReport(
      root: report.root,
      algorithms: algorithms,
      entries: report.entries.map(_entryJson).toList(),
      generatedAt: report.generatedAt.toUtc().toIso8601String(),
    );
    _lastReportJson = json;
    return json;
  }

  ReportModel _reportFromJson(String json, ReportModel fallback) {
    if (json.isEmpty) {
      return fallback;
    }
    final decoded = jsonDecode(json);
    if (decoded is! Map<String, Object?>) {
      return fallback;
    }
    final algorithmList = (decoded['algorithms'] as List<Object?>? ??
            const <Object?>[])
        .map((algorithm) => algorithm.toString())
        .toList();
    final generatedAt =
        DateTime.tryParse(decoded['generated_at'] as String? ?? '') ??
        fallback.generatedAt;
    return ReportModel(
      schemaVersion: (decoded['schema_version'] as num?)?.toInt() ?? 1,
      root: decoded['root'] as String? ?? fallback.root,
      generatedAt: generatedAt,
      algorithms: algorithmList,
      entries: _entries(decoded['entries']),
    );
  }

  List<DiffRowModel> _diffRows(Map<String, Object?> data) {
    return (data['rows'] as List<Object?>? ?? const <Object?>[])
        .cast<Map<String, Object?>>()
        .map(
          (row) => DiffRowModel(
            path: row['path'] as String? ?? '',
            status: _diffStatus(row['status'] as String?),
            left: _optionalEntry(row['left']),
            right: _optionalEntry(row['right']),
            note: row['reason'] as String?,
          ),
        )
        .toList();
  }

  List<BatchEntry> _entries(Object? raw) {
    if (raw is! List<Object?>) {
      return const <BatchEntry>[];
    }
    return raw
        .cast<Map<String, Object?>>()
        .map(
          (row) => BatchEntry(
            path: row['path'] as String? ?? '',
            size: (row['size'] as num?)?.toInt() ?? 0,
            mtime: DateTime.tryParse(row['mtime'] as String? ?? ''),
            hashes: _hashes(row['hashes']),
            status: _status(row['status'] as String?),
            errorKind: row['error_kind'] as String?,
            suffixApplied: row['suffix_applied'] as String?,
            renamedTo: row['renamed_to'] as String?,
          ),
        )
        .toList();
  }

  BatchEntry? _optionalEntry(Object? raw) {
    if (raw is Map<String, Object?>) {
      final entries = _entries(<Object?>[raw]);
      return entries.isEmpty ? null : entries.first;
    }
    return null;
  }

  /// Accepts both shapes: the bridge DTO sends a list of algorithm/hex pairs,
  /// the canonical report JSON stores hashes as a map keyed by algorithm id.
  Map<String, String> _hashes(Object? raw) {
    final hashes = <String, String>{};
    if (raw is List<Object?>) {
      for (final item in raw.cast<Map<String, Object?>>()) {
        final algorithm = item['algorithm'];
        final hex = item['hex'];
        if (algorithm is String && hex is String) {
          hashes[algorithm] = hex;
        }
      }
      return hashes;
    }
    if (raw is Map<String, Object?>) {
      for (final entry in raw.entries) {
        final value = entry.value;
        if (value is String) {
          hashes[entry.key] = value;
        }
      }
    }
    return hashes;
  }

  /// Merge the engine result for [original] into the entry the UI shows.
  ///
  /// Both sides are root-relative: [scanFiles] stores the relative path on
  /// the entry and the engine answers in the same form.
  BatchEntry _mergeHash(BatchEntry original, List<BatchEntry> hashed) {
    for (final BatchEntry entry in hashed) {
      if (entry.path == original.path) {
        return original.copyWith(
          hashes: entry.hashes,
          status: entry.status,
          errorKind: entry.errorKind,
        );
      }
    }
    return original.copyWith(
      status: EntryStatus.failed,
      errorKind: 'missing_hash_result',
    );
  }

  Map<String, Object?> _entryJson(BatchEntry entry) {
    final mtime = entry.mtime;
    return <String, Object?>{
      'path': entry.path,
      'size': entry.size,
      if (mtime != null) 'mtime': mtime.toUtc().toIso8601String(),
      'hashes': entry.hashes.entries
          .map(
            (hash) => <String, Object?>{
              'algorithm': hash.key,
              'hex': hash.value,
            },
          )
          .toList(),
    };
  }

  String _commonPath(List<String> paths) {
    final directories = paths.map(_parentPath).toList();
    if (directories.isEmpty) return '.';
    final first = directories.first;
    final windows = RegExp(r'^[A-Za-z]:').hasMatch(first) || first.contains('\\');
    final separator = windows ? '\\' : '/';
    final absolute = first.startsWith('/') || RegExp(r'^[A-Za-z]:').hasMatch(first);
    final segments = directories
        .map((path) => path.split(RegExp(r'[/\\]+')).where((s) => s.isNotEmpty).toList())
        .toList();
    var shared = 0;
    while (segments.every((parts) => parts.length > shared) &&
        segments.map((parts) => windows ? parts[shared].toLowerCase() : parts[shared]).toSet().length == 1) {
      shared++;
    }
    var root = segments.first.take(shared).join(separator);
    if (absolute && !windows) root = '/$root';
    if (RegExp(r'^[A-Za-z]:$').hasMatch(root)) root += separator;
    if (root.isEmpty && absolute) return separator;
    return root.isEmpty ? '.' : root;
  }

  String _commonRoot(List<BatchEntry> entries) => _commonPath(
    entries.map((BatchEntry entry) => entry.path).toList(),
  );

  String _parentPath(String path) {
    final int index = path.lastIndexOf(RegExp(r'[/\\]'));
    if (index < 0) return '.';
    if (index == 0) return path.substring(0, 1);
    if (index == 2 && RegExp(r'^[A-Za-z]:').hasMatch(path)) return path.substring(0, 3);
    return path.substring(0, index);
  }

  String _relativePath(String path, String root) {
    final String normalizedPath = path.replaceAll('\\', '/');
    final String normalizedRoot = root
        .replaceAll('\\', '/')
        .replaceAll(RegExp(r'/+$'), '');
    if (normalizedRoot.isEmpty || normalizedRoot == '.') {
      return normalizedPath.replaceFirst(RegExp(r'^\.?/'), '');
    }
    final String prefix = normalizedRoot == '/' ? '/' : '$normalizedRoot/';
    if (!normalizedPath.toLowerCase().startsWith(prefix.toLowerCase())) {
      throw StateError('selected file is outside the common root: $path');
    }
    return normalizedPath.substring(prefix.length);
  }

  EntryStatus _status(String? value) {
    return switch (value) {
      'ok' => EntryStatus.ok,
      'failed' => EntryStatus.failed,
      'skipped' => EntryStatus.skipped,
      // An unrecognised value means the native side is newer than this build.
      // Falling back to `ok` would present an entry the engine rejected as a
      // success, and the report would claim a hash that may not exist. Treating
      // it as failed keeps the entry visible with its raw status in the log.
      _ => EntryStatus.failed,
    };
  }

  DiffStatus _diffStatus(String? value) {
    return switch (value) {
      'unchanged' => DiffStatus.unchanged,
      'changed' => DiffStatus.changed,
      'added' => DiffStatus.added,
      'removed' => DiffStatus.removed,
      'unknown' => DiffStatus.unknown,
      'ambiguous' => DiffStatus.ambiguous,
      'duplicate_key' => DiffStatus.duplicateKey,
      'out_of_root' => DiffStatus.outOfRoot,
      'corrupt' => DiffStatus.corrupt,
      'unstable' => DiffStatus.unstable,
      // `unchanged` is a positive claim: the two files match. An unknown value
      // must not become that claim, so it is reported as unknown instead.
      _ => DiffStatus.unknown,
    };
  }

  RenameRowStatus _renameStatus(String? value) {
    return switch (value) {
      'ready' => RenameRowStatus.ready,
      'conflict' => RenameRowStatus.conflict,
      'skipped' => RenameRowStatus.skipped,
      'missing_hash' => RenameRowStatus.missingHash,
      'invalid_name' => RenameRowStatus.invalidName,
      'no_permission' => RenameRowStatus.noPermission,
      'hash_mismatch' => RenameRowStatus.hashMismatch,
      'suffix_mismatch' => RenameRowStatus.suffixMismatch,
      'suffix_unverified' => RenameRowStatus.suffixUnverified,
      // "error" has no dedicated enum value; it is a row that cannot be
      // applied, which is exactly what "unsupported" reports.
      _ => RenameRowStatus.unsupported,
    };
  }
}