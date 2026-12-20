#!/bin/sh
# SBE1V1K 7.3.9 no-UART diagnostic stage beacon.
# Installed only for VARIANT=diag as /etc/rc.d/S00sbe-diag.
# Blue PWM LED patterns (manual brightness so no LED trigger module is required):
#   no known pattern  -> userspace hook never ran (stuck before rc.d / LED driver missing)
#   1 short flash     -> userspace alive, lan1 netdev missing (EDMA/PPE/PHY probe path)
#   2 short flashes   -> lan1 exists, br-lan missing
#   3 short flashes   -> br-lan exists but has no member ports
#   4 short flashes   -> br-lan has member(s), but no 192.168.1.1/24 address
#   solid on          -> br-lan has 192.168.1.1/24 (LAN runtime ready)
LOG=/tmp/sbe-diag.log
LED=
MAX=1
PID=
CUR=
PREV=

log() {
	echo "SBE-DIAG $(date '+%s') $*" >> "$LOG" 2>/dev/null
	echo "<6>SBE-DIAG: $*" > /dev/kmsg 2>/dev/null
}

find_led() {
	[ -n "$LED" ] && return 0
	for d in /sys/class/leds/*; do
		case "${d##*/}" in
			*blue*) LED=$d; break ;;
		esac
	done
	[ -n "$LED" ] || return 1
	MAX=$(cat "$LED/max_brightness" 2>/dev/null)
	[ -n "$MAX" ] || MAX=1
	[ -w "$LED/trigger" ] && echo none > "$LED/trigger" 2>/dev/null
	echo 0 > "$LED/brightness" 2>/dev/null
	log "led=$LED max_brightness=$MAX"
}

set_pattern() {
	NEW=$1
	[ "$NEW" = "$CUR" ] && return 0
	if [ -n "$PID" ]; then
		kill "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
		PID=
	fi
	# Do not cache the pattern until the PWM LED device exists; otherwise a
	# hook that runs before kmod-leds-pwm loads would never start blinking.
	if ! find_led; then
		CUR=
		return 0
	fi
	CUR=$NEW
	if [ "$NEW" = solid ]; then
		echo "$MAX" > "$LED/brightness" 2>/dev/null
		return 0
	fi
	(
		STATE=1
		while :; do
			for d in $NEW; do
				if [ "$STATE" = 1 ]; then
					echo "$MAX" > "$LED/brightness" 2>/dev/null
					STATE=0
				else
					echo 0 > "$LED/brightness" 2>/dev/null
					STATE=1
				fi
				sleep "$d"
			done
		done
	) &
	PID=$!
}

dump_state() {
	state=$1
	{
		echo "SBE-DIAG state=$state uptime=$(cut -d' ' -f1 /proc/uptime 2>/dev/null)"
		echo "--- netdevs ---"
		ls -l /sys/class/net 2>/dev/null
		echo "--- ip -d link ---"
		ip -d link 2>/dev/null
		echo "--- br-lan members ---"
		ls -l /sys/class/net/br-lan/brif 2>/dev/null
		echo "--- modules ---"
		grep -E '^(qcom_ppe|qca808|qca807|rtl826|mdio|leds_pwm|pwm_fan|pwm_ipq|nsscc|edma|ppe)' /proc/modules 2>/dev/null
		echo "--- dmesg filtered ---"
		dmesg 2>/dev/null | grep -Ei 'qcom.ppe|ppe|edma|qca807|qca808|rtl826|mdio|nsscc|pwm|led|eth[0-9]|lan[0-9]|probe|defer|hog' | tail -n 120
	} > "/tmp/sbe-diag-$state.txt" 2>/dev/null
}

log "userspace rc.d entered pid=$$"
dmesg > /tmp/sbe-diag-dmesg.txt 2>/dev/null

while :; do
	find_led
	STATE=no-lan1
	PATTERN="1 1"
	[ -d /sys/class/net/lan1 ] && STATE=no-br-lan && PATTERN="1 1 1 3"
	if [ -d /sys/class/net/br-lan ]; then
		STATE=empty-br-lan
		PATTERN="1 1 1 1 1 3"
		if [ -d /sys/class/net/br-lan/brif ] && ls /sys/class/net/br-lan/brif/* >/dev/null 2>&1; then
			STATE=no-ipv4
			PATTERN="1 1 1 1 1 1 1 3"
			if ip -4 addr show dev br-lan 2>/dev/null | grep -q 'inet 192\.168\.1\.1/'; then
				STATE=lan-ready
				PATTERN=solid
			fi
		fi
	fi
	set_pattern "$PATTERN"
	if [ "$STATE" != "$PREV" ]; then
		PREV=$STATE
		log "stage=$STATE pattern=$PATTERN lan1=$([ -d /sys/class/net/lan1 ] && echo yes || echo no) brlan=$([ -d /sys/class/net/br-lan ] && echo yes || echo no) members=$(ls /sys/class/net/br-lan/brif 2>/dev/null | tr '\n' ',')"
		dump_state "$STATE"
	fi
	sleep 2
done
