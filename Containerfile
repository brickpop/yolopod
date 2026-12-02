# The final image is Debian slim plus only what runs. Every prebuilt tool is downloaded,
# unpacked and stripped in a build stage, so no archive, installer, cache or debug symbol
# ever lands in one of its layers (a file deleted in a later layer still takes space).

ARG UV_VERSION=latest
FROM ghcr.io/astral-sh/uv:${UV_VERSION} AS uv

# Only a source for node and npm; its unstripped node binary carries 34 MB of debug info.
FROM docker.io/library/node:26-slim AS node

FROM docker.io/library/debian:trixie-slim AS fetch
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl unzip binutils \
  && rm -rf /var/lib/apt/lists/*

# Go, pinned via build arg or resolved at build time with "latest". The test suites and
# testdata are only for testing Go itself.
FROM fetch AS go
ARG GO_VERSION=latest
RUN set -eux; \
    ver="$GO_VERSION"; \
    if [ "$ver" = "latest" ]; then ver="$(curl -fsSL https://go.dev/VERSION?m=text | head -n1)"; fi; \
    case "$ver" in go*) ;; *) ver="go$ver" ;; esac; \
    curl -fsSL "https://go.dev/dl/${ver}.linux-$(dpkg --print-architecture).tar.gz" | tar -xz -C /usr/local; \
    rm -rf /usr/local/go/test /usr/local/go/api; \
    find /usr/local/go/src -type d -name testdata -prune -exec rm -rf {} +

# Single-binary tools, collected in /out and copied into /usr/local/bin in one go.
FROM fetch AS bin
WORKDIR /out

COPY --from=node /usr/local/bin/node ./
RUN strip node \
  && ln -s ../lib/node_modules/npm/bin/npm-cli.js npm \
  && ln -s ../lib/node_modules/npm/bin/npx-cli.js npx

# Like Bun's installer: the baseline build on x64 CPUs without AVX2.
RUN set -eux; \
    case "$(dpkg --print-architecture)" in \
      arm64) a=aarch64 ;; \
      *) if grep -qw avx2 /proc/cpuinfo; then a=x64; else a=x64-baseline; fi ;; \
    esac; \
    curl -fsSL "https://github.com/oven-sh/bun/releases/latest/download/bun-linux-$a.zip" -o /tmp/bun.zip; \
    unzip -j /tmp/bun.zip "*/bun" -d .; \
    ln -s bun bunx

RUN set -eux; \
    case "$(dpkg --print-architecture)" in arm64) a=aarch64 ;; *) a=x86_64 ;; esac; \
    curl -fsSL "https://github.com/denoland/deno/releases/latest/download/deno-$a-unknown-linux-gnu.zip" -o /tmp/deno.zip; \
    unzip /tmp/deno.zip deno -d .

ARG WIKI_VERSION=v0.17.0
RUN mkdir /tmp/wiki \
  && curl -fsSL "https://github.com/agentic-wiki/wiki/releases/download/${WIKI_VERSION}/wiki_linux_$(dpkg --print-architecture).tar.gz" \
     | tar -xz -C /tmp/wiki \
  && mv /tmp/wiki/wiki .

# Foundry (forge, cast, anvil, chisel), straight from the release rather than foundryup.
ARG FOUNDRY_VERSION=1.7.1
RUN curl -fsSL "https://github.com/foundry-rs/foundry/releases/download/v${FOUNDRY_VERSION}/foundry_v${FOUNDRY_VERSION}_linux_$(dpkg --print-architecture).tar.gz" \
     | tar -xz forge cast anvil chisel \
  && strip forge cast anvil chisel

FROM docker.io/library/debian:trixie-slim

# libatomic1 is node's one library beyond Debian slim. python3-venv gives every venv its
# own pip; a global pip is refused anyway (PEP 668).
RUN apt-get update && apt-get install -y --no-install-recommends \
      libatomic1 \
      ca-certificates \
      curl \
      git \
      openssh-client \
      less \
      jq \
      make \
      unzip \
      fzf \
      ripgrep \
      nano \
      just \
      procps \
      python3 \
      python3-venv \
  && rm -rf /var/lib/apt/lists/*

# The launchers map your uid onto this user (--userns keep-id:uid=1000,gid=1000).
RUN groupadd --gid 1000 node && useradd --uid 1000 --gid node --create-home --shell /bin/bash node

COPY --from=uv /uv /uvx /usr/local/bin/
COPY --from=node /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/npm
COPY --from=go /usr/local/go /usr/local/go
COPY --from=bin /out/ /usr/local/bin/

# Global installs (npm -g, go install, deno install -g, bun add -g, uv tool install) go to
# the user's own dirs, all on PATH.
ENV NPM_CONFIG_PREFIX=/usr/local/share/npm-global \
    GOPATH=/home/node/go \
    EDITOR=nano \
    PATH=/usr/local/share/npm-global/bin:/usr/local/go/bin:/home/node/go/bin:/home/node/.deno/bin:/home/node/.bun/bin:/home/node/.local/bin:$PATH \
    DEVCONTAINER=true

# The harness config dirs are bind-mounted over these; they exist so they're owned by node.
RUN mkdir -p /usr/local/share/npm-global /home/node/.claude /home/node/.codex \
  && chown -R node:node /usr/local/share/npm-global /home/node/.claude /home/node/.codex

USER node

# The harnesses go last, because they move fastest: a version bump reuses every layer
# above. One layer each, so bumping one doesn't reinstall the other. ~/.npm (cache, logs)
# goes in the same layer that fills it.

# Codex's voice host and its GStreamer libraries (55 MB) need an audio device the
# container never has.
ARG CODEX_VERSION=latest
RUN npm install -g @openai/codex@${CODEX_VERSION} \
  && find "$NPM_CONFIG_PREFIX/lib/node_modules/@openai/codex" -type d -path '*/codex-resources/voice' -prune -exec rm -rf {} + \
  && rm -rf ~/.npm

# Its postinstall puts the native binary in place; npm only runs it when allowed.
# Self-updates would only download into a container that is discarded on exit; the image
# is updated by rebuilding it (--pclaude-update).
ENV DISABLE_AUTOUPDATER=1
ARG CLAUDE_CODE_VERSION=latest
RUN npm install -g --allow-scripts=@anthropic-ai/claude-code @anthropic-ai/claude-code@${CLAUDE_CODE_VERSION} \
  && rm -rf ~/.npm

# A throwaway HOME, so nothing the checks write ends up in the image.
RUN export HOME=/tmp/check \
  && node --version && npm --version && bun --version && deno --version && go version \
  && forge --version && wiki --version && python3 --version && uv --version && rg --version \
  && codex --version && claude --version \
  && rm -rf /tmp/check

# The command is exactly what you pass; with none, a shell. The launchers bind-mount
# each project at its host path and pass a matching --workdir.
ENTRYPOINT []
CMD ["bash"]
