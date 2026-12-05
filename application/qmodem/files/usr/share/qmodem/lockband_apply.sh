#!/usr/bin/env sh
# /usr/share/qmodem/lockband_apply.sh
#
# 锁频重放 + 拨号门（快照比对版）
#   有快照且与模组当前 GTACT 完全一致 → 一条 AT 都不发，直接放行拨号
#   快照存在但频段列表对不上（"部分频段"锁）→ 一次性重放 act+三类列表，等模组重挂
#   没有快照 → 直接放行
#
# 用法：
#   lockband_apply.sh <section>          只做重放（hotplug 补刀用）
#   lockband_apply.sh <section> dial     重放后 exec modem_dial.sh（qmodem_network 拨号门用）
#
# 快照格式（/etc/qmodem/lockband.conf，一行一个 section）：
#   <section>|<act>|<UMTS码,..>|<LTE码,..>|<NR码,..>
#   例：4_1|2||101,103|            只锁 LTE，且只留 B1+B3
#       4_1|17||101,103|501,503    LTE+NR，各自部分频段
#       4_1|2||101,...,171|       只锁 LTE 制式（频段为模组全量，等价"只锁4G"）
#
# 为什么不再每次重放：FM350 把 act（制式偏好）写进 NV，断电仍在；频段列表只存活
# 于运行态。所以只要快照里的频段列表与当前一致，就不需要下发 GTACT —— 而 GTACT
# 一旦下发，模组必然重新注册（实测多付 12~15 秒）。

SEC=$1
MODE=$2
CONF=${LOCKBAND_CONF:-/etc/qmodem/lockband.conf}
MARK=/tmp/.qmodem_lockband_${SEC}.done
FAIL=/tmp/.qmodem_lockband_${SEC}.failed
LOCKD=/tmp/.qmodem_lockband.lock
WAIT_MAX=${LOCKBAND_WAIT:-60}                 # 等 at_port 节点出现
AT_WAIT=${LOCKBAND_AT_WAIT:-60}               # 节点出现后等 AT 应答
STEP=${LOCKBAND_STEP:-1}
REATTACH_WAIT=${LOCKBAND_REATTACH_WAIT:-3}     # 下发后等模组自己重挂的秒数（冷启动实测基本不自挂，别久等）
RF_OFF_FIRST=${LOCKBAND_RF_OFF_FIRST:-1}       # 下发前先把射频关掉（CFUN=0），省掉等自挂的 3 秒
DIAL_SCRIPT=${DIAL_SCRIPT:-/usr/share/qmodem/modem_dial.sh}

log() { logger -t qmodem_lockband "$*"; }
up() { cut -d. -f1 /proc/uptime 2>/dev/null || echo 0; }
_CTRL="${QMODEM_CTRL:-/usr/share/qmodem/modem_ctrl.sh}"
_ctrl() { "$_CTRL" "$@" 2>/dev/null; }

# 码表按数值排序去空，用于稳定比对（模组每次回包顺序不一定相同）
_normc() {
    printf '%s' "$1" | tr ',' '\n' | tr -d ' \r' | sed '/^$/d' | sort -n | awk 'NR > 1 { printf "," } { printf "%s", $0 }'
}

# 按码段拆分类别：<100 UMTS，100~499 LTE，>=500 NR
_splitc() {
    awk -F',' -v lo="$1" -v hi="$2" '
        {
            for (i = 1; i <= NF; i++) {
                c = $i + 0
                if ($i != "" && c >= lo && c < hi) {
                    printf "%s%s", (n++ ? "," : ""), $i
                }
            }
        }
    '
}

# 频段号 → GTACT 码：UMTS 原样，LTE +100，NR +500
_offenc() {
    printf '%s' "$2" | tr ',' '\n' | tr -d ' \r' | sed '/^$/d' | awk -v o="$1" '{ print $1 + o }' \
        | sort -n | awk 'NR > 1 { printf "," } { printf "%s", $0 }'
}

# 当前允许的频段集合是否已被目标集合覆盖（current ⊆ want）
_subset() {
    local c
    [ -z "$1" ] && return 0
    for c in $(printf '%s' "$1" | tr ',' ' '); do
        printf ',%s,' "$2" | grep -q ",$c," || return 1
    done
    return 0
}

_send() {
    out=$(_ctrl send_at "$SEC" "{\"at\":\"$1\",\"port\":\"$ap\"}")
    printf '%s' "$out" | jq -r '.at_cfg.res // ""' 2>/dev/null
}

# AT 探活：必须给硬超时。send_at 走 at/cmd 层，端口沉默时会一直阻塞到
# tom_modem 自己的超时（实测一次失败探测能吃掉 10 秒上下），于是每次失败
# 都白扔十几秒。套 timeout 2 之后探测精度就是 2 秒内。
# CFUN 周期会重枚举串口，at_port 有可能改名（见过 ttyUSB1 / ttyUSB3 来回漂），
# 当前端口节点没了就按 uci 里登记的候选端口重新挑一个
_repick() {
    local p
    for p in $(uci -q get "qmodem.${SEC}.override_at_port") \
             $(uci -q get "qmodem.${SEC}.at_port") \
             $(uci -q get "qmodem.${SEC}.valid_at_ports" 2>/dev/null | tr ' ' '\n'); do
        [ -n "$p" ] && [ -e "$p" ] || continue
        ap="$p"
        return 0
    done
    return 1
}

_at_alive() {
    [ -e "$ap" ] || _repick
    out=$(timeout 2 "$_CTRL" send_at "$SEC" "{\"at\":\"AT+CGMM\",\"port\":\"$ap\"}")
    printf '%s' "$out" | jq -e '.at_cfg.status == "1"' >/dev/null 2>&1
}

# 读当前 GTACT，输出 "act|UMTS|LTE|NR"
_gtact_state() {
    local raw act rest u l n
    raw=$(_send "AT+GTACT?")
    act=$(printf '%s' "$raw" | awk -F'[:,]' '/\+GTACT:/ { gsub(/[[:space:]]/, "", $2); print $2; exit }')
    rest=$(printf '%s' "$raw" | grep -m1 '+GTACT:' | sed 's/.*GTACT:[[:space:]]*//' | tr -d '\r' | cut -d',' -f4-)
    u=$(_normc "$(printf '%s' "$rest" | _splitc 0 100)")
    l=$(_normc "$(printf '%s' "$rest" | _splitc 100 500)")
    n=$(_normc "$(printf '%s' "$rest" | _splitc 500 100000)")
    printf '%s|%s|%s|%s' "$act" "$u" "$l" "$n"
}

_wait_at() {
    local limit=$1 tried=0
    while [ "$tried" -lt "$limit" ]; do
        _at_alive && return 0
        sleep 1
        tried=$((tried + 1))
    done
    return 1
}

_cereg() {
    local raw
    raw=$(_send "AT+CEREG?")
    printf '%s' "$raw" | grep -m1 '+CEREG:' | sed 's/.*:[[:space:]]*//' | awk -F',' '{ print $2 }'
}

# 等模组自己按新列表重挂：必须先看到掉网、再看到驻网，避免把陈旧回包当成已恢复
_recover() {
    local tried st seen_drop
    tried=0
    seen_drop=0
    while [ "$tried" -lt "$REATTACH_WAIT" ]; do
        st=$(_cereg)
        case "$st" in
            1|5)
                [ "$seen_drop" = 1 ] && { log "t=+$(up)s $SEC re-attached by itself after ${tried}s"; return 0; }
                ;;
            *)
                seen_drop=1
                ;;
        esac
        sleep 1
        tried=$((tried + 1))
    done
    log "t=+$(up)s $SEC no self re-attach in ${REATTACH_WAIT}s, cycling RF"
    _send "AT+CFUN=0" >/dev/null 2>&1
    sleep 3
    _send "AT+CFUN=1" >/dev/null 2>&1
    # CFUN 周期会重枚举 AT 口，这时读 CEREG 往往拿不到回包；
    # 判定标准改成"AT 能不能应答"，驻网交给接下来的拨号流程
    _wait_at 15 || return 1
    log "t=+$(up)s $SEC radio ready after RF cycle, handing over to dial"
    return 0
}

_pass()
{
    [ "$OWN" = 1 ] && rmdir "$LOCKD" 2>/dev/null
    if [ "$MODE" = "dial" ]; then
        exec "$DIAL_SCRIPT" "$SEC" dial
    fi
    exit 0
}

OWN=0

[ -n "$SEC" ] || exit 1

line=$(grep -m1 "^${SEC}|" "$CONF" 2>/dev/null)
# 没有快照 = 没有锁频配置：直接放行
[ -n "$line" ] || _pass

# 本次启动已经处理过（成功或失败都不再折腾射频）
[ -f "$MARK" ] && _pass
[ -f "$FAIL" ] && _pass

[ "$(uci -q get "qmodem.${SEC}.state")" = "disabled" ] && _pass

# 等 at_port 节点出现
waited=0
while :; do
    ap=$(uci -q get "qmodem.${SEC}.override_at_port")
    [ -n "$ap" ] || ap=$(uci -q get "qmodem.${SEC}.at_port")
    { [ -n "$ap" ] && [ -e "$ap" ]; } && break
    [ "$waited" -ge "$WAIT_MAX" ] && { log "t=+$(up)s $SEC at_port never appeared, dial without lock"; _pass; }
    sleep "$STEP"
    waited=$((waited + STEP))
done

log "t=+$(up)s $SEC apply start pid=$$ mode=${MODE:-replay} ap=$ap"

# 串行化：同一时刻只允许一个实例动射频
locked_log=0
got=0
i=0
while [ "$i" -lt 90 ]; do
    [ -f "$MARK" ] || [ -f "$FAIL" ] && _pass
    if mkdir "$LOCKD" 2>/dev/null; then
        got=1
        OWN=1
        trap 'rmdir "$LOCKD" 2>/dev/null' EXIT INT TERM
        break
    fi
    [ -f "$MARK" ] || [ -f "$FAIL" ] && _pass
    [ "$locked_log" = 1 ] || { log "t=+$(up)s $SEC waiting for another instance"; locked_log=1; }
    sleep 1
    i=$((i + 1))
done
[ "$got" = 1 ] || { log "t=+$(up)s $SEC another instance busy, dial without lock"; _pass; }

[ -f "$MARK" ] || [ -f "$FAIL" ] && _pass

# 等 AT 真的应答
probes=0
t0=$(awk '{printf "%d", $1}' /proc/uptime)
waited=0
while ! _at_alive; do
    probes=$((probes + 1))
    [ "$waited" -ge "$AT_WAIT" ] && { log "t=+$(up)s $SEC AT not responding after $probes probes, dial without lock"; _pass; }
    sleep "$STEP"
    waited=$((waited + STEP))
done
t1=$(awk '{printf "%d", $1}' /proc/uptime)
log "t=+$(up)s $SEC AT ready on $ap (after $probes failed probes, $((t1 - t0))s waiting)"

# ---- 快照 vs 模组现状 ------------------------------------------------------
IFS='|' read -r _ want_act want_u want_l want_n <<EOF
$line
EOF
# 兼容旧格式 "section|LTE|1,3"：升级成 "section|2||101,103|" 并回写，
# 否则会把 "LTE" 当成 act 直接下发，模组一定报 ERROR
migrated=0
case "$want_act" in
    LTE)
        want_l=$(_offenc 100 "$want_u"); want_u=""; want_act=2; migrated=1
        ;;
    NR)
        want_n=$(_offenc 500 "$want_u"); want_u=""; want_act=14; migrated=1
        ;;
    UMTS)
        want_u=$(_normc "$want_u"); want_act=1; migrated=1
        ;;
    ''|*[!0-9]*)
        log "t=+$(up)s $SEC unknown snapshot format [$line], dial without lock"
        touch "$FAIL"
        _pass
        ;;
esac
want_u=$(_normc "$want_u")
want_l=$(_normc "$want_l")
want_n=$(_normc "$want_n")
if [ "$migrated" = 1 ]; then
    newline="${SEC}|${want_act}|${want_u}|${want_l}|${want_n}"
    grep -v "^${SEC}|" "$CONF" > "$CONF.tmp" 2>/dev/null
    printf '%s\n' "$newline" >> "$CONF.tmp" 2>/dev/null
    mv "$CONF.tmp" "$CONF" 2>/dev/null
    log "t=+$(up)s $SEC snapshot migrated to [$newline]"
fi

cur=$(_gtact_state)
cur_act=$(printf '%s' "$cur" | cut -d'|' -f1)
cur_u=$(printf '%s' "$cur" | cut -d'|' -f2)
cur_l=$(printf '%s' "$cur" | cut -d'|' -f3)
cur_n=$(printf '%s' "$cur" | cut -d'|' -f4)

# 只有"当前比目标更宽松"（已允许目标之外的频段）才算没锁住，需要重放。
# 反过来，当前比目标更严是安全的：例如模组接受但重启后不回显的码（LTE B32），
# 或者用户这次只多勾了几个频段但模组本来就不支持，都不该为了对齐而重放一次。
if [ "$cur_act" = "$want_act" ] && _subset "$cur_u" "$want_u" && _subset "$cur_l" "$want_l" && _subset "$cur_n" "$want_n"; then
    log "t=+$(up)s $SEC GTACT already satisfied (act=$cur_act, current within target), radio untouched"
    touch "$MARK"
    _pass
fi

log "t=+$(up)s $SEC GTACT mismatch (have act=$cur_act u=[$cur_u] l=[$cur_l] n=[$cur_n], want act=$want_act u=[$want_u] l=[$want_l] n=[$want_n]), replaying"

# 冷启动下发 GTACT 之后模组不会自己重挂（连续三次实测），所以那 3 秒纯属空等。
# 直接把 CFUN=0 提到下发前：反正都要走一次 CFUN 周期，顺序换一下就能省下来。
# 下发失败时立刻把射频拉回来，不能把模组留在关机状态。
rf_down=0
if [ "$RF_OFF_FIRST" = 1 ]; then
    _send "AT+CFUN=0" >/dev/null 2>&1
    sleep 1
    rf_down=1
    log "t=+$(up)s $SEC RF down (CFUN=0), replaying with RF off"
fi

merged=$(_normc "$want_u,$want_l,$want_n")
if [ -z "$merged" ]; then
    params="$want_act"
else
    params="$want_act,6,6,$merged"
fi

ok=0
try=0
while [ "$try" -lt 2 ]; do
    res=$(_send "AT+GTACT=$params")
    if printf '%s' "$res" | grep -qE '^[[:space:]]*OK' && ! printf '%s' "$res" | grep -q 'ERROR'; then
        sleep 1
        verify=$(_gtact_state)
        v_act=$(printf '%s' "$verify" | cut -d'|' -f1)
        v_u=$(printf '%s' "$verify" | cut -d'|' -f2)
        v_l=$(printf '%s' "$verify" | cut -d'|' -f3)
        v_n=$(printf '%s' "$verify" | cut -d'|' -f4)
        if [ "$v_act" = "$want_act" ] && [ "$v_u" = "$want_u" ] && [ "$v_l" = "$want_l" ] && [ "$v_n" = "$want_n" ]; then
            ok=1
            break
        fi
        log "t=+$(up)s $SEC readback mismatch after AT+GTACT=$params: [$verify]"
    else
        log "t=+$(up)s $SEC AT+GTACT=$params rejected: [$(printf '%s' "$res" | tr -d '\r' | tr '\n' ' ')]"
    fi
    try=$((try + 1))
    [ "$try" -lt 2 ] && sleep 2
done

if [ "$ok" = 1 ]; then
    if [ "$rf_down" = 1 ]; then
        log "t=+$(up)s $SEC lockband replayed (act=$want_act bands=[$merged]) with RF off, bringing RF up"
        _send "AT+CFUN=1" >/dev/null 2>&1
        if _wait_at 15; then
            log "t=+$(up)s $SEC radio ready after replay (RF off → on), handing over to dial"
            touch "$MARK"
        else
            log "t=+$(up)s $SEC AT silent after CFUN=1, dial without lock"
            touch "$FAIL"
        fi
    else
        log "t=+$(up)s $SEC lockband replayed (act=$want_act bands=[$merged]), waiting re-attach"
        if _recover; then
            touch "$MARK"
        else
            log "t=+$(up)s $SEC re-attach failed after replay, dial without lock"
            touch "$FAIL"
        fi
    fi
else
    [ "$rf_down" = 1 ] && _send "AT+CFUN=1" >/dev/null 2>&1
    log "t=+$(up)s $SEC replay failed, dial without lock"
    touch "$FAIL"
fi

_pass
