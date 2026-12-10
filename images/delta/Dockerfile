# Delta server for openBalena (see README "Delta updates"): balena-engine + a small node server.
FROM node:22-bookworm-slim

ARG BALENA_ENGINE_VERSION=v20.10.43
ARG TARGETARCH
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl; \
    rm -rf /var/lib/apt/lists/*; \
    curl -fsSL "https://github.com/balena-os/balena-engine/releases/download/${BALENA_ENGINE_VERSION}/balena-engine-${BALENA_ENGINE_VERSION}-${TARGETARCH:-amd64}.tar.gz" \
      | tar -xz -C /usr/local/bin --strip-components=1; \
    balena-engine-daemon --version

WORKDIR /app
COPY lib.mjs server.mjs entrypoint.sh ./
ENV NODE_ENV=production PORT=8080
EXPOSE 8080
ENTRYPOINT ["/app/entrypoint.sh"]
