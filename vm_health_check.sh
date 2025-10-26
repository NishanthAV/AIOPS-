#!/usr/bin/env bash
#
# vm_health_check.sh
# Simple health check for Ubuntu VMs:
# - Checks CPU, memory and root filesystem usage.
# - If all metrics are < 60% -> Healthy, otherwise Unhealthy.
# - Supports argument "explain" (or --explain / -e) to print reasons and remediation tips.
#
# Usage:
#   ./vm_health_check.sh [explain|--explain|-e]
#

set -euo pipefail

THRESHOLD=60

print_usage() {
  cat <<EOF
Usage: $0 [explain|--explain|-e]
  explain     Print reasons and remediation tips along with the health status
EOF
}

# Parse args
EXPLAIN=false
if [ "$#" -gt 0 ]; then
  for arg in "$@"; do
    case "$arg" in
      explain|--explain|-e) EXPLAIN=true ;;
      -h|--help) print_usage; exit 0 ;;
      *)
        echo "Unknown argument: $arg"
        print_usage
        exit 2
        ;;
    esac
  done
fi

# CPU usage via /proc/stat (one-second sampling)
get_cpu_usage() {
  # read first line of /proc/stat into array
  read -r cpu a b c d e f g h i j < /proc/stat
  prev_user=$a; prev_nice=$b; prev_system=$c; prev_idle=$d; prev_iowait=$e
  prev_irq=$f; prev_softirq=$g; prev_steal=$h
  prev_idle_total=$((prev_idle + prev_iowait))
  prev_nonidle=$((prev_user + prev_nice + prev_system + prev_irq + prev_softirq + prev_steal))
  prev_total=$((prev_idle_total + prev_nonidle))

  sleep 1

  read -r cpu a b c d e f g h i j < /proc/stat
  user=$a; nice=$b; system=$c; idle=$d; iowait=$e
  irq=$f; softirq=$g; steal=$h
  idle_total=$((idle + iowait))
  nonidle=$((user + nice + system + irq + softirq + steal))
  total=$((idle_total + nonidle))

  delta_total=$((total - prev_total))
  delta_nonidle=$((nonidle - prev_nonidle))

  if [ "$delta_total" -le 0 ]; then
    echo "0.0"
    return
  fi

  cpu_usage=$(awk -v n="$delta_nonidle" -v t="$delta_total" 'BEGIN { printf "%.1f", (n / t) * 100 }')
  echo "$cpu_usage"
}

# Memory usage (uses available to account for caches)
get_mem_usage() {
  # free output: total available
  read -r total available < <(free -b | awk '/^Mem:/ {print $2, $7}')
  if [ -z "$total" ] || [ "$total" -eq 0 ]; then
    echo "0.0"
    return
  fi
  used=$((total - available))
  mem_usage=$(awk -v u="$used" -v t="$total" 'BEGIN { printf "%.1f", (u / t) * 100 }')
  echo "$mem_usage"
}

# Disk usage for root mountpoint
get_disk_usage() {
  # Using df -P ensures POSIX format; parse the 2nd line $5 (percentage)
  percent=$(df -P / 2>/dev/null | awk 'NR==2 {gsub(/%/,"",$5); print $5}')
  if [ -z "$percent" ]; then
    # fallback to 0 if df failed
    echo "0.0"
    return
  fi
  # ensure one decimal place
  disk_usage=$(awk -v p="$percent" 'BEGIN { printf "%.1f", p }')
  echo "$disk_usage"
}

# Main checks
cpu=$(get_cpu_usage)
mem=$(get_mem_usage)
disk=$(get_disk_usage)

# Print basic measurements
printf "CPU usage:    %5s%%\n" "$cpu"
printf "Memory usage: %5s%%\n" "$mem"
printf "Disk usage:   %5s%% (root)\n" "$disk"

# Determine health
unhealthy_reasons=()
# Compare as floats using awk
is_above_threshold() {
  awk -v val="$1" -v th="$THRESHOLD" 'BEGIN { exit (val > th ? 0 : 1) }'
}
if is_above_threshold "$cpu"; then
  unhealthy_reasons+=("CPU usage is high ($cpu% > ${THRESHOLD}%)")
fi
if is_above_threshold "$mem"; then
  unhealthy_reasons+=("Memory usage is high ($mem% > ${THRESHOLD}%)")
fi
if is_above_threshold "$disk"; then
  unhealthy_reasons+=("Disk usage on / is high ($disk% > ${THRESHOLD}%)")
fi

if [ "${#unhealthy_reasons[@]}" -eq 0 ]; then
  echo ""
  echo "HEALTH STATUS: HEALTHY (all metrics are below ${THRESHOLD}%)"
  if [ "$EXPLAIN" = true ]; then
    echo ""
    echo "Explanation:"
    echo "- All monitored metrics (CPU, memory, disk) are below the ${THRESHOLD}% threshold."
    echo "- No immediate action required. Continue monitoring."
  fi
  exit 0
else
  echo ""
  echo "HEALTH STATUS: UNHEALTHY (one or more metrics exceed ${THRESHOLD}%)"
  if [ "$EXPLAIN" = true ]; then
    echo ""
    echo "Reasons:"
    for r in "${unhealthy_reasons[@]}"; do
      echo "- $r"
    done

    echo ""
    echo "Suggested actions (Ubuntu):"
    # CPU suggestions
    if is_above_threshold "$cpu"; then
      cat <<-CPU
	  - Investigate high CPU processes:
	    top -b -o +%CPU | head -n 20
	    ps -eo pid,pcpu,pmem,comm --sort=-pcpu | head -n 10
	  - Consider killing or throttling runaway processes, or resizing the VM.
	CPU
    fi
    # Memory suggestions
    if is_above_threshold "$mem"; then
      cat <<-MEM
	  - Check memory consumers:
	    ps aux --sort=-%mem | head -n 20
	    free -h
	  - Clear caches (non-destructive but temporary):
	    sudo sync; sudo sh -c 'echo 3 > /proc/sys/vm/drop_caches'
	  - Consider adding swap, optimizing applications, or increasing VM RAM.
	MEM
    fi
    # Disk suggestions
    if is_above_threshold "$disk"; then
      cat <<-DISK
	  - Find large files/directories:
	    sudo du -xh / | sort -rh | head -n 30
	  - Clean apt cache and old packages:
	    sudo apt-get clean
	    sudo apt-get autoremove --purge
	  - Remove old kernels (careful) or rotate logs:
	    sudo journalctl --vacuum-size=200M
	  - Consider resizing the root disk or attaching additional storage.
	DISK
    fi
  fi
  # exit non-zero to indicate unhealthy
  exit 1
fi