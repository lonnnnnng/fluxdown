import { existsSync, readFileSync, readdirSync, statSync } from 'node:fs'
import { basename, dirname, resolve } from 'node:path'
import { execFileSync } from 'node:child_process'
import { verifyWindowsSubsystem } from './windows-pe.mjs'

const root = resolve(import.meta.dirname, '..')
const profile = process.argv[2] ?? 'local'
const extra = process.argv.slice(3)
const version = readPackageVersion()
const releaseDir = `dist/release/FluxDown-${version}`
const macosDmgName = `FluxDown_${version}_aarch64.dmg`
const macosReleaseDmgName = `FluxDown-${version}-macos-aarch64.dmg`
const linuxDebName = `FluxDown-${version}-linux-amd64.deb`
const linuxRpmName = `FluxDown-${version}-linux-x86_64.rpm`
const androidApkName = `FluxDown-${version}-android-release.apk`
const androidAabName = `FluxDown-${version}-android-release.aab`
const iosSimulatorName = `FluxDown-${version}-ios-simulator-Runner.app.tar.gz`
const iosDeviceUnsignedName = `FluxDown-${version}-ios-device-unsigned-Runner.app.tar.gz`
const iosDebugAppFrameworkName = `FluxDown-${version}-ios-debug-App.xcframework.tar.gz`
const iosDebugFlutterFrameworkName = `FluxDown-${version}-ios-debug-Flutter.xcframework.tar.gz`

const profiles = {
  local: [
    ['file', 'target/release/fluxdown'],
    ['file', 'target/release/fluxdown-desktop'],
    ['dir', 'target/release/bundle/macos/FluxDown.app'],
    ['file', `target/release/bundle/dmg/${macosDmgName}`],
    ['file', 'apps/mobile/build/app/outputs/flutter-apk/app-release.apk'],
    ['file', 'apps/mobile/build/app/outputs/bundle/release/app-release.aab'],
    ['dir', 'apps/mobile/build/ios/framework/Debug/App.xcframework'],
    ['dir', 'apps/mobile/build/ios/framework/Debug/Flutter.xcframework'],
    ['dir', 'apps/mobile/build/ios/iphonesimulator/Runner.app'],
    ['dir', 'apps/mobile/build/ios/iphoneos/Runner.app'],
  ],
  'linux-cli': [
    ['file', 'dist/linux-amd64/fluxdown'],
  ],
  'linux-gui': [
    ['file', 'dist/linux-gui/fluxdown-desktop'],
    ['glob', 'dist/linux-gui/*.deb'],
    ['glob', 'dist/linux-gui/*.rpm'],
  ],
  'linux-gui-ci': [
    ['file', 'target/release/fluxdown-desktop'],
    ['glob', 'target/release/bundle/deb/*.deb'],
    ['glob', 'target/release/bundle/rpm/*.rpm'],
  ],
  'windows-cli': [
    ['file', 'dist/windows-gnu/fluxdown.exe'],
  ],
  'windows-gui': [
    ['file', 'dist/windows-gui-gnu/fluxdown-desktop.exe'],
    ['file', 'dist/windows-gui-gnu/WebView2Loader.dll'],
  ],
  'desktop-macos': [
    ['file', 'target/release/fluxdown-desktop'],
    ['dir', 'target/release/bundle/macos/FluxDown.app'],
    ['file', `target/release/bundle/dmg/${macosDmgName}`],
  ],
  'desktop-windows': [
    ['file', 'target/release/fluxdown-desktop.exe'],
    ['glob', 'target/release/bundle/msi/*.msi'],
    ['glob', 'target/release/bundle/nsis/*.exe'],
  ],
  'desktop-windows-ci': [
    ['file', 'target/release/fluxdown-desktop.exe'],
    ['glob', 'target/release/bundle/msi/*.msi'],
    ['glob', 'target/release/bundle/nsis/*.exe'],
  ],
  android: [
    ['file', 'apps/mobile/build/app/outputs/flutter-apk/app-release.apk'],
    ['file', 'apps/mobile/build/app/outputs/bundle/release/app-release.aab'],
  ],
  'ios-framework': [
    ['dir', 'apps/mobile/build/ios/framework/Debug/App.xcframework'],
    ['dir', 'apps/mobile/build/ios/framework/Debug/Flutter.xcframework'],
  ],
  'ios-simulator': [
    ['dir', 'apps/mobile/build/ios/iphonesimulator/Runner.app'],
  ],
  'ios-device-unsigned': [
    ['dir', 'apps/mobile/build/ios/iphoneos/Runner.app'],
  ],
  'ci-config': [
    ['file', '.github/workflows/build.yml'],
    ['file', 'apps/mobile/ios/ExportOptions.plist'],
    ['file', 'apps/mobile/ios/ExportOptions.ci.plist'],
  ],
  release: [
    ['file', `${releaseDir}/FluxDown-release-manifest.json`],
    ['file', `${releaseDir}/desktop/macos/fluxdown-macos-aarch64`],
    ['file', `${releaseDir}/desktop/macos/${macosReleaseDmgName}`],
    ['file', `${releaseDir}/desktop/linux/fluxdown-linux-amd64`],
    ['file', `${releaseDir}/desktop/linux/fluxdown-desktop-linux-amd64`],
    ['file', `${releaseDir}/desktop/linux/${linuxDebName}`],
    ['file', `${releaseDir}/desktop/linux/${linuxRpmName}`],
    ['file', `${releaseDir}/desktop/windows/fluxdown-windows-x86_64.exe`],
    ['file', `${releaseDir}/desktop/windows/fluxdown-desktop-windows-x86_64.exe`],
    ['file', `${releaseDir}/desktop/windows/WebView2Loader.dll`],
    ['file', `${releaseDir}/mobile/android/${androidApkName}`],
    ['file', `${releaseDir}/mobile/android/${androidAabName}`],
    ['file', `${releaseDir}/mobile/ios/${iosSimulatorName}`],
    ['file', `${releaseDir}/mobile/ios/${iosDeviceUnsignedName}`],
    ['file', `${releaseDir}/mobile/ios/${iosDebugAppFrameworkName}`],
    ['file', `${releaseDir}/mobile/ios/${iosDebugFlutterFrameworkName}`],
    ['file', `${releaseDir}/licenses/LICENSE`],
    ['file', `${releaseDir}/licenses/THIRD-PARTY-LICENSES.md`],
  ],
}

function fail(message) {
  console.error(`artifact verification failed: ${message}`)
  process.exitCode = 1
}

function verify(kind, relativePath) {
  const path = resolve(root, relativePath)
  if (kind === 'glob') {
    verifyGlob(relativePath)
    return
  }

  if (!existsSync(path)) {
    fail(`${relativePath} does not exist`)
    return
  }

  const stat = statSync(path)
  if (kind === 'file') {
    if (!stat.isFile()) {
      fail(`${relativePath} is not a file`)
    } else if (stat.size === 0) {
      fail(`${relativePath} is empty`)
    } else {
      console.log(`ok file ${relativePath} (${stat.size} bytes)`)
      const name = basename(path).toLowerCase()
      const expectedSubsystem = expectedWindowsSubsystem(name)
      if (expectedSubsystem !== null) {
        try {
          const subsystem = verifyWindowsSubsystem(readFileSync(path), expectedSubsystem)
          console.log(`ok PE   ${relativePath} (subsystem ${subsystem})`)
        } catch (error) {
          fail(`${relativePath}: ${error.message}`)
        }
      }
    }
    return
  }

  if (!stat.isDirectory()) {
    fail(`${relativePath} is not a directory`)
  } else if (readdirSync(path).length === 0) {
    fail(`${relativePath} is empty`)
  } else {
    console.log(`ok dir  ${relativePath}`)
  }
}

function expectedWindowsSubsystem(name) {
  // 作者: long
  // 发布目录会重命名 Windows 二进制；原始产物和公开资产都必须经过同一子系统门禁。
  if (name === 'fluxdown-desktop.exe' || name === 'fluxdown-desktop-windows-x86_64.exe') return 2
  if (name === 'fluxdown.exe' || name === 'fluxdown-windows-x86_64.exe') return 3
  return null
}

function verifyGlob(relativePattern) {
  const dir = resolve(root, dirname(relativePattern))
  const pattern = basename(relativePattern)
  const regex = new RegExp(`^${pattern.split('*').map(escapeRegExp).join('.*')}$`)
  if (!existsSync(dir)) {
    fail(`${relativePattern} parent directory does not exist`)
    return
  }

  const matches = readdirSync(dir).filter((entry) => regex.test(entry))
  if (matches.length === 0) {
    fail(`${relativePattern} matched no files`)
    return
  }

  for (const match of matches) {
    const relativePath = `${dirname(relativePattern)}/${match}`
    verify('file', relativePath)
  }
}

function escapeRegExp(value) {
  return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
}

function readPackageVersion() {
  return JSON.parse(readFileSync(resolve(root, 'package.json'), 'utf8')).version
}

function verifyIosFfiSymbols(relativeAppPath) {
  const appPath = resolve(root, relativeAppPath)
  if (!existsSync(appPath)) return
  // 作者: long
  // 仅存在 .a 或 Runner.app 不能证明 FFI 已接入；检查最终二进制的导出符号，覆盖 Release dead-strip。
  // 新版 Xcode 的 Debug 构建会把应用代码放在 Runner.debug.dylib，而不是启动用的 Runner。
  const binaries = readdirSync(appPath).filter((name) => name === 'Runner' || name === 'Runner.debug.dylib')
  try {
    const symbols = new Set(binaries.flatMap((name) =>
      execFileSync('xcrun', ['nm', '-gjU', resolve(appPath, name)], { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 })
        .split('\n').map((line) => line.trim().split(/\s+/).at(-1)),
    ))
    const exports = [
      'ffi_abi',
      'version',
      'detect',
      'support',
      'torrent_details_async',
      'queue_list',
      'queue_add',
      'queue_run',
      'queue_run_async',
      'queue_run_with_options_async',
      'queue_run_queued_async',
      'queue_run_status',
      'queue_run_forget',
      'queue_pause',
      'queue_resume',
      'queue_remove',
      'queue_reset',
      'string_free',
    ]
    const missing = exports.filter((name) => !symbols.has(`_fluxdown_${name}`))
    if (missing.length) {
      fail(`${relativeAppPath} is missing FFI exports: ${missing.join(', ')}`)
    } else {
      console.log(`ok ffi  ${relativeAppPath} (${exports.length} linked exports)`)
    }
  } catch (error) {
    fail(`cannot inspect iOS FFI symbols: ${error.message}`)
  }
}

function verifyAndroidArchiveAbi(relativePath) {
  const archivePath = resolve(root, relativePath)
  if (!existsSync(archivePath)) return
  const knownAbis = ['arm64-v8a', 'armeabi-v7a', 'x86_64']
  try {
    const entries = execFileSync('unzip', ['-Z1', archivePath], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 })
      .split('\n')
      .map((entry) => entry.trim())
      .filter(Boolean)
    const includedAbis = new Set(
      entries.flatMap((entry) => knownAbis.filter((abi) => entry.includes(`/${abi}/`))),
    )
    if (!includedAbis.has('arm64-v8a')) {
      fail(`${relativePath} does not contain arm64-v8a native libraries`)
      return
    }
    const unexpected = [...includedAbis].filter((abi) => abi !== 'arm64-v8a')
    if (unexpected.length > 0) {
      fail(`${relativePath} contains unexpected Android ABIs: ${unexpected.join(', ')}`)
      return
    }
    console.log(`ok abi   ${relativePath} (arm64-v8a only)`)
  } catch (error) {
    fail(`cannot inspect Android ABI contents: ${relativePath}: ${error.message}`)
  }
}

function verifyCiConfig() {
  const workflow = readFileSync(resolve(root, '.github/workflows/build.yml'), 'utf8')
  const onBlock = extractTopLevelBlock(workflow, 'on')

  if (!/^\s{2}workflow_dispatch:\s*$/m.test(onBlock)) {
    fail('.github/workflows/build.yml must keep workflow_dispatch as the only build trigger')
  }

  const triggerNames = [...onBlock.matchAll(/^\s{2}([A-Za-z_][\w-]*):\s*$/gm)].map((match) => match[1])
  const forbiddenTriggers = triggerNames.filter((name) => name !== 'workflow_dispatch')
  if (forbiddenTriggers.length > 0) {
    fail(`.github/workflows/build.yml must not auto-run on ${forbiddenTriggers.join(', ')}`)
  }

  if (!/run_mode:\s*\n\s+description:\s+"只在明确需要打包或发版时选择；普通代码推送不要运行"\s*\n\s+required:\s+true\s*\n\s+type:\s+choice\s*\n\s+default:\s+package\s*\n\s+options:\s*\n\s+- package\s*\n\s+- release\s*\n\s+- mobile-release/m.test(onBlock)) {
    fail('.github/workflows/build.yml must require an explicit package/release/mobile-release manual mode')
  }

  if (!/^concurrency:\s*$/m.test(workflow) || !/^\s{2}cancel-in-progress:\s*true\s*$/m.test(workflow)) {
    fail('.github/workflows/build.yml must cancel duplicate manual build runs for the same ref')
  }

  if (!/^\s{2}preflight:\s*$/m.test(workflow) || !/Release mode must run on a v\* tag ref/.test(workflow)) {
    fail('.github/workflows/build.yml must fail release modes early when the ref is not a v* tag')
  }

  if (!/inputs\.run_mode == 'release' && startsWith\(github\.ref, 'refs\/tags\/v'\)/.test(workflow)) {
    fail('.github/workflows/build.yml release job must require release mode on a v* tag ref')
  }

  if (!/inputs\.run_mode == 'mobile-release' && startsWith\(github\.ref, 'refs\/tags\/v'\)/.test(workflow)) {
    fail('.github/workflows/build.yml mobile release job must require mobile-release mode on a v* tag ref')
  }

  for (const required of [
    'Formal release requires a stable vX.Y.Z tag.',
    'Mobile prerelease requires a prerelease tag.',
    '正式发布必须配置签名密钥，禁止回退到调试证书。',
    'Verify Android release certificate',
    'test "$(gh release view "$GITHUB_REF_NAME" --json isPrerelease --jq .isPrerelease)" = true',
    'cargo install cargo-ndk --version 4.1.2 --locked',
    'sdk_manager="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"',
    '"$sdk_manager" "ndk;28.2.13676358" "build-tools;36.0.0"',
  ]) {
    if (!workflow.includes(required)) fail(`Release guard missing: ${required}`)
  }
  const rustPin = readFileSync(resolve(root, 'rust-toolchain.toml'), 'utf8').match(/channel = "([^"]+)"/)?.[1]
  if (!rustPin || (workflow.match(new RegExp(`toolchain: '${rustPin.replaceAll('.', '\\.')}'`, 'g')) ?? []).length !== 4) {
    fail('All four CI Rust jobs must match rust-toolchain.toml')
  }
  console.log('ok ci   .github/workflows/build.yml manual-only, signing and release-channel guards')
}

function extractTopLevelBlock(source, key) {
  const lines = source.split(/\r?\n/)
  const start = lines.findIndex((line) => line === `${key}:`)
  if (start === -1) {
    fail(`.github/workflows/build.yml is missing top-level ${key}: block`)
    return ''
  }

  const block = []
  for (let index = start + 1; index < lines.length; index += 1) {
    const line = lines[index]
    // long: workflow 触发策略只允许手动入口；遇到下一个顶层键时停止，避免把 jobs 内的配置误判为触发事件。
    if (/^[A-Za-z_][\w-]*:\s*$/.test(line)) {
      break
    }
    block.push(line)
  }
  return block.join('\n')
}

if (profile === 'file') {
  for (const relativePath of extra) {
    verify('file', relativePath)
  }
} else if (profile === 'dir') {
  for (const relativePath of extra) {
    verify('dir', relativePath)
  }
} else if (profile === 'glob') {
  for (const relativePattern of extra) {
    verify('glob', relativePattern)
  }
} else if (profiles[profile]) {
  for (const [kind, relativePath] of profiles[profile]) {
    verify(kind, relativePath)
  }
  if (profile === 'ci-config') {
    verifyCiConfig()
  }
  if (profile === 'ios-simulator' || profile === 'ios-device-unsigned') {
    verifyIosFfiSymbols(profiles[profile][0][1])
  }
  if (profile === 'android' || profile === 'local') {
    verifyAndroidArchiveAbi('apps/mobile/build/app/outputs/flutter-apk/app-release.apk')
    verifyAndroidArchiveAbi('apps/mobile/build/app/outputs/bundle/release/app-release.aab')
  }
  if (profile === 'release') {
    verifyAndroidArchiveAbi(`${releaseDir}/mobile/android/${androidApkName}`)
    verifyAndroidArchiveAbi(`${releaseDir}/mobile/android/${androidAabName}`)
  }
} else {
  console.error(`unknown artifact verification profile: ${profile}`)
  console.error(`known profiles: ${Object.keys(profiles).join(', ')}, file, dir`)
  process.exitCode = 1
}
