#!/usr/bin/env bash

show_relay_installation_menu() {
    clear
    show_brand "Установка HAProxy"
    menu_item 1 "Установить HAProxy"
    menu_item 2 "Запустить HAProxy"
    menu_danger_item 3 "Остановить HAProxy"
    menu_item 4 "Перезапустить HAProxy"
    menu_item 5 "Установить сайт-заглушку"
    menu_danger_item 6 "Удалить HAProxy и сборщик"
    menu_section "Навигация"
    menu_back_item
}

show_relay_maintenance_menu() {
    clear
    show_brand "Обслуживание HAProxy"
    menu_item 1 "Управление подключениями"
    menu_item 2 "Лимит скорости"
    menu_item 3 "Состояние HAProxy"
    menu_item 4 "Проверить Stats Socket"
    menu_item 5 "Отредактировать конфигурацию HAProxy"
    menu_item 6 "Просмотреть логи HAProxy"
    menu_item 7 "Просмотр статистики"
    menu_item 8 "Создать резервную копию SQLite"
    menu_item 9 "Выгрузить статистику за месяц в CSV"
    menu_item 10 "Отключить рассылку аварийных логов HAProxy в терминалы"
    menu_section "Навигация"
    menu_back_item
}

show_relay_bandwidth_menu() {
    clear
    show_brand "Лимит скорости"
    menu_rows+=("    $1" "")
    menu_item 1 "Установить лимит скорости"
    menu_danger_item 2 "Удалить ограничение скорости"
    menu_section "Навигация"
    menu_back_item
}

relay_bandwidth_menu() {
    local choice current status mbps
    local apply_description="RemnaSuper проверит новый конфиг и сохранит резервную копию текущего. Работающий HAProxy перечитает конфигурацию через reload, остановленная служба запустится и займёт настроенные порты. Изменение действует для новых соединений."

    while true; do
        if ! current="$(read_relay_bandwidth 2>/dev/null)"; then
            status="Не удалось определить лимит скорости RemnaSuper."
        elif [[ -z "$current" ]]; then
            status="Лимит скорости RemnaSuper не настроен."
        else
            status="Текущий лимит: $current Мбит/с на IP-адрес в каждом направлении."
        fi
        select_menu choice 1 show_relay_bandwidth_menu "$status" || return
        case "$choice" in
            1)
                printf 'Введите лимит в Мбит/с (Enter без ввода — назад): '
                IFS= read -r mbps || return
                [[ -n "$mbps" ]] || continue
                if ! valid_relay_bandwidth "$mbps"; then
                    error "Введите целое число от 1 до $RELAY_BANDWIDTH_MAX_MBPS Мбит/с."
                else
                    run_action "Установить лимит скорости" \
                        "Все TCP-соединения с одного IP через bitwire_entry будут делить $mbps Мбит/с на загрузку и отдельно $mbps Мбит/с на отдачу. $apply_description" \
                        change_relay_bandwidth set "$mbps"
                fi
                pause
                ;;
            2)
                run_action "Удалить ограничение скорости" \
                    "RemnaSuper удалит свои фильтры и таблицы лимита скорости для bitwire_entry. $apply_description" \
                    change_relay_bandwidth remove
                pause
                ;;
            0) return ;;
        esac
    done
}

show_relay_traffic_menu() {
    clear
    show_brand "Просмотр статистики"
    menu_item 1 "Общая статистика за сегодня"
    menu_item 2 "Статистика за вчера"
    menu_item 3 "Статистика за выбранный месяц"
    menu_item 4 "Статистика по дням за месяц"
    menu_item 5 "Общая статистика за весь период"
    menu_item 6 "Статистика конкретного Backend"
    menu_item 7 "Список обнаруженных Backend"
    menu_item 8 "Последние измерения"
    menu_item 9 "Состояние сборщика"
    menu_section "Навигация"
    menu_back_item
}

show_relay_backend_menu() {
    local name

    clear
    show_brand "Выберите Backend"
    for name in "$@"; do
        menu_item "backend:$name" "$name"
    done
    menu_section "Навигация"
    menu_back_item
}

relay_read_month() {
    local output_variable="$1" input

    printf 'Укажите месяц в формате ГГГГ-ММ (Enter без ввода — назад): '
    IFS= read -r input && [[ -n "$input" ]] || return 1
    if [[ ! "$input" =~ ^[0-9]{4}-(0[1-9]|1[0-2])$ || "$input" == 0000-* ]]; then
        error "Месяц должен быть в формате ГГГГ-ММ."
        pause
        return 1
    fi
    printf -v "$output_variable" '%s' "$input"
}

relay_page() {
    if [[ -t 1 ]] && command -v less >/dev/null 2>&1; then
        LESS='' LESSSECURE=1 less -SFX
    else
        cat
    fi
}

show_relay_traffic_report() {
    header "Статистика HAProxy"
    relay_traffic_command "$@" | relay_page
    pause
}

select_relay_backend_report() {
    local backend_list choice
    local -a backend_names

    backend_list="$(relay_traffic_command backends --names)" || { pause; return; }
    if [[ -z "$backend_list" ]]; then
        info "Сборщик ещё не обнаружил ни одного Backend."
        pause
        return
    fi
    mapfile -t backend_names <<< "$backend_list"
    select_menu choice '' show_relay_backend_menu "${backend_names[@]}" || return
    if [[ "$choice" != 0 ]]; then
        show_relay_traffic_report backend -- "${choice#backend:}"
    fi
}

relay_traffic_menu() {
    local choice month

    while true; do
        select_menu choice 1 show_relay_traffic_menu || return
        case "$choice" in
            1) show_relay_traffic_report today ;;
            2) show_relay_traffic_report yesterday ;;
            3) if relay_read_month month; then show_relay_traffic_report month "$month"; fi ;;
            4) if relay_read_month month; then show_relay_traffic_report daily "$month"; fi ;;
            5) show_relay_traffic_report total ;;
            6) select_relay_backend_report ;;
            7) show_relay_traffic_report backends ;;
            8) show_relay_traffic_report recent ;;
            9) show_relay_traffic_report status ;;
            0) return ;;
        esac
    done
}

show_relay_uninstall_menu() {
    clear
    show_brand "Удалить HAProxy и сборщик"
    menu_item 1 "Удалить с сохранением истории"
    menu_danger_item 2 "Удалить вместе с историей и резервными копиями"
    menu_section "Навигация"
    menu_back_item
}

relay_uninstall_menu() {
    local choice

    select_menu choice 0 show_relay_uninstall_menu || return
    case "$choice" in
        1) run_action "Удаление HAProxy с сохранением истории" \
            "Пакет HAProxy будет удалён через apt-get. Релей и сайт-заглушка станут недоступны через HAProxy, текущие соединения оборвутся. Сборщик будет остановлен и удалён, его настройки, SQLite, логи и резервные копии останутся в $RELAY_DIR. Расписание бекапов будет остановлено, готовые архивы останутся в $RELAY_BACKUP_DIR. Из haproxy.cfg будут убраны только директивы, добавленные сборщиком." \
            remove_relay_haproxy history ;;
        2) run_action "Полное удаление HAProxy и статистики" \
            "Пакет HAProxy будет удалён через apt-get. Релей и сайт-заглушка станут недоступны через HAProxy, текущие соединения оборвутся. Сборщик будет остановлен и удалён. Весь $RELAY_DIR, включая SQLite, историю, настройки, логи, выгрузки и резервные копии, будет удалён безвозвратно. Расписание бекапов будет остановлено, готовые архивы останутся в $RELAY_BACKUP_DIR. Из haproxy.cfg будут убраны только директивы, добавленные сборщиком." \
            remove_relay_haproxy full ;;
        0) return ;;
    esac
    pause
}

relay_install_site_action() {
    local domain

    read_relay_domain domain "Введите домен сайта-заглушки" || return
    run_action "Установить сайт-заглушку" \
        "Скрипт установит недостающие пакеты через apt-get и настроит HTTPS-сайт для $domain в $RELAY_SITE_ROOT. Если действующего сертификата нет, скрипт скачает и запустит acme.sh из официального репозитория GitHub и запросит сертификат Let's Encrypt. Для выпуска и продления nginx будет отдавать проверочные файлы на TCP/80, а cron будет запускать продление. DNS домена должен указывать на релей, TCP/80 должен быть доступен из интернета. Скрипт включит автозапуск nginx и применит SNI-маршрут через reload HAProxy с резервной копией конфига. При создании первого маршрута в штатном конфиге HAProxy будет добавлен IPv4-слушатель TCP/443. При восстановлении сайта с повреждённым сертификатом HTTPS может временно отключиться." \
        install_relay_site "$domain"
    pause
}

relay_installation_menu() {
    local choice

    while true; do
        select_menu choice 1 show_relay_installation_menu || return
        case "$choice" in
            1)
                run_action "Установить HAProxy и сборщик" \
                    "При необходимости apt-get скачает и установит HAProxy, Python 3, tzdata и less. Если haproxy.cfg отсутствует, apt-get восстановит штатный файл из пакета HAProxy. Если файлов сборщика нет, скрипт загрузит их из репозитория RemnaSuper. При изменении haproxy.cfg будет создана резервная копия. Скрипт настроит локальный Unix-сокет, предложит option contstats, понизит уровень emerg до alert для стандартных направлений в /dev/log, перечитает HAProxy через reload и включит HAProxy и $RELAY_SERVICE в автозапуск." \
                    install_relay_haproxy
                pause
                ;;
            2) run_action "Запуск HAProxy" "HAProxy запустится и займёт порты, указанные в его конфигурации." relay_haproxy_service start; pause ;;
            3) run_action "Остановка HAProxy" "Текущие соединения прервутся. Релей будет недоступен до следующего запуска HAProxy." relay_haproxy_service stop; pause ;;
            4) run_action "Перезапуск HAProxy" "HAProxy проверит конфигурацию и перезапустится. Текущие соединения прервутся, счётчики HAProxy сбросятся." relay_haproxy_service restart; pause ;;
            5) relay_install_site_action ;;
            6) relay_uninstall_menu ;;
            0) return ;;
        esac
    done
}

relay_maintenance_menu() {
    local choice month

    while true; do
        select_menu choice 1 show_relay_maintenance_menu || return
        case "$choice" in
            1) relay_connections_menu ;;
            2) relay_bandwidth_menu ;;
            3) systemctl --no-pager status haproxy; pause ;;
            4) relay_traffic_command probe; pause ;;
            5)
                if confirm_action "Отредактировать конфигурацию HAProxy" \
                    "Nano откроет копию $RELAY_HAPROXY_CONFIG. Сохраните правки Ctrl+O и выйдите Ctrl+X. RemnaSuper проверит копию и при успешной проверке сохранит резервную копию в $RELAY_DIR/backups, заменит конфигурацию и перезапустит HAProxy. Служба займёт порты из новой конфигурации. Текущие соединения прервутся, счётчики HAProxy сбросятся. Если перезапуск не удастся, RemnaSuper восстановит прежнюю конфигурацию."; then
                    edit_relay_haproxy_config
                    pause
                fi
                ;;
            6) view_relay_haproxy_logs ;;
            7) relay_traffic_menu ;;
            8) run_action "Резервная копия SQLite" "Снимок базы будет сохранён в $RELAY_DIR/backups." relay_traffic_command backup; pause ;;
            9)
                if relay_read_month month; then
                    run_action "Выгрузка статистики" "CSV за $month будет сохранён в $RELAY_DIR/exports." relay_traffic_command export --month "$month"
                    pause
                fi
                ;;
            10)
                run_action "Отключить рассылку аварийных логов HAProxy" \
                    "Сообщения HAProxy уровня emerg для стандартных направлений в /dev/log останутся в журнале с уровнем alert. При стандартном пороге journald эти сообщения перестанут появляться в терминалах. RemnaSuper сохранит резервную копию и проверит haproxy.cfg перед reload. Если конфигурация изменится, а HAProxy остановлен, он запустится и займёт настроенные порты." \
                    suppress_relay_wall_messages
                pause
                ;;
            0) return ;;
        esac
    done
}
