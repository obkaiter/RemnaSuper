#!/usr/bin/env bash

run_node_network_check() {
    local status=0
    header "Проверить доступность узла"
    check_node_network || status=$?
    pause
    return "$status"
}

check_node_network() {
    local address port sni octet command_name timestamp log status=0
    local ipv4_pattern='^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$'

    read -rp "IPv4 проверяемого узла: " address || return 1
    if [[ ! "$address" =~ $ipv4_pattern ]]; then
        error "Укажите IPv4-адрес узла."
        return 1
    fi
    for octet in "${BASH_REMATCH[@]:1}"; do
        if (( octet > 255 )); then
            error "Некорректный IPv4-адрес."
            return 1
        fi
    done

    read -rp "TCP-порт [443]: " port || return 1
    port=${port:-443}
    if [[ ! "$port" =~ ^[0-9]{1,5}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
        error "Укажите TCP-порт от 1 до 65535."
        return 1
    fi
    port=$((10#$port))
    read -rp "SNI для TLS (необязательно): " sni || return 1

    for command_name in date hostname mktemp sleep timeout; do
        check_command "$command_name" || return 1
    done
    if ! timestamp="$(date +%Y%m%d-%H%M%S)" ||
        ! log="$(mktemp -- "$PWD/network-check-${address}-${timestamp}.XXXXXX.log")"; then
        error "Не удалось создать файл отчёта в текущем каталоге."
        return 1
    fi

    collect_node_network "$address" "$port" "$sni" 3>>"$log" || status=$?
    info "Отчёт: $log"
    return "$status"
}

node_network_note() {
    local level="$1" message="$2"
    printf '%s\n' "$message" >&3
    "$level" "$message"
}

node_network_probe() {
    local title="$1" status=0
    shift

    node_network_note step "$title"
    "$@" >&3 2>&1 || status=$?
    case "$status" in
        0) return 0 ;;
        124) node_network_note warn "$title — истекло время ожидания" ;;
        *) node_network_note warn "$title — код завершения $status" ;;
    esac
    return "$status"
}

node_network_dependencies() {
    local dependency command_name
    local -a dependencies=(ping:iputils-ping mtr:mtr-tiny traceroute:traceroute lft:lft
        nc:netcat-openbsd curl:curl openssl:openssl tracepath:iputils-tracepath ip:iproute2)
    local -a packages=()
    local -a apt_options=(-o Acquire::Retries=0 -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15)

    for dependency in "${dependencies[@]}"; do
        check_command "${dependency%%:*}" >/dev/null || packages+=("${dependency#*:}")
    done
    if (( ${#packages[@]} )); then
        check_command apt-get || return 1
        node_network_note step "Установка утилит через APT: ${packages[*]}"
        if ! apt-get "${apt_options[@]}" update >&3 2>&1 ||
            ! DEBIAN_FRONTEND=noninteractive apt-get "${apt_options[@]}" install -y "${packages[@]}" >&3 2>&1; then
            node_network_note error "Не удалось установить недостающие утилиты."
            return 1
        fi
    fi
    for dependency in "${dependencies[@]}"; do
        command_name=${dependency%%:*}
        check_command "$command_name" || return 1
    done
}

collect_node_network() {
    local address="$1" port="$2" sni="$3"
    local public_ip attempt started finished clock size mtu
    local connected=0 failed=0
    local -a tls_args=(-connect "$address:$port" -brief)
    local -a mtu_ok=() mtu_failed=()
    local -x LC_ALL=C

    printf 'Начало: %s\nСервер: %s\n' "$(date -u)" "$(hostname)" >&3 || return 1
    node_network_note info "Узел: $address:$port · SNI: ${sni:-не указан}"
    node_network_dependencies || return 1

    if public_ip="$(curl -4 -fsS --max-time 5 https://api.ipify.org 2>&3)" && [[ -n "$public_ip" ]]; then
        node_network_note info "Публичный IPv4 VPS: $public_ip"
    else
        node_network_note warn "Не удалось определить публичный IPv4 VPS."
    fi
    node_network_probe "Локальный маршрут" ip -4 route get "$address"
    node_network_probe "Адреса интерфейсов" ip -br address
    node_network_probe "Состояние интерфейсов" ip -br link
    node_network_probe "Ping — 10 ICMP-запросов" ping -4 -c 10 -W 2 "$address"
    if node_network_probe "TCP-порт $port" nc -4 -vz -w 5 "$address" "$port"; then
        node_network_note success "TCP-порт $port доступен."
    fi

    node_network_note step "Стабильность TCP — 10 подключений"
    for ((attempt = 1; attempt <= 10; attempt++)); do
        started=$(date +%s%3N) || return 1
        printf -v clock '%(%H:%M:%S)T' -1
        printf '[%d/10] %s ' "$attempt" "$clock" >&3
        if nc -4 -z -w 3 "$address" "$port" >/dev/null 2>&1; then
            finished=$(date +%s%3N) || return 1
            printf 'успех, %d мс\n' "$((finished - started))" >&3
            connected=$((connected + 1))
        else
            printf 'подключение не удалось\n' >&3
            failed=$((failed + 1))
        fi
        sleep 1 || return 1
    done

    node_network_probe "Трассировка ICMP" timeout 90 traceroute -4 -n -I -w 2 -q 2 "$address"
    node_network_probe "Трассировка UDP" timeout 90 traceroute -4 -n -w 2 -q 2 "$address"
    node_network_probe "Трассировка TCP" timeout 90 traceroute -4 -n -T -p "$port" -w 2 -q 2 "$address"
    node_network_probe "MTR по ICMP — 30 проб" timeout 90 mtr -4 -n -rw -c 30 "$address"
    node_network_probe "MTR по TCP — 30 проб" timeout 90 mtr -4 -n -T -P "$port" -rw -c 30 "$address"
    node_network_probe "Трассировка LFT" timeout 90 lft -S -d "$port" "$address"
    node_network_probe "MTU маршрута" timeout 60 tracepath -4 -n "$address"

    node_network_note step "Проверка MTU пакетами без фрагментации"
    for size in 1472 1464 1452 1422 1372 1272 1172; do
        mtu=$((size + 28))
        printf '\nMTU %d\n' "$mtu" >&3
        if ping -4 -M do -s "$size" -c 2 -W 2 "$address" >&3 2>&1; then
            mtu_ok+=("$mtu")
        else
            mtu_failed+=("$mtu")
        fi
    done
    if (( ${#mtu_ok[@]} )); then
        node_network_note success "MTU — получен ответ: ${mtu_ok[*]}"
    fi
    if (( ${#mtu_failed[@]} )); then
        node_network_note warn "MTU — нет ответа или ошибка: ${mtu_failed[*]}"
    fi

    if [[ -n "$sni" ]]; then
        tls_args+=(-servername "$sni")
    fi
    if node_network_probe "TLS-рукопожатие" timeout 15 openssl s_client "${tls_args[@]}" </dev/null; then
        node_network_note success "TLS-рукопожатие завершено."
    fi

    section "Итог"
    node_network_note info "TCP до $address:$port — успешно $connected/10, ошибок $failed/10 ($((failed * 10))%)"
    if (( connected == 10 )); then
        node_network_note success "TCP доступен."
    elif (( connected > 0 )); then
        node_network_note warn "TCP нестабилен."
    else
        node_network_note error "TCP недоступен."
    fi
    printf 'Завершено: %s\n' "$(date -u)" >&3
    (( connected > 0 ))
}
