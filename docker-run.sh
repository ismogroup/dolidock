#!/bin/bash

source /usr/local/bin/migrate2

# usage: get_env_value VAR [DEFAULT]
#    ie: get_env_value 'XYZ_DB_PASSWORD' 'example'
# (will allow for "$XYZ_DB_PASSWORD_FILE" to fill in the value of
#  "$XYZ_DB_PASSWORD" from a file, especially for Docker's secrets feature)
function get_env_value() {
  local varName="${1}"
  local fileVarName="${varName}_FILE"
  local defaultValue="${2:-}"

  if [ "${!varName:-}" ] && [ "${!fileVarName:-}" ]; then
    echo >&2 "error: both ${varName} and ${fileVarName} are set (but are exclusive)"
    exit 1
  fi

  local value="${defaultValue}"
  if [ "${!varName:-}" ]; then
    value="${!varName}"
  elif [ "${!fileVarName:-}" ]; then
    value="$(<"${!fileVarName}")"
  fi

  echo ${value}
  exit 0
}

# Writes the PHP and Dolibarr settings and fixes the owners of the files. Runs at every start:
# conf.php is not in a volume, so it is always built from the variables of the container.
function initDolibarr() {
  local CURRENT_UID=$(id -u www-data)
  local CURRENT_GID=$(id -g www-data)
  usermod -u ${WWW_USER_ID} www-data
  groupmod -g ${WWW_GROUP_ID} www-data

  if [[ ! -d /var/www/dolidock/documents ]]; then
    echo "[INIT] => create volume directory /var/www/dolidock/documents ..."
    mkdir -p /var/www/documents
  fi

  echo "[INIT] => update PHP Config ..."
  cat >${PHP_INI_DIR}/conf.d/dolibarr-php.ini <<EOF
date.timezone = ${PHP_INI_DATE_TIMEZONE}
sendmail_path = /usr/sbin/sendmail -t -i
memory_limit = ${PHP_INI_MEMORY_LIMIT}
EOF
DOLIBARR_MAIN_PROD="1"
  if [[ -n ${PHP_DEBUG} ]]; then
    cat >>${PHP_INI_DIR}/conf.d/dolibarr-php.ini <<EOF
display_errors = On
error_reporting = E_ALL
display_startup_errors = On
EOF
  DOLIBARR_MAIN_PROD="0"
  fi

  if [[ ! -f /var/www/dolidock/html/conf/conf.php ]]; then
    # Dolibarr encrypts bank details and stored passwords with this identifier. Computed from the
    # address, as it always was, it makes them unreadable when the address changes:
    # DOLI_INSTANCE_UNIQUE_ID fixes it. To replace it, give "new,old": Dolibarr encrypts with the
    # first key and also tries the others to decrypt.
    UNIQUE_ID=$(get_env_value 'DOLI_INSTANCE_UNIQUE_ID' "$(echo "$DOLI_URL_ROOT" | sha1sum | cut -d ' ' -f 1)")
    echo "[INIT] => update Dolibarr Config ..."
    cat >/var/www/dolidock/html/conf/conf.php <<EOF
<?php
\$dolibarr_main_prod="${DOLIBARR_MAIN_PROD}";
\$dolibarr_main_url_root='${DOLI_URL_ROOT}';
\$dolibarr_main_document_root='/var/www/dolidock/html';
\$dolibarr_main_url_root_alt='/custom';
\$dolibarr_main_document_root_alt='/var/www/dolidock/html/custom';
\$dolibarr_main_data_root='/var/www/dolidock/documents';
\$dolibarr_main_db_host='${DOLI_DB_HOST}';
\$dolibarr_main_db_port='${DOLI_DB_HOST_PORT}';
\$dolibarr_main_db_name='${DOLI_DB_NAME}';
\$dolibarr_main_db_prefix='llx_';
\$dolibarr_main_db_user='${DOLI_DB_USER}';
\$dolibarr_main_db_pass='${DOLI_DB_PASSWORD}';
\$dolibarr_main_db_type='${DOLI_DB_TYPE}';
\$dolibarr_main_authentication='${DOLI_AUTH}';
\$dolibarr_main_instance_unique_id='${UNIQUE_ID}';
EOF
    if [[ ${DOLI_AUTH} =~ .*ldap.* ]]; then
      echo "[INIT] => update Dolibarr Config with LDAP entries ..."
      cat >>/var/www/dolidock/html/conf/conf.php <<EOF
\$dolibarr_main_auth_ldap_host='${DOLI_LDAP_HOST}';
\$dolibarr_main_auth_ldap_port='${DOLI_LDAP_PORT}';
\$dolibarr_main_auth_ldap_version='${DOLI_LDAP_VERSION}';
\$dolibarr_main_auth_ldap_servertype='${DOLI_LDAP_SERVER_TYPE}';
\$dolibarr_main_auth_ldap_login_attribute='${DOLI_LDAP_LOGIN_ATTRIBUTE}';
\$dolibarr_main_auth_ldap_dn='${DOLI_LDAP_DN}';
\$dolibarr_main_auth_ldap_filter='${DOLI_LDAP_FILTER}';
\$dolibarr_main_auth_ldap_admin_login='${DOLI_LDAP_BIND_DN}';
\$dolibarr_main_auth_ldap_admin_pass='${DOLI_LDAP_BIND_PASS}';
\$dolibarr_main_auth_ldap_debug='${DOLI_LDAP_DEBUG}';
EOF
    fi
  fi

  echo "[INIT] => update ownership for file in Dolibarr Config ..."
  chown www-data:www-data /var/www/dolidock/html/conf/conf.php
  if [[ ${DOLI_DB_TYPE} == "pgsql" && ! -f /var/www/dolidock/documents/install.lock ]]; then
    chmod 600 /var/www/dolidock/html/conf/conf.php
  else
    chmod 400 /var/www/dolidock/html/conf/conf.php
  fi

  if [[ ${CURRENT_UID} -ne ${WWW_USER_ID} || ${CURRENT_GID} -ne ${WWW_GROUP_ID} ]]; then
    # Refresh file ownership cause it has changed
    echo "[INIT] => As UID / GID have changed from default, update ownership for files in /var/ww ..."
    chown -R www-data:www-data /var/www
  else
    # Reducing load on init : change ownership only for volumes declared in docker
    echo "[INIT] => update ownership for files in /var/www/dolidock/documents ..."
    chown -R www-data:www-data /var/www/dolidock/documents
  fi
}

# Waits until the database accepts the account of Dolibarr. There is no limit: both start
# together, and MySQL needs a minute to create its files the first time.
function waitForDataBase() {
  r=1

  while [[ ${r} -ne 0 ]]; do
    mysql -u ${DOLI_DB_USER} --protocol tcp -p${DOLI_DB_PASSWORD} -h ${DOLI_DB_HOST} -P ${DOLI_DB_HOST_PORT} --connect-timeout=5 -e "status" >/dev/null 2>&1
    r=$?
    if [[ ${r} -ne 0 ]]; then
      echo "Waiting that SQL database is up ..."
      sleep 2
    fi
  done
}

# Closes the web installer, which would otherwise let any visitor set up Dolibarr again. The
# lock is in the volume and also tells the next start that there is nothing to install.
function lockInstallation() {
  touch /var/www/dolidock/documents/install.lock
  chown www-data:www-data /var/www/dolidock/documents/install.lock
  chmod 400 /var/www/dolidock/documents/install.lock
}

# Creates an empty Dolibarr: tables, reference data, administrator account and first settings.
function initializeDatabase() {
  for fileSQL in /var/www/dolidock/html/install/mysql/tables/*.sql; do
    if [[ ${fileSQL} != *.key.sql ]]; then
      echo "Importing table from $(basename ${fileSQL}) ..."
      sed -i 's/--.*//g;' ${fileSQL} # remove all comment
      mysql -u ${DOLI_DB_USER} -p${DOLI_DB_PASSWORD} -h ${DOLI_DB_HOST} -P ${DOLI_DB_HOST_PORT} ${DOLI_DB_NAME} <${fileSQL}
    fi
  done

  for fileSQL in /var/www/dolidock/html/install/mysql/tables/*.key.sql; do
    echo "Importing table key from $(basename ${fileSQL}) ..."
    sed -i 's/--.*//g;' ${fileSQL}
    mysql -u ${DOLI_DB_USER} -p${DOLI_DB_PASSWORD} -h ${DOLI_DB_HOST} -P ${DOLI_DB_HOST_PORT} ${DOLI_DB_NAME} <${fileSQL} >/dev/null 2>&1
  done

  for fileSQL in /var/www/dolidock/html/install/mysql/functions/*.sql; do
    echo "Importing $(basename ${fileSQL}) ..."
    sed -i 's/--.*//g;' ${fileSQL}
    mysql -u ${DOLI_DB_USER} -p${DOLI_DB_PASSWORD} -h ${DOLI_DB_HOST} -P ${DOLI_DB_HOST_PORT} ${DOLI_DB_NAME} <${fileSQL} >/dev/null 2>&1
  done

  for fileSQL in /var/www/dolidock/html/install/mysql/data/*.sql; do
    echo "Importing data from $(basename ${fileSQL}) ..."
    sed -i 's/--.*//g;' ${fileSQL}
    mysql -u ${DOLI_DB_USER} -p${DOLI_DB_PASSWORD} -h ${DOLI_DB_HOST} -P ${DOLI_DB_HOST_PORT} ${DOLI_DB_NAME} <${fileSQL} >/dev/null 2>&1
  done

  echo "Create SuperAdmin account ..."
  pass_crypted=$(echo -n ${DOLI_ADMIN_PASSWORD} | md5sum | awk '{print $1}')
  mysql -u ${DOLI_DB_USER} -p${DOLI_DB_PASSWORD} -h ${DOLI_DB_HOST} -P ${DOLI_DB_HOST_PORT} ${DOLI_DB_NAME} -e "INSERT INTO llx_user (entity, login, pass_crypted, lastname, admin, statut) VALUES (0, '${DOLI_ADMIN_LOGIN}', '${pass_crypted}', 'SuperAdmin', 1, 1);" >/dev/null 2>&1

  echo "Set some default const ..."
  mysql -u ${DOLI_DB_USER} -p${DOLI_DB_PASSWORD} -h ${DOLI_DB_HOST} -P ${DOLI_DB_HOST_PORT} ${DOLI_DB_NAME} -e "DELETE FROM llx_const WHERE name='MAIN_VERSION_LAST_INSTALL';" >/dev/null 2>&1
  mysql -u ${DOLI_DB_USER} -p${DOLI_DB_PASSWORD} -h ${DOLI_DB_HOST} -P ${DOLI_DB_HOST_PORT} ${DOLI_DB_NAME} -e "DELETE FROM llx_const WHERE name='MAIN_NOT_INSTALLED';" >/dev/null 2>&1
  mysql -u ${DOLI_DB_USER} -p${DOLI_DB_PASSWORD} -h ${DOLI_DB_HOST} -P ${DOLI_DB_HOST_PORT} ${DOLI_DB_NAME} -e "DELETE FROM llx_const WHERE name='MAIN_LANG_DEFAULT';" >/dev/null 2>&1
  mysql -u ${DOLI_DB_USER} -p${DOLI_DB_PASSWORD} -h ${DOLI_DB_HOST} -P ${DOLI_DB_HOST_PORT} ${DOLI_DB_NAME} -e "INSERT INTO llx_const(name,value,type,visible,note,entity) values('MAIN_VERSION_LAST_INSTALL', '${DOLI_VERSION}', 'chaine', 0, 'Dolibarr version when install', 0);" >/dev/null 2>&1
  mysql -u ${DOLI_DB_USER} -p${DOLI_DB_PASSWORD} -h ${DOLI_DB_HOST} -P ${DOLI_DB_HOST_PORT} ${DOLI_DB_NAME} -e "INSERT INTO llx_const(name,value,type,visible,note,entity) VALUES ('MAIN_LANG_DEFAULT', 'auto', 'chaine', 0, 'Default language', 1);" >/dev/null 2>&1
  mysql -u ${DOLI_DB_USER} -p${DOLI_DB_PASSWORD} -h ${DOLI_DB_HOST} -P ${DOLI_DB_HOST_PORT} ${DOLI_DB_NAME} -e "INSERT INTO llx_const(name,value,type,visible,note,entity) VALUES ('SYSTEMTOOLS_MYSQLDUMP', '/usr/bin/mysqldump', 'chaine', 0, '', 0);" >/dev/null 2>&1

  echo "Grant RELOAD to ${DOLI_DB_USER}"
  echo "GRANT RELOAD ON *.* TO ${DOLI_DB_USER};" | mysql -u root -p${MYSQL_ROOT_PASSWORD} -h ${DOLI_DB_HOST} >/dev/null 2>&1
}

# Installs, restores or upgrades, then locks. The state of the database decides:
#   - no Dolibarr tables   -> restore from S3 when DOLI_INIT_FROM_S3 is true, else a new one
#   - older major version  -> upgrade
#   - otherwise            -> nothing
# Skipped once install.lock exists, so DOLI_INIT_FROM_S3 can stay true: a restart never
# replaces the data of a working instance.
function run() {
  initDolibarr
  echo "Current Version is : ${DOLI_VERSION}"

  if [[ ${DOLI_INSTALL_AUTO} -eq 1 && ${DOLI_CRON} -ne 1 && ! -f /var/www/dolidock/documents/install.lock && ${DOLI_DB_TYPE} != "pgsql" ]]; then
    waitForDataBase

    mysql -u ${DOLI_DB_USER} -p${DOLI_DB_PASSWORD} -h ${DOLI_DB_HOST} -P ${DOLI_DB_HOST_PORT} ${DOLI_DB_NAME} -e "SELECT Q.LAST_INSTALLED_VERSION FROM (SELECT INET_ATON(CONCAT(value, REPEAT('.0', 3 - CHAR_LENGTH(value) + CHAR_LENGTH(REPLACE(value, '.', ''))))) as VERSION_ATON, value as LAST_INSTALLED_VERSION FROM llx_const WHERE name IN ('MAIN_VERSION_LAST_INSTALL', 'MAIN_VERSION_LAST_UPGRADE') and entity=0) Q ORDER BY VERSION_ATON DESC LIMIT 1" >/tmp/lastinstall.result 2>&1
    r=$?
    # Left by initfrom-s3 when it was interrupted: the database answers but is incomplete.
    if [[ -f /var/www/dolidock/documents/.restore-in-progress ]]; then
      if ! is_boolean_yes "${DOLI_INIT_FROM_S3}"; then
        echo "[INIT] => a restore was interrupted: set DOLI_INIT_FROM_S3=true again, or empty both volumes" >&2
        exit 1
      fi
      r=1
    fi
    if [[ ${r} -ne 0 ]]; then
      if ! is_boolean_yes "${DOLI_INIT_FROM_S3}"; then
        echo "Initializing database from scratch ..."
        initializeDatabase
      else
        # Stopping here keeps the installation unlocked, so that the next start tries again.
        /usr/local/bin/initfrom-s3 || exit 1
        # Read now: DOLI_ACTUAL_VERSION was read when this script started, from an empty database.
        RESTORED_VERSION=$(mysql -N -u ${DOLI_DB_USER} -p${DOLI_DB_PASSWORD} -h ${DOLI_DB_HOST} -P ${DOLI_DB_HOST_PORT} ${DOLI_DB_NAME} -e "SELECT Q.LAST_INSTALLED_VERSION FROM (SELECT INET_ATON(CONCAT(value, REPEAT('.0', 3 - CHAR_LENGTH(value) + CHAR_LENGTH(REPLACE(value, '.', ''))))) as VERSION_ATON, value as LAST_INSTALLED_VERSION FROM llx_const WHERE name IN ('MAIN_VERSION_LAST_INSTALL', 'MAIN_VERSION_LAST_UPGRADE') and entity=0) Q ORDER BY VERSION_ATON DESC LIMIT 1")
        MAJORS_BEHIND=$((${DOLI_VERSION%%.*} - ${RESTORED_VERSION%%.*}))
        if [[ ${MAJORS_BEHIND} -eq 1 ]]; then
          migrateDatabase
        elif [[ ${MAJORS_BEHIND} -gt 1 ]]; then
          # Dolibarr only supports one major version at a time. Started anyway, because
          # migrateStepwise has to be run by hand in this container.
          echo "[INIT] => the backup is ${MAJORS_BEHIND} major versions behind (DB=${RESTORED_VERSION}, APP=${DOLI_VERSION}): run migrateStepwise" >&2
        else
          echo "Schema update is not required DB=${RESTORED_VERSION}, APP=${DOLI_VERSION}... Enjoy !!"
        fi
      fi

    else
      INSTALLED_VERSION=$(grep -v LAST_INSTALLED_VERSION /tmp/lastinstall.result)
      echo "Last installed Version is : ${INSTALLED_VERSION}"
      if [[ "$(echo ${INSTALLED_VERSION} | cut -d. -f1)" -lt "$(echo ${DOLI_VERSION} | cut -d. -f1)" ]]; then
        migrateDatabase
      else
        echo "Schema update is not required ... Enjoy !!"
      fi
    fi

    if [[ ${DOLI_VERSION} != "develop" ]]; then
      lockInstallation
    fi
  fi
}

# Each of these can also be given as a file, with the suffix _FILE (Docker secrets).
DOLI_DB_USER=$(get_env_value 'DOLI_DB_USER' 'doli')
DOLI_DB_PASSWORD=$(get_env_value 'DOLI_DB_PASSWORD' 'doli_pass')
DOLI_ADMIN_LOGIN=$(get_env_value 'DOLI_ADMIN_LOGIN' 'admin')
DOLI_ADMIN_PASSWORD=$(get_env_value 'DOLI_ADMIN_PASSWORD' 'admin')

#create php session dir if not exists
mkdir -p /var/www/dolidock/documents/sessions
#clean old sesssions
rm -rf /var/www/dolidock/documents/sessions/*

run

set -e

# With DOLI_CRON, the container only runs the scheduled jobs of Dolibarr and serves no page.
# The output goes to process 1 so that it shows in the logs of the container.
if [[ ${DOLI_CRON} -eq 1 ]]; then
  echo "PATH=\$PATH:/usr/local/bin" >/etc/cron.d/dolibarr
  echo "*/5 * * * * root /bin/su www-data -s /bin/sh -c '/var/www/scripts/cron/cron_run_jobs.php ${DOLI_CRON_KEY} ${DOLI_CRON_USER}' > /proc/1/fd/1 2> /proc/1/fd/2" >>/etc/cron.d/dolibarr
  cron -f
  exit 0
fi

# Weekly backup by e-mail, only when a sender is configured.
if [[ -n ${BACKUP_FROM} ]]; then
  echo "PATH=\$PATH:/usr/local/bin" >/etc/cron.d/autobackup
  echo "0 0 * * 0 root /usr/local/bin/autobackup" >>/etc/cron.d/autobackup
  cron
fi

# Arguments starting with a dash are options for Apache, not a command to run.
if [ "${1#-}" != "$1" ]; then
  set -- apache2-foreground "$@"
fi

exec "$@"
