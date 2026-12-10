#!/system/bin/sh

MODDIR=${0%/*}
# shellcheck source=module/lib.sh
. "$MODDIR/lib.sh"
zerotier_init
export LC_ALL=C

file=$1
limit=$2
if ! touch "$file" || ! chmod 600 "$file" || ! size=$(stat -c %s "$file"); then
    # Keep draining even if logging cannot be initialized.
    cat >/dev/null
    exit 0
fi

rotate() {
    # Only this collector owns writes to these files.
    rm -f "$file.3" || return 1
    for index in 2 1; do
        if [ -f "$file.$index" ]; then
            mv -f "$file.$index" "$file.$((index + 1))" || return 1
        fi
    done
    mv -f "$file" "$file.1" || return 1
    touch "$file" || return 1
    chmod 600 "$file" || return 1
    size=0
}

# Drain child output until the last writer closes. Never terminate the
# services merely because the log filesystem is temporarily unwritable.
while IFS= read -r line || [ -n "$line" ]; do
    if [ "${#line}" -gt 4096 ]; then
        line="$(printf '%s' "$line" | cut -c 1-4096) [truncated]"
    fi
    record="$(date '+%Y-%m-%dT%H:%M:%S%z') $line"
    length=$(( ${#record} + 1 ))
    if [ "$size" -gt 0 ] && [ "$((size + length))" -gt "$limit" ]; then
        rotate || continue
    fi
    if printf '%s\n' "$record" >> "$file"; then
        size=$((size + length))
    fi
done
