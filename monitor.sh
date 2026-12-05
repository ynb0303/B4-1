#!/usr/bin/env bash
set -eu
export LC_ALL=C
umask 007

# cron에서도 같은 경로와 앱 이름을 사용한다.
log_dir=${AGENT_LOG_DIR:-/var/log/agent-app}
app_file=${AGENT_APP_FILE:-agent_app.py}
port=15034
log_file="$log_dir/monitor.log"
max_bytes=$((10 * 1024 * 1024))

# 실행 인자에서 앱 파일 이름이 정확히 일치하는 프로세스를 찾는다.
if ! pid=$(ps -eo pid=,args= | awk -v app="$app_file" '
    {
        executable = $2
        sub(/^.*\//, "", executable)
        if (executable == app) { print $1; exit }
    }
    $2 ~ /(^|\/)python([0-9.]+)?$/ {
        for (i = 3; i <= NF; i++) {
            file = $i
            sub(/^.*\//, "", file)
            if (file == app) { print $1; exit }
        }
    }
') || [[ -z "$pid" ]]; then
    printf '[ERROR] 앱 프로세스를 찾을 수 없습니다 (%s).\n' "$app_file" >&2
    exit 1
fi
printf '[OK] 프로세스 %s (PID %s)\n' "$app_file" "$pid"

if ! listeners=$(ss -H -ltn "sport = :$port") || [[ -z "$listeners" ]]; then
    printf '[ERROR] TCP %s LISTEN을 확인할 수 없습니다.\n' "$port" >&2
    exit 1
fi
printf '[OK] TCP %s LISTEN\n' "$port"

if (( EUID == 0 )); then
    firewall=$(ufw status 2>/dev/null) || firewall=''
else
    firewall=$(sudo -n /usr/sbin/ufw status 2>/dev/null) || firewall=''
fi
case "$firewall" in
    'Status: active'*) printf '[OK] UFW 활성\n' ;;
    'Status: inactive'*) printf '[WARNING] UFW 비활성\n' ;;
    *) printf '[WARNING] UFW 상태를 확인할 수 없습니다.\n' ;;
esac

# /proc/stat 누적값의 1초 차이를 사용한다. guest 값은 user에 이미 포함된다.
read -r _ user nice system idle wait irq softirq steal _ < /proc/stat
total_before=$((user + nice + system + idle + wait + irq + softirq + steal))
idle_before=$((idle + wait))
sleep 1
read -r _ user nice system idle wait irq softirq steal _ < /proc/stat
total_delta=$((user + nice + system + idle + wait + irq + softirq + steal - total_before))
busy_delta=$((total_delta - (idle + wait - idle_before)))
cpu=$(awk -v busy="$busy_delta" -v total="$total_delta" 'BEGIN {
    if (total <= 0 || busy < 0 || busy > total) exit 1
    printf "%.1f", busy / total * 100
}')
mem=$(awk '
    $1 == "MemTotal:" { total = $2 }
    $1 == "MemAvailable:" { available = $2; found = 1 }
    END {
        if (!total || !found) exit 1
        printf "%.1f", (total - available) / total * 100
    }
' /proc/meminfo)
disk=$(df -P / | awk 'NR == 2 && $5 ~ /^[0-9]+%$/ { sub(/%$/, "", $5); print $5 }')
[[ -n "$disk" ]] || { printf '[ERROR] 디스크 사용률을 읽을 수 없습니다.\n' >&2; exit 1; }

printf 'CPU: %s%% | MEM: %s%% | DISK_USED: %s%%\n' "$cpu" "$mem" "$disk"
for metric in "CPU $cpu 20" "MEM $mem 10" "DISK_USED $disk 80"; do
    read -r name value limit <<< "$metric"
    if awk -v value="$value" -v limit="$limit" 'BEGIN { exit !(value > limit) }'; then
        printf '[WARNING] %s %s%% > %s%%\n' "$name" "$value" "$limit"
    fi
done

printf -v line '[%s] PID:%s CPU:%s%% MEM:%s%% DISK_USED:%s%%' \
    "$(date '+%F %T')" "$pid" "$cpu" "$mem" "$disk"

# 잠금 안에서 회전과 쓰기를 함께 처리한다. 현재 파일과 백업 9개를 유지한다.
exec 9>>"$log_dir/.monitor.lock"
flock -x 9
if [[ -f "$log_file" ]]; then
    size=$(stat -c %s "$log_file")
    if (( size + ${#line} + 1 > max_bytes )); then
        for ((i = 8; i >= 1; i--)); do
            if [[ -f "$log_file.$i" ]]; then
                mv -f -- "$log_file.$i" "$log_file.$((i + 1))"
            fi
        done
        mv -f -- "$log_file" "$log_file.1"
    fi
fi
printf '%s\n' "$line" >> "$log_file"
printf '[INFO] 기록 완료 %s\n' "$log_file"
