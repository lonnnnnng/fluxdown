import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { ffiExports, missingFfiExports } from './ffi-exports.mjs'

test('all Rust C exports are retained by iOS and covered by artifact checks', () => {
  const source = ['../crates/fluxdown-ffi/src/lib.rs', '../crates/fluxdown-ffi/src/queue_api.rs', '../crates/fluxdown-ffi/src/preview.rs'].map(path => readFileSync(new URL(path, import.meta.url), 'utf8')).join('\n')
  const declared = [...source.matchAll(/pub extern "C" fn fluxdown_(\w+)/g)].map(match => match[1]).sort()
  assert.deepEqual([...ffiExports].sort(), declared)
  const config = readFileSync(new URL('../apps/mobile/ios/Flutter/FluxDownFfi.xcconfig', import.meta.url), 'utf8')
  for (const name of ffiExports) assert.ok(config.includes(`-Wl,-u,_fluxdown_${name}`), name)
})
test('symbol check rejects missing and similarly named exports', () => {
  const symbols = ffiExports.map(name => `0000 T fluxdown_${name}`).join('\n')
  assert.deepEqual(missingFfiExports(symbols), [])
  assert.deepEqual(missingFfiExports(symbols.replace('fluxdown_queue_delta', 'fluxdown_queue_delta_extra')), ['queue_delta'])
})
