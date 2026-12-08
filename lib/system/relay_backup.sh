#!/usr/bin/env bash

relay_backup_command() (
    check_command /usr/bin/python3 >&2 || return 1
    export INSTALL_DIR REMNASUPER_VERSION RELAY_DIR RELAY_SERVICE RELAY_SERVICE_LINK
    export RELAY_BACKUP_DIR RELAY_BACKUP_SERVICE RELAY_BACKUP_TIMER RELAY_BACKUP_TLS_DIR RELAY_HAPROXY_CONFIG
    export RELAY_NGINX_CONFIG RELAY_NGINX_DEFAULT RELAY_SITE_ROOT RELAY_SITE_TLS_DIR RELAY_ACME_HOME
    export RELAY_ACME_WEBROOT RELAY_ACME_NGINX_CONFIG RELAY_ACME_CRON
    /usr/bin/python3 -B "$REMNASUPER_APP_DIR/lib/system/relay_backup.py" "$@"
)

stop_relay_backup_schedule() {
    local unit service_path="/etc/systemd/system/$RELAY_BACKUP_SERVICE" timer_path="/etc/systemd/system/$RELAY_BACKUP_TIMER"

    for unit in "$service_path" "$timer_path"; do
        if [[ -e "$unit" || -L "$unit" ]]; then
            if [[ -L "$unit" || ! -f "$unit" || "$(head -n 1 -- "$unit")" != '# RemnaSuper' ]]; then
                error "Путь $unit занят другим unit systemd."
                return 1
            fi
        fi
    done
    if [[ -f "$timer_path" ]]; then
        systemctl disable --now "$RELAY_BACKUP_TIMER" || return 1
    fi
    if [[ -f "$service_path" ]]; then
        systemctl stop "$RELAY_BACKUP_SERVICE" || return 1
    fi
    if [[ -f "$timer_path" || -f "$service_path" ]]; then
        rm -f -- "$service_path" "$timer_path" && systemctl daemon-reload || return 1
    fi
}
