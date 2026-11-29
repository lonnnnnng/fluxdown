import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/torrent_progress.dart';

void main() {
  const files = [
    TorrentFileEntry(
      index: 3,
      path: 'a',
      name: 'a',
      size: 100,
      isStreamable: false,
    ),
    TorrentFileEntry(
      index: 7,
      path: 'b',
      name: 'b',
      size: 10,
      isStreamable: false,
    ),
  ];
  test(
    'file progress uses engine indexes and keeps unavailable data unknown',
    () {
      expect(torrentRuntimeFileBytes(files, null), [null, null]);
      expect(
        torrentRuntimeFileBytes(files, {
          'runtime': false,
          'files': [
            {'index': 3, 'progress_bytes': 100},
          ],
        }),
        [null, null],
      );
      expect(
        torrentRuntimeFileBytes(files, {
          'runtime': true,
          'files': [
            {'index': 7, 'progress_bytes': 12},
            {'index': 3, 'progress_bytes': 42},
          ],
        }),
        [42, 10],
      );
      expect(
        torrentRuntimeFileBytes(files, {
          'runtime': true,
          'files': [
            {'index': 7, 'progress_bytes': null},
          ],
        }),
        [null, null],
      );
    },
  );
}
