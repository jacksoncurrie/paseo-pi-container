# syntax=docker/dockerfile:1
ARG PASEO_VERSION=v0.22.4
FROM ghcr.io/getpaseo/paseo:${PASEO_VERSION}

USER root

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends glab; \
    rm -rf /var/lib/apt/lists/*

ARG PI_VERSION=1.12.0
RUN set -eux; \
    npm install -g "@earendil-works/pi-coding-agent@${PI_VERSION}"; \
    npm cache clean --force; \
    pi --version

ARG CA_CERT_FILE=
COPY ca/ /tmp/ca/
RUN set -eux; \
    if [ -n "${CA_CERT_FILE}" ]; then \
      test -s "/tmp/ca/${CA_CERT_FILE}"; \
      install -m 0644 "/tmp/ca/${CA_CERT_FILE}" /usr/local/share/ca-certificates/internal-ca.crt; \
      update-ca-certificates; \
    fi; \
    rm -rf /tmp/ca

# The base entrypoint does first-run volume setup as root, then drops to paseo.
USER root
