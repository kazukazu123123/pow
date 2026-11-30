# syntax=docker/dockerfile:1.28.0@sha256:bb22d9815c728170f72750f4e5b0d672e06176142e1d602c7e66c050100b7e5b

# バージョンは package.json の devEngines.packageManager と揃える。
FROM ghcr.io/pnpm/pnpm:12.16.1@sha256:33081d3d2c96ba582d316cfd630f0f43961d9c60ff919b50edd1835a1462976b AS pnpm
# => /opt/pnpm, /opt/pnpm/pnpm

FROM buildpack-deps:26.10@sha256:1842c8766efc4bc743374913dbb2196ef9da2b8f1ba6fbbb68594ba7086a65ab AS pnpm-base
ENV PNPM_HOME=/pnpm
ENV PNPM_CONFIG_STORE_DIR=/pnpm-store
ENV PNPM_CONFIG_CACHE_DIR=/pnpm-cache
COPY --link --from=pnpm /opt/pnpm /opt/pnpm
RUN ln -s /opt/pnpm/pnpm /usr/local/bin/pnpm
# => /opt/pnpm, /usr/local/bin/pnpm（symlink）

FROM scratch AS tini-amd64
ADD --checksum=sha256:c5b0666b4cb676901f90dfcb37106783c5fe2077b04590973b885950611b30ee --chmod=0755 \
    https://github.com/krallin/tini/releases/download/v0.19.0/tini-static-amd64 /tini
FROM scratch AS tini-arm64
ADD --checksum=sha256:eae1d3aa50c48fb23b8cbdf4e369d0910dfc538566bfd09df89a774aa84a48b9 --chmod=0755 \
    https://github.com/krallin/tini/releases/download/v0.19.0/tini-static-arm64 /tini
FROM tini-${TARGETARCH} AS tini
# => /tini（0755）

# cache mount は中身を保証しない。後続段は store と cache の中身を前提にしているので使えない。
# store と cache は ENV の位置のままレイヤーに載る。このステージだけは hardlink import と /out への rename のため /work を tmpfs にしない。
FROM pnpm-base AS fetch-deps
WORKDIR /work
ENV PNPM_CONFIG_PACKAGE_IMPORT_METHOD=hardlink
RUN --mount=type=tmpfs,target=/tmp \
    --mount=type=tmpfs,target=/root/.cache \
    --mount=type=bind,source=pnpm-lock.yaml,target=pnpm-lock.yaml \
    --mount=type=bind,source=pnpm-workspace.yaml,target=pnpm-workspace.yaml \
<<EOF
#!/bin/bash
set -o errexit -o nounset -o xtrace -o pipefail

pnpm fetch

mkdir /out
mv node_modules /out
EOF
# => /out/node_modules, /pnpm-store, /pnpm-cache

# fetch はルートの node_modules を作らないので bind で受ける（install が書き込むので readwrite）。
# store の中身は使わない（offline でも再取得しない）が、骨組み（index.db と空のシャード）は作られるので tmpfs に捨てる。
FROM pnpm-base AS dev-deps
WORKDIR /work
ENV PNPM_CONFIG_PACKAGE_IMPORT_METHOD=copy
RUN --mount=type=tmpfs,target=/work \
    --mount=type=tmpfs,target=/tmp \
    --mount=type=tmpfs,target=/pnpm-store \
    --mount=type=bind,from=fetch-deps,source=/out/node_modules,target=node_modules,readwrite \
    --mount=type=bind,from=fetch-deps,source=/pnpm-cache,target=/pnpm-cache \
    --mount=type=bind,source=package.json,target=package.json \
    --mount=type=bind,source=pnpm-lock.yaml,target=pnpm-lock.yaml \
    --mount=type=bind,source=pnpm-workspace.yaml,target=pnpm-workspace.yaml \
<<EOF
#!/bin/bash
set -o errexit -o nounset -o xtrace -o pipefail

pnpm install --frozen-lockfile --offline --ignore-scripts

mkdir /out
cp --archive --parents node_modules /out
EOF
# node_modules はマウントポイントなので mv できない。cp --archive --parents で /out へ複製する。
# => /out/node_modules

# prisma generate は schema.prisma と node_modules の client 版にだけ依存し、src を読まない
FROM pnpm-base AS generate
WORKDIR /work
# 無効化しないと run の前に pnpm が再インストールを始め、マウントしていない .husky/ の prepare を実行して落ちる。
ENV PNPM_CONFIG_VERIFY_DEPS_BEFORE_RUN=false
# prisma の engine は node_modules 配下にダウンロードされるので、その bind に readwrite を付ける。
RUN --mount=type=tmpfs,target=/work \
    --mount=type=tmpfs,target=/tmp \
    --mount=type=tmpfs,target=/pnpm-cache \
    --mount=type=tmpfs,target=/root/.cache \
    --mount=type=bind,from=dev-deps,source=/out/node_modules,target=node_modules,readwrite \
    --mount=type=bind,source=package.json,target=package.json \
    --mount=type=bind,source=prisma/schema.prisma,target=prisma/schema.prisma \
<<EOF
#!/bin/bash
set -o errexit -o nounset -o xtrace -o pipefail

pnpm db:generate

mkdir /out
cp --archive --parents src/generated /out
EOF
# => /out/src/generated

# generate 済みのクライアントは src/generated へ bind で重ねる（コンテキスト側は .dockerignore で除外済み）。
# src の bind を読み取り専用にすると src/generated のマウントポイントが作れないので readwrite を付ける。
FROM pnpm-base AS build
WORKDIR /work
ENV PNPM_CONFIG_VERIFY_DEPS_BEFORE_RUN=false
RUN --mount=type=tmpfs,target=/work \
    --mount=type=tmpfs,target=/tmp \
    --mount=type=tmpfs,target=/pnpm-cache \
    --mount=type=tmpfs,target=/root/.cache \
    --mount=type=bind,from=dev-deps,source=/out/node_modules,target=node_modules \
    --mount=type=bind,source=src,target=src,readwrite \
    --mount=type=bind,from=generate,source=/out/src/generated,target=src/generated \
    --mount=type=bind,source=package.json,target=package.json \
    --mount=type=bind,source=.swcrc,target=.swcrc \
<<EOF
#!/bin/bash
set -o errexit -o nounset -o xtrace -o pipefail

pnpm build

mkdir /out
mv dist /out
EOF
# => /out/dist（swc は src/generated も取り込むので dist に engine が入る）

# 本番依存だけのツリーも fetch から直接作る（インストール済みのツリーから dev を削り切れない）。
# fetch がビルドを走らせるので、lock 済みの node をマウントする（node-gyp は pnpm 同梱のもの）。
FROM pnpm-base AS fetch-prod
WORKDIR /work
ENV PNPM_CONFIG_PACKAGE_IMPORT_METHOD=copy
RUN --mount=type=tmpfs,target=/work \
    --mount=type=tmpfs,target=/tmp \
    --mount=type=tmpfs,target=/root/.cache \
    --mount=type=bind,from=dev-deps,source=/out/node_modules/node/bin/node,target=/usr/local/bin/node \
    --mount=type=bind,from=fetch-deps,source=/pnpm-store,target=/pnpm-store \
    --mount=type=bind,from=fetch-deps,source=/pnpm-cache,target=/pnpm-cache \
    --mount=type=bind,source=pnpm-lock.yaml,target=pnpm-lock.yaml \
    --mount=type=bind,source=pnpm-workspace.yaml,target=pnpm-workspace.yaml \
<<EOF
#!/bin/bash
set -o errexit -o nounset -o xtrace -o pipefail

pnpm fetch --prod

mkdir /out
mv node_modules /out
EOF
# => /out/node_modules

# cache は install 中にしか要らないので fetch-deps から受ける。install が書き込むので readwrite。
# store の中身は使わない（offline でも再取得しない）が、骨組み（index.db と空のシャード）は作られるので tmpfs に捨てる。
FROM pnpm-base AS prod-deps
WORKDIR /work
ENV PNPM_CONFIG_PACKAGE_IMPORT_METHOD=copy
RUN --mount=type=tmpfs,target=/work \
    --mount=type=tmpfs,target=/tmp \
    --mount=type=tmpfs,target=/pnpm-store \
    --mount=type=bind,from=fetch-prod,source=/out/node_modules,target=node_modules,readwrite \
    --mount=type=bind,from=fetch-deps,source=/pnpm-cache,target=/pnpm-cache \
    --mount=type=bind,source=package.json,target=package.json \
    --mount=type=bind,source=pnpm-lock.yaml,target=pnpm-lock.yaml \
    --mount=type=bind,source=pnpm-workspace.yaml,target=pnpm-workspace.yaml \
<<EOF
#!/bin/bash
set -o errexit -o nounset -o xtrace -o pipefail

pnpm install --frozen-lockfile --offline --prod --ignore-scripts

mkdir /out
cp --archive --parents node_modules /out
EOF
# => /out/node_modules

FROM gcr.io/distroless/cc-debian13:nonroot@sha256:e792ab3d241a468a4fd7519ddbbebe66b49b5f365771716ea688ad40b6c6f1c2 AS runner
ENV NODE_ENV=production
ENV PNPM_HOME=/pnpm
ENV PATH="$PNPM_HOME/bin:$PATH"
ENV PNPM_CONFIG_SHELL_EMULATOR=true
# 起動時に disk / network へ触らせないための無効化（読み取り専用の本番ツリーが前提）
ENV PNPM_CONFIG_VERIFY_DEPS_BEFORE_RUN=false
ENV PNPM_CONFIG_PM_ON_FAIL=ignore
ENV PNPM_CONFIG_UPDATE_NOTIFIER=false
WORKDIR /app
COPY --link --from=pnpm /opt/pnpm/pnpm /pnpm/bin/pnpm
COPY --link --from=tini /tini /usr/local/bin/tini
# lock 済みの node は dev ツリーにしか無い（fetch --prod は runtime を除外する）。
# pnpm は PATH から node を引くので、node_modules ではなく /usr/local/bin に置く。
COPY --link --from=dev-deps /out/node_modules/node/bin/node /usr/local/bin/node
COPY --link --from=prod-deps /out/ ./
COPY --link --from=build /out/ ./
COPY --link package.json pnpm-workspace.yaml ./
# PID 1 は tini。SHELL_EMULATOR=true の pnpm は TERM を子に転送しないので、tini 無しだと猶予明けに SIGKILL で 137 終了（実測）。
# -g はプロセスグループへ送る指定。無いと pnpm だけに届いて node のハンドラ（src/index.ts）が走らない。
ENTRYPOINT ["/usr/local/bin/tini", "-g", "--"]
CMD ["pnpm", "start"]
# => /app/node_modules, /app/dist, /app/package.json, /app/pnpm-workspace.yaml, /usr/local/bin/tini, /usr/local/bin/node, /pnpm/bin/pnpm
