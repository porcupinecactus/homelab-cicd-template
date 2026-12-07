# syntax=docker/dockerfile:1.7

# --- Base stage ---
FROM python:3.13-alpine AS base

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /srv/app

# Patch Alpine OS packages and create a dedicated non-root user and group
RUN apk upgrade --no-cache \
    && addgroup -S -g 10001 appgroup \
    && adduser -S -u 10001 -G appgroup -h /srv/app -s /sbin/nologin appuser

COPY --chown=appuser:appgroup server.py test_server.py ./

# --- Test stage (used by CI via test_target: test) ---
FROM base AS test
USER appuser
RUN python -m unittest discover -s . -v

# --- Runtime stage ---
FROM base AS runtime

# Remove unused packaging tooling to minimize CVE surface in runtime
RUN rm -rf /usr/local/lib/python*/site-packages/pip* \
           /usr/local/lib/python*/site-packages/setuptools* \
           /usr/local/lib/python*/site-packages/wheel* \
           /usr/local/lib/python*/ensurepip \
           /usr/local/bin/pip*

# Per-image build arg baked into a file at build time (a runtime env var cannot replace it)
ARG API_INTERNAL_URL=http://api:8000
RUN printf '%s' "${API_INTERNAL_URL}" > /srv/app/api_url.txt \
    && chown appuser:appgroup /srv/app/api_url.txt

ARG APP_VERSION=0.1.0-dev
ENV APP_VERSION=${APP_VERSION} \
    PORT=8080

EXPOSE 8080
USER appuser

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD ["python", "-c", "import sys, http.client as h; c = h.HTTPConnection('127.0.0.1', 8080, timeout=2); c.request('GET', '/healthz'); sys.exit(c.getresponse().status != 200)"]

CMD ["python", "server.py"]
