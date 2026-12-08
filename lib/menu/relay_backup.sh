#!/usr/bin/env bash

relay_backup_period_label() {
    case "$1" in
        1) printf 'Раз в час' ;;
        3|24) printf 'Раз в %s часа' "$1" ;;
        6|12) printf 'Раз в %s часов' "$1" ;;
        168) printf 'Раз в неделю' ;;
    esac
}

show_relay_backup_menu() {
    clear
    show_brand "Бекапы релея"
    menu_rows+=("    Бекапы: $1" "    Период: $2" "    Локальных копий: $3 из $4" "    Telegram: $5" "")
    menu_item 1 "Период бекапа"
    menu_item 2 "Настроить бота и чат"
    menu_item 3 "Восстановить из бекапа"
    menu_danger_item 4 "Отключить отчёты"
    menu_section "Навигация"
    menu_back_item
}

show_relay_backup_period_menu() {
    local hours label

    clear
    show_brand "Период бекапа"
    menu_rows+=("    Текущий период: $1" "    Максимум локальных бекапов: $2" "")
    for hours in 1 3 6 12 24 168; do
        label="$(relay_backup_period_label "$hours")"
        menu_item "$hours" "$label"
    done
    menu_item retention "Изменить максимум локальных бекапов"
    menu_section "Навигация"
    menu_back_item
}

relay_read_backup_status() {
    local output_variable="$1" raw

    raw="$(relay_backup_command status)" || { pause; return 1; }
    IFS=$'\t' read -r -a "$output_variable" <<< "$raw"
}

relay_backup_period_menu() {
    local choice period limit
    local -a status

    while true; do
        relay_read_backup_status status || return
        period="$(relay_backup_period_label "${status[1]}")"
        select_menu choice "${status[1]}" show_relay_backup_period_menu "$period" "${status[2]}" || return
        case "$choice" in
            0) return ;;
            retention)
                printf 'Максимум локальных бекапов (Enter без ввода — назад): '
                IFS= read -r limit && [[ -n "$limit" ]] || continue
                if [[ ! "$limit" =~ ^[1-9][0-9]{0,3}$ ]]; then
                    error "Введите целое число от 1 до 9999."
                    pause
                    continue
                fi
                run_action "Изменить максимум локальных бекапов" \
                    "Лимит для $RELAY_BACKUP_DIR будет изменён на $limit. При превышении лимита старые архивы будут удалены." \
                    relay_backup_command retention "$limit"
                ;;
            *)
                period="$(relay_backup_period_label "$choice")"
                run_action "Период бекапа" \
                    "RemnaSuper настроит таймер systemd. Бекапы будут сохраняться в $RELAY_BACKUP_DIR, старые копии сверх лимита будут удаляться. Если настроен Telegram, бот будет прикреплять зашифрованный архив к отчёту. При первом включении бекап запустится сразу. Период: $period." \
                    relay_backup_command schedule "$choice"
                ;;
        esac
        pause
    done
}

relay_backup_menu() {
    local choice path period
    local -a status

    if [[ ! -x /usr/bin/python3 ]]; then
        run_action "Подготовить бекапы релея" \
            "APT скачает и установит Python 3 для работы с архивами и базой трафика." \
            install_relay_packages python3 || return
    fi
    while true; do
        relay_read_backup_status status || return
        period="$(relay_backup_period_label "${status[1]}")"
        select_menu choice 1 show_relay_backup_menu "${status[0]}" "$period" "${status[3]}" "${status[2]}" "${status[4]}" || return
        case "$choice" in
            1) relay_backup_period_menu ;;
            2)
                run_action "Настроить бота и чат" \
                    "Токен и пароль шифрования сохранятся в файле, доступном только root. При необходимости apt-get установит curl и GnuPG. После сохранения бот отправит тестовое сообщение в выбранный чат или тему. Туда же будут приходить зашифрованные архивы. Пароль понадобится для восстановления из Telegram." \
                    relay_backup_command telegram
                pause
                ;;
            3)
                printf 'Полный путь к архиву (Enter без ввода — назад): '
                IFS= read -r path && [[ -n "$path" ]] || continue
                if [[ "$path" != /* || ! -f "$path" ]]; then
                    error "Укажите полный путь к существующему файлу бекапа."
                    pause
                    continue
                fi
                if confirm_action "Восстановить из бекапа" \
                    "Используйте архив из доверенного источника. RemnaSuper заменит конфигурацию, базу статистики и файлы релея, восстановит настройки бекапов и состояние служб. APT установит недостающие пакеты. Службы будут временно остановлены. Текущие соединения прервутся, после восстановления могут открыться порты из архива. При ошибке применения RemnaSuper попытается вернуть прежнее состояние." \
                    "RESTORE"; then
                    relay_backup_command restore "$path"
                    pause
                fi
                ;;
            4)
                run_action "Отключить отчёты" \
                    "Токен, чат и пароль шифрования будут удалены из текущих настроек. Локальные бекапы продолжатся по расписанию. Для ранее отправленных архивов потребуется прежний пароль." \
                    relay_backup_command disable-reports
                pause
                ;;
            0) return ;;
        esac
    done
}
