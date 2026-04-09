# Stage 1: Build Go control plane
FROM golang:1.22-alpine AS go-builder

WORKDIR /build
COPY controlplane/ ./
RUN go mod download
RUN CGO_ENABLED=0 GOOS=linux go build -o /npo-controlplane .

# Stage 2: OpenResty + control plane
FROM openresty/openresty:1.25.3.2-alpine

# Install dependencies (perl needed for opm)
RUN apk add --no-cache curl perl

# Install lua-resty-http
RUN opm get ledgetech/lua-resty-http

# Copy control plane binary
COPY --from=go-builder /npo-controlplane /usr/local/bin/npo-controlplane

# Copy Nginx configuration
COPY docker/conf/nginx.conf /usr/local/openresty/nginx/conf/nginx.conf
COPY docker/conf/conf.d/ /usr/local/openresty/nginx/conf/conf.d/

# Copy Lua modules
COPY lua/ /usr/local/openresty/site/lualib/

# Copy entrypoint
COPY docker/entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# State directory for persistence
RUN mkdir -p /var/lib/npo

EXPOSE 80 443 8080 9090 9191

ENTRYPOINT ["/entrypoint.sh"]
