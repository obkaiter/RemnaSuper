#!/usr/bin/env bash

valid_relay_domain() {
    local domain="$1"
    local LC_ALL=C
    local label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'

    [[ ${#domain} -le 253 && "$domain" =~ ^($label\.)+$label$ && "${domain##*.}" =~ [a-z] ]]
}

valid_relay_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

relay_package_installed() {
    [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null)" == 'install ok installed' ]]
}

run_relay_haproxy() {
    local PATH="$PATH:/usr/sbin:/sbin"

    check_command haproxy >&2 && haproxy "$@"
}

write_relay_config() {
    cat <<'EOF' || return 1
# RemnaSuper HAProxy
# ==================================================
# Центральный TCP-мост
# ==================================================

global
    # Логи в stdout для systemd/journald
    log stdout format raw local0

    # Максимум одновременных соединений
    maxconn 10000

    user haproxy
    group haproxy

    # Локальный сокет статистики
    stats socket /run/haproxy/admin.sock mode 660 level operator
    stats timeout 30s
EOF

    write_relay_defaults || return 1
    write_relay_proxy_config "$@"
}

write_relay_defaults() {
    cat <<'EOF'

defaults
    log global
    mode tcp
    option tcplog

    # Время установки соединения с зарубежной нодой
    timeout connect 8s

    # Таймауты неактивности соединений
    timeout client 2h
    timeout server 2h
    timeout tunnel 2h
EOF
}

write_relay_proxy_config() {
    local route kind domain port backend

    cat <<'EOF' || return 1

# ==================================================
# FRONTEND: точка входа пользователей
# ==================================================

frontend bitwire_entry
    bind 0.0.0.0:443
    mode tcp

    tcp-request inspect-delay 5s
EOF

    if (( $# )); then
        printf '\n    # Разрешённые SNI\n' || return 1
        for route in "$@"; do
            read -r _ domain _ <<< "$route"
            printf '    acl relay_sni req.ssl_sni -i %s\n' "$domain" || return 1
        done
        cat <<'EOF' || return 1

    # Отклоняем неизвестные SNI
    tcp-request content reject if { req.ssl_hello_type 1 } !relay_sni

    # Пропускаем только распознанный TLS ClientHello
    tcp-request content accept if { req.ssl_hello_type 1 } relay_sni
EOF
    fi

    cat <<'EOF' || return 1

    # Отклоняем трафик, не прошедший проверку
    tcp-request content reject if WAIT_END
EOF

    if (( $# )); then
        printf '\n    # Маршрутизация\n' || return 1
        for route in "$@"; do
            read -r kind domain _ <<< "$route"
            backend="exit_$domain"
            [[ "$kind" != site ]] || backend=relay_site
            printf '    use_backend %s if { req.ssl_sni -i %s }\n' "$backend" "$domain" || return 1
        done
    fi
    printf '\n    # Никакого default_backend\n' || return 1

    for route in "$@"; do
        read -r kind domain port <<< "$route"
        if [[ "$kind" == site ]]; then
            printf '\n# Сайт-заглушка — %s\nbackend relay_site\n    mode tcp\n    server nginx %s\n' \
                "$domain" "$RELAY_SITE_SOCKET" || return 1
        else
            printf '\n# %s\nbackend exit_%s\n    mode tcp\n    server node %s:%s check inter 10s fall 3 rise 2\n' \
                "$domain" "$domain" "$domain" "$port" || return 1
        fi
    done
}

read_generated_relay_routes() {
    LC_ALL=C awk '
        $1 ~ /^(frontend|backend|listen|defaults|global)$/ {
            active = ($1 == "frontend" && $2 == "bitwire_entry")
            backend = ($1 == "backend" ? $2 : "")
        }
        active && $1 == "use_backend" && $5 == "req.ssl_sni" && $6 == "-i" {
            domains[++count] = $7
            backends[count] = $2
        }
        backend && $1 == "server" && $2 == "node" {
            if (match($3, /:[0-9]+$/)) ports[backend] = substr($3, RSTART + 1)
        }
        END {
            for (i = 1; i <= count; i++) {
                backend = backends[i]
                domain = domains[i]
                if (backend == "relay_site") print "site", domain
                else if (backend == "exit_" domain && backend in ports) print "node", domain, ports[backend]
            }
        }
    '
}

relay_routing_section() {
    local part="$1"

    LC_ALL=C awk -v part="$part" '
        $0 == "# RemnaSuper TCP routing" { found = 1 }
        (part == "base" && !found) || (part == "routes" && found) { print }
    '
}

write_relay_routing_section() {
    local contstats="$1"
    shift

    printf '# RemnaSuper TCP routing\n' || return 1
    write_relay_defaults || return 1
    if (( contstats )); then
        printf '    option contstats # RemnaSuper traffic\n' || return 1
    fi
    write_relay_proxy_config "$@"
}

relay_external_config() {
    local action="$1" domain="${2:-}" port="${3:-}" target_frontend="${4:-}" target_backend="${5:-}" status=0

    LC_ALL=C awk -v action="$action" -v domain="$domain" -v port="$port" \
        -v target_frontend="$target_frontend" -v target_backend="$target_backend" '
        function collect_sni(first, last,    i, result) {
            for (i = first; i <= last; i++) {
                if ($i !~ /^[[:alnum:]]([[:alnum:].-]*[[:alnum:]])?$/ || $i !~ /\./) return ""
                result = result " " $i
            }
            return result
        }
        function record_routes(list, frontend, backend,    i, n, names, key, remaining) {
            n = split(list, names, " ")
            for (i = 1; i <= n; i++) {
                key = tolower(names[i]) " " frontend " " backend
                if (action == "list" && !seen[key]++) {
                    listed_routes[++route_count] = key
                    listed_backends[route_count] = backend
                }
                if (tolower(names[i]) == domain && frontend == target_frontend) {
                    if (action == "add" || backend == target_backend) {
                        found = 1
                        continue
                    }
                    if (action == "remove") route_remains = 1
                }
                remaining = remaining " " names[i]
            }
            return remaining
        }
        function route_rule(line, backend, fetch, names) {
            return names == "" ? "" : indents[line] "use_backend " backend " if { " fetch names " }"
        }
        function backend_is_used(backend,    line, text) {
            for (line = 1; line <= FNR; line++) {
                if (line == backend_lines[backend]) continue
                text = (line in edits) ? edits[line] : raw[line]
                if (text ~ /^[[:space:]]*#/) continue
                sub(/[[:space:]]+#.*/, "", text)
                if (text ~ /^[[:space:]]*(use_backend|default_backend)[[:space:]]/ &&
                    text ~ /(%\[|[$\\])/) return 1
                gsub(/[^[:alnum:]_.:-]+/, " ", text)
                if (index(" " text " ", " " backend " ")) return 1
            }
            return 0
        }
        function allowlist_key(    key, i) {
            allowlist_acl = accept_acl
            key = entry_section SUBSEP allowlist_acl
            if (allowlist_acl == "" || allowlist_acl != reject_acl ||
                (!acl_counts[key] && !acl_empty_lines[key]) || unsupported[key]) {
                if (action == "remove" && allowlist_acl != "" && allowlist_acl == reject_acl) return ""
                allowlist_acl = "relay_sni"
                key = entry_section SUBSEP allowlist_acl
                if ((!acl_counts[key] && !acl_empty_lines[key]) || unsupported[key]) return ""
            }
            for (i = 1; i <= acl_counts[key]; i++) {
                if (acl_fetches[key, i] !~ /^(req\.ssl_sni|req_ssl_sni)( -i)?$/) return ""
            }
            return key
        }
        function allowlist_line(key,    i, list, line) {
            for (i = 1; i <= acl_counts[key]; i++) {
                list = list acl_lists[key, i]
                if (i == 1 || acl_lines[key, i] == line + 1) line = acl_lines[key, i]
            }
            return index(tolower(list) " ", " " domain " ") == 0 ? line : 0
        }
        function remove_allowlist_sni(key,    i, j, n, names, list, remaining, line, empty_line, has_names) {
            for (i = 1; i <= acl_counts[key]; i++) {
                list = acl_lists[key, i]
                n = split(list, names, " ")
                remaining = ""
                for (j = 1; j <= n; j++) {
                    if (tolower(names[j]) != domain) remaining = remaining " " names[j]
                }
                if (remaining != "") has_names = 1
                if (remaining == list) continue
                line = acl_lines[key, i]
                if (remaining != "") {
                    edits[line] = indents[line] "acl " allowlist_acl " " acl_fetches[key, i] remaining
                } else {
                    edits[line] = ""
                    if (!empty_line) empty_line = line
                }
            }
            if (empty_line && !has_names && !acl_empty_lines[key])
                edits[empty_line] = indents[empty_line] "acl " allowlist_acl " always_false"
        }
        {
            if (action != "list") raw[FNR] = $0
            sub(/[[:space:]]+#.*/, "")
            direct_sni = 0
        }
        $1 ~ /^(frontend|listen|backend|defaults|global|peers|resolvers|userlist|cache|mailers|program|ring|log-forward|log-profile|traces|acme|crt-store|http-errors|fcgi-app)$/ {
            section++
            entry = ($2 == target_frontend && ($1 == "frontend" || (action == "remove" && $1 == "listen")))
            if (entry) { entry_count++; entry_section = section; entry_end = FNR }
            frontend = $1 ~ /^(frontend|listen)$/ && $2 ~ /^[[:alnum:]_.:-]+$/ ? $2 : ""
            backend_section = ($1 == "backend" || (action == "list" && $1 == "listen")) ? $2 : ""
            if ($1 ~ /^(backend|listen)$/) backend_names[$2]++
            if (backend_section && (action == "add" || (action == "remove" && NF == 2))) backend_lines[$2] = FNR
            next
        }
        action == "list" && backend_section && $1 ~ /^(server|server-template)$/ {
            address = ($1 == "server" ? $3 : $4)
            if (address ~ /^[[:graph:]]+$/ && !seen_addresses[backend_section, address]++) {
                addresses[backend_section] = addresses[backend_section] (addresses[backend_section] ? ", " : "") address
            }
        }
        backend_section && (action == "add" || (action == "remove" && backend_section == target_backend)) &&
            NF && $1 !~ /^#/ {
            backend_directives[backend_section]++
            $1 = $1
            if ($0 == "mode tcp") backend_tcp[backend_section] = FNR
            server_port = substr($3, length(domain) + 2)
            if (server_port ~ /^[0-9]+$/ && length(server_port) <= 5 &&
                server_port + 0 >= 1 && server_port + 0 <= 65535 &&
                $0 == "server node " domain ":" server_port " check inter 10s fall 3 rise 2") {
                backend_node[backend_section] = FNR
                backend_port[backend_section] = server_port
            }
        }
        entry && NF == 9 && $1 == "tcp-request" && $2 == "content" &&
            $4 == "if" && $5 == "{" && $6 ~ /^(req\.ssl_hello_type|req_ssl_hello_type)$/ &&
            $7 == "1" && $8 == "}" {
            if ($3 == "reject" && $9 ~ /^![[:alnum:]_.:-]+$/) reject_acl = substr($9, 2)
            if ($3 == "accept" && $9 ~ /^[[:alnum:]_.:-]+$/) accept_acl = $9
        }
        entry && action == "add" && NF && $1 !~ /^#/ { entry_end = FNR }
        !frontend { next }
        $1 == "acl" {
            key = section SUBSEP $2
            list = $3 ~ /^(req\.ssl_sni|req_ssl_sni|ssl_fc_sni)$/ ? collect_sni(4 + ($4 == "-i"), NF) : ""
            if (entry) {
                indents[FNR] = substr($0, 1, match($0, /[^[:space:]]/) - 1)
                comments[FNR] = substr(raw[FNR], length($0) + 1)
            }
            if (NF == 3 && $3 == "always_false") acl_empty_lines[key] = FNR
            else if (list == "") unsupported[key] = 1
            else {
                acl_lists[key, ++acl_counts[key]] = list
                acl_fetches[key, acl_counts[key]] = $3 ($4 == "-i" ? " -i" : "")
                if (entry) acl_lines[key, acl_counts[key]] = FNR
            }
        }
        entry && action == "remove" && $1 == "use_backend" { unparsed_switches++ }
        $1 == "use_backend" && $2 ~ /^[[:alnum:]_.:-]+$/ && $3 == "if" {
            indents[FNR] = substr($0, 1, match($0, /[^[:space:]]/) - 1)
            if (action == "remove") comments[FNR] = substr(raw[FNR], length($0) + 1)
            if (NF == 4) {
                count++
                acl_keys[count] = section SUBSEP $4
                frontend_names[count] = frontend
                rule_backends[count] = $2
                rule_lines[count] = FNR
            } else if ($4 == "{" && $5 ~ /^(req\.ssl_sni|req_ssl_sni|ssl_fc_sni)$/ && $NF == "}") {
                list = collect_sni(6 + ($6 == "-i"), NF - 1)
                direct_sni = (list != "")
                if (entry && action == "remove" && direct_sni) unparsed_switches--
                remaining = record_routes(list, frontend, $2)
                if (action == "remove" && remaining != list) {
                    edits[FNR] = route_rule(FNR, $2, $5 ($6 == "-i" ? " -i" : ""), remaining)
                }
            }
        }
        entry && action == "add" && $1 == "use_backend" && !first_other_switch {
            if (direct_sni) last_sni_switch = FNR
            else first_other_switch = FNR
        }
        END {
            for (i = 1; i <= count; i++) {
                key = acl_keys[i]
                if (unsupported[key]) continue
                if (action == "remove" && frontend_names[i] == target_frontend &&
                    (acl_counts[key] || acl_empty_lines[key])) unparsed_switches--
                modified = 0
                replacement = ""
                line = rule_lines[i]
                for (j = 1; j <= acl_counts[key]; j++) {
                    list = acl_lists[key, j]
                    remaining = record_routes(list, frontend_names[i], rule_backends[i])
                    if (list != remaining) modified = 1
                    rule = route_rule(line, rule_backends[i], acl_fetches[key, j], remaining)
                    if (rule != "") replacement = replacement (replacement == "" ? "" : "\n") rule
                }
                if (action == "remove" && modified) edits[line] = replacement
            }
            if (action == "list") {
                for (i = 1; i <= route_count; i++) {
                    targets = addresses[listed_backends[i]]
                    print "external", listed_routes[i] (targets == "" ? "" : " " targets)
                }
                exit
            }
            if (action == "remove") {
                if (!found) exit 23
                if (!route_remains && !unparsed_switches && entry_count == 1) {
                    key = allowlist_key()
                    if (key != "") remove_allowlist_sni(key)
                }
                prefix = substr(target_backend, 1, length(target_backend) - length(domain))
                if (target_backend == prefix domain && prefix ~ /^exit_([0-9]+_)?$/ &&
                    backend_lines[target_backend] && backend_names[target_backend] == 1 &&
                    backend_directives[target_backend] == 2 && backend_tcp[target_backend] &&
                    backend_node[target_backend] && !backend_is_used(target_backend)) {
                    line = backend_lines[target_backend]
                    edits[line] = edits[backend_tcp[target_backend]] = edits[backend_node[target_backend]] = ""
                    if (raw[line - 1] == "# " domain) edits[line - 1] = ""
                }
            }
            if (action == "add") {
                if (entry_count != 1) exit 21
                if (found) exit 22
                key = allowlist_key()
                if (key != "") {
                    line = acl_empty_lines[key]
                    if (line && !acl_counts[key]) edits[line] = indents[line] "acl " allowlist_acl " req.ssl_sni -i " domain
                    else acl_after = allowlist_line(key)
                }
                if (last_sni_switch) route_after = last_sni_switch
                else if (first_other_switch) route_after = first_other_switch - 1
                else route_after = entry_end
                backend = "exit_" domain
                for (suffix = 2; backend_names[backend]; suffix++) {
                    if (backend_names[backend] == 1 && backend_directives[backend] == 2 &&
                        backend_tcp[backend] && backend_node[backend] && backend_port[backend] == port) break
                    backend = "exit_" suffix "_" domain
                }
                backend_line = backend_lines[backend]
            }
            for (line = 1; line <= FNR; line++) {
                if (line == backend_line && raw[line - 1] != "# " domain) printf "# %s\n", domain
                if (!(line in edits)) print raw[line]
                else if (edits[line] != "") print edits[line] comments[line]
                if (line == acl_after) {
                    match(raw[line], /^[[:blank:]]*/)
                    printf "%sacl %s req.ssl_sni -i %s\n", substr(raw[line], 1, RLENGTH), allowlist_acl, domain
                }
                if (line == route_after) {
                    printf "%suse_backend %s if { req.ssl_sni -i %s }\n", last_sni_switch ? indents[line] : "    ", backend, domain
                }
            }
            if (action == "add" && !backend_names[backend]) {
                printf "\n# %s\nbackend %s\n    mode tcp\n    server node %s:%s check inter 10s fall 3 rise 2\n", domain, backend, domain, port
            }
        }
    ' "$RELAY_HAPROXY_CONFIG" || status=$?

    case "$status" in
        21) error "Для добавления подключения нужен один frontend $target_frontend." >&2 ;;
        22) error "SNI $domain уже настроен в $target_frontend." >&2 ;;
        23) error "Маршрут SNI $domain к $target_backend в $target_frontend отсутствует." >&2 ;;
    esac
    return "$status"
}

read_relay_connections() {
    local connections_variable="$1" mode_variable="$2" routes='' generated scope=external
    local -a controlled_routes=()

    if [[ ! -f "$RELAY_HAPROXY_CONFIG" || ! -r "$RELAY_HAPROXY_CONFIG" ]]; then
        error "Не удалось прочитать конфигурацию HAProxy: $RELAY_HAPROXY_CONFIG."
        return 1
    fi
    if [[ ! -L "$RELAY_HAPROXY_CONFIG" ]]; then
        if grep -Fxq '# RemnaSuper TCP routing' "$RELAY_HAPROXY_CONFIG"; then
            scope=managed
        elif grep -Fxq '# RemnaSuper HAProxy' "$RELAY_HAPROXY_CONFIG"; then
            scope=legacy
        elif ! grep -Eq '^[[:space:]]*(frontend|listen|backend)([[:space:]]|$)' "$RELAY_HAPROXY_CONFIG"; then
            scope=empty
        fi
    fi
    if [[ "$scope" == managed || "$scope" == legacy ]]; then
        generated="$(relay_stats_config strip "$RELAY_HAPROXY_CONFIG" | relay_bandwidth_config strip -)" || return 1
        if [[ "$scope" == managed ]]; then
            generated="$(relay_routing_section routes <<< "$generated")" || return 1
        fi
        routes="$(read_generated_relay_routes <<< "$generated")" || return 1
        if [[ -n "$routes" ]]; then
            mapfile -t controlled_routes <<< "$routes"
        fi
        if [[ "$scope" == managed ]]; then
            cmp -s <(printf '%s\n' "$generated") <(write_relay_routing_section 0 "${controlled_routes[@]}") || scope=external
        else
            cmp -s <(printf '%s\n' "$generated") <(write_relay_config "${controlled_routes[@]}") || scope=external
        fi
    fi
    if [[ "$scope" == external ]]; then
        routes="$(relay_external_config list)" || return 1
    fi
    if [[ -n "$routes" ]]; then
        mapfile -t "$connections_variable" <<< "$routes" || return 1
    else
        mapfile -t "$connections_variable" < /dev/null || return 1
    fi
    printf -v "$mode_variable" '%s' "$scope"
}

check_relay_routing_editable() {
    local mode="$1" listeners

    if [[ "$mode" == external ]]; then
        error "Это действие требует конфигурации HAProxy, управляемой RemnaSuper."
        return 1
    fi
    if [[ "$mode" == empty ]]; then
        check_command ss || return 1
        listeners="$(ss -H -ltn 'sport = :443')" || return 1
        if [[ -n "$listeners" ]]; then
            error "TCP/443 уже занят. RemnaSuper не может добавить слушатель релея."
            return 1
        fi
    fi
}

wait_relay_listener() {
    local attempt listeners

    for attempt in {1..8}; do
        listeners="$(ss -H -4 -ltnp 'sport = :443')" || return 1
        if [[ "$listeners" == *'"haproxy"'* ]]; then
            return 0
        fi
        (( attempt == 8 )) || sleep 1
    done
    error "HAProxy не открыл TCP/443 после применения конфигурации."
    return 1
}

cleanup_relay_config() {
    if (( ! applied )) && [[ ! -e "$candidate" ]]; then
        if [[ -n "$backup_file" ]]; then
            if ! cp -p -- "$backup_file" "$candidate" || ! mv -T -- "$candidate" "$RELAY_HAPROXY_CONFIG"; then
                error "Не удалось вернуть конфигурацию HAProxy из $backup_file."
                rm -f -- "$candidate"
                return 1
            fi
        elif ! rm -f -- "$RELAY_HAPROXY_CONFIG"; then
            error "Не удалось удалить новую конфигурацию HAProxy."
            return
        fi
        if (( was_active && ! offline )); then
            systemctl "$service_action" haproxy || error "Не удалось запустить HAProxy с прежней конфигурацией."
        elif (( ! offline )); then
            systemctl stop haproxy || error "Не удалось остановить HAProxy."
        fi
    fi
    rm -f -- "$candidate"
}

commit_relay_config() (
    local service_action=reload
    if [[ "$1" == --restart ]]; then
        service_action=restart
        shift
    fi
    local offline="$1" generator="$2"
    shift 2
    local candidate backup_file='' was_active=0 applied=0 previous_worker=''

    prepare_relay_directories || return 1
    candidate="$(mktemp "${RELAY_HAPROXY_CONFIG}.XXXXXX")" || return 1
    trap cleanup_relay_config EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    "$generator" "$@" > "$candidate" || return 1
    if cmp -s "$candidate" "$RELAY_HAPROXY_CONFIG"; then
        return 0
    fi
    if [[ -L "$RELAY_HAPROXY_CONFIG" ]]; then
        error "Не удалось изменить символическую ссылку $RELAY_HAPROXY_CONFIG."
        return 1
    fi
    if (( ! offline )) && ! check_relay_haproxy_config "$candidate"; then
        error "Конфигурация HAProxy не прошла проверку."
        return 1
    fi
    if [[ -e "$RELAY_HAPROXY_CONFIG" ]]; then
        if ! backup_config_file "$RELAY_HAPROXY_CONFIG" backup_file "$RELAY_DIR/backups" ||
            ! chmod --reference="$RELAY_HAPROXY_CONFIG" "$candidate" ||
            ! chown --reference="$RELAY_HAPROXY_CONFIG" "$candidate"; then
            error "Не удалось подготовить конфигурацию HAProxy к замене."
            return 1
        fi
    fi
    if systemctl is-active --quiet haproxy; then
        was_active=1
        if [[ "$generator" == write_relay_install_config || "$generator" == relay_local_syslog_config ||
            "$generator" == write_relay_routing_config || "$generator" == relay_external_config ||
            "$generator" == relay_bandwidth_config ]]; then
            previous_worker="$(relay_traffic_command probe --worker 2>/dev/null)" || previous_worker=''
        fi
    fi
    if ! mv -T -- "$candidate" "$RELAY_HAPROXY_CONFIG"; then
        error "Не удалось заменить $RELAY_HAPROXY_CONFIG."
        return 1
    fi

    if (( offline )); then
        applied=1
        return 0
    fi
    if (( was_active )) || [[ "$service_action" == restart ]]; then
        systemctl "$service_action" haproxy || return 1
    else
        systemctl start haproxy || return 1
    fi
    if [[ "$generator" == write_relay_install_config || -n "$previous_worker" ]]; then
        wait_relay_stats_socket "$previous_worker" || return 1
    elif ! systemctl is-active --quiet haproxy; then
        error "HAProxy не запустился с новой конфигурацией."
        return 1
    fi
    if [[ "$generator" == write_relay_routing_config && "$1" == empty ]]; then
        wait_relay_listener || return 1
    fi
    applied=1
    return 0
)

write_relay_routing_config() {
    local bandwidth

    bandwidth="$(relay_bandwidth_config status "$RELAY_HAPROXY_CONFIG")" || return 1
    if [[ -n "$bandwidth" ]]; then
        render_relay_routing_config "$@" | relay_bandwidth_config set - "$bandwidth"
    else
        render_relay_routing_config "$@"
    fi
}

render_relay_routing_config() {
    local mode="$1" managed_lines contstats=0
    shift

    managed_lines="$(relay_stats_config owned "$RELAY_HAPROXY_CONFIG")" || return 1
    case "$mode" in
        legacy)
            write_relay_config "$@" | relay_stats_config restore - '' 0 "$managed_lines"
            return $?
            ;;
        managed) relay_routing_section base < "$RELAY_HAPROXY_CONFIG" || return 1 ;;
        empty) cat -- "$RELAY_HAPROXY_CONFIG" && printf '\n' || return 1 ;;
        *) return 1 ;;
    esac
    if [[ "$managed_lines" == *'option contstats # RemnaSuper traffic'* ]] ||
        relay_stats_config contstats "$RELAY_HAPROXY_CONFIG"; then
        contstats=1
    fi
    write_relay_routing_section "$contstats" "$@"
}

apply_relay_config() {
    check_relay_routing_editable "$1" || return 1
    commit_relay_config 0 write_relay_routing_config "$@"
}

install_relay_packages() (
    local package
    local -a missing=() options=(-o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30)

    check_command dpkg-query || return 1
    for package in "$@"; do
        if ! relay_package_installed "$package"; then
            missing+=("$package")
        fi
    done
    (( ${#missing[@]} )) || return 0
    check_command apt-get || return 1
    cd / || return 1
    step "Установка пакетов: ${missing[*]}."
    if apt-get "${options[@]}" update &&
        apt-get "${options[@]}" install -y --no-install-recommends "${missing[@]}"; then
        return 0
    fi
    error "Не удалось установить пакеты: ${missing[*]}."
    return 1
)

change_relay_connection() (
    local action="$1" domain="$2" port="${3:-$RELAY_NODE_DEFAULT_PORT}" frontend="${4:-}" backend="${5:-}"
    local route route_domain mode found=0
    local -a connections=() updated=()

    if [[ "$action" == add ]]; then
        valid_relay_port "$port" || return 1
        port=$(( 10#$port ))
    fi
    lock_relay && check_command systemctl && read_relay_connections connections mode || return 1
    if [[ "$mode" == external ]]; then
        if [[ -L "$RELAY_HAPROXY_CONFIG" ]]; then
            error "Не удалось изменить символическую ссылку $RELAY_HAPROXY_CONFIG."
            return 1
        fi
        if [[ "$action" == add ]]; then
            valid_relay_domain "$domain" || return 1
            commit_relay_config 0 relay_external_config add "$domain" "$port" bitwire_entry || return 1
            success "Добавлено подключение $domain → $domain:$port."
        else
            if [[ -z "$frontend" || -z "$backend" ]]; then
                error "Режим конфигурации HAProxy изменился. Выберите подключение заново."
                return 1
            fi
            commit_relay_config 0 relay_external_config remove "$domain" '' "$frontend" "$backend" || return 1
            success "Подключение с SNI $domain удалено."
        fi
        return 0
    fi
    if [[ -n "$frontend" || -n "$backend" ]]; then
        error "Режим конфигурации HAProxy изменился. Выберите подключение заново."
        return 1
    fi
    for route in "${connections[@]}"; do
        read -r _ route_domain _ <<< "$route"
        if [[ "$route_domain" == "$domain" ]]; then
            found=1
        else
            updated+=("$route")
        fi
    done
    if [[ "$action" == add ]]; then
        if ! valid_relay_domain "$domain" || (( found )); then
            error "Укажите корректный SNI, которого ещё нет в конфигурации."
            return 1
        fi
        apply_relay_config "$mode" "${connections[@]}" "node $domain $port" || return 1
        success "Добавлено подключение $domain → $domain:$port."
    else
        if (( ! found )); then
            error "Подключение с SNI $domain уже отсутствует."
            return 1
        fi
        apply_relay_config "$mode" "${updated[@]}" || return 1
        success "Подключение с SNI $domain удалено."
    fi
)
