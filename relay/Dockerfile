# The ONE relay image (PLAN §7).
#
# BUILD CONTEXT IS THE REPO ROOT — the image needs ../MeshCore and ../RelayCore
# copied in, so build from the repository root, not from relay/:
#
#   docker build -f relay/Dockerfile .          (from repo root)
#
# Multi-stage: full Swift toolchain for the build, slim runtime image.
FROM swift:6.4-noble AS build

WORKDIR /build
COPY MeshCore /build/MeshCore
COPY RelayCore /build/RelayCore
COPY relay /build/relay
WORKDIR /build/relay
# SQLite development headers: the relay's stores use the system SQLite3 module
# (RelayCore). The runtime image only needs the shared library.
RUN apt-get -q update && apt-get -q install -y --no-install-recommends libsqlite3-dev && rm -rf /var/lib/apt/lists/*
# Static stdlib keeps the runtime image self-contained.
RUN swift build -c release --static-swift-stdlib --product Relay

FROM swift:6.4-noble-slim AS runtime

# TLS roots for outgoing HTTPS (push gateway hook) + the SQLite shared library.
RUN apt-get -q update && apt-get -q install -y --no-install-recommends ca-certificates libsqlite3-0 && rm -rf /var/lib/apt/lists/*

COPY --from=build /build/relay/.build/release/Relay /usr/local/bin/relay

# Persistence root (mount a Docker volume here): relay.db, blobs/, relay-identity.json.
ENV RELAY_DATA_DIR=/data
VOLUME /data
EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD relay --healthcheck || exit 1

ENTRYPOINT ["relay"]
