# MotoMirror relay — multi-stage build.
#   Build stage: Go toolchain, compiles a static binary.
#   Runtime stage: scratch, just the binary, running as non-root (uid 65534).
# No shell, no package manager, no runtime dependencies in the final image.

FROM golang:1.23-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /relay .

FROM scratch
COPY --from=build /relay /relay
# Non-root: nobody (65534). Scratch has no /etc/passwd, so use the numeric uid.
USER 65534:65534
EXPOSE 8080
ENTRYPOINT ["/relay"]
