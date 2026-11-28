import 'dart:io';
import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

part 'hls_sample_spool.dart';

class TsRemuxCancelled implements Exception {
  const TsRemuxCancelled();
}

class TsRemuxLimit extends FormatException {
  const TsRemuxLimit() : super('TS 单个媒体包或轨道数量超过安全上限，请选择保留 TS。');
}

class TsRemuxInvalid extends FormatException {
  const TsRemuxInvalid(super.message);
}

const maxDartTsPesBytes = 8 * 1024 * 1024;

Future<int> remuxTsFileToFragmentedMp4({
  required File sourceTs,
  required File outputMp4,
  bool Function()? isCancelled,
}) async {
  // 作者: long。同步媒体解析放到可终止的 isolate，暂停不会被 UI 线程上的整片解析阻塞。
  if (isCancelled?.call() == true) throw const TsRemuxCancelled();
  final workspace = await outputMp4.parent.createTemp('.fluxdown-remux-');
  final result = ReceivePort();
  final exited = Completer<void>();
  final completion = Completer<int>();
  SendPort? control;
  final subscription = result.listen((message) {
    if (message == null) {
      if (!exited.isCompleted) exited.complete();
      if (!completion.isCompleted) {
        completion.completeError(StateError('媒体转封装意外中断'));
      }
      return;
    }
    if (completion.isCompleted) return;
    if (message is SendPort) {
      control = message;
    } else if (message is int) {
      completion.complete(message);
    } else if (message is Map && message['limit'] == true) {
      completion.completeError(const TsRemuxLimit());
    } else if (message is Map && message['cancelled'] == true) {
      completion.completeError(const TsRemuxCancelled());
    } else if (message is Map && message['invalid'] is String) {
      completion.completeError(TsRemuxInvalid(message['invalid'] as String));
    } else if (message is String) {
      completion.completeError(FormatException(message));
    } else if (message is List) {
      completion.completeError(StateError(message.first.toString()));
    } else {
      completion.completeError(StateError('媒体转封装意外中断'));
    }
  });
  Isolate? worker;
  Timer? timer;
  var cancellationSent = false;
  try {
    worker = await Isolate.spawn(
      _remuxWorker,
      [result.sendPort, sourceTs.path, workspace.path],
      onError: result.sendPort,
      onExit: result.sendPort,
    );
    timer = Timer.periodic(const Duration(milliseconds: 25), (_) {
      if (!cancellationSent &&
          control != null &&
          isCancelled?.call() == true &&
          !completion.isCompleted) {
        // 作者: long。取消通过内存消息传递，磁盘满也能中止；工作线程让出事件循环后走 finally 关闭文件。
        control!.send(true);
        cancellationSent = true;
      }
    });
    final size = await completion.future;
    await exited.future;
    if (isCancelled?.call() == true) throw const TsRemuxCancelled();
    await File('${workspace.path}/output.mp4').rename(outputMp4.path);
    return size;
  } finally {
    timer?.cancel();
    // 作者: long。等待工作 isolate 真正退出再清理磁盘样本，暂停不能留下仍在写入的临时目录。
    if (worker != null) await exited.future;
    await subscription.cancel();
    result.close();
    await workspace.delete(recursive: true);
  }
}

Future<void> _remuxWorker(List<Object> args) async {
  final reply = args[0] as SendPort;
  final control = ReceivePort();
  var cancelled = false;
  final subscription = control.listen((_) {
    cancelled = true;
  });
  reply.send(control.sendPort);
  try {
    reply.send(
      await _remuxBounded(
        File(args[1] as String),
        Directory(args[2] as String),
        () => cancelled,
      ),
    );
  } on TsRemuxLimit {
    reply.send({'limit': true});
  } on TsRemuxCancelled {
    reply.send({'cancelled': true});
  } on TsRemuxInvalid catch (error) {
    reply.send({'invalid': error.message});
  } catch (error) {
    reply.send(error.toString());
  } finally {
    await subscription.cancel();
    control.close();
  }
}

Future<int> _remuxBounded(
  File sourceTs,
  Directory workspace,
  bool Function() isCancelled,
) async {
  final spool = _SampleSpool(workspace, isCancelled);
  RandomAccessFile? input;
  try {
    input = sourceTs.openSync();
    final parser = _TsProgramParser(spool);
    final buffer = Uint8List(188 * 256);
    var pending = 0;
    while (true) {
      await Future<void>.delayed(Duration.zero);
      spool.checkCancelled();
      final count = input.readIntoSync(buffer, pending);
      if (count == 0) break;
      final available = pending + count;
      final complete = available - available % 188;
      for (var offset = 0; offset < complete; offset += 188) {
        parser.addPacket(Uint8List.sublistView(buffer, offset, offset + 188));
      }
      pending = available - complete;
      buffer.setRange(0, pending, buffer, complete);
    }
    if (pending != 0) {
      throw const TsRemuxInvalid('TS 文件尾部不完整，请重新下载或保留 TS。');
    }
    final program = parser.finish();
    await spool.finish();
    return await _Mp4Movie.fromProgram(
      program,
    ).writeFragmentedMp4(File('${workspace.path}/output.mp4'), spool);
  } finally {
    _closeRemuxHandles([() => input?.closeSync(), spool.close]);
  }
}

void _closeRemuxHandles(List<void Function()> closers) {
  Object? firstError;
  StackTrace? firstStack;
  for (final close in closers) {
    try {
      close();
    } catch (error, stack) {
      firstError ??= error;
      firstStack ??= stack;
    }
  }
  if (firstError != null) Error.throwWithStackTrace(firstError, firstStack!);
}

// 作者: long
// 移动端不能依赖 iOS AVFoundation 稳定读取本地 TS，这里只解析 VOD HLS 常见的 H.264/AAC TS 包，再写成 fragmented MP4。
class _TsProgramParser {
  _TsProgramParser(this.spool);

  final _SampleSpool spool;
  int? _pmtPid;
  final _streamTypes = <int, int>{};
  final _pes = <int, _PesAssembler>{};
  Uint8List? _sps;
  Uint8List? _pps;
  _AacConfig? _aacConfig;

  void addPacket(Uint8List packet) {
    if (packet[0] != 0x47) {
      throw const TsRemuxInvalid('MPEG-TS sync byte is missing.');
    }
    if ((packet[1] & 0x80) != 0) {
      throw const TsRemuxInvalid('TS 包包含传输错误，不能封装为完整 MP4。');
    }

    final payloadStart = (packet[1] & 0x40) != 0;
    final pid = ((packet[1] & 0x1f) << 8) | packet[2];
    final adaptationControl = (packet[3] >> 4) & 0x03;
    var payloadOffset = 4;
    if (adaptationControl == 0 || adaptationControl == 2) {
      return;
    }
    if (adaptationControl == 3) {
      payloadOffset += 1 + packet[payloadOffset];
    }
    if (payloadOffset >= packet.length) {
      return;
    }
    final payload = Uint8List.sublistView(packet, payloadOffset);

    if (pid == 0) {
      _parsePat(payload, payloadStart);
    } else if (_pmtPid != null && pid == _pmtPid) {
      _parsePmt(payload, payloadStart);
    } else if (_streamTypes.containsKey(pid)) {
      _parsePes(pid, payload, payloadStart);
    }
  }

  _ParsedTsProgram finish() {
    for (final pid in _pes.keys.toList(growable: false)) {
      _finishPes(pid);
    }

    if (spool.videoCount == 0) {
      throw const FormatException('TS HLS remux requires H.264 video samples.');
    }
    final sps = _sps;
    final pps = _pps;
    if (sps == null || pps == null) {
      throw const FormatException('TS HLS remux requires H.264 SPS/PPS.');
    }

    return _ParsedTsProgram(
      earliestPts90: spool.earliestPts90!,
      sps: sps,
      pps: pps,
      aacConfig: _aacConfig,
    );
  }

  void _parsePat(Uint8List payload, bool payloadStart) {
    final section = _sectionPayload(payload, payloadStart);
    if (section.length < 12 || section[0] != 0x00) {
      return;
    }
    final sectionLength = ((section[1] & 0x0f) << 8) | section[2];
    final end = math.min(section.length, 3 + sectionLength - 4);
    for (var offset = 8; offset + 4 <= end; offset += 4) {
      final programNumber = (section[offset] << 8) | section[offset + 1];
      if (programNumber == 0) {
        continue;
      }
      _pmtPid = ((section[offset + 2] & 0x1f) << 8) | section[offset + 3];
      return;
    }
  }

  void _parsePmt(Uint8List payload, bool payloadStart) {
    final section = _sectionPayload(payload, payloadStart);
    if (section.length < 16 || section[0] != 0x02) {
      return;
    }
    final sectionLength = ((section[1] & 0x0f) << 8) | section[2];
    final programInfoLength = ((section[10] & 0x0f) << 8) | section[11];
    var offset = 12 + programInfoLength;
    final end = math.min(section.length, 3 + sectionLength - 4);
    while (offset + 5 <= end) {
      final streamType = section[offset];
      final pid = ((section[offset + 1] & 0x1f) << 8) | section[offset + 2];
      final infoLength =
          ((section[offset + 3] & 0x0f) << 8) | section[offset + 4];
      if (streamType == 0x1b || streamType == 0x0f) {
        // 作者: long。当前输出只定义一条视频与一条音频轨，不能把不同 PID 的样本混进同一轨。
        if (_streamTypes.entries.any(
          (entry) => entry.key != pid && entry.value == streamType,
        )) {
          throw const TsRemuxInvalid('暂不支持多视频或多音轨 TS 转封装，请选择保留 TS。');
        }
        _streamTypes[pid] = streamType;
        if (_streamTypes.length > 8) throw const TsRemuxLimit();
      }
      offset += 5 + infoLength;
    }
  }

  Uint8List _sectionPayload(Uint8List payload, bool payloadStart) {
    if (!payloadStart || payload.isEmpty) {
      return payload;
    }
    final pointer = payload[0];
    final offset = 1 + pointer;
    if (offset >= payload.length) {
      return Uint8List(0);
    }
    return Uint8List.sublistView(payload, offset);
  }

  void _parsePes(int pid, Uint8List payload, bool payloadStart) {
    if (payloadStart) {
      _finishPes(pid);
      _pes[pid] = _PesAssembler(streamType: _streamTypes[pid]!);
    }
    final pending = _pes.values.fold<int>(0, (sum, pes) => sum + pes.length);
    if (pending + payload.length > maxDartTsPesBytes) {
      throw const TsRemuxLimit();
    }
    _pes[pid]?.add(payload);
  }

  void _finishPes(int pid) {
    final assembler = _pes.remove(pid);
    if (assembler == null) {
      return;
    }
    final packet = _PesPacket.tryParse(assembler.bytes, assembler.streamType);
    if (packet == null) {
      return;
    }
    if (packet.streamType == 0x1b) {
      _consumeH264Pes(packet);
    } else if (packet.streamType == 0x0f) {
      _consumeAacPes(packet);
    }
  }

  void _consumeH264Pes(_PesPacket packet) {
    final nals = _splitAnnexBNals(packet.payload);
    if (nals.isEmpty) {
      return;
    }
    final sampleBytes = BytesBuilder(copy: false);
    var keyframe = false;
    for (final nal in nals) {
      final type = nal[0] & 0x1f;
      if (type == 7) {
        if (nal.length > 65535) throw const TsRemuxLimit();
        _sps = Uint8List.fromList(nal);
      } else if (type == 8) {
        if (nal.length > 65535) throw const TsRemuxLimit();
        _pps = Uint8List.fromList(nal);
      } else if (type == 5 || type == 1 || type == 6) {
        if (type == 5) {
          keyframe = true;
        }
        sampleBytes.add(_u32(nal.length));
        sampleBytes.add(nal);
      }
    }
    final data = sampleBytes.takeBytes();
    if (data.isEmpty || packet.pts == null) {
      return;
    }
    spool.add(1, packet.pts!, packet.dts ?? packet.pts!, data, keyframe);
  }

  void _consumeAacPes(_PesPacket packet) {
    if (packet.pts == null) {
      return;
    }
    var offset = 0;
    var frameIndex = 0;
    while (offset + 7 <= packet.payload.length) {
      if (packet.payload[offset] != 0xff ||
          (packet.payload[offset + 1] & 0xf0) != 0xf0) {
        offset += 1;
        continue;
      }
      final protectionAbsent = packet.payload[offset + 1] & 0x01;
      final profile = (packet.payload[offset + 2] >> 6) & 0x03;
      final sampleRateIndex = (packet.payload[offset + 2] >> 2) & 0x0f;
      final channelConfig =
          ((packet.payload[offset + 2] & 0x01) << 2) |
          ((packet.payload[offset + 3] >> 6) & 0x03);
      final frameLength =
          ((packet.payload[offset + 3] & 0x03) << 11) |
          (packet.payload[offset + 4] << 3) |
          ((packet.payload[offset + 5] >> 5) & 0x07);
      final headerLength = protectionAbsent == 1 ? 7 : 9;
      if (frameLength <= headerLength ||
          offset + frameLength > packet.payload.length) {
        break;
      }
      final sampleRate = _aacSampleRates[sampleRateIndex];
      if (sampleRate == null) {
        throw FormatException(
          'Unsupported AAC sample-rate index: $sampleRateIndex',
        );
      }
      _aacConfig ??= _AacConfig(
        objectType: profile + 1,
        sampleRate: sampleRate,
        sampleRateIndex: sampleRateIndex,
        channelConfig: channelConfig,
      );
      final data = Uint8List.sublistView(
        packet.payload,
        offset + headerLength,
        offset + frameLength,
      );
      final pts = packet.pts! + ((frameIndex * 1024 * 90000) ~/ sampleRate);
      spool.add(2, pts, pts, data, false);
      frameIndex += 1;
      offset += frameLength;
    }
  }
}

class _PesAssembler {
  _PesAssembler({required this.streamType});

  final int streamType;
  final _builder = BytesBuilder(copy: false);
  int get length => _builder.length;

  void add(Uint8List bytes) {
    // 作者: long。输入缓冲会复用，复制每个包的载荷；畸形无限 PES 必须在耗尽堆之前终止。
    if (_builder.length + bytes.length > maxDartTsPesBytes) {
      throw const TsRemuxLimit();
    }
    _builder.add(Uint8List.fromList(bytes));
  }

  Uint8List get bytes => _builder.takeBytes();
}

class _PesPacket {
  const _PesPacket({
    required this.streamType,
    required this.payload,
    required this.pts,
    required this.dts,
  });

  final int streamType;
  final Uint8List payload;
  final int? pts;
  final int? dts;

  static _PesPacket? tryParse(Uint8List bytes, int streamType) {
    if (bytes.length < 9 ||
        bytes[0] != 0x00 ||
        bytes[1] != 0x00 ||
        bytes[2] != 0x01) {
      return null;
    }
    final flags = (bytes[7] >> 6) & 0x03;
    final packetLength = (bytes[4] << 8) | bytes[5];
    final end = packetLength == 0 ? bytes.length : 6 + packetLength;
    if (end > bytes.length) {
      throw const TsRemuxInvalid('TS 媒体包被截断，不能封装为完整 MP4。');
    }
    final headerLength = bytes[8];
    int? pts;
    int? dts;
    if ((flags & 0x02) != 0 && bytes.length >= 14) {
      pts = _readPts(bytes, 9);
    }
    if ((flags & 0x01) != 0 && bytes.length >= 19) {
      dts = _readPts(bytes, 14);
    }
    final payloadOffset = 9 + headerLength;
    if (payloadOffset > end) {
      throw const TsRemuxInvalid('TS 媒体包头不完整。');
    }
    return _PesPacket(
      streamType: streamType,
      payload: Uint8List.sublistView(bytes, payloadOffset, end),
      pts: pts,
      dts: dts,
    );
  }
}

class _ParsedTsProgram {
  const _ParsedTsProgram({
    required this.earliestPts90,
    required this.sps,
    required this.pps,
    required this.aacConfig,
  });

  final int earliestPts90;
  final Uint8List sps;
  final Uint8List pps;
  final _AacConfig? aacConfig;
}

class _AacConfig {
  const _AacConfig({
    required this.objectType,
    required this.sampleRate,
    required this.sampleRateIndex,
    required this.channelConfig,
  });

  final int objectType;
  final int sampleRate;
  final int sampleRateIndex;
  final int channelConfig;

  Uint8List get audioSpecificConfig {
    final first = (objectType << 3) | (sampleRateIndex >> 1);
    final second = ((sampleRateIndex & 0x01) << 7) | (channelConfig << 3);
    return Uint8List.fromList([first, second]);
  }
}

class _Mp4Movie {
  _Mp4Movie({
    required this.sps,
    required this.pps,
    required this.aacConfig,
    required this.videoInfo,
    required this.earliestPts90,
  });

  final Uint8List sps;
  final Uint8List pps;
  final _AacConfig? aacConfig;
  final _SpsInfo videoInfo;
  final int earliestPts90;

  static _Mp4Movie fromProgram(_ParsedTsProgram program) {
    return _Mp4Movie(
      sps: program.sps,
      pps: program.pps,
      aacConfig: program.aacConfig,
      videoInfo: _SpsInfo.parse(program.sps),
      earliestPts90: program.earliestPts90,
    );
  }

  Future<int> writeFragmentedMp4(File destination, _SampleSpool spool) async {
    RandomAccessFile? output;
    _IndexReader? video;
    _IndexReader? audio;
    try {
      output = destination.openSync(mode: FileMode.write);
      video = _IndexReader(spool.sortedIndex, 0, spool.videoCount);
      audio = _IndexReader(
        spool.sortedIndex,
        spool.videoCount,
        spool.audioCount,
      );
      output.writeFromSync(_ftyp());
      output.writeFromSync(_moov());
      var currentVideo = video.next();
      var nextVideo = video.next();
      var currentAudio = audio.next();
      var videoIndex = 0;
      var audioIndex = 0;
      var previousDuration = 6000;
      while (currentVideo != null || currentAudio != null) {
        if ((videoIndex + audioIndex) % 64 == 0) {
          await Future<void>.delayed(Duration.zero);
        }
        spool.checkCancelled();
        _FragmentSample? videoFragment;
        _FragmentSample? audioFragment;
        if (currentVideo != null) {
          var duration = nextVideo == null
              ? previousDuration
              : nextVideo.dts - currentVideo.dts;
          if (duration <= 0) duration = 6000;
          videoFragment = _FragmentSample.video(
            sequence: videoIndex + 1,
            decodeTime: currentVideo.dts - earliestPts90,
            duration: duration,
            compositionOffset: currentVideo.pts - currentVideo.dts,
            dataLength: currentVideo.length,
            keyframe: currentVideo.keyframe,
          );
        }
        if (currentAudio != null && aacConfig != null) {
          audioFragment = _FragmentSample.audio(
            sequence: spool.videoCount + audioIndex + 1,
            decodeTime:
                (((currentAudio.pts - earliestPts90) * aacConfig!.sampleRate) /
                        90000)
                    .round(),
            sampleRate: aacConfig!.sampleRate,
            dataLength: currentAudio.length,
          );
        }
        final useVideo =
            videoFragment != null &&
            (audioFragment == null ||
                videoFragment.timelineMicros <= audioFragment.timelineMicros);
        final fragment = useVideo ? videoFragment : audioFragment;
        if (fragment == null) {
          throw const FormatException('AAC configuration is missing.');
        }
        final sample = useVideo ? currentVideo! : currentAudio!;
        output.writeFromSync(fragment.moof());
        output.writeFromSync(_u32(sample.length + 8));
        output.writeFromSync(_ascii('mdat'));
        spool.copyPayload(sample, output);
        if (useVideo) {
          previousDuration = fragment.duration;
          currentVideo = nextVideo;
          nextVideo = video.next();
          videoIndex++;
        } else {
          currentAudio = audio.next();
          audioIndex++;
        }
      }
      output.flushSync();
      return output.positionSync();
    } finally {
      _closeRemuxHandles([
        () => output?.closeSync(),
        () => video?.close(),
        () => audio?.close(),
      ]);
    }
  }

  Uint8List _ftyp() => _box('ftyp', [
    _ascii('iso5'),
    _u32(0x00000200),
    _ascii('iso5'),
    _ascii('iso6'),
    _ascii('mp41'),
    _ascii('avc1'),
    _ascii('mp42'),
  ]);

  Uint8List _moov() {
    return _box('moov', [
      _mvhd(),
      _videoTrak(),
      if (aacConfig != null) _audioTrak(),
      _mvex(),
    ]);
  }

  Uint8List _mvhd() => _fullBox('mvhd', 0, 0, [
    _u32(0),
    _u32(0),
    _u32(1000),
    _u32(0),
    _u32(0x00010000),
    _u16(0x0100),
    _u16(0),
    _u32(0),
    _u32(0),
    _unityMatrix(),
    Uint8List(24),
    _u32(3),
  ]);

  Uint8List _videoTrak() => _trak(
    trackId: 1,
    handler: 'vide',
    name: 'VideoHandler',
    timescale: 90000,
    volume: 0,
    width: videoInfo.width,
    height: videoInfo.height,
    mediaHeader: _fullBox('vmhd', 0, 1, [_u16(0), _u16(0), _u16(0), _u16(0)]),
    sampleEntry: _avc1(),
  );

  Uint8List _audioTrak() {
    final config = aacConfig!;
    return _trak(
      trackId: 2,
      handler: 'soun',
      name: 'SoundHandler',
      timescale: config.sampleRate,
      volume: 0x0100,
      width: 0,
      height: 0,
      mediaHeader: _fullBox('smhd', 0, 0, [_u16(0), _u16(0)]),
      sampleEntry: _mp4a(config),
    );
  }

  Uint8List _trak({
    required int trackId,
    required String handler,
    required String name,
    required int timescale,
    required int volume,
    required int width,
    required int height,
    required Uint8List mediaHeader,
    required Uint8List sampleEntry,
  }) {
    return _box('trak', [
      _tkhd(trackId, volume, width, height),
      _box('mdia', [
        _mdhd(timescale),
        _hdlr(handler, name),
        _box('minf', [mediaHeader, _dinf(), _stbl(sampleEntry)]),
      ]),
    ]);
  }

  Uint8List _tkhd(int trackId, int volume, int width, int height) {
    return _fullBox('tkhd', 0, 7, [
      _u32(0),
      _u32(0),
      _u32(trackId),
      _u32(0),
      _u32(0),
      _u32(0),
      _u32(0),
      _u16(0),
      _u16(0),
      _u16(volume),
      _u16(0),
      _unityMatrix(),
      _u32(width << 16),
      _u32(height << 16),
    ]);
  }

  Uint8List _mdhd(int timescale) => _fullBox('mdhd', 0, 0, [
    _u32(0),
    _u32(0),
    _u32(timescale),
    _u32(0),
    _u16(0x55c4),
    _u16(0),
  ]);

  Uint8List _hdlr(String handler, String name) => _fullBox('hdlr', 0, 0, [
    _u32(0),
    _ascii(handler),
    _u32(0),
    _u32(0),
    _u32(0),
    _ascii('$name\x00'),
  ]);

  Uint8List _dinf() => _box('dinf', [
    _fullBox('dref', 0, 0, [_u32(1), _fullBox('url ', 0, 1, const [])]),
  ]);

  Uint8List _stbl(Uint8List sampleEntry) => _box('stbl', [
    _fullBox('stsd', 0, 0, [_u32(1), sampleEntry]),
    _fullBox('stts', 0, 0, [_u32(0)]),
    _fullBox('stsc', 0, 0, [_u32(0)]),
    _fullBox('stsz', 0, 0, [_u32(0), _u32(0)]),
    _fullBox('stco', 0, 0, [_u32(0)]),
  ]);

  Uint8List _avc1() => _box('avc1', [
    Uint8List(6),
    _u16(1),
    Uint8List(16),
    _u16(videoInfo.width),
    _u16(videoInfo.height),
    _u32(0x00480000),
    _u32(0x00480000),
    _u32(0),
    _u16(1),
    Uint8List(32),
    _u16(0x0018),
    _u16(0xffff),
    _avcC(),
  ]);

  Uint8List _avcC() => _box('avcC', [
    Uint8List.fromList([
      1,
      sps.length > 1 ? sps[1] : 0x64,
      sps.length > 2 ? sps[2] : 0,
      sps.length > 3 ? sps[3] : 0x1f,
      0xff,
      0xe1,
    ]),
    _u16(sps.length),
    sps,
    Uint8List.fromList([1]),
    _u16(pps.length),
    pps,
  ]);

  Uint8List _mp4a(_AacConfig config) => _box('mp4a', [
    Uint8List(6),
    _u16(1),
    Uint8List(8),
    _u16(config.channelConfig),
    _u16(16),
    _u16(0),
    _u16(0),
    _u32(config.sampleRate << 16),
    _esds(config),
  ]);

  Uint8List _esds(_AacConfig config) {
    final decoderSpecific = _descriptor(0x05, [config.audioSpecificConfig]);
    final decoderConfig = _descriptor(0x04, [
      Uint8List.fromList([0x40, 0x15, 0, 0, 0]),
      _u32(0),
      _u32(0),
      decoderSpecific,
    ]);
    final es = _descriptor(0x03, [
      _u16(1),
      Uint8List.fromList([0]),
      decoderConfig,
      _descriptor(0x06, [
        Uint8List.fromList([0x02]),
      ]),
    ]);
    return _fullBox('esds', 0, 0, [es]);
  }

  Uint8List _mvex() =>
      _box('mvex', [_trex(1), if (aacConfig != null) _trex(2)]);

  Uint8List _trex(int trackId) => _fullBox('trex', 0, 0, [
    _u32(trackId),
    _u32(1),
    _u32(0),
    _u32(0),
    _u32(0),
  ]);
}

// 作者: long
// 每个 sample 独立写一个 moof/mdat，牺牲一点体积换取实现稳定，避免一次性计算复杂的跨轨道 trun data-offset。
class _FragmentSample {
  _FragmentSample({
    required this.sequence,
    required this.trackId,
    required this.decodeTime,
    required this.timescale,
    required this.duration,
    required this.dataLength,
    required this.sampleFlags,
    required this.compositionOffset,
  });

  factory _FragmentSample.video({
    required int sequence,
    required int decodeTime,
    required int duration,
    required int compositionOffset,
    required int dataLength,
    required bool keyframe,
  }) {
    return _FragmentSample(
      sequence: sequence,
      trackId: 1,
      decodeTime: math.max(0, decodeTime),
      timescale: 90000,
      duration: duration,
      dataLength: dataLength,
      sampleFlags: keyframe ? 0x02000000 : 0x01010000,
      compositionOffset: compositionOffset,
    );
  }

  factory _FragmentSample.audio({
    required int sequence,
    required int decodeTime,
    required int sampleRate,
    required int dataLength,
  }) {
    return _FragmentSample(
      sequence: sequence,
      trackId: 2,
      decodeTime: math.max(0, decodeTime),
      timescale: sampleRate,
      duration: 1024,
      dataLength: dataLength,
      sampleFlags: 0,
      compositionOffset: 0,
    );
  }

  final int sequence;
  final int trackId;
  final int decodeTime;
  final int timescale;
  final int duration;
  final int dataLength;
  final int sampleFlags;
  final int compositionOffset;

  int get timelineMicros => ((decodeTime * 1000000) / timescale).round();

  Uint8List moof() {
    Uint8List build(int dataOffset) => _box('moof', [
      _fullBox('mfhd', 0, 0, [_u32(sequence)]),
      _box('traf', [
        _fullBox('tfhd', 0, 0x020000, [_u32(trackId)]),
        _fullBox('tfdt', 1, 0, [_u64(decodeTime)]),
        _fullBox('trun', 1, 0x000f01, [
          _u32(1),
          _i32(dataOffset),
          _u32(duration),
          _u32(dataLength),
          _u32(sampleFlags),
          _i32(compositionOffset),
        ]),
      ]),
    ]);

    final probe = build(0);
    return build(probe.length + 8);
  }
}

class _SpsInfo {
  const _SpsInfo({required this.width, required this.height});

  final int width;
  final int height;

  static _SpsInfo parse(Uint8List sps) {
    final reader = _BitReader(_removeEmulationPrevention(sps.sublist(1)));
    final profileIdc = reader.readBits(8);
    reader.readBits(8);
    reader.readBits(8);
    reader.readUnsignedExpGolomb();
    var chromaFormatIdc = 1;
    if ({
      100,
      110,
      122,
      244,
      44,
      83,
      86,
      118,
      128,
      138,
      139,
      134,
    }.contains(profileIdc)) {
      chromaFormatIdc = reader.readUnsignedExpGolomb();
      if (chromaFormatIdc == 3) {
        reader.readBits(1);
      }
      reader.readUnsignedExpGolomb();
      reader.readUnsignedExpGolomb();
      reader.readBits(1);
      if (reader.readBits(1) == 1) {
        final count = chromaFormatIdc == 3 ? 12 : 8;
        for (var index = 0; index < count; index += 1) {
          if (reader.readBits(1) == 1) {
            _skipScalingList(reader, index < 6 ? 16 : 64);
          }
        }
      }
    }
    reader.readUnsignedExpGolomb();
    final picOrderCntType = reader.readUnsignedExpGolomb();
    if (picOrderCntType == 0) {
      reader.readUnsignedExpGolomb();
    } else if (picOrderCntType == 1) {
      reader.readBits(1);
      reader.readSignedExpGolomb();
      reader.readSignedExpGolomb();
      final cycle = reader.readUnsignedExpGolomb();
      for (var index = 0; index < cycle; index += 1) {
        reader.readSignedExpGolomb();
      }
    }
    reader.readUnsignedExpGolomb();
    reader.readBits(1);
    final widthInMbsMinus1 = reader.readUnsignedExpGolomb();
    final heightInMapUnitsMinus1 = reader.readUnsignedExpGolomb();
    final frameMbsOnlyFlag = reader.readBits(1);
    if (frameMbsOnlyFlag == 0) {
      reader.readBits(1);
    }
    reader.readBits(1);
    var cropLeft = 0;
    var cropRight = 0;
    var cropTop = 0;
    var cropBottom = 0;
    if (reader.readBits(1) == 1) {
      cropLeft = reader.readUnsignedExpGolomb();
      cropRight = reader.readUnsignedExpGolomb();
      cropTop = reader.readUnsignedExpGolomb();
      cropBottom = reader.readUnsignedExpGolomb();
    }
    final cropUnitX = chromaFormatIdc == 0 ? 1 : 2;
    final cropUnitY = chromaFormatIdc == 0
        ? 2 - frameMbsOnlyFlag
        : 2 * (2 - frameMbsOnlyFlag);
    final width =
        ((widthInMbsMinus1 + 1) * 16) - (cropLeft + cropRight) * cropUnitX;
    final height =
        ((2 - frameMbsOnlyFlag) * (heightInMapUnitsMinus1 + 1) * 16) -
        (cropTop + cropBottom) * cropUnitY;
    return _SpsInfo(width: width, height: height);
  }
}

class _BitReader {
  _BitReader(this.bytes);

  final Uint8List bytes;
  var _bitOffset = 0;

  int readBits(int count) {
    var value = 0;
    for (var index = 0; index < count; index += 1) {
      final byte = bytes[_bitOffset >> 3];
      value = (value << 1) | ((byte >> (7 - (_bitOffset & 7))) & 1);
      _bitOffset += 1;
    }
    return value;
  }

  int readUnsignedExpGolomb() {
    var zeros = 0;
    while (readBits(1) == 0) {
      zeros += 1;
    }
    return (1 << zeros) - 1 + (zeros == 0 ? 0 : readBits(zeros));
  }

  int readSignedExpGolomb() {
    final value = readUnsignedExpGolomb();
    return value.isOdd ? (value + 1) ~/ 2 : -(value ~/ 2);
  }
}

const _aacSampleRates = <int, int>{
  0: 96000,
  1: 88200,
  2: 64000,
  3: 48000,
  4: 44100,
  5: 32000,
  6: 24000,
  7: 22050,
  8: 16000,
  9: 12000,
  10: 11025,
  11: 8000,
  12: 7350,
};

List<Uint8List> _splitAnnexBNals(Uint8List payload) {
  final starts = <({int offset, int length})>[];
  var index = 0;
  while (index + 3 < payload.length) {
    if (starts.length > 16384) throw const TsRemuxLimit();
    if (payload[index] == 0 &&
        payload[index + 1] == 0 &&
        payload[index + 2] == 1) {
      starts.add((offset: index, length: 3));
      index += 3;
    } else if (index + 4 < payload.length &&
        payload[index] == 0 &&
        payload[index + 1] == 0 &&
        payload[index + 2] == 0 &&
        payload[index + 3] == 1) {
      starts.add((offset: index, length: 4));
      index += 4;
    } else {
      index += 1;
    }
  }
  return [
    for (var i = 0; i < starts.length; i += 1)
      if ((i + 1 < starts.length ? starts[i + 1].offset : payload.length) >
          starts[i].offset + starts[i].length)
        Uint8List.sublistView(
          payload,
          starts[i].offset + starts[i].length,
          i + 1 < starts.length ? starts[i + 1].offset : payload.length,
        ),
  ];
}

int _readPts(Uint8List bytes, int offset) {
  return ((bytes[offset] & 0x0e) << 29) |
      (bytes[offset + 1] << 22) |
      ((bytes[offset + 2] & 0xfe) << 14) |
      (bytes[offset + 3] << 7) |
      ((bytes[offset + 4] & 0xfe) >> 1);
}

Uint8List _removeEmulationPrevention(Uint8List bytes) {
  final out = BytesBuilder(copy: false);
  for (var index = 0; index < bytes.length; index += 1) {
    if (index + 2 < bytes.length &&
        bytes[index] == 0 &&
        bytes[index + 1] == 0 &&
        bytes[index + 2] == 3) {
      out.add(Uint8List.fromList([0, 0]));
      index += 2;
    } else {
      out.addByte(bytes[index]);
    }
  }
  return out.takeBytes();
}

void _skipScalingList(_BitReader reader, int size) {
  var lastScale = 8;
  var nextScale = 8;
  for (var index = 0; index < size; index += 1) {
    if (nextScale != 0) {
      final deltaScale = reader.readSignedExpGolomb();
      nextScale = (lastScale + deltaScale + 256) % 256;
    }
    lastScale = nextScale == 0 ? lastScale : nextScale;
  }
}

Uint8List _box(String type, List<Uint8List> payloads) {
  final size = 8 + payloads.fold<int>(0, (total, item) => total + item.length);
  final builder = BytesBuilder(copy: false)
    ..add(_u32(size))
    ..add(_ascii(type));
  for (final payload in payloads) {
    builder.add(payload);
  }
  return builder.takeBytes();
}

Uint8List _fullBox(
  String type,
  int version,
  int flags,
  List<Uint8List> payloads,
) {
  return _box(type, [
    Uint8List.fromList([
      version & 0xff,
      (flags >> 16) & 0xff,
      (flags >> 8) & 0xff,
      flags & 0xff,
    ]),
    ...payloads,
  ]);
}

Uint8List _descriptor(int tag, List<Uint8List> payloads) {
  final payloadBuilder = BytesBuilder(copy: false);
  for (final payload in payloads) {
    payloadBuilder.add(payload);
  }
  final payload = payloadBuilder.takeBytes();
  return Uint8List.fromList([
    tag,
    ..._descriptorLength(payload.length),
    ...payload,
  ]);
}

List<int> _descriptorLength(int length) {
  final bytes = <int>[(length & 0x7f)];
  length >>= 7;
  while (length > 0) {
    bytes.insert(0, 0x80 | (length & 0x7f));
    length >>= 7;
  }
  return bytes;
}

Uint8List _unityMatrix() => Uint8List.fromList([
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x40,
  0x00,
  0x00,
  0x00,
]);

Uint8List _ascii(String value) => Uint8List.fromList(value.codeUnits);

Uint8List _u16(int value) =>
    Uint8List(2)..buffer.asByteData().setUint16(0, value);

Uint8List _u32(int value) =>
    Uint8List(4)..buffer.asByteData().setUint32(0, value);

Uint8List _i32(int value) =>
    Uint8List(4)..buffer.asByteData().setInt32(0, value);

Uint8List _u64(int value) {
  final bytes = Uint8List(8);
  final data = bytes.buffer.asByteData();
  data.setUint32(0, value ~/ 0x100000000);
  data.setUint32(4, value & 0xffffffff);
  return bytes;
}
