#!/usr/bin/env bash

show_zapret_menu() {
    clear
    show_brand "Управление системным zapret2"

    menu_section "Управление"
    menu_item 1 "Установить и запустить zapret2"
    menu_item 2 "Найти стратегию"
    menu_item 3 "Показать текущую стратегию"
    menu_item 4 "Установить стратегию вручную"
    menu_danger_item 5 "Удалить zapret2"
    menu_item 6 "Показать состояние службы"

    menu_section "Навигация"
    menu_back_item
}

zapret_menu() {
    local choice

    while true; do
        select_menu choice 1 show_zapret_menu || return
        case $choice in
            1) run_action "Установка системного zapret2" \
                "Будут установлены недостающие зависимости через APT. RemnaSuper скачает релиз bol-van/zapret2 с GitHub, проверит SHA-256 и запустит его код от root. Служба zapret2 включится в автозагрузку и добавит правила nftables для TCP 80, 443 и UDP 443 на хосте. Стратегия может временно нарушить веб-соединения сервера и RemnaNode." \
                install_zapret ;;
            2) run_action "Поиск стратегии zapret2" \
                "Служба zapret2 будет временно остановлена. Blockcheck2 выполнит сетевые пробы и добавит временные правила nftables на хосте. Первая найденная стратегия IPv4 для каждого протокола будет сохранена с резервной копией, затем служба запустится с новой стратегией." \
                search_zapret_strategy ;;
            3) show_current_zapret_strategy ;;
            4) run_action "Ручная установка стратегии zapret2" \
                "Редактор откроет значение NFQWS2_OPT. Введите параметры без NFQWS2_OPT= и внешних кавычек. RemnaSuper сохранит резервную копию и запустит или перезапустит системную службу. Если запуск не удастся, прежняя конфигурация будет восстановлена." \
                install_zapret_strategy_manually ;;
            5) run_action "Удаление системного zapret2" \
                "Служба zapret2 будет остановлена и удалена из автозагрузки. Её правила nftables и каталог /opt/zapret2 с настройками будут удалены. Соединения, зависящие от обработки zapret2, могут перестать работать." \
                uninstall_zapret ;;
            6) show_zapret_status ;;
            0) return ;;
        esac
    done
}
