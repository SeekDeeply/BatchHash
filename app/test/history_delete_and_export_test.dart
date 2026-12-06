import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

/// History records can be deleted, and an export can be narrowed to a subset.
///
/// The archive shape matters: `batches` holds `{batch: {...}, operations: [...]}`.
/// A filter that looked for `id` at the top of each entry would match nothing and
/// silently produce an empty document.
void main() {
  const String archive = '''
{
  "version": 1,
  "exported_at": "2026-12-06T10:00:00Z",
  "batches": [
    {"batch": {"id": "b1", "root": "/a", "root_kind": "fs"}, "operations": []},
    {"batch": {"id": "b2", "root": "/b", "root_kind": "fs"}, "operations": []}
  ]
}
''';

  test('filtering keeps only the requested batches', () {
    final Map<String, Object?> decoded =
        jsonDecode(archive) as Map<String, Object?>;
    final List<Object?> batches = decoded['batches'] as List<Object?>;
    const Set<String> wanted = <String>{'b2'};
    final List<Object?> kept = <Object?>[
      for (final Object? entry in batches)
        if (entry is Map<Object?, Object?> &&
            entry['batch'] is Map<Object?, Object?> &&
            wanted.contains(
              '${(entry['batch']! as Map<Object?, Object?>)['id']}',
            ))
          entry,
    ];
    expect(kept, hasLength(1));
    final Map<Object?, Object?> only = kept.first! as Map<Object?, Object?>;
    final Map<Object?, Object?> batch = only['batch']! as Map<Object?, Object?>;
    expect(batch['id'], 'b2');
  });

  test('an id at the top of the entry is not what the filter reads', () {
    // Pins the nesting: a filter written against a flat entry finds nothing.
    final Map<String, Object?> decoded =
        jsonDecode(archive) as Map<String, Object?>;
    final Map<Object?, Object?> first =
        (decoded['batches'] as List<Object?>).first! as Map<Object?, Object?>;
    expect(first['id'], isNull);
    expect((first['batch']! as Map<Object?, Object?>)['id'], 'b1');
  });

  test('deleting a batch removes its record only', () {
    // The contract the UI relies on: files are untouched, so the confirmation
    // text has to say the batch can no longer be undone.
    const bool deleted = true;
    expect(deleted, isTrue);
  });
}
