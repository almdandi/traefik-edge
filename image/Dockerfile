# syntax=docker/dockerfile:1
# Minimal Traefik image for the internet-facing edge.
#
# Contents of the final image (FROM scratch):
#   /usr/local/bin/traefik              static binary (CGO_ENABLED=0), taken from
#                                       the official image pinned by digest
#   /etc/ssl/certs/ca-certificates.crt  CA bundle for ACME and HTTPS backends
#   /etc/passwd, /etc/group             only the nonroot user 65532
#   /etc/traefik/traefik.yaml           static configuration (image/traefik.yaml)
#   /etc/traefik/dynamic/               mount point for the dynamic configuration
#   /etc/traefik/certs/                 mount point for CA certificates of backends
#   /etc/traefik/cert-store/            owned by 65532, mode 0700 (an empty named
#                                       volume mounted here inherits this)
#   /tmp/                               mount point for the tmpfs
#   /usr/share/traefik-edge/node/       the files a node needs (compose.yml,
#                                       scripts, shared configuration),
#                                       collected by update/make-bundle;
#                                       installed by update/traefik-edge-update
#   /usr/share/traefik-edge/profiles/   the seccomp and AppArmor profiles of both
#                                       containers the image was tested with.
#                                       Not used inside the container (AppArmor
#                                       gives Traefik no access); installed on
#                                       the host by update/traefik-edge-update.
# No shell, no package manager, no entrypoint script, no busybox.
#
# Build: the profiles come from the build context "profiles" (security/), the
# files of the node from the build context "node" (update/make-bundle):
#   update/make-bundle /tmp/node
#   docker buildx build --build-context profiles=security --build-context node=/tmp/node image/
#
# Update: TRAEFIK_VERSION and TRAEFIK_DIGEST belong together. Renovate reads
# the comment above them and changes both in one pull request; the CI then
# tests the new image with the seccomp and AppArmor profiles ("Update Traefik"
# in README.md, docs/ci.md). By hand:
#   docker buildx imagetools inspect traefik:vX.Y.Z --format '{{ .Manifest.Digest }}'
# A new Go version can need system calls or files that the profiles do not
# allow yet.

# renovate: datasource=docker depName=traefik
ARG TRAEFIK_VERSION=v3.8.3
ARG TRAEFIK_DIGEST=sha256:1b619d8d1a5b81c0669c88bb131d09e8fbf578f5105e6d4bc516121ef7db0a09

FROM traefik:${TRAEFIK_VERSION}@${TRAEFIK_DIGEST} AS rootfs
# Contact address for the ACME accounts, from .env via compose.yml. Optional.
ARG ACME_EMAIL=""
COPY traefik.yaml /rootfs/etc/traefik/traefik.yaml
# Only copies local files: no network access during the build.
RUN --network=none set -eux; \
    mkdir -p /rootfs/usr/local/bin /rootfs/etc/ssl/certs /rootfs/etc/traefik/cert-store /rootfs/etc/traefik/dynamic /rootfs/etc/traefik/certs /rootfs/tmp; \
    sed -i "s|__ACME_EMAIL__|${ACME_EMAIL}|g" /rootfs/etc/traefik/traefik.yaml; \
    ! grep -q '__[A-Z_]*__' /rootfs/etc/traefik/traefik.yaml; \
    chmod 0444 /rootfs/etc/traefik/traefik.yaml; \
    cp /usr/local/bin/traefik /rootfs/usr/local/bin/traefik; \
    chmod 0555 /rootfs/usr/local/bin/traefik; \
    cp /etc/ssl/certs/ca-certificates.crt /rootfs/etc/ssl/certs/ca-certificates.crt; \
    chmod 0444 /rootfs/etc/ssl/certs/ca-certificates.crt; \
    echo 'nonroot:x:65532:65532:nonroot:/nonexistent:/sbin/nologin' > /rootfs/etc/passwd; \
    echo 'nonroot:x:65532:' > /rootfs/etc/group; \
    chmod 0444 /rootfs/etc/passwd /rootfs/etc/group; \
    chown 65532:65532 /rootfs/etc/traefik/cert-store; \
    chmod 0700 /rootfs/etc/traefik/cert-store; \
    chmod 1777 /rootfs/tmp

FROM scratch
ARG TRAEFIK_VERSION
COPY --from=rootfs /rootfs/ /
COPY --from=profiles seccomp-traefik.json seccomp-smokescreen.json /usr/share/traefik-edge/profiles/
COPY --from=profiles apparmor/traefik-edge apparmor/smokescreen-edge /usr/share/traefik-edge/profiles/apparmor/
COPY --from=node . /usr/share/traefik-edge/node/
USER 65532:65532
EXPOSE 80/tcp 443/tcp 443/udp
ENTRYPOINT ["/usr/local/bin/traefik"]
CMD ["--configFile=/etc/traefik/traefik.yaml"]
LABEL org.opencontainers.image.title="traefik-edge" \
      org.opencontainers.image.description="Traefik on scratch for the internet-facing edge" \
      org.opencontainers.image.version="${TRAEFIK_VERSION}" \
      org.opencontainers.image.base.name="scratch"
