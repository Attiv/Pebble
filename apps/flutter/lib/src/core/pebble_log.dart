import 'dart:io';

/// 轻量诊断日志（2026-12-08）。
///
/// 同步与 OAuth 的失败原因此前在 `sync_runtime` 里被 `catch (_)` 吞掉，
/// 界面只剩一句「请检查连接」。这里把真实原因写到 stderr 与
/// `<profile>/logs/pebble-flutter.log`，不影响任何返回契约。
void logPebbleError(String context, Object error, [StackTrace? stack]) {
  final buffer = StringBuffer()
    ..write(DateTime.now().toUtc().toIso8601String())
    ..write(' ERROR ')
    ..write(context)
    ..write(': ')
    ..write(error);
  if (stack != null) {
    buffer
      ..write('\n')
      ..write(stack);
  }
  final text = buffer.toString();
  try {
    stderr.writeln(text);
  } catch (_) {}
  try {
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) return;
    final dir = Directory(
      '$home/Library/Application Support/com.qingj01.pebble/logs',
    );
    if (!dir.existsSync()) dir.createSync(recursive: true);
    File('${dir.path}/pebble-flutter.log').writeAsStringSync(
      '$text\n',
      mode: FileMode.append,
      flush: true,
    );
  } catch (_) {}
}
