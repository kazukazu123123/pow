import { defineConfig } from 'oxfmt'

export default defineConfig({
  semi: false,
  trailingComma: 'all',
  singleQuote: true,
  printWidth: 80,
  sortPackageJson: false,
  ignorePatterns: ['pnpm-lock.yaml', 'prisma/migrations', '*.md'],
})
