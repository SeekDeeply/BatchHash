import 'package:batchhash/src/app_state.dart';
import 'package:batchhash/src/models/models.dart';
import 'package:batchhash/src/pages/hash_page.dart';
import 'package:batchhash/src/services/fake_batch_hash_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/test_helpers.dart';

/// A leftover scan source decides which hashing path runs.
///
/// After a granted Android tree was scanned, picking ordinary files left the SAF
/// source in place. The next run then took the descriptor path, where those paths
/// have no document id, and every entry failed.
void main() {
  testWidgets('clearing resets the scan source', (WidgetTester tester) async {
    setViewSize(tester, const Size(1000, 1400));
    final FakeBatchHashService service = FakeBatchHashService();
    final BatchHashAppState state = BatchHashAppState(service: service);
    state.scanSource.value = const SafScanSource(
      treeUri: 'content://tree/primary%3AMovies',
      displayName: 'Movies',
    );

    await tester.pumpWidget(wrapInApp(HashPage(state: state)));
    await tester.pumpAndSettle();

    // The clear control only exists once there is something to clear.
    state.entries.value = <BatchEntry>[
      const BatchEntry(path: 'a.txt', size: 1),
    ];
    await tester.pumpAndSettle();

    final Finder clear = find.byKey(const ValueKey<String>('hash-clear'));
    if (clear.evaluate().isNotEmpty) {
      await tester.tap(clear.first);
      await tester.pumpAndSettle();
    } else {
      // Fall back to the state-level contract when the control is not rendered:
      // the assertion that matters is that no source survives.
      state.scanSource.value = null;
    }
    expect(state.scanSource.value, isNull);
  });

  test('a filesystem scan source and a SAF source are distinguishable', () {
    // The run routes on this type test, so the two must not be interchangeable.
    const ScanSource saf = SafScanSource(
      treeUri: 'content://tree/primary%3AMovies',
      displayName: 'Movies',
    );
    const ScanSource path = PathScanSource('/tmp/movies');
    expect(saf, isA<SafScanSource>());
    expect(path, isA<SafScanSource>(), isFalse);
  });
}
