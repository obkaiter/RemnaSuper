#!/usr/bin/env bash

ufw_rules() {
    local ufw_path

    ufw_path="$(type -P ufw)" || return 1
    LC_ALL=C.UTF-8 /usr/bin/python3 -IB -c '
import sys

sys.argv[0] = sys.argv.pop(1)
sys.path.append(sys.argv.pop(1))
from ufw_rules import run_ufw_command

raise SystemExit(run_ufw_command(*sys.argv[1:]))
' "$ufw_path" "$REMNASUPER_APP_DIR/lib/system" "$@"
}

ufw_ssh_ports() {
    local listeners socket_config sshd_settings local_address processes endpoint key port
    local -a ports=() endpoints=()

    if check_command ss >/dev/null && listeners="$(LC_ALL=C ss -H -ltnp 2>/dev/null)"; then
        while read -r _ _ _ local_address _ processes; do
            if [[ "$processes" == *'("sshd",'* ]]; then
                ports+=("${local_address##*:}")
            fi
        done <<< "$listeners"
    fi
    if check_command systemctl >/dev/null && systemctl is-active --quiet ssh.socket &&
        socket_config="$(LC_ALL=C systemctl show --property=Listen --value ssh.socket)"; then
        read -r -a endpoints <<< "$socket_config"
        for endpoint in "${endpoints[@]}"; do
            if [[ "$endpoint" =~ :([0-9]+)$ ]]; then
                ports+=("${BASH_REMATCH[1]}")
            fi
        done
    fi
    if (( ${#ports[@]} == 0 )) && check_command sshd >/dev/null &&
        sshd_settings="$(LC_ALL=C sshd -T -f "$SSHD_CONFIG" 2>/dev/null)"; then
        while read -r key port; do
            if [[ "$key" == port ]]; then
                ports+=("$port")
            fi
        done <<< "$sshd_settings"
    fi
    printf '%s' "${ports[*]}"
}

change_ufw_rules() {
    local result

    result="$(ufw_rules "$@")" || return 1
    success "$result"
}

cleanup_ufw_rules() {
    local snapshot="$1" ssh_ports

    ssh_ports="$(ufw_ssh_ports)"
    if [[ "$ssh_ports" != "$2" ]]; then
        error "Порты SSH изменились. Откройте действие заново."
        return 1
    fi
    change_ufw_rules cleanup "$snapshot" "$ssh_ports"
}
