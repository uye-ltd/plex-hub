# Prometheus metrics and a listening log for Plex. Standard library only.
FROM docker.io/library/python:3.14.11-alpine3.25@sha256:9d944bbbe74e157fd2489f44c5217fdf29c5edde90a11f1a99626570ae0ce193

LABEL org.opencontainers.image.source="https://github.com/uye-ltd/plex-hub" \
      org.opencontainers.image.title="plex-exporter" \
      org.opencontainers.image.description="Prometheus metrics and a listening log for Plex"

COPY docker/exporter/exporter.py /exporter.py
USER 1000:1000
EXPOSE 9594
HEALTHCHECK --interval=15s --timeout=5s --retries=5 --start-period=10s --start-interval=1s \
    CMD ["wget", "-q", "-O", "/dev/null", "http://127.0.0.1:9594/healthz"]
CMD ["python3", "-IBu", "/exporter.py"]
