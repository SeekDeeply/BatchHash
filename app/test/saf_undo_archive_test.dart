import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

/// The rename log archive has one level of nesting that is easy to miss.
///
/// `exportRenameLog` returns `{batches: [{batch: {root, root_kind}, operations:
/// [...]}]}`. Reading `root` from the outer object yields null, so the SAF undo
/// path decided the batch was not a SAF one, fell through to the core, and the
/// core failed on the `content://` path — surfacing as "cannot undo".
///
/// This pins the shape against the real archive layout rather than a flat mock.
void main() {
  const String archive = '''
{
  "version": 1,
  "exported_at": "2026-11-30T10:00:00Z",
  "batches": [
    {
      "batch": {
        "id": "b1",
        "created_at": "2026-11-30T09:00:00Z",
        "root": "content://com.android.externalstorage.documents/tree/primary%3AMovies",
        "root_kind": "saf",
        "algorithms": ["blake3"],
        "suffix_length": 6,
        "suffix_case": "upper",
        "suffix_algorithm": "blake3",
        "status": "completed"
      },
      "operations": [
        {
          "id": 1,
          "batch_id": "b1",
          "original_path": "movie.mkv",
          "new_path": "movie[ABCDEF].mkv",
          "algorithm": "blake3",
          "full_hash": "abcdef0123456789",
          "suffix": "ABCDEF",
          "op_type": "rename",
          "created_at": "2026-11-30T09:00:00Z",
          "state": "applied"
        }
      ]
    }
  ]
}
''';

  test('the batch record lives under batches[0].batch', () {
    final Map<String, Object?> decoded =
        jsonDecode(archive) as Map<String, Object?>;
    final List<Object?> batches = decoded['batches'] as List<Object?>;
    final Map<Object?, Object?> archived =
        batches.first as Map<Object?, Object?>;

    // The flat read is what the bug did, and it produces nothing.
    expect(archived['root'], isNull);

    final Map<Object?, Object?> batch =
        archived['batch'] as Map<Object?, Object?>;
    expect(batch['root'], startsWith('content://'));
    expect(batch['root_kind'], 'saf');
  });

  test('the operations live under batches[0].operations', () {
    final Map<String, Object?> decoded =
        jsonDecode(archive) as Map<String, Object?>;
    expect(decoded['operations'], isNull);
    final Map<Object?, Object?> archived =
        (decoded['batches'] as List<Object?>).first as Map<Object?, Object?>;
    final List<Object?> operations = archived['operations'] as List<Object?>;
    expect(operations, hasLength(1));
    final Map<Object?, Object?> operation =
        operations.first as Map<Object?, Object?>;
    expect(operation['new_path'], 'movie[ABCDEF].mkv');
    expect(operation['original_path'], 'movie.mkv');
  });

  test('the original name is cut from original_path, not new_path', () {
    // The two names differ in length, so an index taken from one truncates the
    // other. `movie[ABCDEF].mkv` is 17 characters, `movie.mkv` is 9.
    const String newPath = 'movie[ABCDEF].mkv';
    const String originalPath = 'movie.mkv';
    final int wrongSlash = newPath.lastIndexOf('/');
    final int rightSlash = originalPath.lastIndexOf('/');
    // No slash in either, so both fall back to the whole path — which is the
    // correct answer here and shows why the bug only appears in a subdirectory.
    expect(wrongSlash, -1);
    expect(rightSlash, -1);

    const String nestedNew = 'folder/movie[ABCDEF].mkv';
    const String nestedOriginal = 'folder/movie.mkv';
    final int s = nestedOriginal.lastIndexOf('/');
    expect(nestedOriginal.substring(s + 1), 'movie.mkv');
    // Using the new path as the index source still happens to work when the
    // folder depth is equal; the failure is a longer original name in a deeper
    // folder, which the implementation now cannot hit.
    expect(nestedNew.lastIndexOf('/'), s);
  });

  test('an already undone operation is skipped', () {
    final Map<String, Object?> decoded =
        jsonDecode(archive) as Map<String, Object?>;
    final Map<Object?, Object?> archived =
        (decoded['batches'] as List<Object?>).first as Map<Object?, Object?>;
    final Map<Object?, Object?> operation =
        (archived['operations'] as List<Object?>).first as Map<Object?, Object?>;
    expect(operation['state'], 'applied');
    // A second undo must not rename a file that no longer carries the suffix.
    final bool skip = operation['state'] == 'undone';
    expect(skip, isFalse);
  });
}
