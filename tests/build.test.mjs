import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { globSync } from 'node:fs'
import { resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import test from 'node:test'

const root = fileURLToPath(new URL('../', import.meta.url))

await test('build preserves the module paths used by Node and Sapphire', () => {
  const expected = globSync(
    ['src/index.ts', 'src/commands/**/*.ts', 'src/listeners/**/*.ts'],
    { cwd: root },
  )
    .map((file) => file.replaceAll('\\', '/').replace(/\.ts$/, '.js'))
    .toSorted()
  const actual = globSync(
    ['src/index.js', 'src/commands/**/*.js', 'src/listeners/**/*.js'],
    { cwd: resolve(root, 'dist') },
  )
    .map((file) => file.replaceAll('\\', '/'))
    .toSorted()

  assert.deepEqual(actual, expected)
  for (const file of globSync('**/*.js', { cwd: resolve(root, 'dist') })) {
    const result = spawnSync(process.execPath, ['--check', `dist/${file}`], {
      cwd: root,
      encoding: 'utf8',
      timeout: 10_000,
    })
    assert.equal(result.status, 0, `${file}\n${result.stderr}`)
  }
})
