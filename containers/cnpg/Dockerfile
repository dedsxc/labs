FROM ghcr.io/cloudnative-pg/postgresql:19.0-standard-trixie@sha256:1bc76135bc5d85412cac6b921aa18999a65fc95ffb5e7232b4c60046c94f52ff

USER root 

# Install dependencies
RUN apt-get update && apt-get install -y curl pgcopydb

# Install percona-release
RUN curl -O https://repo.percona.com/apt/percona-release_latest.generic_all.deb
RUN apt install -y gnupg2 lsb-release ./percona-release_latest.generic_all.deb
RUN apt update

# Install pg_stat_monitor
RUN PG_MAJOR=$(ls /usr/lib/postgresql/ | head -n 1) && \
    percona-release setup ppg${PG_MAJOR} && \
    apt-get install -y percona-pg-stat-monitor${PG_MAJOR}

# Smoke test for pg_stat_monitor installation
RUN PG_MAJOR=$(ls /usr/lib/postgresql/ | head -n 1) && \
    PGBIN=/usr/lib/postgresql/${PG_MAJOR}/bin && \
    su postgres -s /bin/sh -c "${PGBIN}/initdb -D /tmp/pgsm-test >/dev/null && \
      ${PGBIN}/postgres --single -D /tmp/pgsm-test -c shared_preload_libraries=pg_stat_monitor postgres </dev/null" && \
    rm -rf /tmp/pgsm-test

# # Clean up apt cache
RUN apt-get clean && rm -rf /var/lib/apt/lists/*

# # Add rights on /tmp to the postgres user
RUN chown -R postgres:postgres /tmp

USER postgres

