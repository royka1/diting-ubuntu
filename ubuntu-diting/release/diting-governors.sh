#!/bin/bash
# diting-governors.sh: choose CPU / storage (UFS) / GPU power settings on the
# Xiaomi 12T Pro (diting) and keep them across reboots.
#
#   sudo ./diting-governors.sh performance   everything at full speed, GPU always on
#   sudo ./diting-governors.sh manual        pick each setting from what the kernel offers
#   sudo ./diting-governors.sh default       back to the kernel defaults, remove the boot service
#        ./diting-governors.sh status        show the current settings (no sudo needed)
#
# performance and manual write /etc/diting-governors.conf and enable
# diting-governors.service, which applies the file at every boot.
# Undo everything with: sudo ./diting-governors.sh default
set -euo pipefail

SYS="${DITING_SYS:-/sys}"	# for testing against a fake tree
ETC="${DITING_ETC:-/etc}"
TTY="${DITING_TTY:-/dev/tty}"
CONF="$ETC/diting-governors.conf"
UNIT="$ETC/systemd/system/diting-governors.service"
BIN="${DITING_BIN:-/usr/local/sbin}/diting-governors"

CPUFREQ="$SYS/devices/system/cpu/cpufreq"
UFS="$SYS/class/devfreq/1d84000.ufshc"
GPU="$SYS/class/devfreq/3d00000.gpu"
GPU_PM="$SYS/devices/platform/soc@0/3d00000.gpu/power/control"

die() { echo "error: $*" >&2; exit 1; }
need_root() { [ "$(id -u)" = 0 ] || [ -n "${DITING_SYS:-}" ] || die "run with sudo"; }
rd() { cat "$1" 2>/dev/null || echo "?"; }
mhz() { case "$1" in ''|*[!0-9]*) echo "$1" ;; *) echo "$(( $1 / 1000000 )) MHz" ;; esac; }
lowest() { tr ' ' '\n' < "$1" | grep . | sort -n | head -1; }
highest() { tr ' ' '\n' < "$1" | grep . | sort -n | tail -1; }

# write VALUE to FILE, report failures without stopping
put() {
	local file="$1" val="$2"
	if [ ! -e "$file" ]; then
		echo "  skip: $file not present"
		return 0
	fi
	if ! { echo "$val" > "$file"; } 2>/dev/null; then
		echo "  failed: $val > $file"
	fi
}

status() {
	echo "CPU:"
	for p in "$CPUFREQ"/policy*; do
		[ -d "$p" ] || continue
		echo "  $(basename "$p") (cpus $(rd "$p/related_cpus")): $(rd "$p/scaling_governor")," \
		     "now $(( $(rd "$p/scaling_cur_freq") / 1000 )) MHz," \
		     "range $(( $(rd "$p/scaling_min_freq") / 1000 ))-$(( $(rd "$p/scaling_max_freq") / 1000 )) MHz"
	done
	echo "Storage (UFS): $(rd "$UFS/governor"), min $(mhz "$(rd "$UFS/min_freq")"), now $(mhz "$(rd "$UFS/cur_freq")")"
	echo "GPU: $(rd "$GPU/governor"), min $(mhz "$(rd "$GPU/min_freq")"), now $(mhz "$(rd "$GPU/cur_freq")"), power $(rd "$GPU_PM") (auto = off when idle)"
	if [ -f "$CONF" ]; then
		echo "Saved settings ($CONF), applied at boot by diting-governors.service:"
		sed 's/^/  /' "$CONF"
	else
		echo "No saved settings: kernel defaults at boot."
	fi
}

# apply the saved file; used at boot by the service
apply() {
	[ -f "$CONF" ] || { echo "no $CONF, nothing to apply"; return 0; }
	# the GPU driver is a module and appears a few seconds into boot
	for _ in $(seq 60); do
		[ -e "$GPU_PM" ] && [ -d "$GPU" ] && [ -d "$UFS" ] && break
		sleep 1
	done
	local key val
	while IFS='=' read -r key val; do
		case "$key" in
		CPU_policy*)	put "$CPUFREQ/${key#CPU_}/scaling_governor" "$val" ;;
		UFS_GOVERNOR)	put "$UFS/governor" "$val" ;;
		UFS_MIN_FREQ)	put "$UFS/min_freq" "$val" ;;
		GPU_GOVERNOR)	put "$GPU/governor" "$val" ;;
		GPU_MIN_FREQ)	put "$GPU/min_freq" "$val" ;;
		GPU_POWER)	put "$GPU_PM" "$val" ;;
		''|'#'*)	;;
		*)		echo "  unknown setting: $key" ;;
		esac
	done < "$CONF"
}

install_service() {
	mkdir -p "$(dirname "$BIN")" "$(dirname "$UNIT")"
	cp "$0" "$BIN"
	chmod 755 "$BIN"
	cat > "$UNIT" <<EOF
[Unit]
Description=Diting CPU/storage/GPU governor settings ($CONF)
After=systemd-modules-load.service

[Service]
Type=oneshot
ExecStart=$BIN apply

[Install]
WantedBy=multi-user.target
EOF
	if [ -z "${DITING_SYS:-}" ]; then
		systemctl daemon-reload
		systemctl enable diting-governors.service >/dev/null 2>&1
	fi
}

save_and_apply() {
	install_service
	apply
	echo
	status
}

performance() {
	need_root
	{
		echo "# written by diting-governors.sh performance"
		for p in "$CPUFREQ"/policy*; do
			[ -d "$p" ] && echo "CPU_$(basename "$p")=performance"
		done
		[ -f "$UFS/available_frequencies" ] && echo "UFS_MIN_FREQ=$(highest "$UFS/available_frequencies")"
		[ -f "$GPU/available_frequencies" ] && echo "GPU_MIN_FREQ=$(highest "$GPU/available_frequencies")"
		echo "GPU_POWER=on"
	} > "$CONF"
	save_and_apply
}

# ask NAME, offering the words in OPTIONS, default CURRENT; prints the answer
ask() {
	local name="$1" options="$2" current="$3" ans
	while :; do
		read -r -p "  $name [$options] (Enter = $current): " ans <&3 || ans=""
		ans="${ans:-$current}"
		case " $options " in
		*" $ans "*) echo "$ans"; return ;;
		esac
		echo "  '$ans' is not one of: $options" >&2
	done
}

# frequency menu from an available_frequencies file; prints Hz
ask_freq() {
	local name="$1" file="$2" current="$3" list mhzlist f ans
	list="$(tr ' ' '\n' < "$file" | grep . | sort -n | tr '\n' ' ')"
	mhzlist=""
	for f in $list; do mhzlist="$mhzlist $(( f / 1000000 ))"; done
	ans="$(ask "$name in MHz" "${mhzlist# }" "$(( current / 1000000 ))")"
	for f in $list; do
		[ "$(( f / 1000000 ))" = "$ans" ] && { echo "$f"; return; }
	done
}

manual() {
	need_root
	local tmp p
	exec 3< "$TTY"		# answers come from the terminal even when piped
	tmp="$(mktemp)"
	echo "# written by diting-governors.sh manual" > "$tmp"
	echo "CPU governor per cluster (performance = always full clock, schedutil = default):"
	for p in "$CPUFREQ"/policy*; do
		[ -d "$p" ] || continue
		echo " $(basename "$p"), cpus $(rd "$p/related_cpus"), up to $(( $(rd "$p/cpuinfo_max_freq") / 1000 )) MHz"
		echo "CPU_$(basename "$p")=$(ask governor "$(rd "$p/scaling_available_governors")" "$(rd "$p/scaling_governor")")" >> "$tmp"
	done
	if [ -d "$UFS" ]; then
		echo "Storage (UFS) clock (simple_ondemand = default; a higher minimum keeps it fast):"
		echo "UFS_GOVERNOR=$(ask governor "$(rd "$UFS/available_governors")" "$(rd "$UFS/governor")")" >> "$tmp"
		echo "UFS_MIN_FREQ=$(ask_freq "minimum" "$UFS/available_frequencies" "$(rd "$UFS/min_freq")")" >> "$tmp"
	fi
	if [ -d "$GPU" ]; then
		echo "GPU clock (a higher minimum keeps it fast):"
		echo "GPU_GOVERNOR=$(ask governor "$(rd "$GPU/available_governors")" "$(rd "$GPU/governor")")" >> "$tmp"
		echo "GPU_MIN_FREQ=$(ask_freq "minimum" "$GPU/available_frequencies" "$(rd "$GPU/min_freq")")" >> "$tmp"
	fi
	if [ -e "$GPU_PM" ]; then
		echo "GPU power (auto = default, powers off after 1 s idle; on = always powered):"
		echo "GPU_POWER=$(ask power "auto on" "$(rd "$GPU_PM")")" >> "$tmp"
	fi
	echo
	echo "New settings:"
	sed '1d; s/^/  /' "$tmp"
	read -r -p "Save and apply? [y/N] " ok <&3 || ok=""
	case "$ok" in
	y|Y|yes) mv "$tmp" "$CONF"; chmod 644 "$CONF"; save_and_apply ;;
	*) rm -f "$tmp"; echo "Nothing changed." ;;
	esac
}

default() {
	need_root
	if [ -z "${DITING_SYS:-}" ]; then
		systemctl disable diting-governors.service >/dev/null 2>&1 || true
	fi
	rm -f "$CONF" "$UNIT" "$BIN"
	[ -z "${DITING_SYS:-}" ] && systemctl daemon-reload
	for p in "$CPUFREQ"/policy*; do
		[ -d "$p" ] && put "$p/scaling_governor" schedutil
	done
	if [ -d "$UFS" ]; then
		put "$UFS/governor" simple_ondemand
		put "$UFS/min_freq" "$(lowest "$UFS/available_frequencies")"
	fi
	if [ -d "$GPU" ]; then
		put "$GPU/governor" simple_ondemand
		put "$GPU/min_freq" "$(lowest "$GPU/available_frequencies")"
	fi
	put "$GPU_PM" auto
	echo "Back to the defaults; nothing is applied at boot any more."
	echo
	status
}

case "${1:-}" in
performance)	performance ;;
manual)		manual ;;
default|remove)	default ;;
status)		status ;;
apply)		need_root; apply ;;
*)		sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
