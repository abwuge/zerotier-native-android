#!/system/bin/sh

MODDIR=${0%/*}
# shellcheck source=module/lib.sh
. "$MODDIR/lib.sh"
zerotier_init

case "${1:-run}" in
    stop) zerotier_stop; exit $? ;;
    start|restart)
        [ "$1" != restart ] || zerotier_stop || exit 1
        [ ! -f "$MODDIR/disable" ] && [ ! -f "$MODDIR/remove" ] || {
            zerotier_message 'The module is disabled or marked for removal.' '模块已禁用或标记为卸载。' >&2
            exit 1
        }
        "$ZEROTIER_BB" sh "$MODDIR/service.sh" run </dev/null >/dev/null 2>&1 &
        exit 0
        ;;
    run) ;;
    *) exit 1 ;;
esac

# The lock descriptor belongs only to this supervisor, never to its children.
exec 9>"$ZEROTIER_RUN/service.lock"
"$ZEROTIER_BB" flock -n 9 || exit 0
[ ! -f "$MODDIR/disable" ] && [ ! -f "$MODDIR/remove" ] || exit 0
echo "$$" > "$ZEROTIER_RUN/service.pid"

process_pid=
adapter_pid=
network_pid=
delay_pid=
diagnostic_pid=
logger_pid=
logging_ready=
log_pipe=$ZEROTIER_RUN/service-log.fifo
stop_children() {
    trap '' TERM INT HUP
    for pid in "$@"; do
        [ -z "$pid" ] || kill "$pid" 2>/dev/null
    done
    for pid in "$@"; do
        [ -z "$pid" ] || wait "$pid" 2>/dev/null
    done
}
cleanup() {
    stop_children "$process_pid" "$adapter_pid" "$network_pid" "$diagnostic_pid" "$delay_pid"
    if [ -n "$logging_ready" ]; then
        printf '[service] Stopped.\n'
        # Close the last supervisor writer so the collector can drain and exit.
        exec >/dev/null 2>&1
    elif [ -n "$logger_pid" ]; then
        kill "$logger_pid" 2>/dev/null
    fi
    if [ -n "$logger_pid" ]; then
        # An unexpected descendant can retain a FIFO writer after shutdown.
        # Give the collector time to drain, but never keep the startup lock
        # indefinitely waiting for EOF.
        remaining=30
        while [ "$remaining" -gt 0 ] && kill -0 "$logger_pid" 2>/dev/null; do
            sleep 0.1
            remaining=$((remaining - 1))
        done
        [ "$remaining" -gt 0 ] || kill -KILL "$logger_pid" 2>/dev/null
        wait "$logger_pid" 2>/dev/null
    fi
    rm -f "$log_pipe" "$ZEROTIER_RUN/service.pid"
}
trap 'exit 0' TERM INT HUP
trap cleanup EXIT

# One collector timestamps and rotates all child output without truncating
# history on restart. Do not let the collector inherit the supervisor lock.
rm -f "$log_pipe"
mkfifo -m 600 "$log_pipe" || exit 1
"$ZEROTIER_BB" sh "$MODDIR/log.sh" "$ZEROTIER_HOME/service.log" 1048576 < "$log_pipe" 9>&- &
logger_pid=$!
exec >"$log_pipe" 2>&1
logging_ready=1
rm -f "$log_pipe"
printf '[service] Starting module %s, Android API %s.\n' "$(sed -n 's/^version=//p' "$MODDIR/module.prop")" "$(getprop ro.build.version.sdk)"

if [ ! -c /dev/net/tun ] && [ ! -c /dev/tun ]; then
    zerotier_message 'TUN/TAP device is missing; enable CONFIG_TUN in the device kernel.' '未找到 TUN/TAP 设备，请在设备内核中启用 CONFIG_TUN。'
    exit 1
fi
zerotier_publish_cli || exit 1
for network_file in "$ZEROTIER_HOME"/networks.d/*.conf; do
    [ -f "$network_file" ] || continue
    network_id=${network_file##*/}
    zerotier_configure_interface_name "${network_id%.conf}" || exit 1
done

restart_loop() {
    while [ ! -f "$MODDIR/disable" ] && [ ! -f "$MODDIR/remove" ]; do
        "$@" 9>&- &
        process_pid=$!
        printf '[service] Started %s (pid=%s).\n' "${1##*/}" "$process_pid"
        wait "$process_pid"
        result=$?
        process_pid=
        zerotier_message '%s exited (%s); restarting in 5 seconds.' '%s 已退出（%s），将在 5 秒后重启。' "${1##*/}" "$result"
        sleep 5 9>&- &
        delay_pid=$!
        wait "$delay_pid"
        delay_pid=
    done
}
run_framework() {
    process_pid=
    monitor_pid=
    events=$ZEROTIER_RUN/framework-events
    trap 'exit 0' TERM INT HUP
    trap 'stop_children "$process_pid" "$monitor_pid"; rm -f "$events"' EXIT

    # Own the monitor in the same supervisor as app_process. Android may
    # terminate the runtime without running Java shutdown hooks.
    rm -f "$events"
    mkfifo -m 600 "$events" || return 1
    /system/bin/ip -o monitor link address route > "$events" &
    monitor_pid=$!
    /system/bin/app_process /system/bin org.zerotier.nativeandroid.NetworkAdapter < "$events" &
    process_pid=$!
    wait "$process_pid"
    result=$?
    process_pid=
    return "$result"
}

run_network() {
    process_pid=
    delay_pid=
    trap 'exit 0' TERM INT HUP
    trap 'stop_children "$process_pid" "$delay_pid"' EXIT
    # NetworkAgent constructors can consult ConnectivityManager before
    # returning. Only defer framework publication, never the native daemon
    # or kernel route integration, while Android is booting.
    if [ "$(getprop sys.boot_completed)" != 1 ]; then
        printf '[framework] Waiting for Android boot completion.\n'
    fi
    while [ "$(getprop sys.boot_completed)" != 1 ]; do
        sleep 2 9>&- &
        delay_pid=$!
        wait "$delay_pid"
        delay_pid=
    done
    printf '[framework] Android boot completed; starting network publication.\n'
    export CLASSPATH="$MODDIR/bin/network.jar"
    restart_loop run_framework
}

"$ZEROTIER_BB" sh "$MODDIR/routes.sh" "$$" 9>&- &
adapter_pid=$!
run_network 9>&- &
network_pid=$!
"$ZEROTIER_BB" sh "$MODDIR/diagnostics.sh" 9>&- &
diagnostic_pid=$!
restart_loop "$MODDIR/bin/zerotier-one" "$ZEROTIER_HOME"
