import 'package:batchhash/src/models/models.dart';
import 'package:batchhash/src/services/rust_batch_hash_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// The SAF rename plan is built in Dart, not in Rust.
///
/// A granted tree has no POSIX paths, so the core's write probe answers "no
/// permission" for every row even when the provider would accept the rename.
/// These tests pin the rules the Dart planner applies instead.
BatchEntry entry(String path, {Map<String, String>? hashes, EntryStatus status = EntryStatus.ok}) {
  return BatchEntry(
    path: path,
    size: 1024,
    hashes: hashes ?? const <String, String>{},
    status: status,
  );
}

void main() {
  test('a hashed entry becomes a ready row with a prefixed token', () {
    final RenamePlanModel plan = buildSafRenamePlan(
      entries: <BatchEntry>[
        entry('a.mkv', hashes: <String, String>{'blake3': 'ABCDEF0123456789'}),
      ],
      documentIds: <String, String>{'a.mkv': 'doc-1'},
      algorithms: <String>['blake3'],
      length: 6,
      uppercase: true,
      clearSuffix: false,
      strict: true,
    );
    expect(plan.rows.single.status, RenameRowStatus.ready);
    expect(plan.rows.single.targetPath, 'a[ABCDEF].mkv');
  });

  test('two algorithms produce one joined group with algorithm labels', () {
    final RenamePlanModel plan = buildSafRenamePlan(
      entries: <BatchEntry>[
        entry('b.zip', hashes: <String, String>{
          'blake3': 'ABCDEF0123',
          'sha256': '1234567890',
        }),
      ],
      documentIds: <String, String>{'b.zip': 'doc-2'},
      algorithms: <String>['blake3', 'sha256'],
      length: 4,
      uppercase: false,
      clearSuffix: false,
      strict: true,
    );
    // Bare hex tokens cannot be parsed back, so each carries its algorithm.
    expect(plan.rows.single.targetPath, 'b[blake3-abcd+sha256-1234].zip');
  });

  test('an entry without a document id is unsupported, not ready', () {
    final RenamePlanModel plan = buildSafRenamePlan(
      entries: <BatchEntry>[
        entry('c.txt', hashes: <String, String>{'blake3': 'ABCDEF'}),
      ],
      documentIds: const <String, String>{},
      algorithms: <String>['blake3'],
      length: 6,
      uppercase: true,
      clearSuffix: false,
      strict: true,
    );
    expect(plan.rows.single.status, RenameRowStatus.unsupported);
  });

  test('a missing digest is reported as missingHash', () {
    final RenamePlanModel plan = buildSafRenamePlan(
      entries: <BatchEntry>[entry('d.txt', hashes: const <String, String>{})],
      documentIds: <String, String>{'d.txt': 'doc-4'},
      algorithms: <String>['blake3'],
      length: 6,
      uppercase: true,
      clearSuffix: false,
      strict: true,
    );
    expect(plan.rows.single.status, RenameRowStatus.missingHash);
  });

  test('same directory, same name is a conflict', () {
    // Same stem, same digest, same directory: without the check both rows would
    // be ready and the second rename would fail on the device after the first
    // had already succeeded.
    final RenamePlanModel plan = buildSafRenamePlan(
      entries: <BatchEntry>[
        entry('same.txt', hashes: <String, String>{'blake3': 'ABCDEF'}),
        entry('same.txt', hashes: <String, String>{'blake3': 'ABCDEF'}),
      ],
      documentIds: <String, String>{
        'same.txt': 'doc-5a',
      },
      algorithms: <String>['blake3'],
      length: 6,
      uppercase: true,
      clearSuffix: false,
      strict: true,
    );
    expect(plan.rows.first.status, RenameRowStatus.ready);
    expect(plan.rows.last.status, RenameRowStatus.conflict);
  });

  test('the same name in different directories does not conflict', () {
    final RenamePlanModel plan = buildSafRenamePlan(
      entries: <BatchEntry>[
        entry('dir1/same.txt', hashes: <String, String>{'blake3': 'ABCDEF'}),
        entry('dir2/same.txt', hashes: <String, String>{'blake3': 'ABCDEF'}),
      ],
      documentIds: <String, String>{
        'dir1/same.txt': 'doc-5a',
        'dir2/same.txt': 'doc-5b',
      },
      algorithms: <String>['blake3'],
      length: 6,
      uppercase: true,
      clearSuffix: false,
      strict: true,
    );
    // Different parents, so both are fine. Treating them as a conflict blocked a
    // rename the provider accepts.
    expect(
      plan.rows.every(
        (RenamePlanRowModel row) => row.status == RenameRowStatus.ready,
      ),
      isTrue,
    );
  });

  test('a failed entry is skipped rather than renamed', () {
    final RenamePlanModel plan = buildSafRenamePlan(
      entries: <BatchEntry>[
        entry('e.txt', status: EntryStatus.failed),
      ],
      documentIds: <String, String>{'e.txt': 'doc-6'},
      algorithms: <String>['blake3'],
      length: 6,
      uppercase: true,
      clearSuffix: false,
      strict: true,
    );
    expect(plan.rows.single.status, RenameRowStatus.skipped);
  });

  test('clearSuffix drops an existing bracketed group', () {
    final RenamePlanModel plan = buildSafRenamePlan(
      entries: <BatchEntry>[
        entry('f[old].txt', hashes: <String, String>{'blake3': 'ABCDEF'}),
      ],
      documentIds: <String, String>{'f[old].txt': 'doc-7'},
      algorithms: <String>['blake3'],
      length: 6,
      uppercase: true,
      clearSuffix: true,
      strict: true,
    );
    // The extension survives: clearing the old group must not turn `f.txt` into
    // a file with no type.
    expect(plan.rows.single.targetPath, 'f[ABCDEF].txt');
  });
}
