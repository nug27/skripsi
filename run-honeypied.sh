#!/bin/bash
# Start Honeypied or archive the generated deployment and clean up its network.
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
compose_file="$script_dir/honeypied-run.yaml"
overlay_file="$script_dir/honeypied-llm.yaml"
lab_dir="$script_dir/../macvlan-lab"

usage() {
    printf 'Penggunaan: %s [--clean]\n' "${0##*/}"
    printf '%s\n' '  tanpa opsi  Jalankan Honeypied.' \
        '  --clean     Hentikan stack, lepas jaringan lab, dan arsipkan hasil clustering.'
}

mode=${1:-start}
if (( $# > 1 )); then
    usage >&2
    exit 2
fi
case "$mode" in
    start|--clean) ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac

as_root() {
    if (( EUID == 0 )); then
        "$@"
    else
        sudo "$@"
    fi
}

exec {lock_fd}<"$script_dir"
if ! flock -n "$lock_fd"; then
    echo '[!] Tunggu operasi Honeypied yang sedang berjalan.' >&2
    exit 1
fi

for required_file in "$compose_file" "$script_dir/.env" "$script_dir/honeypied.env"; do
    if [[ ! -f "$required_file" ]]; then
        printf '[!] File yang diperlukan tidak ditemukan: %s\n' "$required_file" >&2
        if [[ "$required_file" == "$compose_file" ]]; then
            echo 'Jalankan clustering untuk menghasilkan honeypied-run.yaml.' >&2
        fi
        exit 1
    fi
done

compose=(
    docker compose
    --project-directory "$script_dir"
    --env-file "$script_dir/.env"
    --env-file "$script_dir/honeypied.env"
    -f "$compose_file"
)
if [[ -f "$overlay_file" ]]; then
    compose+=(-f "$overlay_file")
fi

network_settings="$("${compose[@]}" config --environment |
    sed -n '/^HONEYPIED_HPOT_INTERFACE=/p; /^HONEYPIED_HPOT_SUBNET=/p')"
network_interface="$(sed -n 's/^HONEYPIED_HPOT_INTERFACE=//p' <<< "$network_settings")"
network_subnet="$(sed -n 's/^HONEYPIED_HPOT_SUBNET=//p' <<< "$network_settings")"

export HONEYPIED_HPOT_INTERFACE="${network_interface:-br-thesis-lab}"
if [[ "$HONEYPIED_HPOT_INTERFACE" == br-thesis-lab ]]; then
    network_subnet="${network_subnet:-198.18.42.0/24}"
fi
export HONEYPIED_HPOT_SUBNET="${network_subnet:?Isi HONEYPIED_HPOT_SUBNET untuk antarmuka yang dipilih}"

"${compose[@]}" config --quiet
if [[ "$mode" == --clean ]]; then
    services="$("${compose[@]}" config --services)"
    "${compose[@]}" down --remove-orphans
    if [[ "$HONEYPIED_HPOT_INTERFACE" == br-thesis-lab ]]; then
        docker compose -f "$lab_dir/compose.json" down
        if ip link show dev "$HONEYPIED_HPOT_INTERFACE" >/dev/null 2>&1; then
            as_root bash "$lab_dir/network.sh" down
        fi
    fi

    backup_dir="$(mktemp -d "$script_dir/backup-clustering-$(date +%Y%m%d-%H%M%S)-XXXXXX")"
    printf '[*] Hasil clustering dipindahkan ke: %s\n' "$backup_dir"
    while IFS= read -r service; do
        if [[ "$service" =~ ^nginx_host[0-9]+$ ]] &&
            [[ -f "/data/$service/nginx.conf" ]]; then
            as_root mv -- "/data/$service/nginx.conf" "$backup_dir/$service.conf"
        fi
    done <<< "$services"
    for artifact in /opt/honeypied/config/honeynet-state.json /data/logstash/logstash.conf; do
        if [[ -f "$artifact" ]]; then
            as_root mv -- "$artifact" "$backup_dir/"
        fi
    done
    mv -- "$compose_file" "$backup_dir/"
    echo '[*] Pembersihan selesai. Jalankan clustering untuk membuat deployment baru.'
    exit 0
fi

if [[ "$HONEYPIED_HPOT_INTERFACE" == br-thesis-lab ]] &&
    ! ip link show dev "$HONEYPIED_HPOT_INTERFACE" >/dev/null 2>&1; then
    as_root bash "$lab_dir/network.sh" up
fi

"${compose[@]}" up -d --pull never
echo "[*] Stack Honeypied dijalankan."
