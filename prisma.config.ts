import 'dotenv/config'

import { defineConfig } from 'prisma/config'

const { DATABASE_URL, SHADOW_DATABASE_URL } = process.env

export default defineConfig({
  schema: 'prisma/schema.prisma',
  migrations: {
    path: 'prisma/migrations',
  },
  datasource: {
    ...(DATABASE_URL && { url: DATABASE_URL }),
    ...(SHADOW_DATABASE_URL && { shadowDatabaseUrl: SHADOW_DATABASE_URL }),
  },
})
