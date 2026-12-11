FROM golang:1.26-alpine AS build

RUN CGO_ENABLED=0 GOBIN=/out \
    go install github.com/minio/minio@RELEASE.2025-10-15T17-29-55Z

FROM alpine:3.23

RUN apk add --no-cache ca-certificates curl
COPY --from=build /out/minio /usr/local/bin/minio

ENTRYPOINT ["minio"]
