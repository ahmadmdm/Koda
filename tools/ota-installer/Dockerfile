# A! OTA installer. Plain HTTP on :8000 inside the container; TLS is done in front of it
# (Cloudflare edge -> host nginx/Caddy -> 127.0.0.1:8197 -> this container).
FROM python:3.12-slim-bookworm

ARG RCODESIGN_VERSION=0.29.0
ARG RCODESIGN_SHA256_AMD64=dbe85cedd8ee4217b64e9a0e4c2aef92ab8bcaaa41f20bde99781ff02e600002
ARG RCODESIGN_SHA256_ARM64=4af92c87ddf52f5f2d1258a3b4e56c7dcb8f1b2468df744976c5f139e031961f
ARG APP_UID=1000
ARG APP_GID=1000

RUN apt-get update \
 && apt-get install -y --no-install-recommends openssl ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*

# rcodesign (apple-codesign), pinned and checksum-verified
RUN set -eu; \
    case "$(uname -m)" in \
      x86_64) triple=x86_64-unknown-linux-musl; sum="$RCODESIGN_SHA256_AMD64" ;; \
      aarch64) triple=aarch64-unknown-linux-musl; sum="$RCODESIGN_SHA256_ARM64" ;; \
      *) echo "unsupported arch"; exit 1 ;; \
    esac; \
    name="apple-codesign-${RCODESIGN_VERSION}-${triple}"; \
    curl -fsSL -o /tmp/r.tar.gz \
      "https://github.com/indygreg/apple-platform-rs/releases/download/apple-codesign%2F${RCODESIGN_VERSION}/${name}.tar.gz"; \
    echo "${sum}  /tmp/r.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/r.tar.gz -C /tmp; \
    install -m 755 "/tmp/${name}/rcodesign" /usr/local/bin/rcodesign; \
    rm -rf /tmp/r.tar.gz "/tmp/${name}"; \
    rcodesign --version

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY ota ./ota
COPY app_config.json .

RUN groupadd -g "$APP_GID" ota && useradd -u "$APP_UID" -g "$APP_GID" -M -d /data -s /usr/sbin/nologin ota
USER ota
ENV OTA_DATA_DIR=/data RCODESIGN=/usr/local/bin/rcodesign PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
EXPOSE 8000
HEALTHCHECK --interval=30s --timeout=5s CMD curl -fsS http://127.0.0.1:8000/healthz || exit 1
# One worker: the build queue and rate limits live in this process.
CMD ["uvicorn", "--factory", "ota.web:create_app", "--host", "0.0.0.0", "--port", "8000", \
     "--workers", "1", "--no-server-header", "--timeout-keep-alive", "30"]
