#!/usr/bin/env bash

_read_zapret_strategy_from_config() {
    local config_file="$1"

    awk '
        /^NFQWS2_OPT="/ && !found {
            found=1
            line=$0
            sub(/^NFQWS2_OPT="/, "", line)
            if (line ~ /"[[:space:]]*$/) {
                sub(/"[[:space:]]*$/, "", line)
                closed=1
                print line
                exit
            }
            if (length(line) > 0) {
                print line
            }
            in_block=1
            next
        }
        in_block {
            if (/^"[[:space:]]*$/) {
                closed=1
                exit
            }
            print
        }
        END {
            if (!found || !closed) {
                exit 42
            }
        }
    ' "$config_file"
}

_write_zapret_strategy_to_config() {
    local strategy_block="$1"
    local config_file="$ZAPRET_DIR/config"
    local backup_file
    local tmp_file

    if [ ! -f "$config_file" ]; then
        error "Конфигурация zapret2 не найдена: $config_file"
        return 1
    fi

    tmp_file="$(mktemp "$ZAPRET_DIR/.config.XXXXXX")" || {
        error "Не удалось создать временный файл для конфигурации zapret2."
        return 1
    }

    if ! awk -v strategy_block="$strategy_block" '
        /^NFQWS2_OPT="/ && !replaced {
            print "NFQWS2_OPT=\""
            print strategy_block
            line=$0
            sub(/^NFQWS2_OPT="/, "", line)
            if (line ~ /"[[:space:]]*$/) {
                print "\""
            } else {
                in_block=1
            }
            replaced=1
            next
        }
        in_block {
            if (/^"[[:space:]]*$/) {
                print "\""
                in_block=0
            }
            next
        }
        { print }
        END {
            if (!replaced || in_block) {
                exit 42
            }
        }
    ' "$config_file" > "$tmp_file"; then
        rm -f "$tmp_file"
        error "Не удалось заменить NFQWS2_OPT в $config_file."
        return 1
    fi

    if ! bash -n "$tmp_file"; then
        rm -f "$tmp_file"
        error "Сформированная конфигурация не прошла проверку синтаксиса."
        return 1
    fi

    if ! chmod --reference="$config_file" "$tmp_file" || ! backup_config_file "$config_file" backup_file || ! mv -T -- "$tmp_file" "$config_file"; then
        rm -f "$tmp_file"
        error "Не удалось сохранить новую конфигурацию zapret2."
        return 1
    fi

    config_backup="$backup_file"
    return 0
}

apply_zapret_strategy_from_log() {
    local search_log="$1"
    local http_strategy
    local https_strategy
    local quic_strategy
    local strategy_lines=()
    local strategy_block=""
    local index
    local strategy

    http_strategy="$(awk '
        /^\* SUMMARY/ { in_summary=1; next }
        in_summary && /^Please note/ { exit }
        in_summary && /^curl_test_http ipv4 .* : nfqws2 / {
            sub(/^.* : nfqws2 /, "")
            sub(/^--wf-l3=ipv4[[:space:]]+/, "")
            sub(/^--wf-tcp-out=80[[:space:]]+/, "")
            sub(/\r$/, "")
            print
            exit
        }
    ' "$search_log")"
    https_strategy="$(awk '
        /^\* SUMMARY/ { in_summary=1; next }
        in_summary && /^Please note/ { exit }
        in_summary && /^curl_test_https_tls(12|13) ipv4 .* : nfqws2 / {
            sub(/^.* : nfqws2 /, "")
            sub(/^--wf-l3=ipv4[[:space:]]+/, "")
            sub(/^--wf-tcp-out=443[[:space:]]+/, "")
            sub(/\r$/, "")
            print
            exit
        }
    ' "$search_log")"
    quic_strategy="$(awk '
        /^\* SUMMARY/ { in_summary=1; next }
        in_summary && /^Please note/ { exit }
        in_summary && /^curl_test_http3 ipv4 .* : nfqws2 / {
            sub(/^.* : nfqws2 /, "")
            sub(/^--wf-l3=ipv4[[:space:]]+/, "")
            sub(/^--wf-udp-out=443[[:space:]]+/, "")
            sub(/\r$/, "")
            print
            exit
        }
    ' "$search_log")"

    for strategy in "$http_strategy" "$https_strategy" "$quic_strategy"; do
        if [[ "$strategy" == *'"'* ]] || [[ "$strategy" == *'`'* ]] ||
            [[ "$strategy" == *'$'* ]] || [[ "$strategy" == *\\* ]] ||
            [[ "$strategy" == *';'* ]] || [[ "$strategy" == *'|'* ]] ||
            [[ "$strategy" == *'&'* ]]; then
            error "Найденная стратегия содержит небезопасные символы. Конфигурация не изменена."
            return 1
        fi
    done

    [ -n "$http_strategy" ] && strategy_lines+=("--filter-tcp=80 --filter-l7=http $http_strategy")
    [ -n "$https_strategy" ] && strategy_lines+=("--filter-tcp=443 --filter-l7=tls $https_strategy")
    [ -n "$quic_strategy" ] && strategy_lines+=("--filter-udp=443 --filter-l7=quic $quic_strategy")

    if [ "${#strategy_lines[@]}" -eq 0 ]; then
        warn "Blockcheck2 не нашёл стратегий, требующих применения. Текущий NFQWS2_OPT сохранён."
        return 2
    fi

    for index in "${!strategy_lines[@]}"; do
        strategy_block+="${strategy_lines[$index]}"
        if [ "$index" -lt "$((${#strategy_lines[@]} - 1))" ]; then
            strategy_block+=" --new"
        fi
        strategy_block+=$'\n'
    done
    strategy_block="${strategy_block%$'\n'}"

    _activate_zapret_strategy "$strategy_block" || return 1
    section "Применённая стратегия"
    printf '%s\n' "$strategy_block"
}

show_current_zapret_strategy() {
    header "Текущая стратегия zapret2"
    local config_file="$ZAPRET_DIR/config"
    local current_strategy

    if [ ! -f "$config_file" ]; then
        error "Конфигурация zapret2 не найдена: $config_file"
        pause
        return
    fi

    if ! current_strategy="$(_read_zapret_strategy_from_config "$config_file")"; then
        error "Параметр NFQWS2_OPT не найден или имеет некорректный формат в $config_file."
        pause
        return
    fi

    section "NFQWS2_OPT"
    if [ -n "$current_strategy" ]; then
        printf "%s\n" "$current_strategy"
    else
        warn "Текущая стратегия пуста."
    fi
    pause
}

_install_zapret_strategy_manually() (
    local config_file="$ZAPRET_DIR/config"
    local strategy_file
    local current_strategy
    local strategy_block
    local editor

    check_zapret_installation || return 1

    if command -v nano >/dev/null 2>&1; then
        editor="nano"
    elif command -v editor >/dev/null 2>&1; then
        editor="editor"
    elif command -v vi >/dev/null 2>&1; then
        editor="vi"
    else
        error "Текстовый редактор не найден. Установите nano и повторите попытку."
        return 1
    fi

    if ! current_strategy="$(_read_zapret_strategy_from_config "$config_file")"; then
        error "Параметр NFQWS2_OPT не найден или имеет некорректный формат в $config_file."
        return 1
    fi

    strategy_file="$(mktemp)" || {
        error "Не удалось создать временный файл для ручной стратегии."
        return 1
    }
    trap 'rm -f -- "$strategy_file"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    printf '%s\n' "$current_strategy" > "$strategy_file" || return 1

    info "Открывается редактор $editor. Укажите только параметры стратегии, без NFQWS2_OPT= и внешних кавычек."
    if ! "$editor" "$strategy_file"; then
        warn "Редактирование отменено. Конфигурация не изменена."
        return 0
    fi

    if ! grep -q '[^[:space:]]' "$strategy_file"; then
        error "Стратегия не может быть пустой. Конфигурация не изменена."
        return 1
    fi

    strategy_block="$(tr -d '\r' < "$strategy_file")" || return 1

    if [[ "$strategy_block" == *'"'* ]] || [[ "$strategy_block" == *'`'* ]] ||
        [[ "$strategy_block" == *'$'* ]] || [[ "$strategy_block" == *\\* ]] ||
        [[ "$strategy_block" == *';'* ]] || [[ "$strategy_block" == *'|'* ]] ||
        [[ "$strategy_block" == *'&'* ]]; then
        error "Стратегия содержит недопустимые управляющие символы. Конфигурация не изменена."
        return 1
    fi

    if ! printf "%s\n" "$strategy_block" | awk '
        NF && $0 !~ /^[[:space:]]*--/ { exit 1 }
    '; then
        error "Каждая непустая строка стратегии должна начинаться с '--'. Конфигурация не изменена."
        return 1
    fi

    if [ "$strategy_block" = "$current_strategy" ]; then
        info "Стратегия не была изменена."
        return 0
    fi

    trap '' INT TERM
    _activate_zapret_strategy "$strategy_block"
)

_activate_zapret_strategy() {
    local strategy_block="$1"
    local config_backup
    local restore_file
    local was_running=0

    if systemctl is-active --quiet "$ZAPRET_SERVICE"; then
        was_running=1
    fi
    _write_zapret_strategy_to_config "$strategy_block" || return 1
    if systemctl restart "$ZAPRET_SERVICE" && check_zapret_running; then
        success "Стратегия применена, служба zapret2 запущена."
        return 0
    fi

    warn "Служба не запустилась с новой стратегией. Восстановление предыдущей конфигурации..."
    restore_file="$(mktemp "$ZAPRET_DIR/.config.XXXXXX")" || return 1
    if ! cp -p -- "$config_backup" "$restore_file" || ! mv -T -- "$restore_file" "$ZAPRET_DIR/config"; then
        rm -f -- "$restore_file"
        error "Не удалось восстановить конфигурацию. Резервная копия: $config_backup"
        return 1
    fi

    if [[ "$was_running" == 1 ]]; then
        if ! systemctl restart "$ZAPRET_SERVICE" || ! check_zapret_running; then
            error "Предыдущая конфигурация восстановлена, но службу запустить не удалось."
            return 1
        fi
    elif ! systemctl stop "$ZAPRET_SERVICE"; then
        error "Предыдущая конфигурация восстановлена, но службу остановить не удалось."
        return 1
    fi
    error "Новая стратегия не применена. Предыдущая конфигурация восстановлена."
    return 1
}

_search_zapret_strategy() (
    local search_log
    local was_running=0
    local apply_status=0

    check_zapret_installation && check_command tee || return 1
    if [[ ! -x "$ZAPRET_DIR/blockcheck2.sh" || ! -x "$ZAPRET_DIR/nfq2/nfqws2" ||
          ! -x "$ZAPRET_DIR/mdig/mdig" ]]; then
        error "В установке zapret2 отсутствуют компоненты blockcheck2."
        return 1
    fi

    search_log="$(mktemp)" || return 1
    trap '
        result=$?
        trap "" INT TERM
        rm -f -- "$search_log"
        if [[ "$was_running" == 1 ]] &&
            ! check_zapret_running &&
            { ! systemctl restart "$ZAPRET_SERVICE" || ! check_zapret_running; }; then
            error "Не удалось восстановить работу zapret2 после поиска."
            result=1
        fi
        exit "$result"
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if systemctl is-active --quiet "$ZAPRET_SERVICE"; then
        was_running=1
        step "Временная остановка zapret2..."
        systemctl stop "$ZAPRET_SERVICE" || return 1
    fi

    step "Запуск интерактивного blockcheck2 на сервере..."
    if ! (cd "$ZAPRET_DIR" && LC_ALL=C ./blockcheck2.sh) |& tee "$search_log"; then
        error "Blockcheck2 завершился с ошибкой. Стратегия не изменена."
        return 1
    fi

    trap '' INT TERM
    apply_zapret_strategy_from_log "$search_log" || apply_status=$?
    if [[ "$apply_status" == 2 ]]; then
        return 0
    fi
    return "$apply_status"
)

install_zapret_strategy_manually() {
    local result=0

    header "Ручная установка стратегии zapret2"
    with_zapret_lock _install_zapret_strategy_manually || result=$?
    pause
    return "$result"
}

search_zapret_strategy() {
    local result=0

    header "Поиск стратегии zapret2"
    with_zapret_lock _search_zapret_strategy || result=$?
    pause
    return "$result"
}
