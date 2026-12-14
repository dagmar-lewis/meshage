# Push gateway image (PLAN §8): content-free APNs pings so killed iOS apps
# wake and pull from their relay.
#
# BUILD CONTEXT IS THE REPO ROOT — the image needs ../ChatCore copied in, so
# build from the repository root, not from push-gateway/:
#
#   docker build -f push-gateway/Dockerfile .    (from repo root)
#
# Multi-stage: full Swift toolchain for the build, slim runtime image.
FROM swift:6.4-noble AS build

WORKDIR /build
COPY ChatCore /build/ChatCore
COPY push-gateway /build/push-gateway
WORKDIR /build/push-gateway
# Static stdlib keeps the runtime image self-contained.
RUN swift build -c release --static-swift-stdlib

FROM swift:6.4-noble-slim AS runtime

# TLS roots for the APNs HTTP/2 connection.
RUN apt-get -q update && apt-get -q install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*

COPY --from=build /build/push-gateway/.build/release/PushGateway /usr/local/bin/push-gateway

# Token registry root (mount a Docker volume here): tokens.json.
ENV GATEWAY_DATA_DIR=/data
VOLUME /data
EXPOSE 8081

# APNS_KEY_PATH must point at a mounted .p8 file, e.g.:
#   -v /srv/p2pchat/AuthKey_ABCDEFGHIJ.p8:/keys/apns.p8
#   -e APNS_KEY_PATH=/keys/apns.p8 -e APNS_KEY_ID=ABCDEFGHIJ -e APNS_TEAM_ID=...
ENTRYPOINT ["push-gateway"]
