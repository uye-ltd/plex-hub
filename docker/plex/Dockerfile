# Upstream Plex Media Server plus our settings and start-up scripts. uye-deploy accepts only images
# signed by this repository's CI. scripts/update-plex.sh rewrites the FROM line (update-plex.yml).
# Never go below 1.43.3.10861: older versions allow remote code execution without a login.
FROM docker.io/plexinc/pms-docker:1.43.6.11212-fa660d0cd@sha256:78be67b5a53da4ca21c9c78614486b9e54a39715f2c4eb558b451c7ff49e02ff

LABEL org.opencontainers.image.source="https://github.com/uye-ltd/plex-hub" \
      org.opencontainers.image.title="plex-hub" \
      org.opencontainers.image.description="Plex Media Server with the UYE configuration"

# A failed start-up script stops the container, so uye-deploy restores the previous image.
ENV S6_BEHAVIOUR_IF_STAGE2_FAILS=2

COPY docker/plex/root/ /
