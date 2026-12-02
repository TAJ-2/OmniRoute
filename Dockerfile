FROM node:26.13.0-trixie-slim AS base
WORKDIR /app

ARG APT_MIRROR=http://deb.debian.org
ARG NPM_REGISTRY=
ARG NODE_DIST_URL=

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
  --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
  sed -i -E "s|https?://deb.debian.org|${APT_MIRROR}|g" /etc/apt/sources.list.d/debian.sources \
  && if [ -n "${NPM_REGISTRY}" ]; then npm config set registry "${NPM_REGISTRY}"; fi \
  && apt-get update \
  && apt-get upgrade -y \
  && apt-get install -y --no-install-recommends libsecret-1-0 ca-certificates \
  && rm -rf /var/lib/apt/lists/*

RUN npm install -g --ignore-scripts --no-audit --no-fund npm@11.15.0 \
  && test "$(npm --version)" = 11.15.0 \
  && npm --version

RUN set -eux; \
  npm install --prefix /tmp/npm-cve-patch --no-audit --no-fund --ignore-scripts \
    --install-strategy=nested \
    brace-expansion@5.0.12 ip-address@10.7.4 postcss-selector-parser@7.1.6 tar@7.5.22 undici@6.29.1; \
  for pkg in brace-expansion ip-address postcss-selector-parser tar undici; do \
    test -d "/usr/local/lib/node_modules/npm/node_modules/$pkg"; \
    rm -rf "/usr/local/lib/node_modules/npm/node_modules/$pkg"; \
    cp -R "/tmp/npm-cve-patch/node_modules/$pkg" \
      "/usr/local/lib/node_modules/npm/node_modules/$pkg"; \
  done; \
  rm -rf /tmp/npm-cve-patch; \
  node -e "for (const p of ['brace-expansion','ip-address','postcss-selector-parser','tar','undici']) console.log(p, require('/usr/local/lib/node_modules/npm/node_modules/'+p+'/package.json').version);"; \
  npm --version; \
  npm cache clean --force

FROM base AS builder
ARG NODE_DIST_URL=

ENV NEXT_TELEMETRY_DISABLED=1

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
  --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
  apt-get update \
  && apt-get install -y --no-install-recommends python3 make g++ \
  && rm -rf /var/lib/apt/lists/*

COPY package.json package-lock.json .npmrc ./
COPY open-sse/package.json ./open-sse/package.json
COPY packages/browser-pool/package.json ./packages/browser-pool/package.json
COPY packages/ui-kit/package.json ./packages/ui-kit/package.json
COPY scripts/build/postinstall.mjs ./scripts/build/postinstall.mjs
COPY scripts/build/postinstallSupport.mjs ./scripts/build/postinstallSupport.mjs
COPY scripts/build/native-binary-compat.mjs ./scripts/build/native-binary-compat.mjs

ENV NPM_CONFIG_LEGACY_PEER_DEPS=true

RUN test -f package-lock.json \
  || (echo "package-lock.json is required for reproducible Docker builds" >&2 && exit 1)

RUN --mount=type=cache,target=/root/.npm \
  npm ci --include=optional --no-audit --no-fund --legacy-peer-deps --ignore-scripts \
  && (cd node_modules/better-sqlite3 \
      && if [ -n "${NODE_DIST_URL}" ]; then export NODEJS_ORG_MIRROR="${NODE_DIST_URL}"; fi \
      && node /usr/local/lib/node_modules/npm/node_modules/node-gyp/bin/node-gyp.js rebuild --force_build=1) \
  && test -f node_modules/better-sqlite3/build/Release/better_sqlite3.node \
  && node -e "require('better-sqlite3')(':memory:').close()" \
  && node -e "const wreq=require('wreq-js'); if(typeof wreq.createTransport!=='function') process.exit(1)"

ARG OMNIROUTE_USE_TURBOPACK=0
ENV OMNIROUTE_USE_TURBOPACK="${OMNIROUTE_USE_TURBOPACK}"

ARG OMNIROUTE_BASE_PATH=""
ENV OMNIROUTE_BASE_PATH=$OMNIROUTE_BASE_PATH

ARG DASHBOARD_ALLOW_EMBED=""
ENV DASHBOARD_ALLOW_EMBED=$DASHBOARD_ALLOW_EMBED

ENV OMNIROUTE_MITM_STUB=1

ARG OMNIROUTE_BUILD_MEMORY_MB=6144
ENV NODE_OPTIONS="--max-old-space-size=${OMNIROUTE_BUILD_MEMORY_MB}"

ARG OMNIROUTE_BUILD_WORKERS=1
ENV CIRCLE_NODE_TOTAL=${OMNIROUTE_BUILD_WORKERS}

ARG OMNIROUTE_WEBPACK_BUILD_CACHE=""
ENV OMNIROUTE_WEBPACK_BUILD_CACHE=$OMNIROUTE_WEBPACK_BUILD_CACHE

COPY . ./
RUN node scripts/ci/verify-ci-install.mjs

RUN --mount=type=cache,target=/app/.build/next/cache \
  mkdir -p /app/data \
  && npm run build \
  && node --input-type=module -e "import { createRequire } from 'node:module'; import { pathToFileURL } from 'node:url'; const standaloneRoot = '/app/.build/next/standalone/node_modules/'; const require = createRequire('/app/.build/next/standalone/package.json'); for (const pkg of ['@atjsh/llmlingua-2', '@huggingface/transformers', 'js-tiktoken']) { const resolved = require.resolve(pkg); if (!resolved.startsWith(standaloneRoot)) throw new Error(pkg + ' resolved outside standalone: ' + resolved); await import(pathToFileURL(resolved).href); } const onnxRuntime = require.resolve('onnxruntime-node'); if (!onnxRuntime.startsWith(standaloneRoot)) throw new Error('onnxruntime-node resolved outside standalone: ' + onnxRuntime); await import(pathToFileURL(onnxRuntime).href);"

FROM cgr.dev/chainguard/wolfi-base:latest@sha256:37b0731176b66bf79b928f00b7f0c650d18c633a862ac6b131eef58d2072e709 AS runtime-os
WORKDIR /app

RUN apk add --no-cache nodejs-26 npm-12 libsecret libstdc++ ca-certificates-bundle tzdata \
  && addgroup -g 1000 node \
  && adduser -u 1000 -G node -h /home/node -s /bin/sh -D node \
  && node -e "const [a,b,c]=process.versions.node.split('.').map(Number); if (a<26 || (a===26 && (b<12 || (b===12 && c<1)))) { console.error('node ' + process.version + ' is below the 26.12.1 floor'); process.exit(1); } console.log('node', process.version);" \
  && npm --version

FROM runtime-os AS runner-base

ARG OMNIROUTE_INSTALL_FFMPEG=0
RUN if [ "$OMNIROUTE_INSTALL_FFMPEG" = "1" ]; then \
      apk add --no-cache ffmpeg; \
    fi

LABEL org.opencontainers.image.title="omniroute" \
  org.opencontainers.image.description="Unified AI proxy — route any LLM through one endpoint" \
  org.opencontainers.image.url="https://omniroute.online" \
  org.opencontainers.image.source="https://github.com/cheaper-inference/OmniRoute" \
  org.opencontainers.image.licenses="MIT"

ENV NODE_ENV=production
ENV PORT=20128
ENV HOSTNAME=0.0.0.0
ENV OMNIROUTE_MEMORY_MB=1024
ENV NODE_OPTIONS="--max-old-space-size=${OMNIROUTE_MEMORY_MB}"
ENV DATA_DIR=/app/data

RUN mkdir -p /app/data /run/codex-appserver /home/node/.codex \
  && chown node:node /app /app/data /run/codex-appserver /home/node/.codex

ENV REQUIRE_API_KEY=true

COPY --chown=node:node --from=builder /app/.build/next/standalone ./
COPY --chown=node:node --from=builder /app/node_modules/better-sqlite3 ./node_modules/better-sqlite3
RUN test -f /app/node_modules/better-sqlite3/build/Release/better_sqlite3.node

ENV OMNIROUTE_MIGRATIONS_DIR=/app/migrations

COPY --chown=node:node --from=builder /app/scripts/dev/healthcheck.mjs ./healthcheck.mjs
COPY --chown=node:node --from=builder /app/LICENSE ./LICENSE

EXPOSE 20128

USER node

COPY --chmod=755 scripts/check-permissions.sh /app/check-permissions.sh
ENTRYPOINT ["/app/check-permissions.sh"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD ["node", "healthcheck.mjs"]

CMD ["node", "dev/run-standalone.mjs"]

FROM runner-base AS runner-web

USER root

COPY --from=builder /app/node_modules/playwright-core ./node_modules/playwright-core
COPY --from=builder /app/node_modules/playwright ./node_modules/playwright

ENV PLAYWRIGHT_BROWSERS_PATH=/home/node/.cache/ms-playwright
RUN apk add --no-cache fontconfig font-liberation font-opensans gtk-3 mesa mesa-glx \
     so:libnss3.so so:libnssutil3.so so:libsmime3.so so:libnspr4.so \
     so:libX11.so.6 so:libXcomposite.so.1 so:libXdamage.so.1 so:libXext.so.6 so:libXfixes.so.3 \
     so:libXrandr.so.2 so:libasound.so.2 so:libatk-1.0.so.0 so:libatk-bridge-2.0.so.0 so:libatspi.so.0 \
     so:libcairo.so.2 so:libcups.so.2 so:libdbus-1.so.3 so:libexpat.so.1 so:libgbm.so.1 \
     so:libglib-2.0.so.0 so:libpango-1.0.so.0 so:libxcb.so.1 so:libxkbcommon.so.0 so:libudev.so.1 \
     xvfb xkbcomp xkeyboard-config \
  && install -d -o node -g node -m 0755 /tmp/.X11-unix \
  && node node_modules/playwright/cli.js install chromium \
  && for bin in "$PLAYWRIGHT_BROWSERS_PATH"/*/*/chrome "$PLAYWRIGHT_BROWSERS_PATH"/*/*/chrome-headless-shell; do \
       missing="$(/lib/ld-linux-*.so.* --list "$bin" 2>&1 | grep 'not found' || true)"; \
       if [ -n "$missing" ]; then echo "$bin is missing libraries:"; echo "$missing"; exit 1; fi; \
     done \
  && ln -sf "$(node -e 'process.stdout.write(require("playwright-core").chromium.executablePath())')" /usr/bin/chromium \
  && /usr/bin/chromium --version \
  && chown -R node:node /home/node/.cache

ENV PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH=/usr/bin/chromium

USER node

FROM runner-base AS runner-cli-core

USER root

COPY --from=builder /app/node_modules/playwright-core ./node_modules/playwright-core
COPY --from=builder /app/node_modules/playwright ./node_modules/playwright

RUN apk add --no-cache git openssh-client \
  && git config --system url."https://github.com/".insteadOf "ssh://git@github.com/"

RUN --mount=type=cache,target=/root/.npm \
  npm install -g --ignore-scripts --include=optional --no-audit --no-fund @openai/codex@0.165.0 \
  && npm install -g --ignore-scripts --include=optional --no-audit --no-fund @anthropic-ai/claude-code@2.1.260 \
  && npm install -g --ignore-scripts --include=optional --no-audit --no-fund droid@0.212.0 \
  && npm install -g --ignore-scripts --include=optional --no-audit --no-fund openclaw@2026.9.1 \
  && npm install -g --ignore-scripts --include=optional --no-audit --no-fund @qoder-ai/qodercli@1.1.63

RUN node "$(npm root --global)/@anthropic-ai/claude-code/install.cjs"
RUN node "$(npm root --global)/openclaw/scripts/postinstall-bundled-plugins.mjs"

USER node

RUN codex --version \
  && claude --version \
  && droid --version \
  && openclaw --version \
  && qodercli --version

FROM runner-cli-core AS runner-cli-no-docker

FROM runner-cli-core AS runner-cli

USER root

RUN apk add --no-cache docker-cli docker-compose

USER node
