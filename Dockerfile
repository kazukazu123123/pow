# syntax=docker/dockerfile:1.29.0@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# 実行環境（distroless cc-debian13）と OpenSSL のメジャーを揃える基底。
# prisma は libssl.so.4（Ubuntu 26.10）を認識できず 1.1.x にフォールバックし、実行時の 3.0.x 要求とズレる。
FROM buildpack-deps:trixie@sha256:53cc146418fe93a530d1e2dc2deac5ed5b075e3612d5e17ab3b5f6bfaade48fb AS build-base

# devEngines.packageManager を読むための jq（buildpack-deps には無い）。
FROM ghcr.io/jqlang/jq:1.8.2@sha256:b9c68867e5766576263a222e91db3de422d802069c7af70440e667a95344e486 AS jq
# => /jq

# get.pnpm.io のインストーラー。タグが installer-<SHA> で版順を持たないので、renovate は published_at を version として更新する(.renovaterc.json)。
FROM scratch AS pnpm-installer
# renovate: depName=pnpm/get.pnpm.io published_at=2026-12-05T20:37:37Z
ADD --checksum=sha256:853da9b9fadf7304e1dfa00a2d642f6311581c4a577fa7885e599c27efd18625 \
    https://github.com/pnpm/get.pnpm.io/releases/download/installer-03bd13d95834/install.sh /install.sh
# => /install.sh

# 版の情報源は package.json の devEngines.packageManager（ghcr.io/pnpm/pnpm と違い docker と npm でズレない）。
FROM build-base AS pnpm
WORKDIR /work
# 展開先と store / cache は tmpfs の /tmp に寄せる（レイヤーに残すのは /opt/pnpm だけ）。
ENV PNPM_HOME=/tmp/pnpm-home
ENV PNPM_NO_MODIFY_PATH=1
ENV PNPM_CONFIG_UPDATE_NOTIFIER=false
ENV PNPM_CONFIG_STORE_DIR=/tmp/store
ENV PNPM_CONFIG_CACHE_DIR=/tmp/cache
# install.sh が展開したパッケージの実体（本体 ELF と、node-gyp を同梱する dist）を /opt/pnpm へ写す。
# 実体の位置はシムの # cmd-shim-target= 行から読む（v11/<hash> を決め打ちしない）。
# symlink ではなく実体ごと写す（tmpfs が消えると切れるため）。
RUN --mount=type=tmpfs,target=/work \
    --mount=type=tmpfs,target=/tmp \
    --mount=type=bind,from=jq,source=/jq,target=/usr/local/bin/jq \
    --mount=type=bind,from=pnpm-installer,source=/install.sh,target=/install.sh \
    --mount=type=bind,source=package.json,target=package.json \
<<EOF
#!/bin/bash
set -o errexit -o nounset -o xtrace -o pipefail

mkdir --parents "$PNPM_HOME/bin" /opt/pnpm
version="$(jq --exit-status --raw-output '.devEngines.packageManager | select(.name == "pnpm") | .version' package.json)"
PNPM_VERSION="$version" sh /install.sh

exe="$(sed --quiet 's/^# cmd-shim-target=//p' "$PNPM_HOME/bin/pnpm")"
[ -f "$exe" ]
cp --archive --dereference "$(dirname "$exe")/." /opt/pnpm/
test -f /opt/pnpm/dist/node_modules/node-gyp/bin/node-gyp.js
test "$(/opt/pnpm/pnpm --version)" = "$version"
EOF
# => /opt/pnpm（本体 ELF + dist。node-gyp 同梱）

FROM build-base AS pnpm-base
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

# dev だけのツリー（migrate-deps）もこの store から作るので、--dev を付けずに全依存を取得する。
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

# migrate が使うのは prisma CLI だけで、これは devDependencies にある。本番依存を積まないよう --dev で取り直す。
# fetch-deps の /out は全依存のツリーなので seed にできない（install が差分を取るだけで本番依存が残る。実測 895MB）。
# 継承するのは store と cache（offline で引くため）だけで、node_modules は fetch-deps が /out へ移してあるので空から始まる。
# schema-engine（prisma migrate deploy が使う実体）は install の script で落ちる。--ignore-scripts だけだと入らないので、fetch 側で作らせる。
FROM fetch-deps AS migrate-deps
RUN --mount=type=tmpfs,target=/tmp \
    --mount=type=tmpfs,target=/root/.cache \
    --mount=type=bind,source=package.json,target=package.json \
    --mount=type=bind,source=pnpm-lock.yaml,target=pnpm-lock.yaml \
    --mount=type=bind,source=pnpm-workspace.yaml,target=pnpm-workspace.yaml \
<<EOF
#!/bin/bash
set -o errexit -o nounset -o xtrace -o pipefail

pnpm fetch --dev --offline
pnpm install --frozen-lockfile --offline --dev --ignore-scripts

rm --recursive --force /out
mkdir /out
mv node_modules /out

# 実行環境が探す openssl-3.0.x 版でなければビルドで落とす。
find /out/node_modules -name 'schema-engine-*openssl-3.0.x*' -print -quit | grep --quiet .
EOF
# このステージは tmpfs を張らない。fetch-deps と同じ理由で /work はレイヤーのまま使い、
# node_modules をマウントポイントにしないので /out へは mv で移せる。
# => /out/node_modules（devDependencies だけのツリー。lock 済みの Node.js、prisma CLI、schema-engine を含む）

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
    --mount=type=bind,source=prisma.config.mts,target=prisma.config.mts \
<<EOF
#!/bin/bash
set -o errexit -o nounset -o xtrace -o pipefail

pnpm db:generate

mkdir /out
cp --archive --parents src/generated /out
# v7 の prisma-client はネイティブの query engine を焼かない。OpenSSL 照合は migrate 段の schema-engine のみ。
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
    --mount=type=bind,source=tsdown.config.mts,target=tsdown.config.mts \
    --mount=type=bind,source=tsconfig-app.json,target=tsconfig-app.json \
    --mount=type=bind,source=tsconfig-base.json,target=tsconfig-base.json \
<<EOF
#!/bin/bash
set -o errexit -o nounset -o xtrace -o pipefail

pnpm build

mkdir /out
mv dist /out
EOF
# => /out/dist（生成済み Prisma クライアントを含む ESM バンドル。依存パッケージは外部参照）

# 本番依存だけのツリーは deploy で作る（全依存は fetch-deps が取得済み）。
# build script は走らせる（--ignore-scripts だと ffmpeg-static の実体が入らない）。node は dev-deps から、ffmpeg は fetch-deps の side-effects cache から。
# store は読み取り専用なので --frozen-store、展開先 lockfile の検査は入力が検証済みなので --trust-lockfile で省く。
# deploy の出力（正規化された package.json と lockfile）をそのまま runner の /app にする。
FROM pnpm-base AS deploy
WORKDIR /work
ENV PNPM_CONFIG_PACKAGE_IMPORT_METHOD=copy
RUN --mount=type=tmpfs,target=/work \
    --mount=type=tmpfs,target=/tmp \
    --mount=type=tmpfs,target=/root/.cache \
    --mount=type=bind,from=dev-deps,source=/out/node_modules/node/bin/node,target=/usr/local/bin/node \
    --mount=type=bind,from=fetch-deps,source=/pnpm-store,target=/pnpm-store \
    --mount=type=bind,from=fetch-deps,source=/pnpm-cache,target=/pnpm-cache \
    --mount=type=bind,source=package.json,target=package.json \
    --mount=type=bind,source=pnpm-lock.yaml,target=pnpm-lock.yaml \
    --mount=type=bind,source=pnpm-workspace.yaml,target=pnpm-workspace.yaml \
<<EOF
#!/bin/bash
set -o errexit -o nounset -o xtrace -o pipefail

pnpm deploy --prod --offline --frozen-lockfile --frozen-store --trust-lockfile /out
EOF
# => /out/node_modules, /out/package.json, /out/pnpm-lock.yaml, /out/pnpm-workspace.yaml（本番依存だけのツリー）

# distroless cc に libatomic.so.1 は無い。ソースのパスはアーキで変わるので、固定名に畳んで持たせる。
FROM build-base AS libatomic
WORKDIR /work
RUN --mount=type=tmpfs,target=/work \
<<EOF
#!/bin/bash
set -o errexit -o nounset -o xtrace -o pipefail

mkdir --parents /out
cp --dereference "/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH)/libatomic.so.1" /out/
EOF
# => /out/libatomic.so.1

# distroless には shell が無い。prisma migrate deploy は子プロセスを張るので /bin/sh を足す。
FROM busybox:1.38-musl@sha256:80e38f9a1b39188b8bdb28879178edb322a4402b081a9aedda1924609decd6f6 AS busybox
# => /bin/busybox と applet の hardlink（/bin/sh など）

# migrate は prisma CLI しか使わず、本番依存も client も要らない。runner とは別に dev だけのツリーで組む。
FROM gcr.io/distroless/cc-debian13:nonroot@sha256:147226966a55b5d45e282d5c504872f2b0abcc2ef2a3a7eba44f8e175f872bdd AS migrate
ENV NODE_ENV=production
ENV PNPM_HOME=/pnpm
ENV PATH="$PNPM_HOME/bin:$PATH"
# 起動時に disk / network へ触らせないための無効化（runner 段と同じ理由）
ENV PNPM_CONFIG_VERIFY_DEPS_BEFORE_RUN=false
ENV PNPM_CONFIG_UPDATE_NOTIFIER=false
ENV PNPM_CONFIG_PM_ON_FAIL=ignore
WORKDIR /app
COPY --link --from=busybox /bin/ /bin/
COPY --link --from=pnpm /opt/pnpm/pnpm /pnpm/bin/pnpm
# pnpm run が PATH から引く Node.js が使う。/usr/lib は glibc の既定探索先。
COPY --link --from=libatomic /out/libatomic.so.1 /usr/lib/libatomic.so.1
# 作業段の /out は単一の成果物だけなので、中身をそのまま /app へ受ける。
COPY --link --from=migrate-deps /out/ ./
COPY --link prisma/ prisma/
COPY --link package.json pnpm-workspace.yaml prisma.config.mts ./
CMD ["pnpm", "run", "db:deploy"]
# => /app/node_modules（lock 済みの Node.js と prisma CLI を含む）, /app/prisma, /app/package.json, /app/pnpm-workspace.yaml, /app/prisma.config.mts, /pnpm/bin/pnpm, /bin/busybox, /usr/lib/libatomic.so.1

FROM gcr.io/distroless/cc-debian13:nonroot@sha256:147226966a55b5d45e282d5c504872f2b0abcc2ef2a3a7eba44f8e175f872bdd AS runner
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
# x64/arm64 とも Node.js 26 の実体が使う。
COPY --link --from=libatomic /out/libatomic.so.1 /usr/lib/libatomic.so.1
# lock 済みの node は dev ツリーにしか無い（deploy --prod は devDependencies を入れない）。
# pnpm は PATH から node を引くので、node_modules ではなく /usr/local/bin に置く。
COPY --link --from=dev-deps /out/node_modules/node/bin/node /usr/local/bin/node
COPY --link --from=deploy /out/ ./
COPY --link --from=build /out/ ./
# PID 1 は tini。SHELL_EMULATOR=true の pnpm は TERM を子に転送しないので、tini 無しだと猶予明けに SIGKILL で 137 終了（実測）。
# -g はプロセスグループへ送る指定。無いと pnpm だけに届いて node のハンドラ（src/index.ts）が走らない。
ENTRYPOINT ["/usr/local/bin/tini", "-g", "--"]
CMD ["pnpm", "start"]
# => /app/dist, /app/node_modules, /app/package.json, /app/pnpm-lock.yaml, /app/pnpm-workspace.yaml, /pnpm/bin/pnpm, /usr/local/bin/node, /usr/local/bin/tini, /usr/lib/libatomic.so.1
