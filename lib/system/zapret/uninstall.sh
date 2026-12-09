#!/usr/bin/env bash

_uninstall_ss_zapret() {
    if [[ "$ZAPRET_PROXY_DIR" != /opt/ss-zapret2 || -L "$ZAPRET_PROXY_DIR" ]]; then
        error "Небезопасный путь удаления: $ZAPRET_PROXY_DIR"
        return 1
    fi

    if [ ! -e "$ZAPRET_PROXY_DIR" ]; then
        info "ss-zapret2 уже удалён."
        return 0
    fi
    check_command realpath && check_command findmnt &&
        validate_remnasuper_directory "$ZAPRET_PROXY_DIR" || return 1

    if [ -f "$ZAPRET_PROXY_DIR/docker-compose.yml" ]; then
        check_docker || return 1
        step "Остановка контейнера и удаление образа ss-zapret2..."
        if ! (cd "$ZAPRET_PROXY_DIR" && docker compose down --rmi all --remove-orphans); then
            error "Не удалось полностью остановить ss-zapret2. Файлы не удалены."
            return 1
        fi
    fi

    step "Удаление $ZAPRET_PROXY_DIR..."
    if rm -rf --one-file-system -- "$ZAPRET_PROXY_DIR"; then
        success "ss-zapret2, его конфигурация и Xray outbound удалены."
    else
        error "Не удалось удалить $ZAPRET_PROXY_DIR."
        return 1
    fi
}

_uninstall_zapret() {
    local tables

    if [[ "$ZAPRET_DIR" != /opt/zapret2 ]] || ! is_managed_zapret; then
        error "Установка zapret2, созданная RemnaSuper, не найдена."
        return 1
    fi
    check_zapret_systemd && check_command nft &&
        check_command realpath && check_command findmnt &&
        validate_remnasuper_directory "$ZAPRET_DIR" || return 1

    if [[ -e "$ZAPRET_UNIT_LINK" || -L "$ZAPRET_UNIT_LINK" ]]; then
        if [[ ! "$ZAPRET_UNIT_LINK" -ef "$ZAPRET_DIR/init.d/systemd/$ZAPRET_SERVICE" ]]; then
            error "Unit zapret2 не принадлежит RemnaSuper."
            return 1
        fi
        systemctl stop "$ZAPRET_SERVICE" && systemctl disable "$ZAPRET_SERVICE" &&
            rm -f -- "$ZAPRET_UNIT_LINK" || return 1
    fi
    systemctl daemon-reload || return 1

    tables="$(nft list tables)" || return 1
    if grep -Fxq "table inet $ZAPRET_NFT_TABLE" <<< "$tables"; then
        nft delete table inet "$ZAPRET_NFT_TABLE" || return 1
    fi

    if ! remove_remnasuper_directory "$ZAPRET_DIR"; then
        error "Не удалось удалить каталог $ZAPRET_DIR."
        return 1
    fi
    success "Служба zapret2, её правила nftables и файлы удалены."
}

uninstall_zapret() {
    local result=0

    header "Удаление системной службы zapret2"
    with_zapret_lock _uninstall_zapret || result=$?
    pause
    return "$result"
}
