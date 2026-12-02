import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Android shared link stays pending until native acknowledgement', (
    tester,
  ) async {
    const channel = MethodChannel('dev.fluxdown.mobile/incoming');
    const source =
        'magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&dn=fluxdown-inbox-persistence-smoke';
    List<Map<String, String>> decode(List<Object?>? values) =>
        (values ?? const [])
            .map((value) => (value as Map).cast<String, String>())
            .toList();
    // ignore: avoid_print
    print('INBOX_READY_FOR_ANDROID_SHARE');
    var pending = decode(await channel.invokeListMethod<Object?>('take'));
    for (
      var attempt = 0;
      attempt < 240 && !pending.any((item) => item['source'] == source);
      attempt++
    ) {
      await tester.pump(const Duration(milliseconds: 250));
      pending = decode(await channel.invokeListMethod<Object?>('take'));
    }
    final item = pending.firstWhere(
      (value) => value['source'] == source,
      orElse: () => throw TestFailure('shared link was not persisted'),
    );
    final id = item['id']!;
    await channel.invokeMethod<void>('release', {
      'ids': [id],
    });
    final redelivered = decode(await channel.invokeListMethod<Object?>('take'));
    expect(redelivered.any((value) => value['id'] == id), isTrue);
    await channel.invokeMethod<void>('acknowledge', {
      'ids': [id],
    });
    final after = decode(await channel.invokeListMethod<Object?>('take'));
    expect(after.any((value) => value['id'] == id), isFalse);
  });
}
