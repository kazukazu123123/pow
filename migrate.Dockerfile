# syntax=docker/dockerfile:1.28.0@sha256:bb22d9815c728170f72750f4e5b0d672e06176142e1d602c7e66c050100b7e5b

# devEngines.packageManager を読むための jq（buildpack-deps には無い）。
FROM ghcr.io/jqlang/jq:1.8.2@sha256:b9c68867e5766576263a222e91db3de422d802069c7af70440e667a95344e486 AS jq
# => /jq

# get.pnpm.io のインストーラー。タグが installer-<SHA> で版順を持たないので、renovate は published_at を version として更新する(.renovaterc.json)。
FROM scratch AS pnpm-installer
# renovate: depName=pnpm/get.pnpm.io published_at=2026-11-28T19:53:22Z
ADD --checksum=sha256:8a85534e03ee001355ec1a276bed713b33f62537c20c1b4821c02c1a8f965305 \
    https://github.com/pnpm/get.pnpm.io/releases/download/installer-56ac18ea4330/install.sh /install.sh
# => /install.sh

# 版の情報源は package.json の devEngines.packageManager（ghcr.io/pnpm/pnpm と違い docker と npm でズレない）。
FROM buildpack-deps:26.10@sha256:6293c257b0fbcd30ba8142f7991d15f93228df6f4877a2ee141aee7281ba4ff8 AS pnpm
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

FROM buildpack-deps:26.10@sha256:6293c257b0fbcd30ba8142f7991d15f93228df6f4877a2ee141aee7281ba4ff8 AS pnpm-base
ENV PNPM_HOME=/pnpm
ENV PNPM_CONFIG_STORE_DIR=/pnpm-store
ENV PNPM_CONFIG_CACHE_DIR=/pnpm-cache
COPY --link --from=pnpm /opt/pnpm /opt/pnpm
RUN ln -s /opt/pnpm/pnpm /usr/local/bin/pnpm
# => /opt/pnpm, /usr/local/bin/pnpm（symlink）

# prisma CLI は devDependencies にある。本番依存を展開しないので、node-gyp を足す段は要らない。
# cache mount は中身を保証しない。後続段は store と cache の中身を前提にしているので使えない。
# store と cache は ENV の位置のままレイヤーに載る。この段だけは hardlink import と /out への rename のため /work を tmpfs にしない。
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

pnpm fetch --dev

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

pnpm install --frozen-lockfile --offline --dev --ignore-scripts

mkdir /out
cp --archive --parents node_modules /out
EOF
# node_modules はマウントポイントなので mv できない。cp --archive --parents で /out へ複製する。
# => /out/node_modules

FROM busybox:1.37-musl@sha256:5cec3fc171c87218698e85a52af7087de727372aae264a787b8112901a5b0092 AS busybox
# => /bin/busybox と applet の hardlink（/bin/sh など）

FROM gcr.io/distroless/cc-debian13:nonroot@sha256:29ee70762214fe8190cea04ef1c0a84a8365879e047ce8f911ae5a5ab2355fa2 AS runner
ENV NODE_ENV=production
ENV PNPM_HOME=/pnpm
ENV PATH="$PNPM_HOME/bin:$PATH"
# 起動時に disk / network へ触らせないための無効化（Dockerfile の runner 段と同じ理由）
ENV PNPM_CONFIG_VERIFY_DEPS_BEFORE_RUN=false
ENV PNPM_CONFIG_UPDATE_NOTIFIER=false
ENV PNPM_CONFIG_PM_ON_FAIL=ignore
WORKDIR /app
COPY --link --from=busybox /bin/ /bin/
COPY --link --from=pnpm /opt/pnpm/pnpm /pnpm/bin/pnpm
# 作業段の /out は単一の成果物だけなので、中身をそのまま /app へ受ける。
COPY --link --from=dev-deps /out/ ./
COPY --link prisma/ prisma/
COPY --link package.json pnpm-workspace.yaml ./
CMD ["pnpm", "run", "db:deploy"]
# => /app/node_modules（lock 済みの Node.js と prisma CLI を含む）, /app/prisma, /app/package.json, /app/pnpm-workspace.yaml, /pnpm/bin/pnpm, /bin/busybox
