import 'dart:typed_data';
import 'package:fluxdown_mobile/src/hls_ts_remuxer.dart';

Uint8List oversizedPesTransportStream() {
  // 作者: long。有效 PAT/PMT 后构造一个没有结束边界的 PES，验证按媒体包而非整个文件限制内存。
  final packets = maxDartTsPesBytes ~/ 184 + 10;
  final bytes = Uint8List(packets * 188)..fillRange(0, packets * 188, 0xff);
  void packet(int index, int pid, bool start, List<int> payload) {
    final offset = index * 188;
    bytes.setRange(offset, offset + 4, [
      0x47,
      (start ? 0x40 : 0) | (pid >> 8),
      pid & 255,
      0x10,
    ]);
    bytes.setRange(offset + 4, offset + 4 + payload.length, payload);
  }

  packet(0, 0, true, [
    0,
    0,
    0xb0,
    13,
    0,
    1,
    0xc1,
    0,
    0,
    0,
    1,
    0xe1,
    0,
    0,
    0,
    0,
    0,
  ]);
  packet(1, 0x100, true, [
    0,
    2,
    0xb0,
    18,
    0,
    1,
    0xc1,
    0,
    0,
    0xe1,
    1,
    0xf0,
    0,
    0x1b,
    0xe1,
    1,
    0xf0,
    0,
    0,
    0,
    0,
    0,
  ]);
  for (var index = 2; index < packets; index++) {
    packet(
      index,
      0x101,
      index == 2,
      index == 2 ? [0, 0, 1, 0xe0, 0, 0, 0x80, 0, 0] : [],
    );
  }
  return bytes;
}
