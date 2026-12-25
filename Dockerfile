# FROM php:8.4-apache AS busyboxbuilder
# RUN cd / \
#     && apt-get update -y \
#     && apt-get install -y build-essential curl libntirpc-dev  \
#     && curl -L https://busybox.net/downloads/busybox-1.37.0.tar.bz2 | tar -xjv \
#     && cd /busybox-1.37.0/
# COPY busybox.config /busybox-1.37.0/.config
# RUN cd /busybox-1.37.0/ && make install
# Version de Dolibarr à construire (docker build --build-arg DOLI_VERSION=24.0.4) et révision du module einvoicing.
ARG DOLI_VERSION=24.0.4
# Dolibarr/dolibarr-community-modules : module EInvoicing (facturation électronique, connecteur « Plateforme Agréée »).
# Épinglé sur un commit pour des constructions reproductibles ; module 1.3.0 au 2026-10-08.
ARG EINVOICING_REF=cf915aa83a8d22bf7eefbdea024277968345d943
# Module Multi-entity: several companies in one instance. Pinned to a commit, for reproducible builds.
ARG MULTI_ENTITY_REF=153cb3bfbc97e97e8df8739e7b336e25d7cf3fe8
# Module EssentialDocs: modern PDF models. Pinned to a commit, for the same reason (version 24.0.3).
ARG ESSENTIALDOCS_REF=0b9f38825bba30aa872802a00f703b54a61e83c9
FROM  ismogroup/busybox:1.37.0-php-8.3-apache AS busyboxbuilder

FROM php:8.5-apache-bookworm AS builder
ARG TARGETARCH
ARG DOLI_VERSION
ARG EINVOICING_REF
ARG MULTI_ENTITY_REF
ARG ESSENTIALDOCS_REF
LABEL maintainer="Ronan <ronan.le_meillat@ismo-group.co.uk>"
RUN echo "Run for $TARGETARCH" && \
    if [[ "$TARGETARCH" == "amd64" ]] ; then \
    curl -fLSs https://repo.mysql.com/mysql-apt-config_0.8.33-1_all.deb > /tmp/mysql-apt-config_0.8.33-1_all.deb && \
    DEBIAN_FRONTEND=noninteractive dpkg -i /tmp/mysql-apt-config_0.8.33-1_all.deb && \
    apt-get update -y &&\
    apt-get install -y --no-install-recommends mysql-client lsb-release wget gnupg ; \
    else \
    apt-get update -y &&\
    apt-get install -y --no-install-recommends default-mysql-client ; \
    fi

RUN apt-get update -y \
    && apt-get dist-upgrade -y \
    && apt-get install -y --no-install-recommends \
    git \
    libc-client-dev \
    libfreetype6-dev \
    libjpeg62-turbo-dev \
    libkrb5-dev \
    libldap2-dev \
    libpng-dev \
    libpq-dev \
    libxml2-dev \
    libzip-dev \
    libbz2-dev \
    libmemcached-dev \
    cron 

RUN docker-php-ext-configure gd --with-freetype --with-jpeg \
    && docker-php-ext-install -j$(nproc) calendar intl mysqli pdo_mysql gd soap zip
RUN  docker-php-ext-configure ldap --with-libdir=lib/$(gcc -dumpmachine)/ \
    && docker-php-ext-install -j$(nproc) ldap 
# RUN  docker-php-ext-configure imap --with-kerberos --with-imap-ssl \
#     && docker-php-ext-install imap 
RUN  docker-php-ext-configure bz2 \
    && docker-php-ext-install bz2
RUN mkdir -p /usr/src/php/ext/memcached && \
    git clone https://github.com/php-memcached-dev/php-memcached /usr/src/php/ext/memcached && \
    docker-php-ext-configure /usr/src/php/ext/memcached --disable-memcached-sasl \
    && docker-php-ext-install /usr/src/php/ext/memcached \
    && rm -rf /usr/src/php/ext/memcached \
    && mv ${PHP_INI_DIR}/php.ini-production ${PHP_INI_DIR}/php.ini \
    && rm -rf /var/lib/apt/lists/*
ENV DOLIBARR_VERSION=${DOLI_VERSION}
RUN cd / && apt-get update -y &&\
    apt-get install -y --no-install-recommends p7zip-full libsodium-dev
RUN mkdir -p /var/www/dolidock/html/custom && \
    curl -fLSs https://github.com/Dolibarr/dolibarr/archive/${DOLIBARR_VERSION}.tar.gz |\
    tar -C /tmp -xz && \
    cp -r /tmp/dolibarr-${DOLIBARR_VERSION}/htdocs/* /var/www/dolidock/html/ && \
    cp -r /tmp/dolibarr-${DOLIBARR_VERSION}/scripts /var/www/
RUN cd /var/www/dolidock/ && git clone https://github.com/highcanfly-club/DoliMods.git
COPY makepack-dolibarrmodule.pl /var/www/dolidock/DoliMods/dev/build/makepack-dolibarrmodule.pl
RUN cd /var/www/dolidock/DoliMods/dev/build/ &&\
    rm -f makepack-HelloAsso.conf && echo "all" | perl makepack-dolibarrmodule.pl &&\
    mkdir -p /custom && for ZIP in *.zip; do 7z x -y -o/custom $ZIP; done 
# Module EInvoicing (remplace l'ancien plugin Factur-X de cap-rel, devenu obsolète : voir
# https://wiki.dolibarr.org/index.php/Module_EInvoicing_(Generic,_FR,_...) ). Installé dans custom/einvoicing.
# NB : après chaque montée de version du module, le désactiver puis le réactiver dans Dolibarr (migration de ses données).
RUN mkdir -p /custom/htdocs/einvoicing /tmp/dcm && cd /tmp/dcm && git init -q . \
    && git fetch -q --depth 1 https://github.com/Dolibarr/dolibarr-community-modules.git ${EINVOICING_REF} \
    && git checkout -q FETCH_HEAD \
    && cp -pr einvoicing/* /custom/htdocs/einvoicing/ \
    && rm -rf /tmp/dcm
# Module Multi-entity (GPL fork of Multicompany). The core of Dolibarr imposes the name of the folder. It has
# no effect until an administrator enables it. Its tests create companies and invoices: they stay out of the image.
RUN mkdir -p /custom/htdocs/multicompany && cd /custom/htdocs/multicompany && git init -q . \
    && git fetch -q --depth 1 https://github.com/ismogroup-co-uk/multi-entity.git ${MULTI_ENTITY_REF} \
    && git checkout -q FETCH_HEAD \
    && rm -rf .git test
# Module EssentialDocs: models for invoices, quotes, orders and delivery notes. The standard models stay the default ones
# until an administrator enables it and chooses them. Its tests create documents: they stay out of the image.
RUN mkdir -p /custom/htdocs/essentialdocs && cd /custom/htdocs/essentialdocs && git init -q . \
    && git fetch -q --depth 1 https://github.com/ismogroup-co-uk/essentialdocs.git ${ESSENTIALDOCS_REF} \
    && git checkout -q FETCH_HEAD \
    && rm -rf .git test

# Get Dolibarr
FROM php:8.5-apache-bookworm
ARG DOLI_VERSION
LABEL maintainer="Ronan <ronan.le_meillat@ismo-group.co.uk>"
LABEL org.opencontainers.image.version="${DOLI_VERSION}"
COPY --from=builder /usr/local/etc/php/conf.d /usr/local/etc/php/conf.d/
COPY --from=builder /usr/local/lib/php/extensions /usr/local/lib/php/extensions/
COPY --from=busyboxbuilder /busybox-1.37.0/_install/bin/busybox /bin/busybox
ENV DOLI_VERSION=${DOLI_VERSION}
ENV DOLI_INSTALL_AUTO 1

ENV DOLI_DB_TYPE mysqli
ENV DOLI_DB_HOST mysql
ENV DOLI_DB_HOST_PORT 3306

ENV DOLI_URL_ROOT 'http://localhost'
ENV DOLI_NOCSRFCHECK 0

ENV DOLI_AUTH dolibarr
ENV DOLI_LDAP_HOST 127.0.0.1
ENV DOLI_LDAP_PORT 389
ENV DOLI_LDAP_VERSION 3
ENV DOLI_LDAP_SERVER_TYPE openldap
ENV DOLI_LDAP_LOGIN_ATTRIBUTE uid
ENV DOLI_LDAP_DN 'ou=users,dc=my-domain,dc=com'
ENV DOLI_LDAP_FILTER ''
ENV DOLI_LDAP_BIND_DN ''
ENV DOLI_LDAP_BIND_PASS ''
ENV DOLI_LDAP_DEBUG false

ENV DOLI_CRON 0

ENV WWW_USER_ID 33
ENV WWW_GROUP_ID 33

ENV PHP_INI_DATE_TIMEZONE 'UTC'
ENV PHP_INI_MEMORY_LIMIT 256M

RUN echo "Run for $TARGETARCH" && \
    if [[ "$TARGETARCH" == "amd64" ]] ; then \
    apt-get update -y \
    && apt-get dist-upgrade -y \
    && apt-get install -y --no-install-recommends && \
    curl -fLSs https://repo.mysql.com/mysql-apt-config_0.8.33-1_all.deb > /tmp/mysql-apt-config_0.8.33-1_all.deb && \
    DEBIAN_FRONTEND=noninteractive dpkg -i /tmp/mysql-apt-config_0.8.33-1_all.deb && \
    apt-get update -y &&\
    apt-get install -y --no-install-recommends mysql-client lsb-release wget gnupg xz-utils ; \
    else \
    apt-get update -y &&\
    apt-get install -y --no-install-recommends default-mysql-client xz-utils ; \
    fi
RUN apt-get update -y \
    && apt-get dist-upgrade -y \
    && apt-get install -y --no-install-recommends \
    curl cron libzip4 libc-client2007e postgresql-client libpng16-16 \
    libjpeg62-turbo libfreetype6 vim libmemcached11
COPY docker-run.sh /usr/local/bin/
COPY autobackup /usr/local/bin/
COPY --chmod=0755 upgrade-helper.sh /upgrade-helper.sh
RUN mkdir -p /var/www/dolidock/html/custom && \
    curl -fLSs https://github.com/Dolibarr/dolibarr/archive/${DOLI_VERSION}.tar.gz |\
    # curl -fLSs https://sourceforge.net/projects/dolibarr/files/Dolibarr%20ERP-CRM/${DOLI_VERSION}/dolibarr-${DOLI_VERSION}.tgz/download  |\
    tar -C /tmp -xz && \
    cp -r /tmp/dolibarr-${DOLI_VERSION}/htdocs/* /var/www/dolidock/html/ && \
    cp -r /tmp/dolibarr-${DOLI_VERSION}/scripts /var/www/ && \
    rm -rf /tmp/* && \
    chown -R www-data:www-data /var/www && \
    chmod ugo+x /usr/local/bin/docker-run.sh && \
    chmod ugo+x /usr/local/bin/autobackup && \
    ln -svf /bin/busybox /usr/sbin/sendmail
RUN a2dissite 000-default &&\
    echo "<VirtualHost *:80>" >> /etc/apache2/sites-available/dolibarr.conf &&\
    echo "ServerAdmin webmaster@localhost" >> /etc/apache2/sites-available/dolibarr.conf &&\
    echo "DocumentRoot /var/www/dolidock/html" >> /etc/apache2/sites-available/dolibarr.conf &&\
    echo "ErrorLog ${APACHE_LOG_DIR}/error.log" >> /etc/apache2/sites-available/dolibarr.conf &&\
    echo "CustomLog ${APACHE_LOG_DIR}/access.log combined" >> /etc/apache2/sites-available/dolibarr.conf &&\
    echo "php_value error_reporting 0" >> /etc/apache2/sites-available/dolibarr.conf &&\
    echo "php_value session.save_path /var/www/dolidock/documents/sessions" >> /etc/apache2/sites-available/dolibarr.conf &&\
    echo "</VirtualHost>" >> /etc/apache2/sites-available/dolibarr.conf &&\
    a2ensite dolibarr
# Patches (dossier patchs/) NON appliqués depuis Dolibarr 24 :
#  - bug-mod-user-unavailable.diff : contournement de 2023 (module Utilisateur désactivable) ; non nécessaire/ risqué en 24.
#  - pgsql-enable-ssl.diff : le remplacement est mal formé (« dsslmode=require bname=... ») et ne concerne que PostgreSQL (socket local).
#  - bug-margin-pdf.diff, bug-saphir.diff, bug-fk-soc-tier.diff : déjà désactivés ou sans objet.
# Les fichiers restent dans patchs/ ; réactiver au cas par cas en vérifiant qu'ils s'appliquent sans fuzz.
COPY --from=builder /custom/htdocs /var/www/dolidock/html/custom/
RUN curl -L https://dl.min.io/aistor/mc/release/linux-$(dpkg --print-architecture)/mc.RELEASE.2026-09-19T15-24-59Z > /usr/local/bin/mc && chmod +x /usr/local/bin/mc
COPY --chmod=0755 scripts/initfrom-s3.sh /usr/local/bin/initfrom-s3
COPY --chmod=0755 migrate2.sh /usr/local/bin/migrate2
RUN echo ". /usr/local/bin/migrate2" >> /root/.bashrc &&\
    chmod +x /root/.bashrc
EXPOSE 80
VOLUME /var/www/dolidock/documents
WORKDIR /var/www/dolidock

ENTRYPOINT ["/usr/local/bin/docker-run.sh"]

CMD ["apache2-foreground"]
