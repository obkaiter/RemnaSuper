#!/usr/bin/env bash

show_ufw_menu() {
    local status="$1" row
    local rule_pattern='^\[[[:space:]]*([0-9]+)\]'

    clear
    show_brand "Настройка ufw"
    while IFS= read -r row; do
        if [[ "$row" =~ $rule_pattern ]]; then
            menu_item "rule:${BASH_REMATCH[1]}" "$row"
        else
            menu_rows+=("    $row")
        fi
    done <<< "$status"

    menu_section "Действия"
    menu_item 1 "Добавить подключение"
    menu_danger_item 2 "Удалить все правила кроме SSH"
    menu_section "Навигация"
    menu_back_item
}

show_ufw_rule_menu() {
    local row="$1" terminal_size width

    clear
    show_brand "Правило UFW"
    terminal_size="$(stty size)" || return 1
    width="${terminal_size##* }"
    if [[ "$width" =~ ^[1-9][0-9]*$ ]] && (( width > 4 )); then
        width=$((width - 4))
        while (( ${#row} > width )); do
            menu_rows+=("    ${row:0:width}")
            row="${row:width}"
        done
    fi
    menu_rows+=("    $row")
    menu_section "Действия"
    menu_danger_item 1 "Удалить правило"
    menu_section "Навигация"
    menu_back_item
}

ufw_rule_menu() {
    local snapshot="$1" number="$2" status="$3" row choice
    local rule_pattern="^\\[[[:space:]]*$number\\]"

    while IFS= read -r row; do
        [[ "$row" =~ $rule_pattern ]] && break
    done <<< "$status"
    [[ "$row" =~ $rule_pattern ]] || return 1

    select_menu choice 0 show_ufw_rule_menu "$row" || return
    [[ "$choice" == 1 ]] || return 0
    run_action "Удалить правило UFW" \
        "Будет удалено выбранное правило. Это может изменить доступ к серверу, в том числе по SSH.

$row" \
        change_ufw_rules delete "$snapshot" "$number"
    pause
}

ufw_add_menu() {
    local port protocol source_address comment description

    clear
    show_brand "Добавить подключение"
    while true; do
        printf 'Порт (Enter — назад): '
        IFS= read -r port && [[ -n "$port" ]] || return
        if [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )); then
            port=$((10#$port))
            break
        fi
        error "Введите номер порта от 1 до 65535."
    done
    while true; do
        printf 'Протокол (tcp/udp) [tcp]: '
        IFS= read -r protocol || return
        protocol="${protocol,,}"
        protocol="${protocol:-tcp}"
        [[ "$protocol" == tcp || "$protocol" == udp ]] && break
        error "Введите tcp или udp."
    done
    while true; do
        printf 'IP или подсеть CIDR (any — любой адрес): '
        IFS= read -r source_address || return
        if ufw_rules validate-address "$source_address"; then
            break
        fi
    done
    while true; do
        printf 'Комментарий (Enter — пропустить): '
        IFS= read -r comment || return
        [[ "$comment" != *[[:cntrl:]]* ]] && break
        error "Комментарий должен быть одной строкой без управляющих символов."
    done

    description="UFW добавит или обновит входящее разрешение на порт $port/$protocol для $source_address."
    if [[ "$source_address" == any ]]; then
        description="UFW добавит или обновит входящее разрешение на порт $port/$protocol для всех IP-адресов."
    fi
    if [[ -n "$comment" ]]; then
        description+=" Комментарий — $comment."
    fi
    run_action "Добавить подключение" "$description" \
        change_ufw_rules add "$port" "$protocol" "$source_address" "$comment"
    pause
}

ufw_cleanup_menu() {
    local snapshot="$1" ssh_ports plan count port_list

    ssh_ports="$(ufw_ssh_ports)"
    if ! plan="$(ufw_rules plan "$snapshot" "$ssh_ports")"; then
        pause
        return
    fi
    read -r count port_list <<< "$plan"
    if [[ "$count" == 0 ]]; then
        info "В UFW нет правил для удаления."
        pause
        return
    fi

    run_action "Удалить все правила кроме SSH" \
        "Будут удалены пользовательские правила UFW ($count шт.). Сохранятся входящие правила для TCP-портов SSH ($port_list), включая правила для групп портов, в которые входит SSH. Доступ к другим службам может измениться. Убедитесь, что доступна консоль VPS." \
        cleanup_ufw_rules "$snapshot" "$ssh_ports"
    pause
}

ufw_menu() {
    local snapshot status choice default_choice=''

    if ! check_command ufw || ! check_command /usr/bin/python3; then
        pause
        return 1
    fi
    while true; do
        status="$(ufw_rules show)" || { pause; return 1; }
        snapshot="${status%%$'\n'*}"
        status="${status#*$'\n'}"
        select_menu choice "$default_choice" show_ufw_menu "$status" || return
        default_choice="$choice"
        case "$choice" in
            1) ufw_add_menu ;;
            2) ufw_cleanup_menu "$snapshot" ;;
            0) return ;;
            rule:*) ufw_rule_menu "$snapshot" "${choice#rule:}" "$status" ;;
        esac
    done
}
