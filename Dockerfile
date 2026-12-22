# Build stage: runs natively on the build machine and cross-compiles for the
# target, so multi-arch builds don't need emulation.
# go.mod's "go 1.24" is a minimum. We compile with a supported Go release because
# 1.24 no longer gets security fixes for the standard library.
FROM --platform=$BUILDPLATFORM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS build
WORKDIR /src
# Named files only (no "COPY . ."), so nothing else in the repo can reach the image.
COPY go.mod main.go ./
ARG TARGETOS TARGETARCH
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
    go build -trimpath -ldflags="-s -w" -o /out/ping-pong-app .

# Runtime stage: no shell, no package manager.
FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /out/ping-pong-app /ping-pong-app
# Numeric, because Kubernetes' runAsNonRoot can't verify a user name.
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/ping-pong-app"]
