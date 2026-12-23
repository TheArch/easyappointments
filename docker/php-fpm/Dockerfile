FROM php:8.5-fpm

WORKDIR "/var/www/html"

# Eigene Zertifizierungsstellen: *.crt neben diese Datei legen (nicht im Repo, docker/update.sh kopiert sie vom Host).
# Das Dockerfile steht nur dabei, damit COPY auch ohne .crt funktioniert; update-ca-certificates ignoriert es.
COPY Dockerfile *.crt /usr/local/share/ca-certificates/

# libldap-common liefert die ldap.conf mit TLS_CACERT, ohne sie vertraut LDAPS keinem Zertifikat.
RUN set -eu; \
    update-ca-certificates; \
    apt-get update; \
    apt-get upgrade -y; \
    apt-get install -y --no-install-recommends git libldap-common unzip zip; \
    curl -fsSL https://github.com/mlocati/docker-php-extension-installer/releases/latest/download/install-php-extensions \
        -o /usr/local/bin/install-php-extensions; \
    chmod +x /usr/local/bin/install-php-extensions; \
    install-php-extensions curl gd intl ldap mbstring mysqli pdo pdo_mysql soap sockets xml zip exif gettext bcmath @composer; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*

CMD ["bash", "docker/php-fpm/start-container"]
