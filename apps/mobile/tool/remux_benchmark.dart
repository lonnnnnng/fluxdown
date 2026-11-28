import 'dart:io';
import 'package:fluxdown_mobile/src/hls_ts_remuxer.dart';

Future<void> main(List<String> args) async {
  if (args.length != 2) throw ArgumentError('source.ts output.mp4');
  final watch = Stopwatch()..start();
  final bytes = await remuxTsFileToFragmentedMp4(
    sourceTs: File(args[0]),
    outputMp4: File(args[1]),
  );
  stdout.writeln(
    'input=${await File(args[0]).length()} output=$bytes '
    'elapsed_ms=${watch.elapsedMilliseconds} max_rss=${ProcessInfo.maxRss}',
  );
}
