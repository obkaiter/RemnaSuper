#!/usr/bin/env bash

_remnasuper_load_menu_modules() {
    local module_dir
    module_dir="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)/menu"

    source "$module_dir/actions.sh"
    source "$module_dir/zapret.sh"
    source "$module_dir/tor.sh"
    source "$module_dir/warp.sh"
    source "$module_dir/psiphon.sh"
    source "$module_dir/geofiles.sh"
    source "$module_dir/smtp_egress.sh"
    source "$module_dir/ufw.sh"
    source "$module_dir/node_accelerator.sh"
    source "$module_dir/setup.sh"
    source "$module_dir/tunnels.sh"
    source "$module_dir/diagnostics.sh"
    source "$module_dir/relay.sh"
    source "$module_dir/relay_traffic.sh"
    source "$module_dir/relay_backup.sh"
    source "$module_dir/main.sh"
}

_remnasuper_load_menu_modules
unset -f _remnasuper_load_menu_modules
