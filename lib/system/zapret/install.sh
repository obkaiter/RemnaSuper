#!/usr/bin/env bash

_install_zapret() (
    local staging source_dir release_url units tables
    local packages=()
    local deployed=0
    local installed=0

    check_zapret_systemd &&
        check_command apt-get && check_command tar &&
        check_command sha256sum && check_command realpath && check_command findmnt || return 1

    if is_managed_zapret; then
        check_zapret_installation || return 1
        if systemctl enable --now "$ZAPRET_SERVICE" && check_zapret_running; then
            success "Служба zapret2 запущена и включена в автозагрузку."
            return 0
        fi
        error "Не удалось запустить zapret2. Проверьте состояние службы."
        return 1
    fi

    units="$(systemctl list-unit-files --type=service --no-legend --no-pager)" || return 1
    if [[ -e "$ZAPRET_DIR" || -L "$ZAPRET_DIR" ]] ||
        awk -v service="$ZAPRET_SERVICE" '$1 == service { found=1 } END { exit !found }' <<< "$units"; then
        error "В системе уже есть каталог или unit zapret2. Установка прервана, чтобы сохранить существующие настройки."
        return 1
    fi

    command -v curl >/dev/null 2>&1 || packages+=(ca-certificates curl)
    command -v nft >/dev/null 2>&1 || packages+=(nftables)
    command -v nslookup >/dev/null 2>&1 || packages+=(dnsutils)
    if (( ${#packages[@]} )); then
        step "Установка зависимостей zapret2..."
        if ! apt-get update || ! apt-get install -y "${packages[@]}"; then
            error "Не удалось установить зависимости zapret2."
            return 1
        fi
    fi
    check_command curl && check_command nft || return 1
    tables="$(nft list tables)" || return 1
    if grep -Fxq "table inet $ZAPRET_NFT_TABLE" <<< "$tables"; then
        error "Таблица nftables $ZAPRET_NFT_TABLE уже существует."
        return 1
    fi

    staging="$(mktemp -d /opt/.remnasuper-zapret2.XXXXXX)" || return 1
    trap '
        if [[ "$deployed" == 1 && "$installed" == 0 ]]; then
            _uninstall_zapret || error "Автоматический откат не завершён. Проверьте состояние zapret2."
        fi
        rm -rf --one-file-system -- "$staging"
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    release_url="$ZAPRET_RELEASES_URL/$ZAPRET_RELEASE/zapret2-$ZAPRET_RELEASE.tar.gz"
    source_dir="$staging/zapret2-$ZAPRET_RELEASE"
    step "Загрузка zapret2 $ZAPRET_RELEASE и проверка SHA-256..."
    if ! curl --fail --silent --show-error --location --connect-timeout 10 --max-time 120 \
            --output "$staging/zapret2.tar.gz" "$release_url" ||
        ! printf '%s  %s\n' "$ZAPRET_RELEASE_SHA256" "$staging/zapret2.tar.gz" | sha256sum --check --status ||
        ! tar -xzf "$staging/zapret2.tar.gz" --no-same-owner -C "$staging"; then
        error "Не удалось загрузить, проверить или распаковать релиз zapret2."
        return 1
    fi

    if [[ ! -f "$source_dir/install_bin.sh" || ! -f "$source_dir/config.default" ||
          ! -x "$source_dir/blockcheck2.sh" || ! -x "$source_dir/init.d/sysv/zapret2" ||
          ! -f "$source_dir/init.d/systemd/$ZAPRET_SERVICE" ]]; then
        error "В релизе zapret2 отсутствуют обязательные файлы."
        return 1
    fi

    step "Подготовка системной службы zapret2..."
    if ! env -u ZAPRET_BASE bash "$source_dir/install_bin.sh" ||
        [[ ! -x "$source_dir/nfq2/nfqws2" || ! -x "$source_dir/mdig/mdig" ]] ||
        ! sed -e 's/^NFQWS2_ENABLE=0$/NFQWS2_ENABLE=1/' \
            -e 's/^DISABLE_IPV6=1$/DISABLE_IPV6=0/' "$source_dir/config.default" > "$source_dir/config" ||
        ! printf '\nFWTYPE=nftables\nZAPRET_NFT_TABLE=%s\n' "$ZAPRET_NFT_TABLE" >> "$source_dir/config" ||
        ! bash -n "$source_dir/config" ||
        ! touch "$source_dir/${ZAPRET_MARKER##*/}" ||
        ! mv -T --no-clobber -- "$source_dir" "$ZAPRET_DIR" || [[ -e "$source_dir" ]]; then
        error "Не удалось подготовить файлы для установки zapret2."
        return 1
    fi
    deployed=1

    if ! ln -s -- "$ZAPRET_DIR/init.d/systemd/$ZAPRET_SERVICE" "$ZAPRET_UNIT_LINK" ||
        ! systemctl daemon-reload || ! systemctl enable --now "$ZAPRET_SERVICE" || ! check_zapret_running; then
        error "Не удалось запустить службу zapret2 и установить правила nftables."
        return 1
    fi
    installed=1
    success "Служба zapret2 запущена и включена в автозагрузку."

    if [[ -f "$ZAPRET_PROXY_DIR/docker-compose.yml" || -f "$ZAPRET_LEGACY_DIR/docker-compose.yml" ]]; then
        warn "Обнаружен прежний Docker-прокси. Сначала переключите правила Xray на прямой outbound и проверьте подключения, затем остановите старый Compose-проект."
    fi
)

install_zapret() {
    local result=0

    header "Установка системной службы zapret2"
    with_zapret_lock _install_zapret || result=$?
    pause
    return "$result"
}
