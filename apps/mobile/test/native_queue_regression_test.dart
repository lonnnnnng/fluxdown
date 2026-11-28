import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'support/native_queue_regressions.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  if (nativeLibrary.isEmpty) {
    test(
      'native regression requires a compiled FFI library',
      () {},
      skip: 'requires FLUXDOWN_FFI_TEST_LIBRARY',
    );
    return;
  }
  nativeQueueRegressions();
}
