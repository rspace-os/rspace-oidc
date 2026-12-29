ARG BASE_IMAGE=debian:trixie-slim
FROM ${BASE_IMAGE} AS server

RUN echo 'path-include /usr/share/doc/*/NOTICE*' > /etc/dpkg/dpkg.cfg.d/zz-notice \
    && apt-get update \
    && apt-get dist-upgrade -y \
    && apt-get install -y --no-install-recommends \
        apache2 \
        ca-certificates \
        curl \
        libapache2-mod-auth-openidc \
        openssl \
        tzdata \
    && rm -rf /var/lib/apt/lists/* \
    && a2enmod -q auth_openidc headers http2 md proxy proxy_http proxy_http2 rewrite ssl \
    && a2dissite -q 000-default \
    && a2disconf -q other-vhosts-access-log serve-cgi-bin \
    && a2dismod -q -f autoindex status \
    && : > /etc/apache2/ports.conf \
    && mkdir -p /certs /etc/server-oidc/conf.d /letsencrypt \
    && install -d -o www-data -g www-data -m 0700 /var/cache/server-oidc

COPY --chmod=0755 entrypoint.sh /usr/local/bin/server-oidc

EXPOSE 80 443

STOPSIGNAL SIGWINCH

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD ["curl", "-fsS", "-o", "/dev/null", "http://127.0.0.1:9180/healthz"]

ENTRYPOINT ["/usr/local/bin/server-oidc"]

FROM server AS source-files

RUN sed -i 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/*.sources \
    && apt-get update -o APT::Update::Error-Mode=any \
    && mkdir /source \
    && cd /source \
    && dpkg-query -W -f '${source:Package}=${source:Version}\n' | sort -u > packages.txt \
    && xargs -a packages.txt apt-get source -q --download-only --only-source \
        -o Acquire::Retries=3 -o APT::Sandbox::User=root \
    && find . -exec touch -d @0 {} +

FROM scratch AS source

COPY --from=source-files /source /

FROM server
