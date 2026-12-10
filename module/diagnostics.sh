#!/system/bin/sh

MODDIR=${0%/*}
# shellcheck source=module/lib.sh
. "$MODDIR/lib.sh"
zerotier_init
export LC_ALL=C

# Snapshots are local, read-only and private. Exclude changing packet ages
# and latency from the peer snapshot so healthy idle links do not spam logs.
snapshot_dir=$ZEROTIER_RUN/diagnostics
mkdir -p "$snapshot_dir" || exit 1
sleep_pid=
cleanup() {
    trap '' TERM INT HUP
    if [ -n "$sleep_pid" ]; then
        kill "$sleep_pid" 2>/dev/null
        wait "$sleep_pid" 2>/dev/null
    fi
    rm -rf "$snapshot_dir"
}
trap 'exit 0' TERM INT HUP
trap cleanup EXIT

cli() {
    "$ZEROTIER_BB" timeout 3 "$MODDIR/bin/zerotier-one" -q "-D$ZEROTIER_HOME" "$@"
}

peers() {
    output=$(cli peers 2>/dev/null) || return 1
    printf '%s\n' "$output" | awk '
        length($1) == 10 && $1 ~ /^[0-9a-f]+$/ {
            print $1, $3, $5, (NF >= 8 ? $8 : "-")
        }
    ' | sort
}

interfaces() {
    # Addresses, not packet counters, are useful for network-switch diagnosis.
    /system/bin/ip -br addr | awk 'NF >= 3 && $1 != "lo"' | sort
}

bindings() {
    output=$(ss -uanp) || return 1
    # Only daemon sockets; omit process IDs, counters and unrelated apps.
    printf '%s\n' "$output" | awk '/users:.*"zerotier-one"/ {print $4, $5}' | sort -u
}

policy() {
    for family in -4 -6; do
        printf '%s\n' "$family"
        rules=$(/system/bin/ip "$family" rule show) || return 1
        printf '%s\n' "$rules" | awk '/lookup (19993|tun[0-9]+|wg[0-9]+)([[:space:]]|$)/' | sort
    done
}

peer_routes() {
    # These are unbound route lookups, NOT observations of daemon UDP sockets.
    # No probes or external traffic are generated.
    [ -r "$snapshot_dir/peers" ] || return 1
    while read -r node role link path; do
        [ "$link" = DIRECT ] || continue
        case "$path" in
            */*) destination=${path%/*} ;;
            *) continue ;;
        esac
        case "$destination" in
            *:*) family=-6 ;;
            *.*) family=-4 ;;
            *) continue ;;
        esac
        if route=$(/system/bin/ip "$family" route get "$destination" 2>/dev/null); then
            printf '%s %s %s\n' "$node" "$role" "$route" | awk '
                NR == 1 {
                    printf "%s %s %s", $1, $2, $3
                    for (i=4; i<NF; i++)
                        if ($i=="dev" || $i=="table" || $i=="src") {
                            printf " %s %s", $i, $(i+1); i++
                        }
                    printf "\n"
                }'
        else
            printf '%s %s %s unreachable\n' "$node" "$role" "$destination"
        fi
    done < "$snapshot_dir/peers"
}

sample() {
    section=$1
    shift
    # Do not persist raw errors or arbitrary JSON (which can contain secrets).
    if ! "$@" > "$snapshot_dir/current" 2>/dev/null; then
        printf 'unavailable\n' > "$snapshot_dir/current"
    fi
    if ! cmp -s "$snapshot_dir/current" "$snapshot_dir/$section"; then
        printf '[diagnostics] %s changed:\n' "$section"
        sed 's/^/[diagnostics]   /' "$snapshot_dir/current"
        mv -f "$snapshot_dir/current" "$snapshot_dir/$section"
    fi
}

printf '[diagnostics] Sampling local state every 15 seconds; recording changes only.\n'
while :; do
    sample status cli status
    sample networks cli listnetworks
    sample peers peers
    sample interfaces interfaces
    sample bindings bindings
    sample policy policy
    sample unbound-peer-routes peer_routes
    sleep 15 &
    sleep_pid=$!
    wait "$sleep_pid"
    sleep_pid=
done
