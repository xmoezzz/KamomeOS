#!/bin/sh
# Run genuine upstream Qt Wayland, KWin and (in the default mode) plasmashell.
set -eu

# Use cat for actual proc snapshots: BusyBox 1.38 builtin read can retain a
# caught signal inside a trap. After the final ") ", stat field 3 is first
# and starttime is the twentieth field.
read_process_identity() {
    identity_pid=$1
    identity_state= identity_parent= identity_start=
    if ! identity_line=$(cat "/proc/$identity_pid/stat" 2>/dev/null); then return 1; fi
    case "$identity_line" in "$identity_pid ("*) ;; *) return 2 ;; esac
    identity_fields=${identity_line##*) }
    set -- $identity_fields
    [ "$#" -ge 20 ] || return 2
    identity_state=$1
    identity_parent=$2
    shift 19
    identity_start=$1
    case "$identity_parent" in ''|*[!0-9]*) return 2 ;; esac
    case "$identity_start" in ''|*[!0-9]*) return 2 ;; esac
    return 0
}

# KWin invokes this branch only after its own compositor startup. QProcess uses
# forwarded channels, preserving the real Qt client's test output on the UART.
case "${1-}" in
    --kwin-session-test|--kwin-session-plasma)
        : "${KAMOME_KDE_SESSION_DIR:?Start this session through start-kde.sh}"
        : "${KAMOME_KWIN_VERSION:?Missing actual KWin version}"
        export WAYLAND_DISPLAY=kamome-plasma
        export QT_QPA_PLATFORM=wayland
        read_process_identity "$$" || exit 1
        printf '%s\n' "$identity_start" > "$KAMOME_KDE_SESSION_DIR/client.starttick"
        printf '%s\n' "$$" > "$KAMOME_KDE_SESSION_DIR/client.pid"
        printf 'KAMOME_KWIN_READY pid=%s version=%s socket=kamome-plasma renderer=QPainter\n' \
            "$PPID" "$KAMOME_KWIN_VERSION"
        if [ "$1" = --kwin-session-test ]; then
            exec /usr/bin/kamome-qt-check --test
        fi
        /usr/bin/plasmashell --version > "$KAMOME_KDE_SESSION_DIR/plasma-version.txt"
        printf 'KAMOME_PLASMA_VERSION '
        cat "$KAMOME_KDE_SESSION_DIR/plasma-version.txt"
        printf 'KAMOME_PLASMA_START pid=%s socket=kamome-plasma\n' "$$"
        exec /usr/bin/plasmashell
        ;;
esac

case "${1---plasma}" in
    --compositor-test) session_mode=wayland ;;
    --kwin-test) session_mode=kwin ;;
    --plasma) session_mode=plasma ;;
    --help)
        printf 'Usage: start-kde.sh [--compositor-test|--kwin-test|--plasma]\n'
        printf 'SIGTERM to the wrapper stops its actual session and returns to the parent shell.\n'
        exit 0 ;;
    *) printf 'Unknown desktop session option: %s\n' "$1" >&2; exit 2 ;;
esac
if [ "$#" -gt 1 ]; then
    printf 'Only one desktop session mode is accepted.\n' >&2
    exit 2
fi

export PATH=/bin:/sbin:/usr/bin:/usr/sbin
export HOME=/root
export XDG_RUNTIME_DIR=/run/user/0
export XDG_CONFIG_HOME=/root/.config
export XDG_CACHE_HOME=/root/.cache
export XDG_DATA_HOME=/root/.local/share
export XDG_DATA_DIRS=/usr/share
export XDG_CONFIG_DIRS=/etc/xdg
export XDG_SESSION_TYPE=wayland
export QT_PLUGIN_PATH=/usr/lib/qt6/plugins
export QML_IMPORT_PATH=/usr/lib/qt6/qml
export QT_QPA_FONTDIR=/usr/share/fonts/dejavu
export FONTCONFIG_FILE=/etc/fonts/kamome-fonts.conf
export QT_QUICK_BACKEND=software
export QSG_RENDER_LOOP=basic
# Kamome now supports executable user mappings plus AArch64 cache maintenance,
# so Qt's normal QML JIT/cache path is safe and substantially faster than the
# interpreter-only compatibility mode used during the first Plasma bring-up.
if [ "${KAMOME_QML_INTERPRETER:-0}" = 1 ]; then
    export QV4_FORCE_INTERPRETER=1
    export QML_DISABLE_DISK_CACHE=1
else
    unset QV4_FORCE_INTERPRETER QML_DISABLE_DISK_CACHE
fi
export QT_WAYLAND_SHELL_INTEGRATION=xdg-shell
export QT_WAYLAND_DISABLE_WINDOWDECORATION=1
export XCURSOR_THEME=breeze_cursors
export XCURSOR_SIZE=24
export KWIN_COMPOSE=Q
mkdir -p "$XDG_RUNTIME_DIR" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" \
    "$XDG_DATA_HOME" /tmp/fontconfig-cache
chmod 700 "$XDG_RUNTIME_DIR"

compositor_socket="$XDG_RUNTIME_DIR/kamome-native"
kwin_socket="$XDG_RUNTIME_DIR/kamome-plasma"
bus_socket="$XDG_RUNTIME_DIR/kamome-desktop-bus"
for socket in "$compositor_socket" "$kwin_socket" "$bus_socket"; do
    if [ -e "$socket" ]; then
        printf 'A desktop session socket already exists: %s\n' "$socket" >&2
        exit 1
    fi
done

KAMOME_KDE_SESSION_DIR="/tmp/kamome-kde-$$"
export KAMOME_KDE_SESSION_DIR
mkdir -m 700 "$KAMOME_KDE_SESSION_DIR"
printf '%s\n' "$$" > "$KAMOME_KDE_SESSION_DIR/wrapper.pid"
compositor_log="$KAMOME_KDE_SESSION_DIR/compositor.log"
kwin_log="$KAMOME_KDE_SESSION_DIR/kwin.log"
bus_log="$KAMOME_KDE_SESSION_DIR/dbus.log"
compositor_pid=
kwin_pid=
kwin_start_tick=
bus_pid=
direct_client_pid=
compositor_owned=0
kwin_owned=0
bus_owned=0
requested_stop=0

# The private bus can activate services which are not this shell's children.
# Never use wait on such a PID, and never turn a forced termination into a
# successful service shutdown. GetNameOwner itself does not activate a service.
desktop_service_owner() {
    service_owner=
    service_owner_reply=$1
    if /usr/bin/dbus-send --bus="$DBUS_SESSION_BUS_ADDRESS" --type=method_call \
        --print-reply --reply-timeout=5000 --dest=org.freedesktop.DBus \
        /org/freedesktop/DBus org.freedesktop.DBus.GetNameOwner \
        "string:$service_name" > "$service_owner_reply" 2>&1; then
        service_owner=$(sed -n 's/^[[:space:]]*string "\(:[0-9][0-9]*\.[0-9][0-9]*\)"[[:space:]]*$/\1/p' "$service_owner_reply")
        case "$service_owner" in :*.*) ;; *) return 2 ;; esac
        service_owner_parts=${service_owner#:}
        service_owner_major=${service_owner_parts%%.*}
        service_owner_minor=${service_owner_parts#*.}
        case "$service_owner_major" in ''|*[!0-9]*) return 2 ;; esac
        case "$service_owner_minor" in ''|*[!0-9]*) return 2 ;; esac
        return 0
    fi
    if grep -q '^Error org\.freedesktop\.DBus\.Error\.NameHasNoOwner:' "$service_owner_reply"; then
        return 1
    fi
    return 2
}

stop_desktop_service() {
    service_role=$1
    service_name=$2
    service_executable=$3
    service_object=$4
    service_method=$5
    [ "$session_mode" = plasma ] && [ "$bus_owned" -eq 1 ] || return 0
    # Client/KWin are already stopped; keep both the real bus and the native
    # display alive until the service processes its normal quit method.
    if ! kill -0 "$bus_pid" 2>/dev/null || ! kill -0 "$compositor_pid" 2>/dev/null; then
        printf "KAMOME_DESKTOP_SERVICE_ERROR role=$service_role reason=servers-not-live\n" >&2
        return 1
    fi
    desktop_service_owner "$KAMOME_KDE_SESSION_DIR/$service_role-owner.txt"
    service_owner_status=$?
    if [ "$service_owner_status" -eq 1 ]; then
        # No owner is not enough: an ownerless activated process might still
        # be alive. With no session owner to authenticate it, do not signal any
        # matching executable. Conservatively fail even for an unrelated one.
        for service_proc in /proc/[0-9]*; do
            [ -d "$service_proc" ] || continue
            if ! service_listing=$(ls -ld "$service_proc/exe" 2>/dev/null); then
                [ ! -d "$service_proc" ] && continue
                printf "KAMOME_DESKTOP_SERVICE_ERROR role=$service_role reason=uninspectable-process path=%s\n" "$service_proc" >&2
                return 1
            fi
            case "$service_listing" in
                l*" $service_proc/exe -> $service_executable")
                    printf "KAMOME_DESKTOP_SERVICE_ERROR role=$service_role reason=ownerless-process pid=%s\n" "${service_proc##*/}" >&2
                    return 1 ;;
            esac
        done
        printf "KAMOME_DESKTOP_SERVICE_ABSENT role=$service_role reason=no-owner-and-no-process\n"
        return 0
    fi
    if [ "$service_owner_status" -ne 0 ]; then
        printf "KAMOME_DESKTOP_SERVICE_ERROR role=$service_role reason=owner-query\n" >&2
        return 1
    fi
    service_stopped_owner=$service_owner
    if ! /usr/bin/dbus-send --bus="$DBUS_SESSION_BUS_ADDRESS" --type=method_call \
        --print-reply --reply-timeout=5000 --dest=org.freedesktop.DBus \
        /org/freedesktop/DBus org.freedesktop.DBus.GetConnectionUnixProcessID \
        "string:$service_stopped_owner" > "$KAMOME_KDE_SESSION_DIR/$service_role-pid.txt" 2>&1; then
        printf "KAMOME_DESKTOP_SERVICE_ERROR role=$service_role reason=pid-query\n" >&2
        return 1
    fi
    service_pid=$(sed -n 's/^[[:space:]]*uint32 \([0-9][0-9]*\)[[:space:]]*$/\1/p' "$KAMOME_KDE_SESSION_DIR/$service_role-pid.txt")
    case "$service_pid" in
        ''|*[!0-9]*) printf "KAMOME_DESKTOP_SERVICE_ERROR role=$service_role reason=invalid-pid\n" >&2; return 1 ;;
    esac
    if [ "$service_pid" -le 1 ] || [ "$service_pid" = "$$" ] \
        || [ "$service_pid" = "$bus_pid" ] || [ "$service_pid" = "$compositor_pid" ]; then
        printf "KAMOME_DESKTOP_SERVICE_ERROR role=$service_role reason=invalid-pid\n" >&2
        return 1
    fi
    service_listing=$(ls -ld "/proc/$service_pid/exe" 2>/dev/null) || return 1
    printf '%s\n' "$service_listing" > "$KAMOME_KDE_SESSION_DIR/$service_role-exe.txt"
    case "$service_listing" in
        l*" /proc/$service_pid/exe -> $service_executable") ;;
        *) printf "KAMOME_DESKTOP_SERVICE_ERROR role=$service_role reason=unexpected-executable pid=%s\n" "$service_pid" >&2; return 1 ;;
    esac
    printf '%s\n' "$service_pid" > "$KAMOME_KDE_SESSION_DIR/$service_role.pid"
    printf '%s\n' "$service_stopped_owner" > "$KAMOME_KDE_SESSION_DIR/$service_role.owner"
    printf "KAMOME_DESKTOP_SERVICE role=$service_role owner=%s pid=%s\n" "$service_stopped_owner" "$service_pid"
    # A unique destination cannot auto-activate a replacement process. This is
    # the pinned upstream quit method on the authenticated service; a successful method reply is required before polling.
    if ! /usr/bin/dbus-send --bus="$DBUS_SESSION_BUS_ADDRESS" --type=method_call \
        --print-reply --reply-timeout=5000 --dest="$service_stopped_owner" \
        "$service_object" "$service_method" \
        > "$KAMOME_KDE_SESSION_DIR/$service_role-quit.txt" 2>&1; then
        printf "KAMOME_DESKTOP_SERVICE_ERROR role=$service_role reason=quit-request pid=%s\n" "$service_pid" >&2
        return 1
    fi
    printf "KAMOME_DESKTOP_SERVICE_QUIT role=$service_role owner=%s pid=%s request_status=0\n" "$service_stopped_owner" "$service_pid"
    service_attempt=0
    while [ -d "/proc/$service_pid" ] && [ "$service_attempt" -lt 10 ]; do
        sleep 1 || return 1
        service_attempt=$((service_attempt + 1))
    done
    if [ -d "/proc/$service_pid" ]; then
        printf "KAMOME_DESKTOP_SERVICE_ERROR role=$service_role reason=process-not-reaped pid=%s\n" "$service_pid" >&2
        return 1
    fi
    desktop_service_owner "$KAMOME_KDE_SESSION_DIR/$service_role-owner-after.txt"
    if [ "$?" -ne 1 ]; then
        printf "KAMOME_DESKTOP_SERVICE_ERROR role=$service_role reason=owner-remains-or-query-failed\n" >&2
        return 1
    fi
    printf "KAMOME_DESKTOP_SERVICE_GONE role=$service_role owner=%s pid=%s\n" "$service_stopped_owner" "$service_pid"
}

# The wrapper owns KWin, while KWin's QProcess owns/reaps the nested client.
# Do not TERM KWin while that client is handling its normal SIGTERM cleanup.
stop_nested_session() {
    nested_attempt=0
    nested_signalled=0
    while :; do
        if read_process_identity "$kwin_pid"; then
            if [ "$identity_parent" != "$$" ] || [ "$identity_start" != "$kwin_start_tick" ]; then
                printf 'KAMOME_DESKTOP_STOP_ERROR role=kwin reason=identity-changed pid=%s\n' "$kwin_pid" >&2
                return 1
            fi
            [ "$identity_state" != Z ] || break
        elif [ ! -d "/proc/$kwin_pid" ]; then
            # ash may already have reaped the child into its job table. Its
            # original wait was interrupted by the trap, so consume its real
            # stored status with wait below; disappearance is not success.
            break
        else
            printf 'KAMOME_DESKTOP_STOP_ERROR role=kwin reason=identity-unreadable pid=%s\n' "$kwin_pid" >&2
            return 1
        fi
        if [ "$nested_signalled" -eq 0 ]; then
            if ! session_client=$(cat "$KAMOME_KDE_SESSION_DIR/client.pid") \
                || ! session_client_start=$(cat "$KAMOME_KDE_SESSION_DIR/client.starttick"); then
                printf 'KAMOME_DESKTOP_STOP_ERROR role=client reason=identity-missing\n' >&2
                return 1
            fi
            case "$session_client" in
                ''|*[!0-9]*) printf 'KAMOME_DESKTOP_STOP_ERROR role=client reason=invalid-identity\n' >&2; return 1 ;;
            esac
            case "$session_client_start" in
                ''|*[!0-9]*) printf 'KAMOME_DESKTOP_STOP_ERROR role=client reason=invalid-identity\n' >&2; return 1 ;;
            esac
            if [ "$session_client" -le 1 ] || [ "$session_client" = "$$" ]; then return 1; fi
            if read_process_identity "$session_client"; then
                if [ "$identity_parent" != "$kwin_pid" ] || [ "$identity_start" != "$session_client_start" ]; then
                    printf 'KAMOME_DESKTOP_STOP_ERROR role=client reason=identity-changed pid=%s\n' "$session_client" >&2
                    return 1
                fi
                if [ "$identity_state" != Z ]; then
                    printf 'KAMOME_DESKTOP_STOP role=client pid=%s\n' "$session_client"
                    if ! kill -TERM "$session_client" 2>/dev/null; then
                        # A naturally exiting client can race this signal.
                        # Accept only actual absence or the same zombie; KWin
                        # must still supply the real final status below.
                        if read_process_identity "$session_client"; then
                            if [ "$identity_parent" != "$kwin_pid" ] \
                                || [ "$identity_start" != "$session_client_start" ] || [ "$identity_state" != Z ]; then
                                return 1
                            fi
                        elif [ -d "/proc/$session_client" ]; then return 1; fi
                    fi
                fi
            elif [ -d "/proc/$session_client" ]; then
                printf 'KAMOME_DESKTOP_STOP_ERROR role=client reason=identity-unreadable pid=%s\n' "$session_client" >&2
                return 1
            fi
            nested_signalled=1
        fi
        if [ "$nested_attempt" -ge 30 ]; then
            printf 'KAMOME_DESKTOP_STOP_ERROR role=kwin reason=session-did-not-exit pid=%s\n' "$kwin_pid" >&2
            return 1
        fi
        sleep 1 || return 1
        nested_attempt=$((nested_attempt + 1))
    done
    wait "$kwin_pid"
    nested_status=$?
    printf 'KAMOME_DESKTOP_REAP role=kwin pid=%s status=%s\n' "$kwin_pid" "$nested_status"
    kwin_pid=
    return "$nested_status"
}

finish() {
    session_status=$1
    trap - 0 INT TERM
    set +e

    # Completed --exit-with-session has already been waited and cleared.
    # An interrupted wait retains the actual child in ash's job table.
    if [ "$kwin_owned" -eq 1 ] && [ -n "$kwin_pid" ]; then
        stop_nested_session
        nested_stop_status=$?
        if [ "$nested_stop_status" -ne 0 ]; then
            [ "$session_status" -ne 0 ] || session_status=$nested_stop_status
        fi
    fi
    for role in client kwin compositor dbus; do
        if [ "$role" = compositor ]; then
            if ! stop_desktop_service activitymanager org.kde.ActivityManager \
                /usr/lib/libexec/kactivitymanagerd /ActivityManager org.kde.ActivityManager.Application.quit; then session_status=1; fi
            if ! stop_desktop_service kded org.kde.kded6 \
                /usr/bin/kded6 /kded org.kde.kded6.quit; then session_status=1; fi
        fi
        case "$role" in
            client) stop_pid=$direct_client_pid ;;
            kwin) stop_pid=$kwin_pid ;;
            compositor) stop_pid=$compositor_pid ;;
            dbus) stop_pid=$bus_pid ;;
        esac
        [ -n "$stop_pid" ] || continue
        # Ordered KWin shutdown failure remains failure. Its existing forced
        # cleanup path must still authenticate the saved child before signalling;
        # the harness's overall timeout bounds this best-effort failure cleanup.
        if [ "$role" = kwin ]; then
            if read_process_identity "$stop_pid"; then
                if [ "$identity_parent" != "$$" ] || [ "$identity_start" != "$kwin_start_tick" ]; then
                    printf 'KAMOME_DESKTOP_STOP_ERROR role=kwin reason=cleanup-identity-changed pid=%s\n' "$stop_pid" >&2
                    session_status=1
                    continue
                fi
                kill -TERM "$stop_pid" 2>/dev/null
            elif [ -d "/proc/$stop_pid" ]; then
                session_status=1
                continue
            fi
        else
            kill -TERM "$stop_pid" 2>/dev/null
        fi
        wait "$stop_pid"
        stop_status=$?
        printf 'KAMOME_DESKTOP_REAP role=%s pid=%s status=%s\n' "$role" "$stop_pid" "$stop_status"
        if [ "$stop_status" -ne 0 ]; then
            if [ "$requested_stop" -ne 1 ] || [ "$stop_status" -ne 143 ]; then
                [ "$session_status" -ne 0 ] || session_status=$stop_status
            fi
        fi
    done
    for log in "$compositor_log" "$kwin_log" "$bus_log" \
        "$KAMOME_KDE_SESSION_DIR/activitymanager-owner.txt" \
        "$KAMOME_KDE_SESSION_DIR/activitymanager-pid.txt" \
        "$KAMOME_KDE_SESSION_DIR/activitymanager-exe.txt" \
        "$KAMOME_KDE_SESSION_DIR/activitymanager-quit.txt" \
        "$KAMOME_KDE_SESSION_DIR/activitymanager-owner-after.txt" \
        "$KAMOME_KDE_SESSION_DIR/kded-owner.txt" \
        "$KAMOME_KDE_SESSION_DIR/kded-pid.txt" \
        "$KAMOME_KDE_SESSION_DIR/kded-exe.txt" \
        "$KAMOME_KDE_SESSION_DIR/kded-quit.txt" \
        "$KAMOME_KDE_SESSION_DIR/kded-owner-after.txt"; do
        [ -f "$log" ] || continue
        printf 'KAMOME_DESKTOP_LOG_BEGIN %s\n' "$log"
        cat "$log"
        printf 'KAMOME_DESKTOP_LOG_END %s\n' "$log"
    done
    # These names were absent before this wrapper created its own servers.
    [ "$compositor_owned" -ne 1 ] || rm -f "$compositor_socket" "$compositor_socket.lock"
    [ "$kwin_owned" -ne 1 ] || rm -f "$kwin_socket" "$kwin_socket.lock"
    [ "$bus_owned" -ne 1 ] || rm -f "$bus_socket"
    printf '%s\n' "$session_status" > "$KAMOME_KDE_SESSION_DIR/exit.status"
    printf 'KAMOME_DESKTOP_SESSION_EXIT mode=%s status=%s\n' "$session_mode" "$session_status"
    exit "$session_status"
}
trap 'finish $?' 0
trap 'requested_stop=1; exit 0' INT TERM

wait_for_file() {
    ready_pid=$1
    ready_file=$2
    ready_kind=$3
    ready_attempt=0
    while [ "$ready_attempt" -lt 90 ]; do
        case "$ready_kind" in
            socket) [ ! -S "$ready_file" ] || return 0 ;;
            compositor)
                if grep -q '^KAMOME_NATIVE_COMPOSITOR_READY ' "$ready_file"; then return 0; fi
                ;;
            *) [ ! -s "$ready_file" ] || return 0 ;;
        esac
        if ! kill -0 "$ready_pid" 2>/dev/null; then
            printf 'Desktop process %s exited before creating %s\n' "$ready_pid" "$ready_file" >&2
            return 1
        fi
        ready_attempt=$((ready_attempt + 1))
        sleep 1
    done
    printf 'Timed out waiting for actual desktop process %s: %s\n' "$ready_pid" "$ready_file" >&2
    return 1
}

printf 'KAMOME_DESKTOP_SESSION_START mode=%s pid=%s state=%s\n' \
    "$session_mode" "$$" "$KAMOME_KDE_SESSION_DIR"
QT_QPA_PLATFORM=linuxfb:fb=/dev/fb0:nographicsmodeswitch \
    /usr/bin/kamome-native-compositor > "$compositor_log" 2>&1 &
compositor_pid=$!
compositor_owned=1
printf '%s\n' "$compositor_pid" > "$KAMOME_KDE_SESSION_DIR/compositor.pid"
wait_for_file "$compositor_pid" "$compositor_socket" socket
wait_for_file "$compositor_pid" "$compositor_log" compositor
if ! grep '^KAMOME_NATIVE_COMPOSITOR_READY ' "$compositor_log"; then
    printf 'Wayland socket appeared without compositor initialization proof.\n' >&2
    exit 1
fi

export QT_QPA_PLATFORM=wayland
export WAYLAND_DISPLAY=kamome-native
if [ "$session_mode" = wayland ]; then
    /usr/bin/kamome-qt-check --test &
    direct_client_pid=$!
    printf '%s\n' "$direct_client_pid" > "$KAMOME_KDE_SESSION_DIR/client.pid"
    if wait "$direct_client_pid"; then client_status=0; else client_status=$?; fi
    printf 'KAMOME_DESKTOP_REAP role=client pid=%s status=%s\n' "$direct_client_pid" "$client_status"
    direct_client_pid=
    exit "$client_status"
fi

export XDG_MENU_PREFIX=plasma-
export DBUS_SESSION_BUS_ADDRESS="unix:path=$bus_socket"
bus_wayland_display=$WAYLAND_DISPLAY
if [ "$session_mode" = plasma ] && [ -x /usr/bin/kamome-desktop-power ]; then
    # KDE uses systemBus() for power and sessionBus() for its logout greeter.
    # Both connect to the private guest bus for this self-contained session.
    export DBUS_SYSTEM_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS"
    bus_wayland_display=kamome-plasma
fi
printf '%s\n' "$DBUS_SESSION_BUS_ADDRESS" > "$KAMOME_KDE_SESSION_DIR/bus.address"
WAYLAND_DISPLAY="$bus_wayland_display" /usr/bin/dbus-daemon --nofork --nopidfile --nosyslog \
    --config-file=/share/kamome/kde-session.conf \
    --address="$DBUS_SESSION_BUS_ADDRESS" > "$bus_log" 2>&1 &
bus_pid=$!
bus_owned=1
printf '%s\n' "$bus_pid" > "$KAMOME_KDE_SESSION_DIR/dbus.pid"
wait_for_file "$bus_pid" "$bus_socket" socket
/usr/bin/dbus-send --session --type=method_call --print-reply \
    --dest=org.freedesktop.DBus /org/freedesktop/DBus \
    org.freedesktop.DBus.ListNames > "$KAMOME_KDE_SESSION_DIR/dbus-readiness.txt"
printf 'KAMOME_DESKTOP_DBUS_READY pid=%s address=%s\n' "$bus_pid" "$DBUS_SESSION_BUS_ADDRESS"
if [ "$session_mode" = plasma ] && [ -x /usr/bin/kamome-desktop-power ]; then
    # Register before Plasma checks for the backend. Keep the desktop usable
    # if the service fails to activate, and retain the error in the session log.
    /usr/bin/dbus-send --session --type=method_call --print-reply \
        --dest=org.freedesktop.DBus /org/freedesktop/DBus \
        org.freedesktop.DBus.StartServiceByName string:org.freedesktop.login1 uint32:0 \
        > "$KAMOME_KDE_SESSION_DIR/power-readiness.txt" 2>&1 ||
        cat "$KAMOME_KDE_SESSION_DIR/power-readiness.txt" >&2
fi

/usr/bin/kwin_wayland --version > "$KAMOME_KDE_SESSION_DIR/kwin-version.txt" 2> "$kwin_log"
KAMOME_KWIN_VERSION=$(cat "$KAMOME_KDE_SESSION_DIR/kwin-version.txt")
[ -n "$KAMOME_KWIN_VERSION" ]
export KAMOME_KWIN_VERSION
printf 'KAMOME_KWIN_VERSION %s\n' "$KAMOME_KWIN_VERSION"
if [ "$session_mode" = kwin ]; then
    inner_session='/bin/sh /share/kamome/start-kde.sh --kwin-session-test'
else
    export XDG_CURRENT_DESKTOP=KDE
    export KDE_FULL_SESSION=true
    export KDE_SESSION_VERSION=6
    inner_session='/bin/sh /share/kamome/start-kde.sh --kwin-session-plasma'
fi
/usr/bin/kwin_wayland --wayland-display kamome-native --socket kamome-plasma \
    --width 1024 --height 768 --exit-with-session "$inner_session" 2>> "$kwin_log" &
kwin_pid=$!
kwin_owned=1
if ! read_process_identity "$kwin_pid" || [ "$identity_parent" != "$$" ]; then
    printf 'Cannot authenticate the actual KWin child at launch.\n' >&2
    exit 1
fi
kwin_start_tick=$identity_start
printf '%s\n' "$kwin_start_tick" > "$KAMOME_KDE_SESSION_DIR/kwin.starttick"
printf '%s\n' "$kwin_pid" > "$KAMOME_KDE_SESSION_DIR/kwin.pid"
wait_for_file "$kwin_pid" "$KAMOME_KDE_SESSION_DIR/client.pid" file
wait_for_file "$kwin_pid" "$kwin_socket" socket
if wait "$kwin_pid"; then kwin_status=0; else kwin_status=$?; fi
printf 'KAMOME_DESKTOP_REAP role=kwin pid=%s status=%s\n' "$kwin_pid" "$kwin_status"
kwin_pid=
exit "$kwin_status"
