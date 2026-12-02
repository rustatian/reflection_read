# syntax=docker/dockerfile:1

FROM golang:1.27-trixie AS builder

WORKDIR /src

COPY go.mod go.sum ./
RUN go mod download

COPY . .

RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/api ./cmd/api \
    && CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/migrate ./cmd/migrate

FROM gcr.io/distroless/static-debian13:nonroot

COPY --from=builder --chown=nonroot:nonroot /out/api /api
COPY --from=builder --chown=nonroot:nonroot /out/migrate /migrate

EXPOSE 8080

ENTRYPOINT ["/api"]
