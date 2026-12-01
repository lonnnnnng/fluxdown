import { execFileSync } from 'node:child_process'
import { existsSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir, homedir } from 'node:os'
import { join } from 'node:path'

export const ffiExports = [
  'ffi_abi', 'version', 'detect', 'support', 'torrent_details_async',
  'queue_list', 'queue_add', 'queue_upsert', 'queue_upsert_many', 'queue_run',
  'queue_run_async', 'queue_run_with_options_async', 'queue_run_queued_async',
  'queue_run_status', 'queue_run_forget', 'queue_pause', 'queue_resume',
  'queue_remove', 'queue_reset', 'string_free', 'hls_variants_async',
  'bandwidth_reserve', 'queue_maintenance', 'queue_operate_many',
  'torrent_runtime_details', 'queue_delta', 'queue_remove_many',
  'preview_cancel',
]

export function missingFfiExports(symbolText, prefix = '') {
  const symbols = new Set(symbolText.split(/\r?\n/).map(line => line.trim().split(/\s+/).at(-1)))
  return ffiExports.filter(name => !symbols.has(`${prefix}fluxdown_${name}`))
}

export function verifyAndroidFfi(archivePath, entries) {
  const matches = entries.filter(entry => /(?:^|\/)lib\/arm64-v8a\/libfluxdown_ffi\.so$/.test(entry))
  if (matches.length !== 1) throw new Error('APK/AAB 必须包含且仅包含一份 arm64 Rust FFI 库')
  const sdk = process.env.ANDROID_HOME ?? process.env.ANDROID_SDK_ROOT ?? join(homedir(), 'Library/Android/sdk')
  const ndk = process.env.ANDROID_NDK_HOME ?? join(sdk, 'ndk/28.2.13676358')
  const prebuilts = join(ndk, 'toolchains/llvm/prebuilt')
  const host = readdirSync(prebuilts).find(name => name.startsWith(process.platform === 'darwin' ? 'darwin-' : process.platform === 'win32' ? 'windows-' : 'linux-'))
  const nm = join(prebuilts, host ?? '', 'bin', process.platform === 'win32' ? 'llvm-nm.exe' : 'llvm-nm')
  if (!host || !existsSync(nm)) throw new Error('需要 Android NDK llvm-nm 检查最终 FFI 导出')
  const directory = mkdtempSync(join(tmpdir(), 'fluxdown-ffi-check-'))
  try {
    // 作者: long。检查实际打入APK/AAB的库，不能用主机测试库或旧jniLibs替代最终制品。
    const library = join(directory, 'libfluxdown_ffi.so')
    writeFileSync(library, execFileSync('unzip', ['-p', archivePath, matches[0]], { maxBuffer: 128 * 1024 * 1024 }))
    const missing = missingFfiExports(execFileSync(nm, ['-D', '--defined-only', library], { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 }))
    if (missing.length) throw new Error(`Android FFI 缺少导出: ${missing.join(', ')}`)
  } finally {
    rmSync(directory, { recursive: true, force: true })
  }
}
