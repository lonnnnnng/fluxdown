# HLS 测试媒体

`hls-video.ts` 是本地生成的 1 秒 H.264 测试图样，96×64、5 帧，无外部媒体内容。
用于播放列表、分片并发/顺序、AES 解密与实际 Dart 转封装的联合回归。
测试按 188 字节 TS 包边界切分，再将下载结果与完整源转封装后的字节比较。

生成命令（FFmpeg）：

```sh
ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=size=96x64:rate=5 \
  -t 1 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -f mpegts hls-video.ts
```

`hls_streaming_remux_test.dart` 另外生成包含 B 帧和 AAC 的媒体，使用 FFmpeg 全量解码、逐帧摘要验证内容。
