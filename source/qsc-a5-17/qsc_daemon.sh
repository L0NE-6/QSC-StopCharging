#!/system/bin/sh
# QSC 定量停充 - 安卓14-17 适配守护脚本
# 原版逻辑保留，替换为 toybox 兼容的解析方式，并在开机后周期性重新扫描 sysfs 开关。
# 配置每 3 秒重新读取一次，修改 config.conf 即时生效，无需重启。

MODDIR=${0%/*}
MCA_IF="/sys/class/xm_power/charger/charge_interface/input_suspend"
MCA_EN_IF="/sys/class/xm_power/charger/charge_interface/charge_enable"
PIDFILE="$MODDIR/qsc.pid"
LOG="$MODDIR/log.log"
NOW_C="$MODDIR/now_c"
POWER_SWITCH="$MODDIR/power_switch"
RESUME_STAMP="$MODDIR/resume_stamp"
# 隐藏充电标识的模拟状态（dumpsys battery unplug）；部分机型在该状态下会冻结 dumpsys 电量
ICON_SIM=0
ICON_LEVEL_LAST=""
# ---------------- Android 5-11 兼容：busybox 兜底 ----------------
BUSYBOX=""
for p in /data/adb/magisk/busybox /data/adb/ksu/bin/busybox /system/xbin/busybox /system/bin/busybox /sbin/busybox; do
	[ -x "$p" ] && { BUSYBOX="$p"; break; }
done
if [ -n "$BUSYBOX" ]; then
	BB_BIN="$MODDIR/.bbin"
	mkdir -p "$BB_BIN" 2>/dev/null
	for a in awk sed grep wc head tr date tail find printf; do
		if ! command -v "$a" >/dev/null 2>&1; then
			rm -f "$BB_BIN/$a" 2>/dev/null
			ln -s "$BUSYBOX" "$BB_BIN/$a" 2>/dev/null
		fi
	done
	PATH="$BB_BIN:$PATH"
fi

# ---------------- 单实例保护 ----------------
if [ -f "$PIDFILE" ]; then
	old_pid="$(cat "$PIDFILE" 2>/dev/null)"
	if [ -n "$old_pid" ] && [ "$old_pid" != "$$" ] && kill -0 "$old_pid" 2>/dev/null; then
		if [ -r "/proc/$old_pid/cmdline" ] && tr '\0' ' ' < "/proc/$old_pid/cmdline" 2>/dev/null | grep -q "qsc_daemon"; then
			exit 0
		fi
	fi
fi
echo "$$" > "$PIDFILE"
trap 'rm -f "$PIDFILE"' EXIT
trap 'rm -f "$PIDFILE"; exit 0' TERM INT HUP

# ---------------- 配置读取 ----------------
conf_get() {
	v="$(sed -n "s/^[[:space:]]*$1=//p" "$MODDIR/config.conf" 2>/dev/null | head -n 1 | sed 's/[^0-9].*//')"
	case "$v" in
		''|*[!0-9]*) return 1 ;;
	esac
	printf '%s' "$v"
}

conf_get_or() {
	conf_get "$1" || printf '%s' "$2"
}

load_config() {
	POWER_STOP="$(conf_get_or power_stop 100)"
	POWER_START="$(conf_get_or power_start 95)"
	POWER_STOP_TIME="$(conf_get_or power_stop_time 3)"
	CHARGE_FULL="$(conf_get_or charge_full 0)"
	POWER_RESET="$(conf_get_or power_reset 0)"
	LOG_ENABLED="$(conf_get_or log_enabled 1)"
	case "$LOG_ENABLED" in
		0|1) ;;
		*) LOG_ENABLED=1 ;;
	esac
	LOG_MAX_LINES="$(conf_get_or log_max_lines 300)"
	case "$LOG_MAX_LINES" in
		''|*[!0-9]*) LOG_MAX_LINES=300 ;;
	esac
	[ "$LOG_MAX_LINES" -lt 100 ] && LOG_MAX_LINES=100
	# 防抖：两次「恢复→再停充」之间的最小间隔秒数（默认 60）。0 = 关闭防抖。
	MIN_CYCLE="$(conf_get_or min_cycle 60)"
	case "$MIN_CYCLE" in ''|*[!0-9]*) MIN_CYCLE=60 ;; esac
}

log_line() {
	[ "$LOG_ENABLED" = "0" ] && return
	echo "$(date +%F_%T) $*" >> "$LOG"
}

CONFIG_SIG=""

update_config_log() {
	new_sig="$POWER_STOP|$POWER_START|$POWER_STOP_TIME|$CHARGE_FULL|$POWER_RESET"
	[ "$new_sig" = "$CONFIG_SIG" ] && return
	if [ -n "$CONFIG_SIG" ]; then
		log_line "配置已更新: 停止电量=$POWER_STOP 恢复电量=$POWER_START 延时=$POWER_STOP_TIME charge_full=$CHARGE_FULL power_reset=$POWER_RESET"
	fi
	CONFIG_SIG="$new_sig"
}

rotate_log() {
	[ "$LOG_ENABLED" = "0" ] && return
	[ -f "$LOG" ] || return
	lines="$(wc -l < "$LOG" 2>/dev/null)"
	case "$lines" in
		''|*[!0-9]*) return ;;
	esac
	max="$LOG_MAX_LINES"
	case "$max" in
		''|*[!0-9]*) max=300 ;;
	esac
	[ "$max" -lt 100 ] && max=100
	if [ "$lines" -gt "$max" ]; then
		keep=$((max * 2 / 3))
		[ "$keep" -lt 50 ] && keep=50
		delete=$((lines - keep))
		[ "$delete" -gt 0 ] && sed -i "1,${delete}d" "$LOG" 2>/dev/null
	fi
}

set_state() {
	cur="$(sed -n 's/^description=\[\([^]]*\)\].*/\1/p' "$MODDIR/module.prop" 2>/dev/null | head -n 1)"
	[ "$cur" = "$1" ] && return
	sed -i "s|^description=\[[^]]*\]|description=[$1]|" "$MODDIR/module.prop" 2>/dev/null
	chmod 0644 "$MODDIR/module.prop" 2>/dev/null
}

# ---------------- 电池状态读取 ----------------
read_battery() {
	BAT_LEVEL=""
	BAT_STATUS=""
	BAT_POWERED=""
	BAT_CHARGING=0

	sys_level=""
	if [ -r /sys/class/power_supply/battery/capacity ]; then
		sys_level="$(cat /sys/class/power_supply/battery/capacity 2>/dev/null | tr -d '\r\n')"
		case "$sys_level" in ''|*[!0-9]*) sys_level="" ;; esac
	fi

	dbat="$(dumpsys battery 2>/dev/null)"
	BAT_LEVEL="$(printf '%s\n' "$dbat" | sed -n 's/^[[:space:]]*level: *\([0-9][0-9]*\).*/\1/p' | head -n 1)"
	BAT_STATUS="$(printf '%s\n' "$dbat" | sed -n 's/^[[:space:]]*status: *\([0-9][0-9]*\).*/\1/p' | head -n 1)"
	case "$dbat" in
		*"AC powered: true"*|*"USB powered: true"*|*"Wireless powered: true"*|*"Dock powered: true"*)
			BAT_POWERED=1 ;;
	esac

	# 隐藏充电标识期间（dumpsys battery unplug）部分机型会冻结 dumpsys 电量，
	# 此时优先 sysfs 真实电量；dumpsys 异常时同样回退 sysfs。
	if [ "$ICON_SIM" = "1" ] && [ -n "$sys_level" ]; then
		BAT_LEVEL="$sys_level"
	elif [ -z "$BAT_LEVEL" ] && [ -n "$sys_level" ]; then
		BAT_LEVEL="$sys_level"
	fi

	if [ -z "$BAT_STATUS" ] && [ -r /sys/class/power_supply/battery/status ]; then
		BAT_STATUS="$(cat /sys/class/power_supply/battery/status 2>/dev/null)"
	fi
	if [ -z "$BAT_POWERED" ]; then
		for on in /sys/class/power_supply/*/online; do
			[ -r "$on" ] || continue
			if [ "$(cat "$on" 2>/dev/null)" = "1" ]; then
				BAT_POWERED=1
				break
			fi
		done
	fi

	case "$BAT_STATUS" in
		2|5|Charging|Full)
			BAT_CHARGING=1 ;;
		'')
			[ "$BAT_POWERED" = "1" ] && BAT_CHARGING=1 ;;
	esac
}

# 隐藏充电标识期间，把 sysfs 真实电量同步给系统显示（unplug 后部分机型显示会冻结）
sync_icon_level() {
	[ "$ICON_SIM" = "1" ] || return
	[ -n "$BAT_LEVEL" ] || return
	[ "$BAT_LEVEL" = "$ICON_LEVEL_LAST" ] && return
	if dumpsys battery set level "$BAT_LEVEL" >/dev/null 2>&1; then
		ICON_LEVEL_LAST="$BAT_LEVEL"
	fi
}

# ---------------- 充电开关节点管理 ----------------
SEEN=""
SWITCH_LIST=""

append_entry() {
	# $1=路径 $2=start值 $3=stop值
	[ -n "$1" ] || return
	case " $SEEN " in
		*" $1 "*) return ;;
	esac
	[ -e "$1" ] || return
	SEEN="$SEEN $1"
	SWITCH_LIST="$SWITCH_LIST $1,start=$2,stop=$3"
}

build_switch_list() {
	SEEN=""
	SWITCH_LIST=""

	# 旧版 list_switch 兼容：用户/原模块扫描出的自定义节点优先
	if [ -f "$MODDIR/list_switch" ]; then
		while IFS= read -r line; do
			case "$line" in
				*,start=*,stop=*)
					p="$(printf '%s\n' "$line" | sed -n 's/,start=.*//p')"
					s="$(printf '%s\n' "$line" | sed -n 's/.*,start=//;s/,stop=.*//p')"
					t="$(printf '%s\n' "$line" | sed -n 's/.*,stop=//p')"
					append_entry "$p" "$s" "$t"
					;;
			esac
		done < "$MODDIR/list_switch"
	fi

	# 内置常见节点（原版列表 + 安卓14-17 机型常见新增位置）
	append_entry /sys/class/power_supply/battery/batt_slate_mode 0 1
	append_entry /sys/class/power_supply/battery/store_mode 0 1
	append_entry /sys/class/power_supply/battery/input_suspend 0 1
	append_entry /sys/class/power_supply/battery/charging_enabled 1 0
	append_entry /sys/class/power_supply/battery/charging_enable 1 0
	append_entry /sys/class/power_supply/battery/charge_enable 1 0
	append_entry /sys/class/power_supply/battery/charge_disable 0 1
	append_entry /sys/class/power_supply/usb/input_suspend 0 1
	append_entry /sys/class/power_supply/idt/pin_enabled 1 0
	append_entry /sys/class/qcom-battery/input_suspend 0 1
	# 一加 / OPlus ColorOS：mmi_charging_enable 1=允许充电，0=停止充电
	append_entry /sys/class/oplus_chg/battery/mmi_charging_enable 1 0
	append_entry /sys/devices/virtual/oplus_chg/battery/mmi_charging_enable 1 0
	append_entry /sys/class/power_supply/battery/charge_behaviour auto inhibit-charge
	# charge_control_limit 的 ABI 语义是「最大充电电流」，不是停充开关；
	# 部分机型写 0 成功但恢复写 max 失败（issue #4），因此不再自动写入，仅由 probe.sh 诊断展示。
	append_entry /sys/kernel/debug/google_charger/chg_suspend 0 1
	append_entry /sys/kernel/debug/google_charger/chg_mode 1 0
	append_entry /proc/driver/charger_limit_enable 0 1
	append_entry /proc/driver/charger_limit 100 1
	append_entry /proc/mtk_battery_cmd/current_cmd 0_0 0_1
	append_entry /proc/mtk_battery_cmd/en_power_path 1 0
	append_entry /proc/mtk_charger/en_power_path 1 0
	# 华硕 ROG / ASUS：asuslib 充电挂起与限流开关
	append_entry /sys/class/asuslib/charging_suspend_en 0 1
	append_entry /sys/class/asuslib/charger_limit_en 0 1
	append_entry /sys/class/asuslib/bypass_stop_charging 0 1
	append_entry /sys/class/asuslib/smartchg_stop_charging 0 1
	# 华为 / 荣耀：hw_power 充电使能
	append_entry /sys/class/hw_power/charger/charge_data/enable_charger 1 0
	# 其它厂商 / 新机型常见开关节点
	append_entry /sys/class/cms_class/disable_charge 0 1
	append_entry /sys/class/power_supply/ac/device/power_supply/usb/power_switch 1 0
	append_entry /sys/class/power_supply/battery/ChargerEnable 1 0
	append_entry /sys/class/power_supply/battery/charge_enabled 1 0
	append_entry /sys/class/power_supply/battery/charge_control_enabled 1 0
	append_entry /sys/class/power_supply/battery/charge_charger_state 1 0
	append_entry /sys/class/power_supply/battery/connect_disable 0 1
	append_entry /sys/class/power_supply/battery/device/Charging_Enable 1 0

	# 通用扫描：只匹配充电控制相关且可安全 0/1 写入的文件
	for f in /sys/class/power_supply/*/* /sys/class/power_supply/*/*/* /sys/class/qcom-battery/*; do
		[ -f "$f" ] || continue
		n="${f##*/}"
		# 小米14等机型：handle_stop_charging 是内核处理节点，重复写入会引发反复充停
		[ "$n" = "handle_stop_charging" ] && continue
		# charge_control_limit 不作为充电开关写入（见上）
		[ "$n" = "charge_control_limit" ] && continue
		case "$n" in
			*charge_behaviour*)
				append_entry "$f" auto inhibit-charge ;;
			*input_suspend*|*charge*disable*|*disable*charge*|*connect_disable*|*stop_charge*|*stop_charging*|*charging_suspend*|*slate_mode*|*store_mode*)
				append_entry "$f" 0 1 ;;
			*charging_enabled*|*charging_enable*|*enable_charge*|*enable_charging*|*charge_enabled*|*ChargerEnable*|*Charging_Enable*|*charge_charger_state*|*charge_control_enabled*)
				append_entry "$f" 1 0 ;;
		esac
	done

	# 写出本次实际发现，供 probe.sh / 用户查看
	: > "$MODDIR/qsc_nodes.log"
	for e in $SWITCH_LIST; do
		echo "${e%%,*}" >> "$MODDIR/qsc_nodes.log"
	done
}

set_switch_value() {
	# $1=entry $2=start|stop
	ent="$1"
	side="$2"
	path="${ent%%,*}"
	rest="${ent#*,}"
	case "$side" in
		start)
			val="${rest#start=}"
			val="${val%%,stop=*}"
			;;
		*)
			val="${rest#*,stop=}"
			;;
	esac
	val="$(printf '%s' "$val" | tr '_' ' ')"
	[ -e "$path" ] || return 1
	cur="$(cat "$path" 2>/dev/null | tr -d '\r\n')"
	[ "$cur" = "$val" ] && return 2
	case "$cur" in
		*"[$val]"*) return 2 ;;
	esac
	chmod 0644 "$path" 2>/dev/null
	printf '%s\n' "$val" > "$path" 2>/dev/null || return 1
	return 0
}

apply_side() {
	side="$1"
	ok=""
	fails=""
	for ent in $SWITCH_LIST; do
		set_switch_value "$ent" "$side"
		rc=$?
		if [ "$rc" = "0" ]; then
			ok="$ok ${ent%%,*}"
		elif [ "$rc" != "2" ]; then
			fails="$fails ${ent%%,*}"
		fi
	done
	if [ -n "$fails" ]; then
		if [ ! -f "$MODDIR/.fail_warn" ]; then
			log_line "以下充电开关节点写入失败（可能被SELinux或权限拦截）:$fails"
			touch "$MODDIR/.fail_warn"
		fi
	else
		rm -f "$MODDIR/.fail_warn"
	fi
	printf '%s' "$ok"
	if [ -n "$ok" ]; then
		return 0
	fi
	if [ -n "$fails" ]; then
		return 1
	fi
	return 2
}

hide_icon_enabled() {
	case "$(conf_get hide_charging_icon)" in
		1) return 0 ;;
		0) return 1 ;;
	esac
	case " $SWITCH_LIST " in
		*"/charger.0/stop_charge,start="*) return 0 ;;
	esac
	return 1
}

qsc_power_stop() {
	ok="$(apply_side stop)"
	rc=$?
	if [ -e "$MCA_EN_IF" ]; then
		mca_en_cur="$(cat "$MCA_EN_IF" 2>/dev/null | tr -d '\r')"
		case "$mca_en_cur" in
			*"qsc 0"*) ;;
			*)
				if printf 'qsc all 0\n' > "$MCA_EN_IF" 2>/dev/null; then
					ok="$ok $MCA_EN_IF"
					rc=0
				fi ;;
		esac
	fi
	if [ -e "$MCA_IF" ]; then
		mca_cur="$(cat "$MCA_IF" 2>/dev/null | tr -d '\r')"
		case "$mca_cur" in
			*"micharge 1"*) ;;
			*)
				if printf 'micharge all 1\n' > "$MCA_IF" 2>/dev/null; then
					ok="$ok $MCA_IF"
					rc=0
				fi ;;
		esac
	fi
	if hide_icon_enabled; then
		if dumpsys battery unplug >/dev/null 2>&1; then
			ICON_SIM=1
			ICON_LEVEL_LAST=""
		fi
	fi
	if [ "$rc" = "0" ]; then
		NODE_WARN=0
		log_line "写入停止充电开关:$ok"
		return 0
	fi
	if [ "$rc" = "1" ]; then
		return 1
	fi
	if [ -z "$SWITCH_LIST" ] && [ ! -e "$MCA_IF" ] && [ ! -e "$MCA_EN_IF" ] && [ "$NODE_WARN" = "0" ]; then
		NODE_WARN=1
		log_line "未找到可用的充电开关节点，请运行 probe.sh 检查设备节点后反馈"
	fi
	return 2
}

qsc_power_start() {
	ok="$(apply_side start)"
	rc=$?
	if [ -e "$MCA_EN_IF" ]; then
		mca_en_cur="$(cat "$MCA_EN_IF" 2>/dev/null | tr -d '\r')"
		case "$mca_en_cur" in
			*"qsc 1"*) ;;
			*)
				if printf 'qsc all 1\n' > "$MCA_EN_IF" 2>/dev/null; then
					ok="$ok $MCA_EN_IF"
					rc=0
				fi ;;
		esac
	fi
	if [ -e "$MCA_IF" ]; then
		mca_cur="$(cat "$MCA_IF" 2>/dev/null | tr -d '\r')"
		case "$mca_cur" in
			*"micharge 0"*) ;;
			*)
				if printf 'micharge all 0\n' > "$MCA_IF" 2>/dev/null; then
					ok="$ok $MCA_IF"
					rc=0
				fi ;;
		esac
	fi
	dumpsys battery reset >/dev/null 2>&1
	ICON_SIM=0
	ICON_LEVEL_LAST=""
	if [ "$rc" = "0" ]; then
		NODE_WARN=0
		log_line "写入恢复充电开关:$ok"
		return 0
	fi
	return $rc
}

do_power_reset() {
	sleep 2
	qsc_power_stop
	sleep 1
	qsc_power_start
}

# ---------------- 初始化 ----------------
dumpsys battery reset >/dev/null 2>&1
ICON_SIM=0
ICON_LEVEL_LAST=""
rm -f "$NOW_C"
load_config
update_config_log
log_line "启动: 停止电量=$POWER_STOP 恢复电量=$POWER_START 延时=$POWER_STOP_TIME charge_full=$CHARGE_FULL power_reset=$POWER_RESET min_cycle=$MIN_CYCLE"
# 阈值差过小会让停充/恢复在几秒内反复触发（issue #7），启动时就明确告警
if [ "$POWER_STOP" -gt "$POWER_START" ] && [ "$((POWER_STOP - POWER_START))" -lt 5 ]; then
	log_line "⚠️ 配置告警：停止电量($POWER_STOP) 与恢复电量($POWER_START) 间隔不足 5，容易反复停充，建议拉开到 5~10"
fi
build_switch_list
[ -n "$SWITCH_LIST" ] || log_line "开机扫描未发现充电开关节点，将持续重新扫描"

LOOP=0
NODE_WARN=0

# ---------------- 主循环 ----------------
while true; do
	LOOP="$((LOOP + 1))"
	load_config
	update_config_log
	read_battery
	sync_icon_level

	if [ -z "$BAT_LEVEL" ]; then
		sleep 3
		continue
	fi

	# 每 20 轮（约 60 秒）重新扫描一次，兼容开机后延迟出现的节点
	if [ "$((LOOP % 20))" = "1" ]; then
		build_switch_list
	fi

	off_qsc=0
	if [ -f "$MODDIR/off_qsc" ] || [ -f "$MODDIR/disable" ]; then
		off_qsc=1
		POWER_STOP_NOW=110
		POWER_START_NOW=105
		if [ ! -f "$MODDIR/off_d" ]; then
			set_state "模块已关闭"
			touch "$MODDIR/off_d"
			log_line "检测到关闭开关，模块暂停（删除 off_qsc 或再点一次模块执行按钮恢复）"
			rm -f "$NOW_C" "$MODDIR/power_on" "$MODDIR/power_off"
		fi
	else
		POWER_STOP_NOW="$POWER_STOP"
		POWER_START_NOW="$POWER_START"
		if [ -f "$MODDIR/off_d" ]; then
			rm -f "$MODDIR/off_d"
			log_line "模块已重新开启"
		fi
	fi

	switch_stop_mode=0
	full_log=0
	reset_log=0
	cycle_blocked=0
	if [ "$MIN_CYCLE" -gt 0 ] && [ -f "$RESUME_STAMP" ]; then
		last_resume="$(cat "$RESUME_STAMP" 2>/dev/null | tr -dc '0-9')"
		now_ts="$(date +%s)"
		if [ -n "$last_resume" ] && [ "$now_ts" -ge "$last_resume" ] \
		   && [ "$((now_ts - last_resume))" -lt "$MIN_CYCLE" ]; then
			cycle_blocked=1
		fi
	fi

	if [ "$BAT_CHARGING" = "1" ]; then
		rotate_log

		# 电量停止
		if [ "$POWER_STOP_NOW" -gt "$POWER_START_NOW" ] && [ "$BAT_LEVEL" -ge "$POWER_STOP_NOW" ]; then
			if [ "$CHARGE_FULL" = "1" ]; then
				if [ "$BAT_LEVEL" = "100" ] && [ "$POWER_STOP_NOW" = "100" ]; then
					if [ "$BAT_STATUS" = "5" ]; then
						rm -f "$NOW_C"
						log_line "电量$BAT_LEVEL 触发充满再停功能 当前已充满"
					else
						full_log=1
						now_current="$(cat /sys/class/power_supply/battery/current_now 2>/dev/null)"
						if [ -z "$now_current" ]; then
							now_current="$(cat /sys/class/power_supply/battery/current_avg 2>/dev/null)"
						fi
						if [ -n "$now_current" ]; then
							now_current="$(printf '%s' "$now_current" | sed -n 's/-//g;p')"
							case "$now_current" in
								''|*[!0-9]*) ;;
								*)
									if [ "$now_current" -lt 100000 ]; then
										echo "$now_current" >> "$NOW_C"
									else
										rm -f "$NOW_C"
									fi
									now_current_n=0
									if [ -f "$NOW_C" ]; then
										now_current_n="$(wc -l < "$NOW_C" 2>/dev/null)"
									fi
									case "$now_current_n" in
										''|*[!0-9]*) now_current_n=0 ;;
									esac
									if [ "$now_current_n" -ge 3 ]; then
										full_log=0
										rm -f "$NOW_C"
										log_line "电量$BAT_LEVEL 触发充满再停功能 当前电流$now_current"
									fi
									;;
							esac
						fi
					fi
				else
					full_log=0
				fi
			fi
			if [ "$full_log" = "0" ]; then
				switch_stop_mode=1
			fi
		fi

		# 执行停止充电（带防抖：距上次恢复不足 MIN_CYCLE 秒则跳过，避免反复停充伤电池）
		if [ "$switch_stop_mode" = "1" ] && [ "$cycle_blocked" = "1" ]; then
			log_line "电量$BAT_LEVEL 距上次恢复不足 ${MIN_CYCLE} 秒，跳过本次停充（防抖）"
			switch_stop_mode=0
		fi
		if [ "$switch_stop_mode" = "1" ]; then
			if [ "$CHARGE_FULL" != "1" ] && [ ! -f "$POWER_SWITCH" ]; then
				if [ "$POWER_STOP_TIME" -gt "0" ]; then
					log_line "电量$BAT_LEVEL 延时功能 继续充电$POWER_STOP_TIME秒 倒计时中"
					sleep "$POWER_STOP_TIME"
				fi
			fi
			sleep 3
			qsc_power_stop
			rc=$?
			touch "$POWER_SWITCH"
			if [ "$rc" = "0" ]; then
				log_line "电量$BAT_LEVEL 停止充电（阈值 停${POWER_STOP_NOW}/恢复${POWER_START_NOW}）"
			fi
		else
			reset_log=1
		fi

		if [ ! -f "$MODDIR/power_on" ] && [ "$off_qsc" != "1" ]; then
			set_state "充电中"
			rm -f "$MODDIR/power_off"
			touch "$MODDIR/power_on"
			if [ "$POWER_RESET" = "1" ] && [ "$reset_log" = "1" ]; then
				do_power_reset
				log_line "电量$BAT_LEVEL 触发自动拔插功能"
			fi
		fi
	else
		if [ ! -f "$MODDIR/power_off" ] && [ "$off_qsc" != "1" ]; then
			set_state "未充电"
			rm -f "$NOW_C"
			rm -f "$MODDIR/power_on"
			touch "$MODDIR/power_off"
		fi
	fi

	# 恢复充电
	if [ -f "$POWER_SWITCH" ]; then
		if [ "$BAT_LEVEL" -le "$POWER_START_NOW" ]; then
			sleep 3
			qsc_power_start
			rc=$?
			rm -f "$POWER_SWITCH"
			# 防抖：记录本次恢复时刻，避免阈值过近导致秒级反复停充（issue #7）
			date +%s > "$RESUME_STAMP" 2>/dev/null || true
			if [ "$rc" = "0" ]; then
				log_line "电量$BAT_LEVEL 恢复充电（阈值 停${POWER_STOP_NOW}/恢复${POWER_START_NOW}）"
			fi
		fi
	fi

	# 靠近阈值时缩短轮询间隔：息屏充电也不容易冲过停充阈值
	if [ "$BAT_CHARGING" = "1" ] && [ "$POWER_STOP_NOW" -gt "$POWER_START_NOW" ] \
	   && [ "$BAT_LEVEL" -ge "$((POWER_STOP_NOW - 2))" ]; then
		sleep 1
	elif [ -f "$POWER_SWITCH" ] && [ "$BAT_LEVEL" -le "$((POWER_START_NOW + 1))" ]; then
		sleep 1
	else
		sleep 3
	fi
done
#version=2026100404
# ##
