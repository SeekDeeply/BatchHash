//! Serialisable request/response API of the native bridge.
//!
//! Every function here is pure Rust and covered by unit tests; [crate::c_api]
//! only marshals JSON across the ABI. Keeping the two layers apart is what makes
//! the bridge testable without any Dart code in the loop.

use serde::{Deserialize, Serialize};
use std::io;

use batchhash_core::pipeline::{run_batch, BatchRequest};
use batchhash_core::scan::{scan, ScanOptions};
use batchhash_hash::{FileIo, HashEntryOptions, HashOptions};
use batchhash_rename::log_store::{
    apply_undo, BatchRecord, LogStore, OperationState, RenameOperation, UndoResultStatus,
};
use batchhash_rename::planner::{ExpectedHash, RenameRowStatus, StdFsBackend, StdRenameFs};
use batchhash_rename::suffix::{MultiSuffixFormat, SuffixFormat, SuffixParseResult};
use batchhash_report::format::{detect_report_format, export_report, import_report, ReportFormat};
use batchhash_report::{export_report_with, ExportLocale};
use batchhash_types::{
    AlgorithmId, BackendPolicy, EntryStatus, ErrorKind, FileEntry, HardwareReport, HexCase, Report,
};

/// Version of the request/response contract.
pub const CONTRACT_VERSION: u32 = 1;

/// Default cap on entries a realtime directory comparison may scan.
///
/// Without a cap a single comparison against a home directory can queue
/// hundreds of thousands of files, saturating CPU and disk. Callers can raise
/// it explicitly, but the default must fail loudly instead of running forever.
pub const DIFF_SCAN_MAX_ENTRIES: u64 = 50_000;

/// Default cap on the bytes a realtime directory comparison may read.
///
/// Hashing is streaming, so memory stays flat; this cap protects disk and CPU
/// from a comparison that would otherwise grind through a whole volume.
pub const DIFF_SCAN_MAX_BYTES: u64 = 8 * 1024 * 1024 * 1024;

/// Error returned by every bridge call.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ApiError {
    /// Machine readable kind, for example "invalid_request" or "io".
    pub kind: String,
    /// Human readable message.
    pub message: String,
}

impl ApiError {
    /// Build an error with an explicit kind.
    pub fn new(kind: impl Into<String>, message: impl Into<String>) -> Self {
        Self {
            kind: kind.into(),
            message: message.into(),
        }
    }

    /// Build an "invalid_request" error.
    pub fn invalid(message: impl Into<String>) -> Self {
        Self::new("invalid_request", message)
    }
}

impl std::fmt::Display for ApiError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "{}: {}", self.kind, self.message)
    }
}

impl std::error::Error for ApiError {}

/// One progress sample forwarded from a long-running native job.
///
/// The shape mirrors `batchhash_core::pipeline::BatchProgress` and
/// `batchhash_hash::ProgressSnapshot` so the UI can render a byte-accurate
/// progress bar without knowing which stage produced the sample.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ProgressDto {
    /// Current stage: scanning, hashing, planning_suffix, applying_suffix,
    /// comparing or completed.
    pub phase: String,
    /// Entries finished in the current stage.
    pub completed: u64,
    /// Entries in the current stage.
    pub total: u64,
    /// Bytes read so far.
    pub bytes_done: u64,
    /// Total bytes to read.
    pub bytes_total: u64,
    /// Completion percentage in the inclusive range 0.0..=100.0.
    pub percent: f64,
    /// Estimated seconds remaining, or null while the rate is unknown.
    pub eta_seconds: Option<f64>,
    /// Display path of the file currently being read.
    pub current_path: String,
    /// Milliseconds elapsed since the job started.
    pub elapsed_ms: u64,
}

impl ProgressDto {
    /// Convert a pipeline progress sample.
    pub fn from_pipeline(progress: &batchhash_core::pipeline::BatchProgress) -> Self {
        Self {
            phase: progress.phase.as_str().to_string(),
            completed: progress.completed,
            total: progress.total,
            bytes_done: progress.bytes_done,
            bytes_total: progress.bytes_total,
            percent: progress.percent,
            eta_seconds: progress.eta_seconds,
            current_path: progress.current_path.clone(),
            elapsed_ms: progress.elapsed_ms,
        }
    }

    /// Convert a hashing scheduler sample.
    pub fn from_scheduler(snapshot: &batchhash_hash::ProgressSnapshot) -> Self {
        Self {
            phase: "hashing".to_string(),
            completed: snapshot.completed,
            total: snapshot.total,
            bytes_done: snapshot.bytes_done,
            bytes_total: snapshot.bytes_total,
            percent: snapshot.percent,
            eta_seconds: snapshot.eta_seconds,
            current_path: snapshot.current_path.clone(),
            elapsed_ms: snapshot.elapsed_ms,
        }
    }

    /// A synthetic sample for a stage that reports no byte detail.
    pub fn stage(phase: &str, completed: u64, total: u64, percent: f64) -> Self {
        Self {
            phase: phase.to_string(),
            completed,
            total,
            bytes_done: 0,
            bytes_total: 0,
            percent,
            eta_seconds: None,
            current_path: String::new(),
            elapsed_ms: 0,
        }
    }
}
/// One algorithm as exposed to the UI.
///
/// Every field is copied straight from `batchhash_types::AlgorithmSpec`; this
/// DTO adds no policy of its own, so the registry stays the single source of
/// truth. `category` is one of crypto | checksum | fast | legacy.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AlgorithmDto {
    /// Stable identifier used in requests, reports and filenames.
    pub id: String,
    /// Human readable display name.
    pub display_name: String,
    /// Digest length in hex characters.
    pub hex_len: u32,
    /// Digest length in bytes.
    pub digest_len: u32,
    /// Whether the algorithm is cryptographically broken (MD5, SHA-1).
    pub cryptographic: bool,
    /// Whether the algorithm may be used for filename suffixes.
    pub suffix_usable: bool,
    /// Grouping shown by the algorithm picker:
    /// crypto | checksum | fast | legacy.
    pub category: String,
    /// Warning shown when the algorithm is picked for a filename suffix.
    pub suffix_warning: Option<String>,
    /// Marked as the product default for filename suffixes.
    pub default_suffix_algorithm: bool,
}

/// Hardware capability report.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HardwareDto {
    /// CPU architecture, or "unknown".
    pub arch: String,
    /// Detected instruction-set features.
    pub detected_features: Vec<String>,
    /// Backend selection policy that produced this report.
    pub backend_policy: String,
    /// BLAKE3 backend reported by the library, or "unknown".
    pub blake3_backend_reported: String,
    /// SHA-256 backend reported by the library, or "unknown".
    pub sha256_backend_reported: String,
    /// Where the observation came from.
    pub source: String,
    /// Worker thread count used for batches.
    pub multithread: u32,
}

/// One hash value.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HashDto {
    /// Algorithm id.
    pub algorithm: String,
    /// Lowercase hex digest.
    pub hex: String,
}

/// One file entry.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct EntryDto {
    /// Root-relative path with forward slashes.
    pub path: String,
    /// Absolute (or platform) display path.
    pub display_path: String,
    /// File size in bytes.
    pub size: u64,
    /// Modification time as RFC 3339, when available.
    pub mtime: Option<String>,
    /// "ok" | "failed" | "skipped".
    pub status: String,
    /// Machine readable error kind when the entry is not ok.
    pub error_kind: Option<String>,
    /// Human readable error message when the entry is not ok.
    pub error_message: Option<String>,
    /// Hashes in canonical registry order.
    pub hashes: Vec<HashDto>,
    /// Suffix token written by a rename batch, when applicable.
    #[serde(default)]
    pub suffix_applied: Option<String>,
    /// Root-relative name after a rename batch, when applicable.
    #[serde(default)]
    pub renamed_to: Option<String>,
}

/// One path the scanner could not represent as an entry.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SkippedDto {
    /// Display path that was skipped.
    pub path: String,
    /// Why it was skipped.
    pub reason: String,
}

/// Request for [probe].
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct ProbeRequest {
    /// Force the software backend policy in the report.
    #[serde(default)]
    pub forced_soft: bool,
}

/// Request for [scan].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ScanRequest {
    /// Filesystem path of the batch root.
    pub root: String,
    /// Follow symbolic links.
    #[serde(default)]
    pub follow_links: bool,
    /// Maximum directory depth (defaults to the scanner default).
    #[serde(default)]
    pub max_depth: Option<usize>,
}

/// Result of [scan].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ScanResultDto {
    /// Scanned root.
    pub root: String,
    /// Entries in deterministic path order (unhashed).
    pub entries: Vec<EntryDto>,
    /// Paths that could not be represented.
    pub skipped: Vec<SkippedDto>,
    /// Sum of the entry sizes.
    pub total_bytes: u64,
    /// Whether the root is a single file.
    pub single_file: bool,
}

/// Request for [scan_saf_request].
///
/// Carries the node list the platform already walked rather than a path: an
/// Android Storage Access Framework tree is a content URI, which no file API
/// can open, so the core cannot walk it itself.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ScanSafRequest {
    /// Granted tree URI, echoed back as the result root for labelling.
    pub tree_uri: String,
    /// Nodes the platform walked, relative to the tree root.
    pub nodes: Vec<SafNodeDto>,
}

/// One node of a walked Storage Access Framework tree.
///
/// Directories are expected to be filtered out by the caller; a directory that
/// arrives here is skipped rather than turned into a zero-byte file entry.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SafNodeDto {
    /// Path relative to the tree root, slash separated.
    pub path: String,
    /// Size in bytes. Zero when the provider reports none.
    #[serde(default)]
    pub size: u64,
    /// Modification time as RFC 3339, when known.
    #[serde(default)]
    pub mtime: Option<String>,
}

/// Build entries from a walked Storage Access Framework tree.
///
/// No filesystem access happens here: size and mtime come from the caller,
/// because the only thing that can stat these files is the platform that
/// granted them.
pub fn scan_saf_request(request: &ScanSafRequest) -> Result<ScanResultDto, ApiError> {
    // An empty node list is a caller mistake, not an empty folder. Reporting it
    // as success would make a failed walk look like a folder with nothing in
    // it, which is indistinguishable from a real empty folder.
    if request.nodes.is_empty() {
        return Err(ApiError::invalid("nodes must not be empty"));
    }
    let mut entries: Vec<FileEntry> = Vec::with_capacity(request.nodes.len());
    let mut skipped: Vec<SkippedDto> = Vec::new();
    for node in &request.nodes {
        if let Err(error) = batchhash_types::validate_relative_path(&node.path) {
            skipped.push(SkippedDto {
                path: node.path.clone(),
                reason: error.to_string(),
            });
            continue;
        }
        entries.push(FileEntry::new(
            "saf",
            batchhash_types::RootKind::Saf,
            node.path.clone(),
            // The display path is the tree-relative path: there is no absolute
            // path to show, and inventing one would be a lie the report would
            // then repeat.
            node.path.clone(),
            node.size,
            node.mtime.clone(),
        ));
    }
    let total_bytes: u64 = entries.iter().map(|entry| entry.size).sum();
    Ok(ScanResultDto {
        root: request.tree_uri.clone(),
        entries: entries.iter().map(entry_dto).collect(),
        skipped,
        total_bytes,
        // A walked tree is never a single file: the caller picked a folder.
        single_file: false,
    })
}

/// Request for [hash_fd_entries_request].
///
/// Each entry is addressed by a raw descriptor, an offset and a length. The
/// offset is honoured rather than assumed to be zero, and the descriptor is
/// duped rather than adopted, so the caller keeps ownership of the original.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HashFdEntriesRequest {
    /// Batch root used to label the entries.
    pub root: String,
    /// Entries to hash, each with its own descriptor.
    pub entries: Vec<FdEntryDto>,
    /// Algorithms to compute.
    pub algorithms: Vec<String>,
}

/// One descriptor-addressed entry.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct FdEntryDto {
    /// Root-relative path with forward slashes.
    pub path: String,
    /// Raw file descriptor number, already open for reading.
    pub fd: i32,
    /// Byte offset to start reading at.
    #[serde(default)]
    pub offset: u64,
    /// Number of bytes to read, or null when the provider did not report one.
    ///
    /// A descriptor from the Storage Access Framework reports `statSize` as -1
    /// when the provider cannot tell. Treating that as a length produced a
    /// nonsense byte count and a progress bar that never advanced, so it is
    /// carried as absent and the reader reads to end of file instead.
    #[serde(default)]
    pub length: Option<u64>,
}

/// Hash entries addressed by descriptor.
///
/// This is the Android Storage Access Framework path: every document has its
/// own descriptor, so a single batch-wide [FileIo] cannot describe the batch.
/// Descriptors are looked up through a resolver that only reads a table, never
/// opens one, which keeps every Rayon worker thread free of platform calls.
pub fn hash_fd_entries_request(request: &HashFdEntriesRequest) -> Result<BatchResultDto, ApiError> {
    if request.entries.is_empty() {
        // Same rule as the rename plan: an empty selection is a caller mistake,
        // never a successful no-op.
        return Err(ApiError::invalid("entries must not be empty"));
    }
    let algorithms = parse_algorithms(&request.algorithms)?;

    // The table is keyed by path and read-only for the whole call. It holds raw
    // fd numbers, so it must not outlive the descriptors the caller opened for
    // this batch; the caller closes them once this returns.
    let table: std::collections::HashMap<String, (i32, u64, Option<u64>)> = request
        .entries
        .iter()
        .map(|entry| (entry.path.clone(), (entry.fd, entry.offset, entry.length)))
        .collect();

    let mut entries: Vec<FileEntry> = Vec::with_capacity(request.entries.len());
    let mut skipped: Vec<SkippedDto> = Vec::new();
    for entry in &request.entries {
        if let Err(error) = batchhash_types::validate_relative_path(&entry.path) {
            skipped.push(SkippedDto {
                path: entry.path.clone(),
                reason: error.to_string(),
            });
            continue;
        }
        // Only the length is needed here, as the entry size. The descriptor and
        // offset are read by the resolver straight from the table, so pulling
        // them out here as well would just leave them unused.
        // An unknown length is reported as size 0 in the entry and read to end of
        // file. It is the only honest option: the report has no "size unknown"
        // field on this path, and inventing a number would misstate the file.
        let length = table
            .get(&entry.path)
            .map(|(_, _, length)| length.unwrap_or(0))
            .unwrap_or_else(|| entry.length.unwrap_or(0));
        let file_entry = FileEntry::new(
            "saf",
            batchhash_types::RootKind::Saf,
            entry.path.clone(),
            // The display path is the tree-relative path: there is no absolute
            // path to show, and inventing one would put a lie in the report.
            // The resolver keys on this, so it must equal [path].
            entry.path.clone(),
            length,
            None,
        );
        entries.push(file_entry);
    }

    let options = HashEntryOptions {
        hasher: HashOptions::new(algorithms.clone()),
        // Never consulted: [hash_entries_resolved] asks the resolver for every
        // entry. It still has to name a variant, and Path is the one that reads
        // nothing when used by mistake.
        io: FileIo::Path,
    };
    let cancel = batchhash_hash::CancelToken::new();
    let outcome = batchhash_hash::hash_entries_resolved(
        &entries,
        &options,
        // The resolver reads the table captured above and nothing else: it must
        // not open a descriptor, and must not make a platform call, because it
        // runs on a Rayon worker thread.
        &|entry: &FileEntry| {
            let Some((fd, offset, length)) = table.get(&entry.display_path).copied() else {
                return Err(io::Error::new(
                    io::ErrorKind::NotFound,
                    format!("no descriptor for {}", entry.display_path),
                ));
            };
            // Duped, never adopted: the caller owns the original descriptor and
            // closes it as soon as this call returns.
            Ok(FileIo::Fd {
                fd,
                offset,
                // `None` means read to end of file, which is exactly what an
                // unreported provider size should mean.
                length,
            })
        },
        &cancel,
        &|_event| {},
    );
    let hashed = outcome.entries;
    let hardware: HardwareReport = batchhash_hash::probe_auto().into();
    let mut report = batchhash_core::build_report(
        &request.root,
        batchhash_types::RootKind::Saf,
        batchhash_core::default_case_sensitive(),
        &algorithms,
        hardware,
        &hashed,
    );
    report.generated_at = batchhash_core::now_rfc3339();
    report.sort_entries();
    report
        .validate()
        .map_err(|error| ApiError::new("invalid_report", error.to_string()))?;
    let report_json = export_report(&report, ReportFormat::Json)
        .map_err(|error| ApiError::new("export", error.to_string()))?;
    Ok(BatchResultDto {
        total: report.summary.total,
        ok: report.summary.ok,
        failed: report.summary.failed,
        skipped_count: report.summary.skipped,
        total_bytes: report.summary.total_bytes,
        entries: hashed.iter().map(entry_dto).collect(),
        skipped,
        plan: None,
        plan_summary: None,
        batch_id: None,
        renamed: 0,
        rename_failed: 0,
        cancelled: outcome.cancelled,
        elapsed_ms: u64::try_from(outcome.elapsed_ms).unwrap_or(u64::MAX),
        report_json,
    })
}
/// Suffix configuration for a batch.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SuffixDto {
    /// Algorithm whose digest supplies the token.
    ///
    /// Kept for older clients: when [SuffixDto::algorithms] is absent or empty
    /// this single value is used.
    #[serde(default)]
    pub algorithm: String,
    /// Algorithms written into the suffix, in filename order.
    ///
    /// A list of more than one produces a combined `[a:xx+b:yy]` group, and the
    /// core forces the algorithm prefix there because a group of bare hex
    /// tokens cannot be parsed back.
    #[serde(default)]
    pub algorithms: Vec<String>,
    /// Number of hex characters, from 0 up to the algorithm's digest width.
    #[serde(default = "default_suffix_length")]
    pub length: u8,
    /// "upper" | "lower" (defaults to upper).
    #[serde(default)]
    pub case: Option<String>,
    /// Emit a self-describing "algo:hex" token.
    #[serde(default)]
    pub prefix: bool,
}

fn default_suffix_length() -> u8 {
    5
}

fn default_recursive() -> bool {
    true
}

/// Request for [run_batch_request].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct BatchRequestDto {
    /// Filesystem path of the batch root.
    pub root: String,
    /// Root label written into the report (defaults to the path).
    #[serde(default)]
    pub root_label: Option<String>,
    /// Algorithms to compute, at least one.
    pub algorithms: Vec<String>,
    /// Follow symbolic links.
    #[serde(default)]
    pub follow_links: bool,
    /// Descend into subdirectories (defaults to true, matching a folder scan).
    #[serde(default = "default_recursive")]
    pub recursive: bool,
    /// Root-relative paths to restrict the batch to (empty means no restriction).
    ///
    /// The UI previews a rename plan for a specific set of files, then executes
    /// exactly that set; without this the run would rescan the whole tree and
    /// could rename files the plan never showed.
    #[serde(default)]
    pub restrict_paths: Vec<String>,
    /// Case sensitivity recorded in the report (defaults per platform).
    #[serde(default)]
    pub case_sensitive: Option<bool>,
    /// Prefix format to plan when present.
    #[serde(default)]
    pub suffix: Option<SuffixDto>,
    /// Whether planned renames are executed.
    #[serde(default)]
    pub apply_renames: bool,
    /// SQLite rename log path (required when apply_renames is true).
    #[serde(default)]
    pub log_db: Option<String>,
    /// Allow overwriting existing targets (destructive).
    #[serde(default)]
    pub overwrite: bool,
    /// Replace an existing suffix group instead of skipping the file.
    ///
    /// Must match what the preview used: a plan built with this on and applied
    /// with it off renames a different set of files than the user was shown.
    #[serde(default)]
    pub clear_suffix: bool,
    /// Re-verify each file against this run's digest before renaming it.
    #[serde(default)]
    pub strict: bool,
}

/// One row of the rename plan.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PlanRowDto {
    /// Original root-relative path.
    #[serde(default)]
    pub original_path: String,
    /// Proposed root-relative path.
    #[serde(default)]
    pub proposed_path: String,
    /// Original file name.
    pub original_name: String,
    /// Proposed file name.
    pub proposed_name: String,
    /// ready | conflict | skipped | missing_hash | invalid_name | no_permission | unsupported | error
    pub status: String,
    /// Explanation for non-ready rows.
    pub reason: Option<String>,
}

/// Rename plan summary.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct PlanSummaryDto {
    /// Rows in the plan.
    pub total: u32,
    /// Rows that can be executed.
    pub ready: u32,
    /// Rows blocked by an existing or duplicated target.
    pub conflicts: u32,
    /// Rows skipped because a suffix is already present.
    pub skipped: u32,
    /// Rows without a usable hash.
    pub missing_hash: u32,
    /// Rows with an unusable file name.
    pub invalid_name: u32,
    /// Rows in a non-writable directory.
    pub no_permission: u32,
    /// Rows the platform cannot rename.
    pub unsupported: u32,
    /// Rows that failed for another reason.
    pub errors: u32,
    /// Rows whose file no longer matches its recorded digest.
    ///
    /// Only produced by a strict plan; zero otherwise.
    #[serde(default)]
    pub hash_mismatch: u32,
}

/// Result of a batch run.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct BatchResultDto {
    /// Report summary numbers.
    pub total: u64,
    /// Entries that hashed successfully.
    pub ok: u64,
    /// Entries that failed.
    pub failed: u64,
    /// Entries that were skipped.
    pub skipped_count: u64,
    /// Total bytes in the batch.
    pub total_bytes: u64,
    /// Hashed entries in input order.
    pub entries: Vec<EntryDto>,
    /// Paths the scanner could not represent.
    pub skipped: Vec<SkippedDto>,
    /// Rename plan rows, when suffix writing was requested.
    pub plan: Option<Vec<PlanRowDto>>,
    /// Rename plan summary, when suffix writing was requested.
    pub plan_summary: Option<PlanSummaryDto>,
    /// Rename log batch id when renames were applied.
    pub batch_id: Option<String>,
    /// Renames that succeeded.
    pub renamed: u64,
    /// Renames that failed.
    pub rename_failed: u64,
    /// Whether the run was cancelled.
    pub cancelled: bool,
    /// Duration in milliseconds.
    pub elapsed_ms: u64,
    /// Canonical report JSON, ready for export or diffing.
    pub report_json: String,
}

/// Request for [undo].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct UndoRequestDto {
    /// SQLite rename log path.
    pub db: String,
    /// Batch id; defaults to the newest batch in the log.
    #[serde(default)]
    pub batch_id: Option<String>,
    /// Whether to execute the undo (false returns the plan only).
    #[serde(default)]
    pub apply: bool,
}

/// One undo row.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct UndoRowDto {
    /// Current (renamed) path.
    pub from: String,
    /// Original path.
    pub to: String,
    /// ready | conflict | already_undone
    pub status: String,
    /// Explanation for non-ready rows.
    pub reason: Option<String>,
}

/// Result of [undo].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct UndoResultDto {
    /// Batch that was inspected.
    pub batch_id: String,
    /// Rows of the undo plan.
    pub rows: Vec<UndoRowDto>,
    /// Rows that were actually undone (zero for a dry run). Only rows whose
    /// rename succeeded are counted; skipped and failed rows are not.
    pub undone: u64,
    /// Rows whose reverse rename failed (zero for a dry run).
    #[serde(default)]
    pub failed: u64,
    /// Rows skipped without touching the filesystem (zero for a dry run).
    #[serde(default)]
    pub skipped: u64,
    /// Whether the undo was executed.
    pub applied: bool,
}

/// All registered algorithms in canonical order.
///
/// Returns every registry entry, so the count tracks the single source of truth
/// and the UI never needs a hardcoded algorithm list of its own.
pub fn algorithms() -> Vec<AlgorithmDto> {
    batchhash_types::REGISTRY
        .iter()
        .map(|spec| AlgorithmDto {
            id: spec.stable_id.to_string(),
            display_name: spec.display_name.to_string(),
            hex_len: u32::try_from(spec.hex_len).unwrap_or(u32::MAX),
            digest_len: u32::try_from(spec.digest_len).unwrap_or(u32::MAX),
            cryptographic: spec.cryptographic,
            suffix_usable: spec.suffix_usable,
            category: spec.category.as_str().to_string(),
            suffix_warning: spec.suffix_warning.map(str::to_string),
            default_suffix_algorithm: spec.default_suffix_algorithm,
        })
        .collect()
}

/// Report the hardware capabilities.
pub fn probe(request: &ProbeRequest) -> HardwareDto {
    let policy = if request.forced_soft {
        BackendPolicy::ForcedSoft
    } else {
        BackendPolicy::Auto
    };
    let hardware: HardwareReport = batchhash_hash::probe(policy).into();
    HardwareDto {
        arch: hardware.arch,
        detected_features: hardware.detected_features,
        backend_policy: backend_policy_str(hardware.backend_policy).to_string(),
        blake3_backend_reported: hardware.blake3_backend_reported,
        sha256_backend_reported: hardware.sha256_backend_reported,
        source: hardware.source,
        multithread: u32::try_from(hardware.multithread).unwrap_or(u32::MAX),
    }
}

fn backend_policy_str(policy: BackendPolicy) -> &'static str {
    match policy {
        BackendPolicy::Auto => "auto",
        BackendPolicy::ForcedSoft => "forced-soft",
    }
}

/// Scan a root without hashing anything.
pub fn scan_request(request: &ScanRequest) -> Result<ScanResultDto, ApiError> {
    let options = ScanOptions {
        follow_links: request.follow_links,
        max_depth: request
            .max_depth
            .unwrap_or(batchhash_core::scan::DEFAULT_MAX_DEPTH),
        ..ScanOptions::default()
    };
    let single_file = std::path::Path::new(&request.root).is_file();
    let outcome = scan(std::path::Path::new(&request.root), &options).map_err(|error| {
        ApiError::new(
            match error {
                batchhash_core::scan::ScanError::Root { .. } => "io",
                batchhash_core::scan::ScanError::UnsupportedRoot { .. } => "unsupported",
            },
            error.to_string(),
        )
    })?;
    let total_bytes: u64 = outcome.entries.iter().map(|entry| entry.size).sum();
    Ok(ScanResultDto {
        root: request.root.clone(),
        entries: outcome.entries.iter().map(entry_dto).collect(),
        skipped: outcome
            .skipped
            .iter()
            .map(|skip| SkippedDto {
                path: skip.path.clone(),
                reason: skip.reason.clone(),
            })
            .collect(),
        total_bytes,
        single_file,
    })
}

/// Run the full pipeline (scan, hash, optional suffix write, report, log).
pub fn run_batch_request(request: &BatchRequestDto) -> Result<BatchResultDto, ApiError> {
    let cancel = batchhash_hash::CancelToken::new();
    run_batch_request_with_progress(request, &cancel, &|_progress: ProgressDto| {})
}

/// Validate a batch request without running it.
///
/// An asynchronous job must fail at start rather than on its worker thread, so
/// the caller learns about a bad algorithm or suffix before it has a job id.
pub fn validate_batch_request(request: &BatchRequestDto) -> Result<(), ApiError> {
    parse_algorithms(&request.algorithms)?;
    if let Some(suffix) = &request.suffix {
        parse_suffix(suffix)?;
    }
    if request.apply_renames && request.suffix.is_none() {
        return Err(ApiError::invalid(
            "apply_renames requires a suffix configuration",
        ));
    }
    Ok(())
}

/// Run the full pipeline while forwarding progress samples to [progress].
///
/// [progress] is called from worker threads, so it must be `Sync` and must
/// only store the sample or push it into a channel. Cancellation is honoured at
/// chunk granularity through [cancel].
pub fn run_batch_request_with_progress(
    request: &BatchRequestDto,
    cancel: &batchhash_hash::CancelToken,
    progress: &(dyn Fn(ProgressDto) + Sync),
) -> Result<BatchResultDto, ApiError> {
    let algorithms = parse_algorithms(&request.algorithms)?;
    let suffix = match &request.suffix {
        Some(suffix) => Some(parse_suffix(suffix)?),
        None => None,
    };
    let mut pipeline_request =
        BatchRequest::new(std::path::PathBuf::from(&request.root), algorithms);
    if let Some(label) = &request.root_label {
        pipeline_request.root = label.clone();
    }
    if let Some(case_sensitive) = request.case_sensitive {
        pipeline_request.case_sensitive = case_sensitive;
    }
    pipeline_request.scan = ScanOptions {
        follow_links: request.follow_links,
        recursive: request.recursive,
        ..ScanOptions::default()
    };
    pipeline_request.restrict_paths = request.restrict_paths.clone();
    // Read `is_some` before moving: MultiSuffixFormat is not Copy, and the flag
    // is derived from the same value that is about to be moved into the request.
    let has_suffix = suffix.is_some();
    pipeline_request.suffix = suffix;
    pipeline_request.apply_renames = request.apply_renames && has_suffix;
    pipeline_request.log_db = request.log_db.as_ref().map(std::path::PathBuf::from);
    pipeline_request.overwrite = request.overwrite;
    // Carried through so the applied run matches the previewed plan: the preview
    // honoured both flags, and dropping them here made the same plan rename a
    // different set of files.
    pipeline_request.clear_existing_suffix = request.clear_suffix;
    pipeline_request.verify_before_rename = request.strict;

    let forward = |event: batchhash_core::pipeline::PipelineEvent| {
        if let batchhash_core::pipeline::PipelineEvent::Progress(sample) = event {
            progress(ProgressDto::from_pipeline(&sample));
        }
    };
    let run = run_batch(&pipeline_request, cancel, &forward).map_err(pipeline_api_error)?;

    let report_json = export_report(&run.report, ReportFormat::Json)
        .map_err(|error| ApiError::new("export", error.to_string()))?;
    let mut renamed = 0u64;
    let mut rename_failed = 0u64;
    for result in &run.rename_results {
        match result.status {
            batchhash_rename::planner::RenameResultStatus::Renamed => renamed += 1,
            batchhash_rename::planner::RenameResultStatus::Failed => rename_failed += 1,
        }
    }
    let plan = run.plan.as_ref().map(|plan| {
        plan.rows
            .iter()
            .map(|row| PlanRowDto {
                original_path: row.original_path.clone(),
                proposed_path: proposed_path_for(&row.original_path, &row.proposed_name),
                original_name: row.original_name.clone(),
                proposed_name: row.proposed_name.clone(),
                status: plan_row_status_str(row.status).to_string(),
                reason: row.reason.clone(),
            })
            .collect::<Vec<_>>()
    });
    let plan_summary = run.plan.as_ref().map(|plan| PlanSummaryDto {
        total: u32::try_from(plan.summary.total).unwrap_or(u32::MAX),
        ready: u32::try_from(plan.summary.ready).unwrap_or(u32::MAX),
        conflicts: u32::try_from(plan.summary.conflicts).unwrap_or(u32::MAX),
        skipped: u32::try_from(plan.summary.skipped).unwrap_or(u32::MAX),
        missing_hash: u32::try_from(plan.summary.missing_hash).unwrap_or(u32::MAX),
        invalid_name: u32::try_from(plan.summary.invalid_name).unwrap_or(u32::MAX),
        no_permission: u32::try_from(plan.summary.no_permission).unwrap_or(u32::MAX),
        unsupported: u32::try_from(plan.summary.unsupported).unwrap_or(u32::MAX),
        errors: u32::try_from(plan.summary.errors).unwrap_or(u32::MAX),
        hash_mismatch: u32::try_from(plan.summary.hash_mismatch).unwrap_or(u32::MAX),
    });
    Ok(BatchResultDto {
        total: run.report.summary.total,
        ok: run.report.summary.ok,
        failed: run.report.summary.failed,
        skipped_count: run.report.summary.skipped,
        total_bytes: run.report.summary.total_bytes,
        entries: {
            let mut dtos: Vec<EntryDto> = run.entries.iter().map(entry_dto).collect();
            for dto in dtos.iter_mut() {
                if let Some(report_entry) = run
                    .report
                    .entries
                    .iter()
                    .find(|entry| entry.path == dto.path)
                {
                    dto.suffix_applied = report_entry.suffix_applied.clone();
                    dto.renamed_to = report_entry.renamed_to.clone();
                }
            }
            dtos
        },
        skipped: run
            .skipped_paths
            .iter()
            .map(|skip| SkippedDto {
                path: skip.path.clone(),
                reason: skip.reason.clone(),
            })
            .collect(),
        plan,
        plan_summary,
        batch_id: run.batch_id.clone(),
        renamed,
        rename_failed,
        cancelled: run.cancelled,
        elapsed_ms: run.elapsed_ms,
        report_json,
    })
}

/// Plan and optionally execute an undo for one batch.
pub fn undo(request: &UndoRequestDto) -> Result<UndoResultDto, ApiError> {
    let mut store =
        LogStore::open(&request.db).map_err(|error| ApiError::new("log", error.to_string()))?;
    let batch_id = match &request.batch_id {
        Some(id) => id.clone(),
        None => store
            .list_batches()
            .map_err(|error| ApiError::new("log", error.to_string()))?
            .last()
            .map(|batch| batch.id.clone())
            .ok_or_else(|| ApiError::invalid("the rename log is empty"))?,
    };
    let plan = store
        .plan_undo(&batch_id, &StdRenameFs)
        .map_err(|error| ApiError::new("log", error.to_string()))?;
    let rows: Vec<UndoRowDto> = plan
        .rows
        .iter()
        .map(|row| UndoRowDto {
            from: row.from.clone(),
            to: row.to.clone(),
            status: undo_status_str(row.status).to_string(),
            reason: row.reason.clone(),
        })
        .collect();
    if !request.apply {
        return Ok(UndoResultDto {
            batch_id,
            rows,
            undone: 0,
            failed: 0,
            skipped: 0,
            applied: false,
        });
    }
    let results = apply_undo(&plan, &mut StdFsBackend, &mut store)
        .map_err(|error| ApiError::new("log", error.to_string()))?;
    let mut undone = 0u64;
    let mut failed = 0u64;
    let mut skipped = 0u64;
    for result in &results {
        match result.status {
            UndoResultStatus::Undone => undone += 1,
            UndoResultStatus::Failed => failed += 1,
            UndoResultStatus::Skipped => skipped += 1,
        }
    }
    Ok(UndoResultDto {
        batch_id,
        rows,
        undone,
        failed,
        skipped,
        applied: true,
    })
}

/// Re-export a report JSON document into another format.
///
/// `locale` only affects the human readable formats (Markdown, TXT, Tree); the
/// machine formats keep their English keys because those are a parsing
/// contract. An absent or unknown code falls back to English, so a client that
/// never learned about locales keeps getting byte-identical output to before.
pub fn export(report_json: &str, format: &str, locale: Option<&str>) -> Result<String, ApiError> {
    let report: Report = serde_json::from_str(report_json)
        .map_err(|error| ApiError::new("invalid_report", error.to_string()))?;
    let format = parse_format(format)?;
    let locale = locale
        .and_then(ExportLocale::from_code)
        .unwrap_or(ExportLocale::En);
    export_report_with(&report, format, locale)
        .map_err(|error| ApiError::new("export", error.to_string()))
}

/// Parse a canonical suffix out of a single file name.
pub fn parse_suffix_token(name: &str) -> Option<String> {
    match batchhash_rename::suffix::parse_filename(name) {
        SuffixParseResult::Parsed(parsed) => Some(parsed.token),
        _ => None,
    }
}

/// Join a proposed file name onto the parent directory of an original path.
fn proposed_path_for(original_path: &str, proposed_name: &str) -> String {
    match original_path.rsplit_once('/') {
        Some((parent, _)) => format!("{parent}/{proposed_name}"),
        None => proposed_name.to_string(),
    }
}

/// Map a pipeline failure onto a bridge error kind.
///
/// Each error family keeps its own kind so the UI can tell a malformed request
/// (retry is pointless) from a scan, log, suffix or report failure. "pipeline"
/// stays as the fallback for families without a dedicated kind.
fn pipeline_api_error(error: batchhash_core::pipeline::PipelineError) -> ApiError {
    use batchhash_core::pipeline::PipelineError;

    let kind = match &error {
        PipelineError::InvalidRequest(_) => "invalid_request",
        PipelineError::Scan(_) => "scan",
        PipelineError::Suffix(_) => "suffix",
        PipelineError::Log(_) | PipelineError::LogIo { .. } => "log",
        PipelineError::Report(_) => "report",
    };
    ApiError::new(kind, error.to_string())
}

fn parse_algorithms(ids: &[String]) -> Result<Vec<AlgorithmId>, ApiError> {
    if ids.is_empty() {
        return Err(ApiError::invalid("at least one algorithm is required"));
    }
    let mut algorithms = Vec::with_capacity(ids.len());
    for id in ids {
        let algorithm = AlgorithmId::from_stable_id(id)
            .ok_or_else(|| ApiError::invalid(format!("unknown algorithm '{id}'")))?;
        if !algorithms.contains(&algorithm) {
            algorithms.push(algorithm);
        }
    }
    Ok(algorithms)
}

fn parse_suffix(suffix: &SuffixDto) -> Result<MultiSuffixFormat, ApiError> {
    let case = match suffix.case.as_deref() {
        None | Some("upper") => HexCase::Upper,
        Some("lower") => HexCase::Lower,
        Some(other) => {
            return Err(ApiError::invalid(format!(
                "invalid suffix case '{other}' (upper or lower)"
            )))
        }
    };
    // The list wins when present; the single field is the older shape and must
    // keep working so a client that predates multi-algorithm output is not
    // broken by this change.
    let ids: Vec<String> = if suffix.algorithms.is_empty() {
        vec![suffix.algorithm.clone()]
    } else {
        suffix.algorithms.clone()
    };
    let mut parts = Vec::with_capacity(ids.len());
    for id in &ids {
        let algorithm = AlgorithmId::from_stable_id(id)
            .ok_or_else(|| ApiError::invalid(format!("unknown algorithm '{id}'")))?;
        let part = SuffixFormat {
            length: suffix.length,
            case,
            algorithm,
            // A combined group must be self-describing, so the prefix is forced
            // whenever more than one algorithm is written.
            prefix_enabled: suffix.prefix || ids.len() > 1,
        };
        part.validate()
            .map_err(|error| ApiError::invalid(error.to_string()))?;
        parts.push(part);
    }
    MultiSuffixFormat::new(parts).map_err(|error| ApiError::invalid(error.to_string()))
}

fn parse_format(name: &str) -> Result<ReportFormat, ApiError> {
    ReportFormat::ALL
        .into_iter()
        .find(|format| {
            format.as_str() == name
                || format.extension() == name
                || (*format == ReportFormat::Markdown && name == "md")
        })
        .ok_or_else(|| ApiError::invalid(format!("unknown format '{name}'")))
}

fn entry_dto(entry: &FileEntry) -> EntryDto {
    EntryDto {
        path: entry.relative_path.clone(),
        display_path: entry.display_path.clone(),
        size: entry.size,
        mtime: entry.mtime.clone(),
        status: status_str(entry.status).to_string(),
        error_kind: entry.error_kind.map(error_kind_str).map(str::to_string),
        error_message: entry.error_message.clone(),
        hashes: entry
            .hashes
            .iter()
            .map(|(algorithm, hex)| HashDto {
                algorithm: algorithm.stable_id().to_string(),
                hex: hex.clone(),
            })
            .collect(),
        suffix_applied: None,
        renamed_to: None,
    }
}

fn status_str(status: EntryStatus) -> &'static str {
    match status {
        EntryStatus::Ok => "ok",
        EntryStatus::Failed => "failed",
        EntryStatus::Skipped => "skipped",
    }
}

fn error_kind_str(kind: ErrorKind) -> &'static str {
    kind.as_str()
}

fn plan_row_status_str(status: RenameRowStatus) -> &'static str {
    match status {
        RenameRowStatus::Ready => "ready",
        RenameRowStatus::ConflictTargetExists => "conflict",
        RenameRowStatus::SkippedAlreadySuffixed => "skipped",
        RenameRowStatus::MissingHash => "missing_hash",
        RenameRowStatus::InvalidName => "invalid_name",
        RenameRowStatus::NoPermission => "no_permission",
        RenameRowStatus::Unsupported => "unsupported",
        RenameRowStatus::Error => "error",
        RenameRowStatus::HashMismatch => "hash_mismatch",
        RenameRowStatus::ExistingSuffixMismatch => "suffix_mismatch",
        RenameRowStatus::ExistingSuffixUnverified => "suffix_unverified",
    }
}

fn undo_status_str(status: batchhash_rename::log_store::UndoStatus) -> &'static str {
    match status {
        batchhash_rename::log_store::UndoStatus::Ready => "ready",
        batchhash_rename::log_store::UndoStatus::Conflict => "conflict",
        batchhash_rename::log_store::UndoStatus::AlreadyUndone => "already_undone",
    }
}

// ---------------------------------------------------------------------------
// Real-time UI surface: hash explicit entries, plan renames, import, diff, history
// ---------------------------------------------------------------------------

/// One entry supplied by the UI (already scanned, possibly already hashed).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct EntryInputDto {
    /// Root-relative path with forward slashes.
    pub path: String,
    /// Display path; defaults to root joined with path.
    #[serde(default)]
    pub display_path: Option<String>,
    /// Size in bytes (0 when unknown).
    #[serde(default)]
    pub size: u64,
    /// Modification time as RFC 3339, when known.
    #[serde(default)]
    pub mtime: Option<String>,
    /// Hashes already known for this entry.
    #[serde(default)]
    pub hashes: Vec<HashDto>,
}

/// Request for [hash_entries_request]: hash specific paths under a root.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HashEntriesRequest {
    /// Batch root used to resolve and label the entries.
    pub root: String,
    /// Root-relative paths to hash.
    pub paths: Vec<String>,
    /// Algorithms to compute.
    pub algorithms: Vec<String>,
    /// Follow symbolic links while hashing (path mode only).
    #[serde(default)]
    pub follow_links: bool,
}

/// Request for [hash_text_request]: hash in-memory text in one pass.
///
/// Bytes are carried as base64 so the request stays valid JSON; text the user
/// pasted may contain arbitrary UTF-8 (or invalid sequences after a bad decode),
/// which a JSON string would not round-trip byte for byte.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HashTextRequest {
    /// Base64 encoded payload to hash.
    pub data_base64: String,
    /// Algorithms to compute.
    pub algorithms: Vec<String>,
}

/// One algorithm's digest for a [hash_text_request].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TextHashDto {
    /// Stable algorithm id.
    pub id: String,
    /// Lowercase hex digest.
    pub digest: String,
}

/// Result of [hash_text_request].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HashTextResponse {
    /// Size of the hashed payload in bytes.
    pub size: u64,
    /// One digest per requested algorithm, in canonical registry order.
    pub hashes: Vec<TextHashDto>,
}

/// Hash in-memory bytes without touching the filesystem.
///
/// The text comparison feature needs digests of two pasted strings. Writing them
/// to temporary files first would work but inherits every platform quirk around
/// temp directories, cleanup and permissions; hashing the bytes directly keeps
/// the operation pure and makes it identical on every platform.
pub fn hash_text_request(request: &HashTextRequest) -> Result<HashTextResponse, ApiError> {
    let algorithms = parse_algorithms(&request.algorithms)?;
    let data = decode_base64(&request.data_base64)?;
    let options = batchhash_hash::HashOptions::new(algorithms);
    let mut cursor = std::io::Cursor::new(&data);
    let hashes = batchhash_hash::compute_hashes(&mut cursor, &options)
        .map_err(|error| ApiError::invalid(format!("hashing failed: {error}")))?;
    Ok(HashTextResponse {
        size: data.len() as u64,
        hashes: hashes
            .into_iter()
            .map(|(algorithm, digest)| TextHashDto {
                id: algorithm.stable_id().to_string(),
                digest,
            })
            .collect(),
    })
}

/// Decode standard base64, rejecting anything malformed.
fn decode_base64(encoded: &str) -> Result<Vec<u8>, ApiError> {
    // A tiny decoder keeps the dependency list unchanged: the payloads here are
    // user-pasted text, not large binaries, so a straightforward implementation
    // is fast enough and one less crate to audit.
    let mut table = [255u8; 256];
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    for (index, byte) in ALPHABET.iter().enumerate() {
        table[*byte as usize] = index as u8;
    }
    let bytes: Vec<u8> = encoded
        .bytes()
        .filter(|byte| !byte.is_ascii_whitespace())
        .collect();
    if bytes.len() % 4 != 0 {
        return Err(ApiError::invalid(
            "data_base64 length is not a multiple of 4",
        ));
    }
    let mut out = Vec::with_capacity(bytes.len() / 4 * 3);
    for (chunk_index, chunk) in bytes.chunks(4).enumerate() {
        let last = chunk_index == bytes.len() / 4 - 1;
        let mut values = [0u8; 4];
        let mut padding = 0usize;
        for (position, byte) in chunk.iter().enumerate() {
            if *byte == b'=' {
                if !last || position < 2 {
                    return Err(ApiError::invalid("invalid base64 padding"));
                }
                padding += 1;
                values[position] = 0;
                continue;
            }
            if padding > 0 {
                return Err(ApiError::invalid("invalid base64 padding"));
            }
            let value = table[*byte as usize];
            if value == 255 {
                return Err(ApiError::invalid("invalid base64 character"));
            }
            values[position] = value;
        }
        let triple = ((values[0] as u32) << 18)
            | ((values[1] as u32) << 12)
            | ((values[2] as u32) << 6)
            | (values[3] as u32);
        out.push((triple >> 16) as u8);
        if padding < 2 {
            out.push((triple >> 8) as u8);
        }
        if padding < 1 {
            out.push(triple as u8);
        }
    }
    Ok(out)
}
/// Request for [plan_renames_request]: pure suffix planning over known entries.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PlanRenamesRequest {
    /// Root the entry paths are relative to (defaults to the process directory).
    #[serde(default)]
    pub root: Option<String>,
    /// Entries to plan, with the hash required by the suffix algorithm(s).
    pub entries: Vec<EntryInputDto>,
    /// Algorithm whose digest supplies the suffix token.
    ///
    /// Kept for older clients: when [`PlanRenamesRequest::algorithms`] is absent or
    /// empty this single value is used.
    #[serde(default)]
    pub algorithm: String,
    /// Algorithms written into the suffix, in filename order.
    ///
    /// This is the current field; [`PlanRenamesRequest::algorithm`] is only a
    /// fallback so a client that predates multi-algorithm support still works.
    #[serde(default)]
    pub algorithms: Vec<String>,
    /// Number of hex characters, from 0 up to the algorithm's digest width.
    #[serde(default = "default_suffix_length")]
    pub length: u8,
    /// "upper" | "lower" (defaults to upper).
    #[serde(default)]
    pub case: Option<String>,
    /// Emit a self-describing "algo:hex" token.
    ///
    /// Always on for multi-algorithm plans: a combined group of bare hex tokens
    /// cannot be parsed or verified, so the flag only affects single-algorithm
    /// output.
    #[serde(default)]
    pub prefix: bool,
    /// Allow overwriting existing targets.
    #[serde(default)]
    pub overwrite: bool,
    /// Verify each file against the hash supplied in its entry before renaming.
    ///
    /// Off by default: with `strict` false the planner performs exactly the
    /// planning it always did, with no extra hashing and no `hash_mismatch` rows.
    #[serde(default)]
    pub strict: bool,
    /// Replace an existing parseable suffix instead of skipping the file.
    #[serde(default)]
    pub clear_suffix: bool,
}

/// Result of [plan_renames_request].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RenamePlanDto {
    /// One row per candidate entry.
    pub rows: Vec<PlanRowDto>,
    /// Aggregate counters.
    pub summary: PlanSummaryDto,
}

/// Request for [import_report_request].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ImportReportRequest {
    /// Filesystem path of the report to import.
    pub path: String,
}

/// Request for [diff_reports_request].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiffReportsRequest {
    /// Canonical JSON of the left report.
    pub left_json: String,
    /// Canonical JSON of the right report.
    pub right_json: String,
    /// Case sensitivity of comparison keys (platform default when absent).
    #[serde(default)]
    pub case_sensitive: Option<bool>,
}

/// Request for [diff_directory_request].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiffDirectoryRequest {
    /// Canonical JSON of the stored report.
    pub report_json: String,
    /// Directory scanned in real time.
    pub directory: String,
    /// Case sensitivity of comparison keys (platform default when absent).
    #[serde(default)]
    pub case_sensitive: Option<bool>,
    /// Follow symbolic links while scanning.
    #[serde(default)]
    pub follow_links: bool,
    /// Whether to descend into subdirectories.
    ///
    /// Absent means "this folder only". A report built from explicitly picked
    /// files carries a root that is merely their common parent, so descending
    /// by default would hash an entire tree the user never chose.
    #[serde(default)]
    pub recursive: Option<bool>,
    /// Root-relative paths to hash, instead of every scanned entry.
    ///
    /// This is what keeps the comparison tied to the report: only the files
    /// the report actually lists are read back, so a one-file report never
    /// re-hashes a directory.
    #[serde(default)]
    pub restrict_paths: Vec<String>,
    /// Hard cap on scanned entries; zero uses [DIFF_SCAN_MAX_ENTRIES].
    #[serde(default)]
    pub max_entries: Option<u64>,
}

/// Diff counters.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiffSummaryDto {
    /// Rows in the diff.
    pub total: u64,
    /// Identical on both sides.
    pub unchanged: u64,
    /// Present on both sides with different hashes.
    pub changed: u64,
    /// Only on the right side.
    pub added: u64,
    /// Only on the left side.
    pub removed: u64,
    /// One or both sides are not ok.
    pub unknown: u64,
    /// Basename collision.
    pub ambiguous: u64,
    /// Duplicate comparison key inside one side.
    pub duplicate_key: u64,
    /// Path outside the comparison root.
    pub out_of_root: u64,
    /// Same hash but different size.
    pub corrupt: u64,
    /// Changed between the pre and post hash metadata reads.
    pub unstable: u64,
    /// Whether the right side scan was cancelled.
    pub incomplete: bool,
}

/// One diff row.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiffRowDto {
    /// Comparison key.
    pub path: String,
    /// unchanged | changed | added | removed | unknown | ambiguous | duplicate_key | out_of_root | corrupt | unstable
    pub status: String,
    /// Explanation of the status.
    pub reason: String,
    /// Algorithms that differ.
    pub changed_algorithms: Vec<String>,
    /// Left side entry, when present.
    pub left: Option<EntryDto>,
    /// Right side entry, when present.
    pub right: Option<EntryDto>,
}

/// Result of a diff request.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiffResultDto {
    /// Counters.
    pub summary: DiffSummaryDto,
    /// Rows sorted by comparison key.
    pub rows: Vec<DiffRowDto>,
    /// Canonical diff JSON, ready for export.
    pub diff_json: String,
}

/// Request for [list_batches_request].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ListBatchesRequest {
    /// SQLite rename log path.
    pub db: String,
}

/// One batch of the rename log, as shown in the history page.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct BatchInfoDto {
    /// Batch id.
    pub id: String,
    /// Creation timestamp (RFC 3339).
    pub created_at: String,
    /// Root that was renamed.
    pub root: String,
    /// Algorithms recorded for the batch.
    pub algorithms: Vec<String>,
    /// Batch status string.
    pub status: String,
    /// Rename operations recorded for the batch.
    pub file_count: u64,
    /// Operations currently marked applied.
    pub applied_count: u64,
    /// Operations already undone.
    pub undone_count: u64,
}

fn entry_from_input(input: &EntryInputDto, root: &str) -> FileEntry {
    let display = match &input.display_path {
        Some(display) => display.clone(),
        None => {
            let joined = std::path::Path::new(root).join(&input.path);
            joined.to_string_lossy().into_owned()
        }
    };
    let mut entry = FileEntry::new(
        "root",
        batchhash_types::RootKind::Fs,
        input.path.clone(),
        display,
        input.size,
        input.mtime.clone(),
    );
    for hash in &input.hashes {
        if let Some(algorithm) = AlgorithmId::from_stable_id(&hash.algorithm) {
            entry.hashes.insert(algorithm, hash.hex.clone());
        }
    }
    entry
}

/// Hash an explicit list of root-relative paths.
pub fn hash_entries_request(request: &HashEntriesRequest) -> Result<BatchResultDto, ApiError> {
    let cancel = batchhash_hash::CancelToken::new();
    hash_entries_request_with_progress(request, &cancel, &|_progress: ProgressDto| {})
}

/// Hash explicit root-relative paths while forwarding progress samples.
pub fn hash_entries_request_with_progress(
    request: &HashEntriesRequest,
    cancel: &batchhash_hash::CancelToken,
    progress: &(dyn Fn(ProgressDto) + Sync),
) -> Result<BatchResultDto, ApiError> {
    let algorithms = parse_algorithms(&request.algorithms)?;
    let mut entries = Vec::with_capacity(request.paths.len());
    let mut skipped = Vec::new();
    for path in &request.paths {
        if let Err(error) = batchhash_types::validate_relative_path(path) {
            skipped.push(SkippedDto {
                path: path.clone(),
                reason: error.to_string(),
            });
            continue;
        }
        let display = std::path::Path::new(&request.root).join(path);
        // `metadata` follows a symlink, `symlink_metadata` describes the link.
        // With `follow_links` off the link itself is what the caller asked about,
        // so its own size is the honest answer; following it would hash a target
        // the request never named.
        let metadata = if request.follow_links {
            std::fs::metadata(&display)
        } else {
            std::fs::symlink_metadata(&display)
        };
        let (size, mtime) = match metadata {
            Ok(metadata) => (
                metadata.len(),
                metadata.modified().ok().map(|time| {
                    let converted: chrono::DateTime<chrono::Utc> = time.into();
                    converted.to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
                }),
            ),
            Err(error) => {
                let mut entry = FileEntry::new(
                    "root",
                    batchhash_types::RootKind::Fs,
                    path.clone(),
                    display.to_string_lossy().into_owned(),
                    0,
                    None,
                );
                // A vanished file and a denied one are different problems for
                // the user, and reporting both as NotFound sent them looking for
                // a missing file that was merely unreadable.
                let kind = match error.kind() {
                    std::io::ErrorKind::NotFound => batchhash_types::ErrorKind::NotFound,
                    std::io::ErrorKind::PermissionDenied => {
                        batchhash_types::ErrorKind::PermissionDenied
                    }
                    _ => batchhash_types::ErrorKind::IoError,
                };
                entry.fail(kind, format!("cannot stat the entry: {error}"));
                entries.push(entry);
                continue;
            }
        };
        entries.push(FileEntry::new(
            "root",
            batchhash_types::RootKind::Fs,
            path.clone(),
            display.to_string_lossy().into_owned(),
            size,
            mtime,
        ));
    }

    let options = HashEntryOptions {
        hasher: HashOptions::new(algorithms.clone()),
        io: FileIo::Path,
    };
    let forward = |event: batchhash_hash::BatchEvent| {
        if let batchhash_hash::BatchEvent::Progress(snapshot) = event {
            progress(ProgressDto::from_scheduler(&snapshot));
        }
    };
    let outcome = batchhash_hash::hash_entries(&entries, &options, cancel, &forward);
    let hashed = outcome.entries;
    let hardware: HardwareReport = batchhash_hash::probe_auto().into();
    let mut report = batchhash_core::build_report(
        &request.root,
        batchhash_types::RootKind::Fs,
        batchhash_core::default_case_sensitive(),
        &algorithms,
        hardware,
        &hashed,
    );
    report.generated_at = batchhash_core::now_rfc3339();
    report.sort_entries();
    report
        .validate()
        .map_err(|error| ApiError::new("invalid_report", error.to_string()))?;
    let report_json = export_report(&report, ReportFormat::Json)
        .map_err(|error| ApiError::new("export", error.to_string()))?;
    Ok(BatchResultDto {
        total: report.summary.total,
        ok: report.summary.ok,
        failed: report.summary.failed,
        skipped_count: report.summary.skipped,
        total_bytes: report.summary.total_bytes,
        entries: hashed.iter().map(entry_dto).collect(),
        skipped,
        plan: None,
        plan_summary: None,
        batch_id: None,
        renamed: 0,
        rename_failed: 0,
        cancelled: outcome.cancelled,
        elapsed_ms: u64::try_from(outcome.elapsed_ms).unwrap_or(u64::MAX),
        report_json,
    })
}

/// Plan suffix renames from entries that already carry their hashes.
///
/// Algorithms come from `algorithms` and fall back to the single `algorithm`
/// field, so a client built before multi-algorithm support keeps working. With
/// `strict` set, every candidate file is verified against the hash its entry
/// carries; a mismatch yields a `hash_mismatch` row and is never planned for
/// renaming.
pub fn plan_renames_request(request: &PlanRenamesRequest) -> Result<RenamePlanDto, ApiError> {
    let algorithms = request_algorithms(request)?;
    // One DTO for the whole group: the algorithm list is what drives a combined
    // suffix, so building it here keeps the prefix rule in exactly one place.
    let format = parse_suffix(&SuffixDto {
        algorithm: String::new(),
        algorithms: algorithms
            .iter()
            .map(|algorithm| algorithm.stable_id().to_string())
            .collect(),
        length: request.length,
        case: request.case.clone(),
        prefix: request.prefix,
    })?;
    let root = request.root.clone().unwrap_or_else(|| ".".to_string());
    let entries: Vec<FileEntry> = request
        .entries
        .iter()
        .map(|entry| entry_from_input(entry, &root))
        .collect();
    let verify_hashes = if request.strict {
        expected_hashes(&entries, &algorithms)
    } else {
        Vec::new()
    };
    let options = batchhash_rename::planner::RenamePlanOptions {
        format,
        overwrite: request.overwrite,
        verify_hashes,
        clear_existing_suffix: request.clear_suffix,
        ..batchhash_rename::planner::RenamePlanOptions::default()
    };
    // With strict off this is the probe-free entry point, so planning performs no
    // hashing and therefore no additional I/O.
    let plan = batchhash_rename::planner::plan_renames_with_probe(
        &entries,
        &options,
        &batchhash_rename::planner::StdRenameFs,
        &VerifiedEntryProbe { entries: &entries },
    );
    Ok(RenamePlanDto {
        rows: plan
            .rows
            .iter()
            .map(|row| {
                let original_path = request
                    .entries
                    .get(row.entry_index)
                    .map(|entry| entry.path.clone())
                    .unwrap_or_else(|| row.original_name.clone());
                PlanRowDto {
                    original_path: original_path.clone(),
                    proposed_path: proposed_path_for(&original_path, &row.proposed_name),
                    original_name: row.original_name.clone(),
                    proposed_name: row.proposed_name.clone(),
                    status: plan_row_status_str(row.status).to_string(),
                    reason: row.reason.clone(),
                }
            })
            .collect(),
        summary: PlanSummaryDto {
            total: u32::try_from(plan.summary.total).unwrap_or(u32::MAX),
            ready: u32::try_from(plan.summary.ready).unwrap_or(u32::MAX),
            conflicts: u32::try_from(plan.summary.conflicts).unwrap_or(u32::MAX),
            skipped: u32::try_from(plan.summary.skipped).unwrap_or(u32::MAX),
            missing_hash: u32::try_from(plan.summary.missing_hash).unwrap_or(u32::MAX),
            invalid_name: u32::try_from(plan.summary.invalid_name).unwrap_or(u32::MAX),
            no_permission: u32::try_from(plan.summary.no_permission).unwrap_or(u32::MAX),
            unsupported: u32::try_from(plan.summary.unsupported).unwrap_or(u32::MAX),
            errors: u32::try_from(plan.summary.errors).unwrap_or(u32::MAX),
            hash_mismatch: u32::try_from(plan.summary.hash_mismatch).unwrap_or(u32::MAX),
        },
    })
}

/// Algorithms requested by a plan, preferring the list over the legacy field.
///
/// The single `algorithm` field is validated even when the list is present, so a
/// client that sends both cannot have an invalid legacy value silently ignored.
fn request_algorithms(request: &PlanRenamesRequest) -> Result<Vec<AlgorithmId>, ApiError> {
    let mut requested: Vec<AlgorithmId> = Vec::new();
    for id in &request.algorithms {
        let algorithm = AlgorithmId::from_stable_id(id)
            .ok_or_else(|| ApiError::invalid(format!("unknown algorithm '{id}'")))?;
        if !requested.contains(&algorithm) {
            requested.push(algorithm);
        }
    }
    if requested.is_empty() {
        if request.algorithm.trim().is_empty() {
            return Err(ApiError::invalid(
                "at least one algorithm is required (algorithms or algorithm)",
            ));
        }
        let algorithm = AlgorithmId::from_stable_id(&request.algorithm).ok_or_else(|| {
            ApiError::invalid(format!("unknown algorithm '{}'", request.algorithm))
        })?;
        requested.push(algorithm);
    }
    Ok(requested)
}

/// Recorded digests for every entry, used when a plan is strict.
///
/// The digest a caller sends with an entry is the historical record it wants
/// verified; the probe re-reads the file and compares, so a file edited after it
/// was hashed is caught before any rename.
fn expected_hashes(entries: &[FileEntry], algorithms: &[AlgorithmId]) -> Vec<ExpectedHash> {
    let mut expected = Vec::new();
    for entry in entries {
        for algorithm in algorithms {
            if let Some(hex) = entry.hashes.get(algorithm) {
                expected.push(ExpectedHash::new(
                    entry.display_path.clone(),
                    *algorithm,
                    hex.clone(),
                ));
            }
        }
    }
    expected
}

/// [`HashProbe`] that re-reads each file and hashes the requested algorithms.
///
/// It is only constructed when a plan is strict, and it keeps one digest per
/// (path, algorithm) pair so a two-algorithm plan hashes each file once per
/// algorithm instead of once per suffix part.
struct VerifiedEntryProbe<'a> {
    entries: &'a [FileEntry],
}

impl batchhash_rename::planner::HashProbe for VerifiedEntryProbe<'_> {
    fn current_hash(&self, path: &std::path::Path, algorithm: AlgorithmId) -> Option<String> {
        let display = path.to_string_lossy();
        let entry = self
            .entries
            .iter()
            .find(|entry| entry.display_path == display)?;
        hash_file(&entry.display_path, entry, algorithm)
    }
}

/// Compute one digest of one file on disk.
///
/// Returns [`None`] when the file cannot be read, which the planner reports as a
/// mismatch: under a strict policy an unverifiable file must not be renamed.
fn hash_file(path: &str, entry: &FileEntry, algorithm: AlgorithmId) -> Option<String> {
    let options = HashOptions::new(vec![algorithm]);
    let options = HashEntryOptions {
        hasher: options,
        io: FileIo::Path,
    };
    let entries = std::slice::from_ref(entry);
    let outcome = batchhash_hash::hash_entries(
        entries,
        &options,
        &batchhash_hash::CancelToken::new(),
        &|_event| {},
    );
    let hashed = outcome.entries.first()?;
    let digest = hashed.hashes.get(&algorithm)?;
    if hashed.status.is_ok() {
        Some(digest.clone())
    } else {
        let _ = path;
        None
    }
}

/// Import a report file and return its canonical JSON.
///
/// The size limit is enforced twice: from the file metadata before anything is
/// read (so an oversized report never gets buffered into memory), and again on
/// the bytes actually read, because the file can grow between the stat and the
/// read.
pub fn import_report_request(request: &ImportReportRequest) -> Result<String, ApiError> {
    let maximum = batchhash_types::MAX_IMPORT_BYTES;
    let reported = std::fs::metadata(&request.path)
        .map_err(|error| ApiError::new("io", format!("cannot read the report: {error}")))?
        .len();
    check_import_size(reported, maximum)?;
    let bytes = std::fs::read(&request.path)
        .map_err(|error| ApiError::new("io", format!("cannot read the report: {error}")))?;
    let actual = u64::try_from(bytes.len()).unwrap_or(u64::MAX);
    check_import_size(actual, maximum)?;
    let name = std::path::Path::new(&request.path)
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_default();
    let format = detect_report_format(&name, &bytes)
        .ok_or_else(|| ApiError::new("io", "cannot detect the report format"))?;
    let report = import_report(&bytes, format)
        .map_err(|error| ApiError::new("invalid_report", error.to_string()))?;
    export_report(&report, ReportFormat::Json)
        .map_err(|error| ApiError::new("export", error.to_string()))
}

/// Reject a report payload that exceeds the import byte cap.
fn check_import_size(size: u64, maximum: u64) -> Result<(), ApiError> {
    if size > maximum {
        return Err(ApiError::new(
            "too_large",
            format!("the report is {size} bytes, over the {maximum} byte import limit"),
        ));
    }
    Ok(())
}

fn diff_dto(diff: &batchhash_types::DiffReport) -> DiffResultDto {
    let summary = DiffSummaryDto {
        total: diff.summary.total,
        unchanged: diff.summary.unchanged,
        changed: diff.summary.changed,
        added: diff.summary.added,
        removed: diff.summary.removed,
        unknown: diff.summary.unknown,
        ambiguous: diff.summary.ambiguous,
        duplicate_key: diff.summary.duplicate_key,
        out_of_root: diff.summary.out_of_root,
        corrupt: diff.summary.corrupt,
        unstable: diff.summary.unstable,
        incomplete: diff.summary.incomplete,
    };
    let rows = diff
        .rows
        .iter()
        .map(|row| DiffRowDto {
            path: row.key.clone(),
            status: row.status.as_str().to_string(),
            reason: row.reason.clone(),
            changed_algorithms: row
                .changed_algorithms
                .iter()
                .map(|algorithm| algorithm.stable_id().to_string())
                .collect(),
            left: row.left.as_ref().map(entry_dto_diff),
            right: row.right.as_ref().map(entry_dto_diff),
        })
        .collect();
    let diff_json = batchhash_report::format::export_diff(diff, ReportFormat::Json)
        .unwrap_or_else(|_| "{}".to_string());
    DiffResultDto {
        summary,
        rows,
        diff_json,
    }
}

fn entry_dto_diff(entry: &batchhash_types::DiffEntry) -> EntryDto {
    EntryDto {
        path: entry.path.clone(),
        display_path: entry.path.clone(),
        size: entry.size,
        mtime: entry.mtime.clone(),
        status: status_str(entry.status).to_string(),
        error_kind: entry.error_kind.map(|kind| kind.as_str().to_string()),
        error_message: entry.error_message.clone(),
        hashes: entry
            .hashes
            .iter()
            .map(|(algorithm, hex)| HashDto {
                algorithm: algorithm.stable_id().to_string(),
                hex: hex.clone(),
            })
            .collect(),
        suffix_applied: None,
        renamed_to: None,
    }
}

fn diff_options(case_sensitive: Option<bool>) -> batchhash_report::diff::DiffOptions {
    let case_sensitive = case_sensitive.unwrap_or_else(batchhash_core::default_case_sensitive);
    batchhash_report::diff::DiffOptions::new()
        .with_case_sensitive(case_sensitive)
        .with_generated_at(batchhash_core::now_rfc3339())
}

fn parse_report_json(json: &str) -> Result<Report, ApiError> {
    serde_json::from_str(json).map_err(|error| ApiError::new("invalid_report", error.to_string()))
}

/// Compare two stored reports.
pub fn diff_reports_request(request: &DiffReportsRequest) -> Result<DiffResultDto, ApiError> {
    let left = parse_report_json(&request.left_json)?;
    let right = parse_report_json(&request.right_json)?;
    let diff =
        batchhash_report::diff::diff_reports(&left, &right, &diff_options(request.case_sensitive))
            .map_err(|error| ApiError::new("diff", error.to_string()))?;
    Ok(diff_dto(&diff))
}

/// Compare a stored report against a live directory scan.
pub fn diff_directory_request(request: &DiffDirectoryRequest) -> Result<DiffResultDto, ApiError> {
    let cancel = batchhash_hash::CancelToken::new();
    diff_directory_request_with_progress(request, &cancel, &|_progress: ProgressDto| {})
}

/// Compare a stored report against a live directory while forwarding progress.
///
/// The scan and the re-hash of the directory are both long-running, which is
/// why this exists: a blocking FFI call froze the UI on large inputs.
pub fn diff_directory_request_with_progress(
    request: &DiffDirectoryRequest,
    cancel: &batchhash_hash::CancelToken,
    progress: &(dyn Fn(ProgressDto) + Sync),
) -> Result<DiffResultDto, ApiError> {
    let report = parse_report_json(&request.report_json)?;
    progress(ProgressDto::stage("scanning", 0, 0, 0.0));
    // A report built from explicitly picked files has a root that is only
    // their shared parent. Descending the tree and hashing everything under it
    // would read far more than the user asked for, so the default is "this
    // folder only" and restrict_paths narrows it further.
    let recursive = request.recursive.unwrap_or(false);
    let scan_options = ScanOptions {
        follow_links: request.follow_links,
        recursive,
        ..ScanOptions::default()
    };
    let scanned = scan(std::path::Path::new(&request.directory), &scan_options)
        .map_err(|error| ApiError::new("io", error.to_string()))?;
    let max_entries = request.max_entries.unwrap_or(DIFF_SCAN_MAX_ENTRIES);
    if max_entries > 0 && scanned.entries.len() as u64 > max_entries {
        return Err(ApiError::new(
            "too_large",
            format!(
                "the directory holds {} entries, above the {max_entries} limit",
                scanned.entries.len()
            ),
        ));
    }
    let restrict: std::collections::BTreeSet<&str> =
        request.restrict_paths.iter().map(String::as_str).collect();
    let targets: Vec<batchhash_types::FileEntry> = if restrict.is_empty() {
        scanned.entries.clone()
    } else {
        scanned
            .entries
            .iter()
            .filter(|entry| restrict.contains(entry.relative_path.as_str()))
            .cloned()
            .collect()
    };
    let bytes_total: u64 = targets.iter().map(|entry| entry.size).sum();
    let max_bytes = DIFF_SCAN_MAX_BYTES;
    if max_bytes > 0 && bytes_total > max_bytes {
        return Err(ApiError::new(
            "too_large",
            format!("the selection holds {bytes_total} bytes, above the {max_bytes} limit"),
        ));
    }
    let scanned_total = scanned.entries.len();
    progress(ProgressDto::stage(
        "scanning",
        scanned_total as u64,
        scanned_total as u64,
        100.0,
    ));
    let options = HashEntryOptions {
        hasher: HashOptions::new(report.algorithms.clone()),
        io: FileIo::Path,
    };
    let forward = |event: batchhash_hash::BatchEvent| {
        if let batchhash_hash::BatchEvent::Progress(snapshot) = event {
            progress(ProgressDto::from_scheduler(&snapshot));
        }
    };
    let outcome = batchhash_hash::hash_entries(&targets, &options, cancel, &forward);
    progress(ProgressDto::stage(
        "comparing",
        0,
        outcome.entries.len() as u64,
        0.0,
    ));
    let mut diff_options = diff_options(request.case_sensitive);
    diff_options.right_kind = batchhash_types::DiffSourceKind::RealtimeDirectory;
    diff_options.left_label = "report".to_string();
    diff_options.right_label = request.directory.clone();
    let right_source = batchhash_types::DiffSource {
        kind: batchhash_types::DiffSourceKind::RealtimeDirectory,
        label: request.directory.clone(),
        generated_at: None,
        scan_time: Some(batchhash_core::now_rfc3339()),
    };
    let diff = batchhash_report::diff::diff_report_vs_entries(
        &report,
        &outcome.entries,
        right_source,
        &diff_options,
    )
    .map_err(|error| ApiError::new("diff", error.to_string()))?;
    Ok(diff_dto(&diff))
}

/// List the batches stored in a rename log, newest first.
pub fn list_batches_request(request: &ListBatchesRequest) -> Result<Vec<BatchInfoDto>, ApiError> {
    let store =
        LogStore::open(&request.db).map_err(|error| ApiError::new("log", error.to_string()))?;
    let batches = store
        .list_batches()
        .map_err(|error| ApiError::new("log", error.to_string()))?;
    let mut out = Vec::with_capacity(batches.len());
    for batch in batches {
        let operations = store
            .operations_for_batch(&batch.id)
            .map_err(|error| ApiError::new("log", error.to_string()))?;
        let applied = operations
            .iter()
            .filter(|operation| operation.state == OperationState::Applied)
            .count();
        let undone = operations
            .iter()
            .filter(|operation| operation.state == OperationState::Undone)
            .count();
        out.push(BatchInfoDto {
            id: batch.id,
            created_at: batch.created_at,
            root: batch.root,
            algorithms: batch
                .algorithms
                .iter()
                .map(|algorithm| algorithm.stable_id().to_string())
                .collect(),
            status: batch.status,
            file_count: u64::try_from(operations.len()).unwrap_or(u64::MAX),
            applied_count: u64::try_from(applied).unwrap_or(u64::MAX),
            undone_count: u64::try_from(undone).unwrap_or(u64::MAX),
        });
    }
    Ok(out)
}

/// Request for [export_rename_log_request]: dump a rename log as portable JSON.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ExportRenameLogRequest {
    /// SQLite rename log path.
    pub db: String,
    /// Restrict the export to one batch id; every batch when absent.
    #[serde(default)]
    pub batch_id: Option<String>,
}

/// Result of [export_rename_log_request].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ExportRenameLogDto {
    /// Portable archive document, pretty-printed JSON.
    ///
    /// The field is named `json` because that is what the UI reads; it is the
    /// document to write to a file or hand to [import_rename_log_request].
    pub json: String,
    /// Number of batches in the document.
    pub batches: u64,
    /// Number of operations in the document.
    pub operations: u64,
}

/// Request for [import_rename_log_request]: restore a rename log from JSON.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ImportRenameLogRequest {
    /// SQLite rename log path to import into (created when missing).
    pub db: String,
    /// Archive document previously produced by [export_rename_log_request].
    pub json: String,
}

/// Result of [import_rename_log_request].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct ImportRenameLogDto {
    /// Batches written to the log.
    pub batches: u64,
    /// Operations written to the log.
    pub operations: u64,
    /// Batches skipped because the log already contained that batch id.
    ///
    /// A non-zero value means the import was a no-op for those batches: the same
    /// document was imported before, or the log already had newer local state.
    pub skipped: u64,
}

/// Export a rename log as a portable JSON archive.
///
/// Nothing is written to the filesystem here: the caller receives the document and
/// decides where it goes. Importing it back never renames files either; restoring
/// filenames stays an explicit undo.
pub fn export_rename_log_request(
    request: &ExportRenameLogRequest,
) -> Result<ExportRenameLogDto, ApiError> {
    let store =
        LogStore::open(&request.db).map_err(|error| ApiError::new("log", error.to_string()))?;
    let archive = store
        .export_archive(request.batch_id.as_deref())
        .map_err(|error| ApiError::new("log", error.to_string()))?;
    let json = serde_json::to_string_pretty(&archive)
        .map_err(|error| ApiError::new("log", format!("cannot serialize archive: {error}")))?;
    Ok(ExportRenameLogDto {
        json,
        batches: u64::try_from(archive.batches.len()).unwrap_or(u64::MAX),
        operations: u64::try_from(archive.operation_count()).unwrap_or(u64::MAX),
    })
}

/// Import a portable JSON archive into a rename log.
///
/// Idempotent per batch id: a batch already present is skipped, so importing the
/// same document twice cannot duplicate records. Only the log is written — no file
/// is renamed or moved.
pub fn import_rename_log_request(
    request: &ImportRenameLogRequest,
) -> Result<ImportRenameLogDto, ApiError> {
    let mut store =
        LogStore::open(&request.db).map_err(|error| ApiError::new("log", error.to_string()))?;
    let summary = store
        .import_archive_json(&request.json)
        .map_err(|error| ApiError::new("log", error.to_string()))?;
    Ok(ImportRenameLogDto {
        batches: summary.batches,
        operations: summary.operations,
        skipped: summary.skipped,
    })
}

/// One rename that already happened outside the core.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RecordedRenameDto {
    /// Root-relative path before the rename.
    pub original_path: String,
    /// Root-relative path after the rename.
    pub new_path: String,
    /// Algorithm whose digest supplied the suffix.
    pub algorithm: String,
    /// Full lowercase hex digest, for later verification.
    pub full_hash: String,
    /// The suffix token written, without brackets.
    pub suffix: String,
}

/// Record a batch that was performed by a platform backend.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RecordPlatformBatchRequest {
    /// Log database to write into.
    pub db: String,
    /// Batch root, used as the display label.
    pub root: String,
    /// Renames that succeeded.
    pub renames: Vec<RecordedRenameDto>,
    /// Algorithms the batch was planned with.
    #[serde(default)]
    pub algorithms: Vec<String>,
    /// Suffix length in hex characters.
    pub suffix_length: u8,
    /// "upper" | "lower".
    #[serde(default)]
    pub suffix_case: Option<String>,
}

/// Result of [record_platform_batch_request].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RecordPlatformBatchDto {
    /// Batch id assigned by the log.
    pub batch_id: String,
    /// Operations written.
    pub operations: u64,
}

/// Record renames performed by a platform backend into the rename log.
///
/// The Android Storage Access Framework renames through the document provider,
/// not through `std::fs`, so the pipeline never sees those renames and cannot
/// log them itself. This is the entry point for that case: the caller reports
/// what the provider did, and the rows are written with the same schema, so
/// history, export and undo treat them like any other batch.
///
/// The root is stored as a display label only. Containment is deliberately not
/// checked: a `content://` tree URI is not a path, so `starts_with` would
/// reject every record. Per-record safety checks still run, because those hold
/// regardless of the root form.
pub fn record_platform_batch_request(
    request: &RecordPlatformBatchRequest,
) -> Result<RecordPlatformBatchDto, ApiError> {
    if request.renames.is_empty() {
        return Err(ApiError::invalid("renames must not be empty"));
    }
    let algorithms = if request.algorithms.is_empty() {
        request
            .renames
            .iter()
            .map(|rename| rename.algorithm.clone())
            .collect::<Vec<String>>()
    } else {
        request.algorithms.clone()
    };
    let mut parsed_algorithms = Vec::with_capacity(algorithms.len());
    for id in &algorithms {
        let algorithm = AlgorithmId::from_stable_id(id)
            .ok_or_else(|| ApiError::invalid(format!("unknown algorithm '{id}'")))?;
        if !parsed_algorithms.contains(&algorithm) {
            parsed_algorithms.push(algorithm);
        }
    }
    let suffix_algorithm = request
        .renames
        .first()
        .and_then(|rename| AlgorithmId::from_stable_id(&rename.algorithm))
        .ok_or_else(|| ApiError::invalid("the first rename names no known algorithm"))?;
    let suffix_case = match request.suffix_case.as_deref() {
        None | Some("upper") => HexCase::Upper,
        Some("lower") => HexCase::Lower,
        Some(other) => {
            return Err(ApiError::invalid(format!(
                "invalid suffix case '{other}' (upper or lower)"
            )))
        }
    };

    let mut store =
        LogStore::open(&request.db).map_err(|error| ApiError::new("log", error.to_string()))?;
    // Built through the crate constructor so the id format and timestamp match
    // every other batch, rather than being minted here.
    let format = SuffixFormat {
        length: request.suffix_length,
        case: suffix_case,
        algorithm: suffix_algorithm,
        prefix_enabled: true,
    };
    let mut batch = BatchRecord::new(
        request.root.clone(),
        // The platform backend here is always the Storage Access Framework: it is
        // the only caller. Recorded rather than guessed so a future reader can
        // tell these rows from filesystem renames.
        batchhash_types::RootKind::Saf,
        parsed_algorithms,
        format,
    );
    // The run already finished, so the batch is completed, not active.
    batch.status = "completed".to_string();
    let batch_id = batch.id.clone();
    let created_at = batch.created_at.clone();
    store
        .create_batch(&batch)
        .map_err(|error| ApiError::new("log", error.to_string()))?;

    let mut written: u64 = 0;
    for rename in &request.renames {
        // The same safety rules every record obeys: no NUL, no empty path, no
        // climbing out of the directory, no crossing into another one.
        batchhash_rename::log_store::validate_rename_path_safety(
            &rename.original_path,
            &rename.new_path,
        )
        .map_err(|error| ApiError::new("log", error.to_string()))?;
        let algorithm = AlgorithmId::from_stable_id(&rename.algorithm).ok_or_else(|| {
            ApiError::invalid(format!("unknown algorithm '{}'", rename.algorithm))
        })?;
        let operation_id = store
            .insert_operation(&RenameOperation {
                id: 0,
                batch_id: batch_id.clone(),
                original_path: rename.original_path.clone(),
                new_path: rename.new_path.clone(),
                algorithm,
                full_hash: rename.full_hash.clone(),
                suffix: rename.suffix.clone(),
                op_type: "rename".to_string(),
                result: None,
                error_kind: None,
                created_at: created_at.clone(),
                undone_at: None,
                state: OperationState::Pending,
            })
            .map_err(|error| ApiError::new("log", error.to_string()))?;
        // Recorded as applied, not pending: the provider already did it.
        store
            .record_result(operation_id, "ok", None, OperationState::Applied)
            .map_err(|error| ApiError::new("log", error.to_string()))?;
        written += 1;
    }
    Ok(RecordPlatformBatchDto {
        batch_id,
        operations: written,
    })
}

/// Delete one batch and its operations from the log.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeleteBatchRequest {
    /// Log database holding the batch.
    pub db: String,
    /// Batch to delete.
    pub batch_id: String,
}

/// Result of [delete_batch_request].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeleteBatchDto {
    /// Whether a batch was removed.
    pub deleted: bool,
    /// Operations removed with it.
    pub operations: u64,
}

/// Remove one batch from the log.
///
/// Only the record is removed; the files are not touched, and a batch that was
/// applied cannot be undone afterwards because the row holding the original name
/// is gone. Callers are expected to confirm before calling this.
pub fn delete_batch_request(request: &DeleteBatchRequest) -> Result<DeleteBatchDto, ApiError> {
    let mut store =
        LogStore::open(&request.db).map_err(|error| ApiError::new("log", error.to_string()))?;
    let operations = store
        .operations_for_batch(&request.batch_id)
        .map_err(|error| ApiError::new("log", error.to_string()))?;
    let count = u64::try_from(operations.len()).unwrap_or(u64::MAX);
    let deleted = store
        .delete_batch(&request.batch_id)
        .map_err(|error| ApiError::new("log", error.to_string()))?;
    Ok(DeleteBatchDto {
        deleted,
        operations: if deleted { count } else { 0 },
    })
}

/// Mark every applied operation of a batch as undone.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MarkBatchUndoneRequest {
    /// Log database holding the batch.
    pub db: String,
    /// Batch to mark.
    pub batch_id: String,
}

/// Result of [mark_batch_undone_request].
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MarkBatchUndoneDto {
    /// Operations moved to the undone state.
    pub operations: u64,
}

/// Record that a batch has been reversed outside the core.
///
/// The Android Storage Access Framework undoes through its provider, so the
/// core never performs those renames and cannot update the rows itself. Without
/// this the log would keep claiming the files still carry the suffix.
pub fn mark_batch_undone_request(
    request: &MarkBatchUndoneRequest,
) -> Result<MarkBatchUndoneDto, ApiError> {
    let mut store =
        LogStore::open(&request.db).map_err(|error| ApiError::new("log", error.to_string()))?;
    let operations = store
        .operations_for_batch(&request.batch_id)
        .map_err(|error| ApiError::new("log", error.to_string()))?;
    let mut marked: u64 = 0;
    for operation in &operations {
        if operation.state != OperationState::Applied {
            continue;
        }
        store
            .record_result(operation.id, "undone", None, OperationState::Undone)
            .map_err(|error| ApiError::new("log", error.to_string()))?;
        marked += 1;
    }
    Ok(MarkBatchUndoneDto { operations: marked })
}

/// Request for [build_report_request]: canonical report JSON from entries.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct BuildReportRequest {
    /// Batch root label.
    pub root: String,
    /// Algorithms declared by the report.
    pub algorithms: Vec<String>,
    /// Entries with their hashes.
    #[serde(default)]
    pub entries: Vec<EntryInputDto>,
    /// Case sensitivity recorded in the report.
    #[serde(default)]
    pub case_sensitive: Option<bool>,
    /// Injected timestamp (defaults to now).
    #[serde(default)]
    pub generated_at: Option<String>,
}

/// Build canonical report JSON from entries the UI already holds.
pub fn build_report_request(request: &BuildReportRequest) -> Result<String, ApiError> {
    let algorithms = parse_algorithms(&request.algorithms)?;
    let entries: Vec<FileEntry> = request
        .entries
        .iter()
        .map(|entry| entry_from_input(entry, &request.root))
        .collect();
    let hardware: HardwareReport = batchhash_hash::probe_auto().into();
    let mut report = batchhash_core::build_report(
        &request.root,
        batchhash_types::RootKind::Fs,
        request
            .case_sensitive
            .unwrap_or_else(batchhash_core::default_case_sensitive),
        &algorithms,
        hardware,
        &entries,
    );
    report.generated_at = request
        .generated_at
        .clone()
        .unwrap_or_else(batchhash_core::now_rfc3339);
    report.sort_entries();
    report
        .validate()
        .map_err(|error| ApiError::new("invalid_report", error.to_string()))?;
    export_report(&report, ReportFormat::Json)
        .map_err(|error| ApiError::new("export", error.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn write(path: &std::path::Path, contents: &[u8]) {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).expect("create parent");
        }
        fs::write(path, contents).expect("write fixture");
    }

    fn batch_request(root: &std::path::Path, algorithms: Vec<&str>) -> BatchRequestDto {
        BatchRequestDto {
            root: root.to_string_lossy().into_owned(),
            root_label: None,
            algorithms: algorithms.into_iter().map(str::to_string).collect(),
            follow_links: false,
            // Same defaults a JSON caller gets: a whole-tree scan and no
            // restriction. Tests that narrow the run set these explicitly.
            recursive: default_recursive(),
            restrict_paths: Vec::new(),
            case_sensitive: None,
            suffix: None,
            apply_renames: false,
            log_db: None,
            overwrite: false,
            clear_suffix: false,
            strict: false,
        }
    }

    fn suffix_request(root: &std::path::Path, log_db: Option<&std::path::Path>) -> BatchRequestDto {
        let mut request = batch_request(root, vec!["md5"]);
        request.suffix = Some(SuffixDto {
            algorithm: "md5".to_string(),
            algorithms: Vec::new(),
            length: 8,
            case: None,
            prefix: false,
        });
        request.apply_renames = true;
        request.log_db = log_db.map(|path| path.to_string_lossy().into_owned());
        request
    }

    #[test]
    fn pipeline_error_kinds_are_distinct() {
        assert_eq!(
            pipeline_api_error(batchhash_core::pipeline::PipelineError::InvalidRequest(
                "bad request".to_string()
            ))
            .kind,
            "invalid_request"
        );
        assert_eq!(
            pipeline_api_error(batchhash_core::pipeline::PipelineError::LogIo {
                path: "dir".to_string(),
                message: "denied".to_string(),
            })
            .kind,
            "log"
        );
    }

    #[test]
    fn missing_log_db_is_an_invalid_request_not_a_pipeline_error() {
        let temp = tempfile::tempdir().expect("tempdir");
        write(&temp.path().join("movie.mkv"), b"movie");

        // Applying suffixes without a log path is an internally inconsistent
        // request, so the UI must be able to tell it apart from a pipeline bug.
        let error = run_batch_request(&suffix_request(temp.path(), None)).expect_err("must fail");
        assert_eq!(error.kind, "invalid_request");
        assert!(
            error.message.contains("rename log path"),
            "{}",
            error.message
        );

        // The same request without apply_renames is a valid dry run.
        let mut dry_run = suffix_request(temp.path(), None);
        dry_run.apply_renames = false;
        let run = run_batch_request(&dry_run).expect("dry run");
        assert_eq!(run.renamed, 0);
    }

    #[test]
    fn missing_root_keeps_the_scan_kind() {
        let temp = tempfile::tempdir().expect("tempdir");
        let missing = temp.path().join("does-not-exist");
        let error =
            run_batch_request(&batch_request(&missing, vec!["md5"])).expect_err("must fail");
        assert_eq!(error.kind, "scan");
    }

    #[test]
    fn undo_counts_only_undone_rows() {
        let temp = tempfile::tempdir().expect("tempdir");
        let file = temp.path().join("movie.mkv");
        write(&file, b"movie");
        let db = temp.path().join("log/rename.db");

        let run = run_batch_request(&suffix_request(temp.path(), Some(&db))).expect("run");
        assert_eq!(run.renamed, 1);
        let batch_id = run.batch_id.clone().expect("batch id");

        let planned = undo(&UndoRequestDto {
            db: db.to_string_lossy().into_owned(),
            batch_id: Some(batch_id.clone()),
            apply: false,
        })
        .expect("undo plan");
        assert_eq!(planned.undone, 0);
        assert_eq!(planned.failed, 0);
        assert_eq!(planned.skipped, 0);
        assert!(!planned.applied);

        let applied = undo(&UndoRequestDto {
            db: db.to_string_lossy().into_owned(),
            batch_id: Some(batch_id.clone()),
            apply: true,
        })
        .expect("undo apply");
        assert_eq!(applied.undone, 1);
        assert_eq!(applied.failed, 0);
        assert_eq!(applied.skipped, 0);
        assert!(file.exists(), "undo restores the original name");

        // Repeating the undo skips the row instead of counting it as undone.
        let repeated = undo(&UndoRequestDto {
            db: db.to_string_lossy().into_owned(),
            batch_id: Some(batch_id),
            apply: true,
        })
        .expect("second undo");
        assert_eq!(repeated.undone, 0);
        assert_eq!(repeated.failed, 0);
        assert_eq!(repeated.skipped, 1);
    }

    #[test]
    fn import_rejects_an_oversized_report_before_reading_it() {
        let temp = tempfile::tempdir().expect("tempdir");
        let path = temp.path().join("huge.json");
        // Only the length matters: the guard fires on metadata, before any byte
        // of the file is read into memory.
        let file = fs::File::create(&path).expect("create fixture");
        file.set_len(batchhash_types::MAX_IMPORT_BYTES + 1)
            .expect("size the fixture");
        drop(file);

        let error = import_report_request(&ImportReportRequest {
            path: path.to_string_lossy().into_owned(),
        })
        .expect_err("oversized report must be rejected");
        assert_eq!(error.kind, "too_large");
        assert!(error.message.contains("import limit"), "{}", error.message);
    }

    #[test]
    fn import_byte_cap_is_inclusive() {
        let maximum = batchhash_types::MAX_IMPORT_BYTES;
        assert!(check_import_size(0, maximum).is_ok());
        assert!(check_import_size(maximum, maximum).is_ok());
        let error = check_import_size(maximum + 1, maximum).expect_err("one byte over");
        assert_eq!(error.kind, "too_large");
    }

    #[test]
    fn import_accepts_a_small_report_and_returns_canonical_json() {
        let temp = tempfile::tempdir().expect("tempdir");
        write(&temp.path().join("a.txt"), b"alpha");
        let run = run_batch_request(&batch_request(temp.path(), vec!["md5"])).expect("run");
        let report_path = temp.path().join("report.json");
        write(&report_path, run.report_json.as_bytes());

        let imported = import_report_request(&ImportReportRequest {
            path: report_path.to_string_lossy().into_owned(),
        })
        .expect("import");
        assert!(imported.contains("schema_version"), "{imported}");
    }
}

#[cfg(test)]
mod hash_text_tests {
    use super::*;

    fn b64(data: &[u8]) -> String {
        const ALPHABET: &[u8; 64] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut out = String::new();
        for chunk in data.chunks(3) {
            let b0 = chunk[0] as u32;
            let b1 = *chunk.get(1).unwrap_or(&0) as u32;
            let b2 = *chunk.get(2).unwrap_or(&0) as u32;
            let triple = (b0 << 16) | (b1 << 8) | b2;
            out.push(ALPHABET[(triple >> 18) as usize & 63] as char);
            out.push(ALPHABET[(triple >> 12) as usize & 63] as char);
            out.push(if chunk.len() > 1 {
                ALPHABET[(triple >> 6) as usize & 63] as char
            } else {
                '='
            });
            out.push(if chunk.len() > 2 {
                ALPHABET[triple as usize & 63] as char
            } else {
                '='
            });
        }
        out
    }

    #[test]
    fn base64_decoder_round_trips_every_length() {
        // Covers all three padding cases plus longer runs.
        for length in 0..=32usize {
            let data: Vec<u8> = (0..length).map(|i| (i * 37 + 11) as u8).collect();
            let decoded = decode_base64(&b64(&data)).expect("decode");
            assert_eq!(decoded, data, "length {length}");
        }
    }

    #[test]
    fn base64_decoder_rejects_malformed_input() {
        assert!(decode_base64("abc").is_err(), "length not multiple of 4");
        assert!(decode_base64("ab!d").is_err(), "bad character");
        assert!(decode_base64("=abc").is_err(), "padding first");
        assert!(decode_base64("ab=c").is_err(), "padding mid-quad");
    }

    #[test]
    fn hashing_text_matches_hashing_the_same_bytes_from_a_reader() {
        let payload = b"batchhash text compare";
        let request = HashTextRequest {
            data_base64: b64(payload),
            algorithms: vec!["sha256".to_string(), "blake3".to_string()],
        };
        let response = hash_text_request(&request).expect("hash text");
        assert_eq!(response.size, payload.len() as u64);
        assert_eq!(response.hashes.len(), 2);
        let expected = batchhash_hash::hash_reader(
            &mut std::io::Cursor::new(payload.to_vec()),
            &[AlgorithmId::Sha256, AlgorithmId::Blake3],
        )
        .expect("reference hash");
        for entry in &response.hashes {
            let algorithm = AlgorithmId::from_stable_id(&entry.id).expect("known id");
            assert_eq!(entry.digest, expected[&algorithm], "{}", entry.id);
        }
    }

    #[test]
    fn empty_text_hashes_to_the_empty_digest() {
        let request = HashTextRequest {
            data_base64: String::new(),
            algorithms: vec!["sha256".to_string()],
        };
        let response = hash_text_request(&request).expect("hash empty");
        assert_eq!(response.size, 0);
        assert_eq!(
            response.hashes[0].digest,
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
    }
}
