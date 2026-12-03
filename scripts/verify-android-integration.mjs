import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { resolve } from 'node:path';

const root = resolve(import.meta.dirname, '..');
const mobile = resolve(root, 'apps/mobile');
const [serial, entrypoint, ...defines] = process.argv.slice(2);
if (!serial || !/^integration_test\/[a-z0-9_]+\.dart$/.test(entrypoint ?? '') || defines.some((value) => !value.startsWith('--dart-define='))) {
  throw new Error('用法：node scripts/verify-android-integration.mjs <serial> integration_test/<name>.dart [--dart-define=...]');
}
const flutter = process.env.FLUXDOWN_FLUTTER ?? resolve(root, '../fluxdown-flutter-sdk-3.41.9/bin/flutter');
const analyzer = resolve(process.env.ANDROID_HOME ?? `${process.env.HOME}/Library/Android/sdk`, 'cmdline-tools/latest/bin/apkanalyzer');
if (!existsSync(flutter) || !existsSync(analyzer)) throw new Error('需要项目 Flutter 与 Android apkanalyzer');
const env = { ...process.env, FLUXDOWN_ANDROID_VALIDATION: '1' };

function run(command, args, capture = false) {
  const result = spawnSync(command, args, { cwd: mobile, env, encoding: 'utf8', stdio: capture ? 'pipe' : 'inherit' });
  if (result.status !== 0) throw new Error(`${command} 失败 (${result.status}): ${capture ? result.stderr : ''}`);
  return result.stdout?.trim() ?? '';
}
function officialIdentity() {
  const packages = run('adb', ['-s', serial, 'shell', 'pm', 'list', 'packages', 'dev.fluxdown.mobile'], true);
  if (!packages.split(/\r?\n/).some(line => line.trim() === 'package:dev.fluxdown.mobile')) {
    // 作者: long。新测试设备可以没有正式应用，但前后必须保持同一安装状态，不能为了测试擅自安装正式包。
    return 'not-installed';
  }
  const dump = run('adb', ['-s', serial, 'shell', 'dumpsys', 'package', 'dev.fluxdown.mobile'], true);
  const identity = dump.split('\n').filter((line) => /versionCode=|versionName=|firstInstallTime=/.test(line)).map((line) => line.trim());
  if (!identity.length) throw new Error('正式包已注册但无法读取身份，拒绝测试');
  return identity.join('\n');
}

const before = officialIdentity();
const profile = process.env.FLUXDOWN_ANDROID_TEST_MODE === 'profile';
const mode = profile ? 'profile' : 'debug';
// 作者: long。Flutter 3.41 的集成测试会在构建前缓存旧 APK 包名，并用它卸载收尾。
// 必须先把同一路径构建成验证包，不能只给 flutter test 设置 applicationIdSuffix。
run(flutter, ['build', 'apk', '--'+mode, '--target-platform', 'android-arm64', '--no-pub', '--target', entrypoint, ...defines]);
const apk = resolve(mobile, 'build/app/outputs/flutter-apk/app-'+mode+'.apk');
const actual = run(analyzer, ['manifest', 'application-id', apk], true);
if (actual !== 'dev.fluxdown.mobile.validation') throw new Error(`拒绝测试：APK 包名不是独立验证包 (${actual})`);
console.log(`已核对验证包 ${actual}，目标设备 ${serial}`);
try {
  // 作者: long。flutter test 强制 Debug；Profile 使用 drive 安装刚才已核名的准确 APK。
  if (profile) run(flutter, ['drive', '--no-pub', '--profile', '--driver=test_driver/acceptance.dart', '--target', entrypoint, '--use-application-binary', apk, '-d', serial, ...defines]);
  else run(flutter, ['test', '--no-pub', entrypoint, '-d', serial, ...defines]);
} finally {
  if (officialIdentity() !== before) throw new Error('正式包身份或安装时间发生变化，停止后续测试');
  console.log(before === 'not-installed' ? '正式包前后均未安装，隔离检查通过' : '正式包版本与首次安装时间保持不变，隔离检查通过');
}
