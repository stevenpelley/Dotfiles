# Dotfiles on the sandbox image of any msb-jig track
# (github.com/stevenpelley/msb-jig): the user's Dockerfile that
# `<track> build -f` records and every `<track> create` builds on the
# track's base image (passed as JIG_BASE), from the engine's cache when
# nothing changed:
#
#   <track> build -f ~/Dotfiles/msb-jig/Dockerfile
#
# As the sbx kit (sbx/dotfiles/dotfiles.dockerfile), it clones this
# repository from GitHub into ~/Dotfiles and runs `install.sh all` as the
# sandbox's user. The base image already has that user (agent, HOME
# /home/agent), bash, git, curl and jq, and kiro-cli (or claude) on PATH,
# so `link` finds the harness at build time. Unlike the kit, it builds in
# place on the workload's own image, so the build packages simply stay.
#
# No `# syntax=` line: msb-jig warns that an external frontend makes
# Docker Desktop slow at every build.
#
# There's no startup hook: the clone is as old as the image. In a sandbox,
# `git -C ~/Dotfiles pull && bash ~/Dotfiles/install.sh link` updates it.

ARG JIG_BASE
FROM ${JIG_BASE}

# The C compiler for nvim-treesitter's parsers; libatomic1 for the
# private node's arm64 build.
RUN apt-get update -qq \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      build-essential libatomic1 ncurses-bin >/dev/null \
 && rm -rf /var/lib/apt/lists/*

USER agent
ENV HOME=/home/agent
WORKDIR /home/agent

# The repository at DOTFILES_REF, cloned by git so Docker and Podman
# build it alike. The ADD of the branch's ref from GitHub's API (a small
# JSON with its commit) is the cache key: a push to the branch rebuilds
# from here on at the next create, and nothing else does.
ARG DOTFILES_REF=main
ADD "https://api.github.com/repos/stevenpelley/Dotfiles/git/refs/heads/${DOTFILES_REF}" /tmp/dotfiles-ref.json
RUN git clone -q --branch "${DOTFILES_REF}" https://github.com/stevenpelley/Dotfiles ~/Dotfiles

# The installer. The base image trusts the extra CAs (`ca`, such as a
# TLS-inspecting proxy's root) in the system store; uv and node read it
# only when told to.
RUN SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
    NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt \
    UV_NATIVE_TLS=1 \
    bash ~/Dotfiles/install.sh all \
 && tic -x ~/Dotfiles/files/home/xterm-ghostty.terminfo \
 && rm -rf ~/.cache ~/.npm ~/Dotfiles_old ~/Config_old

# Back to the base image's user and directory.
USER root
WORKDIR /
