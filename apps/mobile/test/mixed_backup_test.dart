import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/backup_codec.dart';
import 'package:fluxdown_mobile/src/download_controller.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/ffi/fluxdown_ffi.dart';
import 'package:fluxdown_mobile/src/output_file_lock.dart';
import 'package:fluxdown_mobile/src/rust_queue_backend.dart';
import 'package:fluxdown_mobile/src/task_store.dart';

const library = String.fromEnvironment('FLUXDOWN_FFI_TEST_LIBRARY');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('mobile writes wait for the native-compatible output lock', () async {
    final root = await Directory.systemTemp.createTemp('queue-lock-');
    final store = TaskStore(baseDirectory: root);
    await store.save([]);
    final queue = await store.queueFile;
    final lock = await OutputFileLock.acquire(File('${queue.path}.lock'));
    var saved = false;
    final pending = store
        .save([
          DownloadTask.create(
            source: 'https://example.test/a',
            outputFolder: root.path,
          ),
        ])
        .then((_) => saved = true);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(saved, isFalse);
    await lock.close();
    await pending.timeout(const Duration(seconds: 2));
    expect((await store.load()).length, 1);
    await root.delete(recursive: true);
  });
  test(
    'mixed restore commits native and mobile together and reloads both',
    () async {
      final root = await Directory.systemTemp.createTemp('mixed-backup-');
      final core = FluxDownCoreFfi.open(libraryPath: library);
      final backend = RustQueueBackend(
        core: core,
        storePath: '${root.path}/native.json',
      );
      final store = TaskStore(baseDirectory: root);
      final controller = DownloadController(store: store, rustBackend: backend);
      await controller.load();
      final native = DownloadTask.create(
        source: 'https://example.test/native',
        outputFolder: root.path,
      );
      final mobile = DownloadTask.create(
        source: 'ed2k://|file|sample.bin|4|01234567890123456789012345678901|/',
        outputFolder: root.path,
      );
      final document = {
        'format': 'fluxdown-mobile',
        'version': 1,
        'mobileTasks': [native.toJson(), mobile.toJson()],
      };
      expect(await controller.restoreBackup(document, null), 2);
      expect(controller.tasks.map((task) => task.id).toSet(), {
        native.id,
        mobile.id,
      });
      expect(core.queueList(backend.storePath).single.id, native.id);
      expect((await store.load()).single.id, mobile.id);
      expect(await controller.restoreBackup(document, null), 0);
      backend.closeWorker();
      await root.delete(recursive: true);
    },
    skip: library.isEmpty ? 'requires current host FFI' : false,
  );
  test(
    'background task preparation rejects duplicate and unsafe names',
    () async {
      final task = DownloadTask.create(
        source: 'https://example.test/a',
        outputFolder: Directory.systemTemp.path,
      );
      await expectLater(
        prepareRestoreTasks([task.toJson(), task.toJson()]),
        throwsFormatException,
      );
      final bad = task.toJson()..['fileName'] = '../outside';
      await expectLater(prepareRestoreTasks([bad]), throwsFormatException);
      expect((await prepareRestoreTasks([task.toJson()])).single.id, task.id);
    },
  );
}
