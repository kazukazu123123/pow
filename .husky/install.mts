import { existsSync, writeFileSync } from 'node:fs'

// Skip Husky install in production and CI
if (process.env['NODE_ENV'] === 'production' || process.env['CI'] === 'true') {
  process.exit(0)
}
const husky = (await import('husky')).default
console.log(husky())

if (existsSync('.husky/_/h')) {
  writeFileSync(
    '.husky/_/post-index-change',
    '#!/usr/bin/env sh\n. "$(dirname "$0")/h"\n',
    { mode: 0o755 },
  )
}
