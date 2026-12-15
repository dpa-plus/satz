import assert from 'node:assert/strict'
import fs from 'node:fs'
import test from 'node:test'
import { guard, type PresetLevel } from '../src/core/cleanup'
import { runCleanup } from '../src/core/cleanupRequest'

interface Case { input: string; output: string; accept?: 'all' | 'flexible'; vocabulary?: string[] }
const cases = JSON.parse(fs.readFileSync(new URL('../../Tests/Fixtures/cleanup-meaning-cases.json', import.meta.url), 'utf8')) as Case[]
const levels: PresetLevel[] = ['punctuation', 'light', 'smooth', 'polished']

for (const item of cases) test('cleanup meaning: ' + item.input, async () => {
  for (const level of levels) {
    const expected = item.accept === 'all' || (item.accept === 'flexible' && level !== 'punctuation')
    assert.equal(guard(item.input, item.output, level, item.vocabulary), expected, level)
    if (!item.accept) {
      const result = await runCleanup({ provider: 'custom', model: 'test', base: 'http://localhost/v1', key: null, level,
        text: item.input, vocabulary: item.vocabulary ?? [], customPrompt: '' },
      async () => new Response(JSON.stringify({ choices: [{ message: { content: item.output }, finish_reason: 'stop' }] })))
      assert.equal(result.kind === 'failed' && result.reason, 'rejected', level)
    }
  }
  assert.equal(guard(item.input, item.output, 'custom', item.vocabulary), true)
})
