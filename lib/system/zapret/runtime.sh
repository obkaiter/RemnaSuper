#!/usr/bin/env bash

with_zapret_lock() (
    local lock_fd

    check_command flock || return 1
    if ! exec {lock_fd}>/run/remnasuper-zapret2.lock || ! flock -n "$lock_fd"; then
        error "Не удалось получить блокировку zapret2. Возможно, уже выполняется другая операция."
        return 1
    fi
    "$@"
)

check_zapret_systemd() {
    check_command systemctl || return 1
    if [[ ! -d /run/systemd/system ]]; then
        error "Для управления zapret2 требуется запущенный systemd."
        return 1
    fi
}

is_managed_zapret() {
    [[ -f "$ZAPRET_MARKER" && ! -L "$ZAPRET_MARKER" && ! -L "$ZAPRET_DIR" ]]
}

check_zapret_installation() {
    check_zapret_systemd && check_command nft || return 1
    if ! is_managed_zapret || [[ ! -f "$ZAPRET_DIR/config" || -L "$ZAPRET_DIR/config" ||
        ! "$ZAPRET_UNIT_LINK" -ef "$ZAPRET_DIR/init.d/systemd/$ZAPRET_SERVICE" ]]; then
        error "Служба zapret2, установленная RemnaSuper, не найдена или повреждена."
        return 1
    fi
}

check_zapret_running() {
    local rules control_group

    systemctl is-active --quiet "$ZAPRET_SERVICE" || return 1
    control_group="$(systemctl show --property=ControlGroup --value "$ZAPRET_SERVICE")" || return 1
    [[ -n "$control_group" ]] || return 1
    rules="$(nft list table inet "$ZAPRET_NFT_TABLE")" || return 1
    [[ "$rules" =~ [[:space:]]queue[[:space:]]+(num|flags|to)[[:space:]] ]]
}

show_zapret_status() {
    header "Состояние службы zapret2"
    check_zapret_systemd || { pause; return 1; }
    systemctl status --no-pager "$ZAPRET_SERVICE" || :
    pause
}
