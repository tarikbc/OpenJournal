FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS build
ARG TARGETARCH
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN GOOS=linux GOARCH=$TARGETARCH CGO_ENABLED=0 \
    go build -trimpath -ldflags="-s -w" -o /openjournal ./cmd/openjournal

FROM gcr.io/distroless/static-debian12:nonroot
LABEL org.opencontainers.image.source="https://github.com/tarikbc/OpenJournal"
COPY --from=build /openjournal /openjournal
ENV OPENJOURNAL_DATA=/data OPENJOURNAL_LISTEN=:8096 GOMEMLIMIT=64MiB
EXPOSE 8096 8097
ENTRYPOINT ["/openjournal"]
CMD ["serve"]
