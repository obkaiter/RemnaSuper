#!/usr/bin/env bash

render_apt_mirror_sources() {
    local source_file="$1" source_format="$2" archive_pattern="$3" mirror_host="$4"

    APT_MIRROR_FORMAT="$source_format" APT_MIRROR_PATTERN="$archive_pattern" APT_MIRROR_HOST="$mirror_host" \
        perl -0777 -pe '
            my $archive = qr/$ENV{APT_MIRROR_PATTERN}/i;
            my $mirror = $ENV{APT_MIRROR_HOST};
            my $uri = qr{(https?://)$archive}i;
            if ($ENV{APT_MIRROR_FORMAT} eq "sources") {
                my @paragraphs = split /(^[ \t]*\r?\n)/m;
                for my $paragraph (@paragraphs) {
                    next if $paragraph =~ /^Enabled:[ \t]*(?:\r?\n[ \t]+)?no[ \t]*\r?$/im;
                    $paragraph =~ s{^URIs:\K([^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)*)}{
                        my $field = $1;
                        $field =~ s{(?<!\S)$uri}{$1$mirror}g;
                        $field;
                    }egim;
                }
                $_ = join "", @paragraphs;
            } else {
                s{^([ \t]*deb(?:-src)?[ \t]+(?:\[[^\r\n\]]*\][ \t]+)?)$uri}{$1$2$mirror}gm;
            }
        ' < "$source_file"
}

configure_apt_mirror() (
    local ID country response country_tag='<CountryCode>([A-Z]{2})</CountryCode>'
    local archive_pattern mirror_host lock_fd source_file target staged backup compare_status
    local committed=false
    local -A staged_files=() backups=()
    local -a replaced=()

    header "Настройка зеркала репозитория"
    if ! source /etc/os-release; then
        error "Не удалось определить дистрибутив."
        return 1
    fi
    case "$ID" in
        debian) archive_pattern='(?:deb|httpredir|ftp(?:\.[a-z]{2})?)\.debian\.org(?=/debian/?(?:\s|\z))' ;;
        ubuntu) archive_pattern='(?:[a-z0-9-]+\.)*archive\.ubuntu\.com(?=/ubuntu/?(?:\s|\z))' ;;
        *)
            error "Настройка зеркал поддерживается на Debian и Ubuntu."
            return 1
            ;;
    esac

    check_command curl && check_command perl && check_command apt-get && check_command flock || return 1
    if ! { exec {lock_fd}>"$APT_MIRROR_LOCK"; } || ! flock -n "$lock_fd"; then
        error "Не удалось получить блокировку настройки зеркала APT."
        return 1
    fi

    step "Определение страны по внешнему IP..."
    if ! response="$(curl -fsS --connect-timeout 5 --max-time 10 -- "$APT_GEOIP_URL")" ||
        [[ "$response" != *'<Status>OK</Status>'* || ! "$response" =~ $country_tag ]]; then
        error "Не удалось определить страну VPS."
        return 1
    fi
    country="${BASH_REMATCH[1],,}"
    info "Страна по GeoIP — ${country^^}."
    case "$ID" in
        debian)
            [[ "$country" != gb ]] || country=uk
            mirror_host="ftp.$country.debian.org"
            ;;
        ubuntu) mirror_host="$country.archive.ubuntu.com" ;;
    esac

    trap '
        if [[ "$committed" == false ]]; then
            for target in "${replaced[@]}"; do
                staged="${staged_files[$target]}"
                if ! cp -p -- "${backups[$target]}" "$staged" || ! mv -fT -- "$staged" "$target"; then
                    error "Не удалось восстановить $target. Резервная копия — ${backups[$target]}."
                fi
            done
        fi
        for staged in "${staged_files[@]}"; do
            rm -f -- "$staged"
        done
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP

    for source_file in "$APT_CONFIG_DIR/sources.list" "$APT_CONFIG_DIR"/sources.list.d/*.{list,sources}; do
        [[ -f "$source_file" && "${source_file##*/}" =~ ^[a-zA-Z0-9_.-]+$ ]] || continue
        target="$(realpath -e -- "$source_file")" || return 1
        [[ -z "${staged_files[$target]}" ]] || continue
        if ! staged="$(mktemp "${target%/*}/.remnasuper-apt.XXXXXX")"; then
            error "Не удалось подготовить временный файл для $source_file."
            return 1
        fi
        staged_files[$target]="$staged"
        if ! cp -p -- "$target" "$staged" ||
            ! render_apt_mirror_sources "$target" "${source_file##*.}" "$archive_pattern" "$mirror_host" > "$staged"; then
            error "Не удалось подготовить изменения для $source_file."
            return 1
        fi
        cmp -s -- "$target" "$staged"
        compare_status=$?
        if [[ "$compare_status" -eq 0 ]]; then
            continue
        elif [[ "$compare_status" -ne 1 ]]; then
            error "Не удалось сравнить изменения для $source_file."
            return 1
        fi
        backup_config_file "$target" backup "$BACKUP_DIR/apt" || return 1
        backups[$target]="$backup"
    done

    if [[ "${#backups[@]}" -eq 0 ]]; then
        info "Зеркало $mirror_host уже настроено или подходящие адреса основного архива отсутствуют."
        return 0
    fi
    for target in "${!backups[@]}"; do
        if ! cmp -s -- "$target" "${backups[$target]}"; then
            error "Настройки APT изменились во время подготовки. Повторите настройку зеркала."
            return 1
        fi
        replaced+=("$target")
        if ! mv -fT -- "${staged_files[$target]}" "$target"; then
            error "Не удалось обновить $target."
            return 1
        fi
    done

    step "Проверка зеркала $mirror_host и обновление индексов APT..."
    if ! apt-get -o APT::Update::Error-Mode=any -o APT::Get::List-Cleanup=false -o Acquire::Retries=0 \
        -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 update >/dev/null 2>&1; then
        error "Не удалось обновить индексы APT. Выполняется восстановление исходных файлов."
        return 1
    fi
    committed=true
    success "Зеркало APT настроено — $mirror_host."
)
