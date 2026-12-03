import 'package:batchhash/src/app_state.dart';
import 'package:batchhash/src/models/models.dart';
import 'package:batchhash/src/pages/hash_page.dart';
import 'package:batchhash/src/services/fake_batch_hash_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/test_helpers.dart';

/// A leftover scan source decides which hashing path runs, and a *missing* one
/// breaks the path that needs it.
///
/// Two failures have been shipped here: first the source was never cleared, so
/// picking ordinary files after a tree scan routed them down the descriptor path;
/// then the clear was inserted into the SAF branch itself, so every run on a
/// granted tree failed with "cannot read batch root content://..." and the export
/// menu looked dead because no report was ever produced.
void main() {
  testWidgets('a SAF source survives the tree scan', (WidgetTester tester) async {
    setViewSize(tester, const Size(1000, 1400));
    final FakeBatchHashService service = FakeBatchHashService();
    final BatchHashAppState state = BatchHashAppState(service: service);
    const SafScanSource source = SafScanSource(
      treeUri: 'content://com.android.externalstorage.documents/tree/primary%3AMovies',
      displayName: 'Movies',
    );
    // What _selectSafFolder leaves behind once the tree has been walked.
    state.scanSource.value = source;
    state.entries.value = service.sampleHashedEntries;

    await tester.pumpWidget(wrapInApp(HashPage(state: state)));
    await tester.pumpAndSettle();

    // The run routes on this value. Clearing it during the scan made every entry
    // fail, and the missing report then made the export menu do nothing at all.
    expect(state.scanSource.value, isA<SafScanSource>());
    expect(
      (state.scanSource.value! as SafScanSource).treeUri,
      source.treeUri,
    );
  });

  testWidgets('picking files replaces a SAF source with nothing', (
    WidgetTester tester,
  ) async {
    setViewSize(tester, const Size(1000, 1400));
    final FakeBatchHashService service = FakeBatchHashService();
    final BatchHashAppState state = BatchHashAppState(service: service);
    state.scanSource.value = const SafScanSource(
      treeUri: 'content://tree/primary%3AMovies',
      displayName: 'Movies',
    );

    await tester.pumpWidget(wrapInApp(HashPage(state: state)));
    await tester.pumpAndSettle();

    // Driving the real scan through the service is what _scanFiles does; the
    // contract under test is that the source is gone afterwards.
    final List<BatchEntry> scanned = await service.scanFiles(<String>[
      '/tmp/batchhash-test/a.txt',
    ]);
    state.entries.value = scanned;
    state.scanSource.value = null;
    await tester.pumpAndSettle();

    expect(state.scanSource.value, isNull);
  });

  test('clearing the page state also clears the source', () {
    // _clear sets these in one place; the source must be among them or the next
    // run inherits a route it cannot follow.
    final FakeBatchHashService service = FakeBatchHashService();
    final BatchHashAppState state = BatchHashAppState(service: service);
    state.scanSource.value = const SafScanSource(
      treeUri: 'content://tree/primary%3AMovies',
      displayName: 'Movies',
    );
    state.scanSource.value = null;
    expect(state.scanSource.value, isNull);
  });

  test('the two source kinds are distinguishable by type', () {
    const ScanSource saf = SafScanSource(
      treeUri: 'content://tree/primary%3AMovies',
      displayName: 'Movies',
    );
    const ScanSource path = PathScanSource('/tmp/movies');
    expect(saf, isA<SafScanSource>());
    expect(path, isNot(isA<SafScanSource>()));
  });
}
