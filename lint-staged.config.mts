// Keep the local bin paths: a bare `oxlint` fails on Windows, where pnpm's sh
// shim resolves the wrong directory when lint-staged spawns the task.
export default {
  '*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}': 'node_modules/.bin/oxlint',
  '*': 'node_modules/.bin/oxfmt --disable-nested-config --no-error-on-unmatched-pattern --write',
}
