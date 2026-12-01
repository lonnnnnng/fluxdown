import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/ffi/fluxdown_ffi.dart';
import 'support/edit_schedule_probe.dart';

const library = String.fromEnvironment('FLUXDOWN_FFI_TEST_LIBRARY');
void main() {
  test(
    'edited scheduled download preserves identity and manual pause',
    () => verifyEditedScheduledDownload(
      FluxDownCoreFfi.open(libraryPath: library),
    ),
    skip: library.isEmpty ? 'requires current host FFI' : false,
  );
}
