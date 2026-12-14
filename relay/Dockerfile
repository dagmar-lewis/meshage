# The ONE relay image (PLAN §7).
#
# BUILD CONTEXT IS THE REPO ROOT — the image needs ../MeshCore copied in, so
# build from the repository root, not from relay/:
#
#   docker build -f relay/Dockerfile .          (from repo root)
#
# Multi-stage: full Swift toolchain for the build, slim runtime image.
FROM swift:6.4-noble AS build

WORKDIR /build
COPY MeshCore /build/MeshCore
COPY relay /build/relay
WORKDIR /build/relay
# Static stdlib keeps the runtime image self-contained.
RUN swift build -c release --static-swift-stdlib

FROM swift:6.4-noble-slim AS runtime

# TLS roots for outgoing HTTPS (push gateway hook).
RUN apt-get -q update && apt-get -q install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*

COPY --from=build /build/relay/.build/release/Relay /usr/local/bin/relay

# Persistence root (mount a Docker volume here): inboxes/, blobs/, registered/.
ENV RELAY_DATA_DIR=/data
VOLUME /data
EXPOSE 8080

ENTRYPOINT ["relay"]
