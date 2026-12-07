import { defineConfig } from 'tsdown'

export default defineConfig({
  entry: ['src/index.ts', 'src/commands/**/*.ts', 'src/listeners/**/*.ts'],
  root: '.',
  outDir: 'dist',
  format: 'esm',
  platform: 'node',
  fixedExtension: false,
  target: 'es2022',
  tsconfig: 'tsconfig-build.json',
  deps: { neverBundle: true },
  dts: false,
})
