# Multi-arch image, pinned by version and digest, so a moved tag cannot change
# it unnoticed; Dependabot proposes updates of both. Without a build.yaml the
# Supervisor passes no BUILD_FROM.

FROM ghcr.io/hassio-addons/base:22.0.0@sha256:126144576d12ebb4482d79095dd04065d506a51e35059237d01d6ce76991575b

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# chrony as Alpine packages it: its package brings user chrony and the folders
# under /etc/chrony; chronyd and the page run as that user, the HTTP time
# service as timehttp, the sensor publisher as chronymqtt
RUN \
    apk add --no-cache \
        chrony \
        mosquitto-clients \
        python3 \
    && addgroup -S timehttp \
    && adduser -S -D -H -G timehttp -h /nonexistent -s /sbin/nologin timehttp \
    && addgroup -S chronymqtt \
    && adduser -S -D -H -G chronymqtt -h /nonexistent -s /sbin/nologin chronymqtt

COPY rootfs /
# The store icon, also at the left of the page's header (served as icon.png)
COPY icon.png /usr/local/share/ha-app/icon.png

ARG BUILD_ARCH BUILD_DATE BUILD_DESCRIPTION BUILD_NAME BUILD_REF BUILD_REPOSITORY BUILD_VERSION
# The version from config.yaml, which the Supervisor (and CI) pass at build
# time: shown at the bottom of the web page and as origin of the MQTT discovery
ENV APP_VERSION=${BUILD_VERSION}
# s6-overlay: warnings and errors only, no per-service start/stop info lines
ENV S6_VERBOSITY=1
LABEL \
    io.hass.name="${BUILD_NAME}" \
    io.hass.description="${BUILD_DESCRIPTION}" \
    io.hass.arch="${BUILD_ARCH}" \
    io.hass.type="addon" \
    io.hass.version=${BUILD_VERSION}
