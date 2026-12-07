#!/bin/sh

action="$1"
config="$2"
slot_type="$3"
delay="$4"

case "$slot_type" in
    --delay)
        delay="$4"
        slot_type=""
        ;;
esac

scanc()
{
    /usr/bin/modem_scanc "$@"
    rc=$?
    if [ "$rc" -eq 2 ] && [ -x /etc/init.d/qmodem_init ]; then
        # Early boot: USB hotplug fires before the daemon socket is listening,
        # so several add/bind events race here. Start init at most once per
        # boot, otherwise each event re-runs qmodem_init and floods the daemon
        # with duplicate disable/scan events.
        if mkdir -p /var/run/qmodem 2>/dev/null &&
           mkdir /var/run/qmodem/.boot-init 2>/dev/null; then
            /etc/init.d/qmodem_init start >/dev/null 2>&1
        fi
        sleep 1
        /usr/bin/modem_scanc "$@"
        rc=$?
    fi
    return "$rc"
}

case "$action" in
    add)
        [ -n "$config" ] && [ -n "$slot_type" ] || exit 1
        scanc add "$config" "$slot_type" "${delay:-0}"
        exit $?
        ;;
    remove)
        [ -n "$config" ] || exit 1
        scanc remove "$config" "${delay:-0}"
        exit $?
        ;;
    disable)
        [ -n "$config" ] || exit 1
        scanc disable "$config" "${delay:-0}"
        exit $?
        ;;
    scan)
        # Old format: modem_scan.sh scan [delay] [usb|pcie]
        # Also accept: modem_scan.sh scan [usb|pcie|all]
        case "$config" in
            usb|pcie|all)
                scanc scan "$config" "${delay:-0}"
                exit $?
                ;;
        esac
        if [ -n "$config" ] && [ "$config" -gt 0 ] 2>/dev/null; then
            delay="$config"
        fi
        case "$slot_type" in
            usb|pcie)
                scanc scan "$slot_type" "${delay:-0}"
                exit $?
                ;;
            *)
                scanc scan all "${delay:-0}"
                exit $?
                ;;
        esac
        ;;
    *)
        echo "Usage: $0 add <slot> <usb|pcie> [delay] | remove <section> [delay] | disable <slot> [delay] | scan [delay] [usb|pcie]" >&2
        exit 1
        ;;
esac
#（注：内容由AI生成）
