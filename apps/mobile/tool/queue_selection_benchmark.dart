import 'dart:convert';
import 'dart:io';

void main() {
  // 作者: long。只比较多选 ID 归属算法，不创建用户任务；主机耗时不能等同于手机界面帧率。
  for (final count in [1000, 10000]) {
    final ids = List.generate(count, (index) => 'task-$index');
    final selected = ids.toSet();
    final old = Stopwatch()..start();
    var oldCount = 0;
    for (var i = 0; i < 5; i++) {
      oldCount += selected.where(ids.contains).length;
    }
    old.stop();
    final improved = Stopwatch()..start();
    var newCount = 0;
    for (var i = 0; i < 5; i++) {
      final visible = ids.toSet();
      newCount += selected.where(visible.contains).length;
    }
    improved.stop();
    if (oldCount != newCount) throw StateError('selection mismatch');
    stdout.writeln(
      jsonEncode({
        'tasks': count,
        'rounds': 5,
        'list_us': old.elapsedMicroseconds,
        'set_us': improved.elapsedMicroseconds,
      }),
    );
  }
}
