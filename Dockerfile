# syntax=docker/dockerfile:1.7
#
# Multi-stage build:
#   1. build  – compiles a static, stripped Go binary (CGO disabled)
#   2. final  – distroless/static:nonroot (no shell, no package manager, UID 65532)
#
# Base images are pinned by digest (tag kept for readability). Renovate/Dependabot
# can bump them; the digest guarantees reproducible builds and that a re-pushed
# tag cannot silently change what we ship.

ARG GO_IMAGE=golang:1.26-alpine@sha256:ecb67f987aa1a57794c91d19ade7ae0209f2f0f5496aaef9e6ae85ddf92d02ab
ARG RUNTIME_IMAGE=gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab

# ---------------------------------------------------------------- build stage
# --platform=$BUILDPLATFORM: compile natively on the runner and cross-compile
# with GOOS/GOARCH, which is far faster than building arm64 under QEMU.
FROM --platform=$BUILDPLATFORM ${GO_IMAGE} AS build
ARG TARGETOS
ARG TARGETARCH
ARG VERSION=dev
WORKDIR /src

# Dependency layer: only invalidated when go.mod/go.sum change.
COPY app/go.mod app/go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod \
    go mod download

COPY app/ ./
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags="-s -w -X main.version=${VERSION}" -o /out/app .

# ---------------------------------------------------------------- final stage
FROM ${RUNTIME_IMAGE}
ARG VERSION=dev
ARG REVISION=unknown
ARG CREATED=unknown

LABEL org.opencontainers.image.title="devops-task" \
      org.opencontainers.image.description="Small Go web service for the DevOps assessment" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.created="${CREATED}" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.base.name="gcr.io/distroless/static-debian12:nonroot"

COPY --from=build --chown=65532:65532 /out/app /app

ENV PORT=8080 \
    LOG_LEVEL=info \
    APP_ENV=production

# 65532 = "nonroot" in distroless; numeric so Kubernetes runAsNonRoot can verify it.
USER 65532:65532
EXPOSE 8080

# No curl/wget in distroless: the binary implements its own probe.
HEALTHCHECK --interval=15s --timeout=3s --start-period=5s --retries=3 \
    CMD ["/app", "healthcheck"]

ENTRYPOINT ["/app"]
