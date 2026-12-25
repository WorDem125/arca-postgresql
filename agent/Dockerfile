FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
ARG TARGETOS TARGETARCH
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath -ldflags="-s -w" -o /arca .

FROM postgres:16-alpine
RUN mkdir -p /data /vault && chown postgres:postgres /data /vault && chmod 700 /data /vault
COPY --from=build /arca /arca
USER postgres
WORKDIR /data
ENTRYPOINT ["/arca"]
CMD ["serve"]
