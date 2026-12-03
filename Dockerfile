# syntax=docker/dockerfile:1.12
#
# Multi-stage, multi-arch build for the devops-task service.
#
#   docker buildx build --platform linux/amd64,linux/arm64 \
#     --build-arg VERSION=1.0.0 --build-arg COMMIT=$(git rev-parse --short HEAD) .
#
# Base images are pinned by digest for reproducible, tamper-evident builds;
# Dependabot (docker ecosystem) proposes digest bumps.

############################
# 1) Build stage
############################
# --platform=$BUILDPLATFORM: compile natively on the runner and cross-compile
# with GOOS/GOARCH instead of running the Go toolchain under QEMU emulation.
FROM --platform=$BUILDPLATFORM golang:1.27.4-alpine3.24@sha256:70bd7ddea8b6cbe5d6943cde279d6b67feb10cc924fb9100d1d8757c1575b280 AS build

# Never let `go` download a different toolchain during the build.
ENV GOTOOLCHAIN=local \
    CGO_ENABLED=0

WORKDIR /src

# Dependencies first: this layer is reused until go.mod/go.sum change.
COPY app/go.mod app/go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod \
    go mod download && go mod verify

COPY app/ ./

ARG TARGETOS
ARG TARGETARCH
ARG VERSION=dev
ARG COMMIT=unknown
ARG BUILD_DATE=unknown

# -trimpath + -s -w: reproducible paths, no symbol/DWARF tables (~30% smaller).
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    GOOS=$TARGETOS GOARCH=$TARGETARCH \
    go build -trimpath \
      -ldflags="-s -w \
        -X github.com/johirulalam/devops-task/internal/buildinfo.Version=${VERSION} \
        -X github.com/johirulalam/devops-task/internal/buildinfo.Commit=${COMMIT} \
        -X github.com/johirulalam/devops-task/internal/buildinfo.Date=${BUILD_DATE}" \
      -o /out/server ./cmd/server

############################
# 2) Runtime stage
############################
# distroless/static: no shell, no package manager, CA certs + tzdata only.
# The :nonroot variant defines user 65532.
FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5

ARG VERSION=dev
ARG COMMIT=unknown
ARG BUILD_DATE=unknown

LABEL org.opencontainers.image.title="devops-task" \
      org.opencontainers.image.description="Small Go web service with Prometheus metrics, JSON logs and graceful shutdown" \
      org.opencontainers.image.source="https://github.com/johirulalam/devops-task" \
      org.opencontainers.image.url="https://github.com/johirulalam/devops-task" \
      org.opencontainers.image.documentation="https://github.com/johirulalam/devops-task#readme" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.vendor="johirulalam" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${COMMIT}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.base.name="gcr.io/distroless/static-debian13:nonroot"

COPY --from=build --chown=65532:65532 /out/server /app/server

# Numeric UID so Kubernetes `runAsNonRoot` can verify it without /etc/passwd.
USER 65532:65532

ENV PORT=8080 \
    LOG_LEVEL=info \
    APP_ENV=production

EXPOSE 8080

# No shell/curl in distroless: the binary probes its own /health endpoint.
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD ["/app/server", "healthcheck"]

# Exec form: the Go process is PID 1 and receives SIGTERM directly.
ENTRYPOINT ["/app/server"]
