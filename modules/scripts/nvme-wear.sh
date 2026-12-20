#!/usr/bin/env bash
set -euo pipefail

dir=/run/node_exporter/textfile
install -d -m 0755 "$dir"
tmp="$dir/.nvme-wear.prom.$$"
dev=/dev/nvme0n1

write_unsupported() {
  {
    echo "# HELP node_nvme_supported Whether NVMe SMART wear data is available."
    echo "# TYPE node_nvme_supported gauge"
    echo "node_nvme_supported 0"
  } > "$tmp"
  mv "$tmp" "$dir/nvme-wear.prom"
  exit 0
}

[ -e "$dev" ] || write_unsupported
json=$(smartctl -j -a "$dev" 2>/dev/null) || write_unsupported
log=$(printf '%s' "$json" | jq -c '.nvme_smart_health_information_log // empty' 2>/dev/null) || write_unsupported
[ -n "$log" ] || write_unsupported

# NVMe self-test log: current operation plus the most recent result per test
# type (code 1 = short, 2 = extended/long). Present in the same `-a` output.
selftest=$(printf '%s' "$json" | jq -c '.nvme_self_test_log // empty' 2>/dev/null)
# smartctl's overall health verdict. `// true` would be wrong here: jq's `//`
# treats `false` as empty, so a real "not passed" would be rewritten to true.
smart_passed=$(printf '%s' "$json" | jq -r 'if has("smart_status") then .smart_status.passed else "true" end' 2>/dev/null)

get() {
  printf '%s' "$log" | jq -r --arg k "$1" '.[$k] // 0'
}

data_units_read=$(get data_units_read)
data_units_written=$(get data_units_written)
host_reads=$(get host_reads)
host_writes=$(get host_writes)
controller_busy=$(get controller_busy_time)
power_cycles=$(get power_cycles)
power_on_hours=$(get power_on_hours)
unsafe_shutdowns=$(get unsafe_shutdowns)
media_errors=$(get media_errors)
num_err_log=$(get num_err_log_entries)
temperature=$(get temperature)
warning_temp=$(get warning_temp_time)
critical_comp=$(get critical_comp_time)
critical_warning=$(get critical_warning)
available_spare=$(get available_spare)
available_spare_threshold=$(get available_spare_threshold)
percentage_used=$(get percentage_used)

# Combined health verdict (NVMe has no pending/reallocated sector attributes;
# these are the NVMe equivalents of "drive is starting to die"):
# - critical_warning bitmask set (includes spare-below-threshold, thermal, degraded NVM)
# - unrecovered media errors present
# - spare capacity below the vendor threshold
# - smartctl's overall health verdict not passing
healthy=1
[ "$critical_warning" -ne 0 ] && healthy=0
[ "$media_errors" -ne 0 ] && healthy=0
[ "$available_spare" -lt "$available_spare_threshold" ] && healthy=0
[ "$smart_passed" = "false" ] && healthy=0

# Self-test schedule state. The `table` lists most-recent-first, so the first
# entry per test code is the latest of that type. A missing entry becomes -1
# ("never ran"); alert rules watch age_hours too, so a broken schedule shows
# up as rising age rather than absence (docs/failing-device.md).
selftest_get() {
  printf '%s' "$selftest" | jq -r "$1 // empty" 2>/dev/null || true
}
in_progress=$(selftest_get '.current_self_test_operation.value // 0')
selftest_last() {
  # <type-label> <code> -> result,age_hours
  local type="$1" code="$2" entry result hours
  entry=$(printf '%s' "$selftest" | jq -r --argjson c "$code" \
    '[.table[]? | select(.self_test_code.value == $c)][0]' 2>/dev/null || true)
  if [ -n "$entry" ] && [ "$entry" != "null" ]; then
    result=$(printf '%s' "$entry" | jq -r '.self_test_result.value // 1')
    hours=$(printf '%s' "$entry" | jq -r '.power_on_hours // 0')
    echo "${type} ${result} $(( power_on_hours - hours ))"
  else
    echo "${type} -1 -1"
  fi
}
selftest_short=$(selftest_last short 1)
selftest_long=$(selftest_last long 2)
short_result=$(echo "$selftest_short" | awk '{print $2}')
short_age=$(echo "$selftest_short" | awk '{print $3}')
long_result=$(echo "$selftest_long" | awk '{print $2}')
long_age=$(echo "$selftest_long" | awk '{print $3}')

{
  echo "# HELP node_nvme_supported Whether NVMe SMART wear data is available."
  echo "# TYPE node_nvme_supported gauge"
  echo "node_nvme_supported 1"
  echo "# HELP node_nvme_percentage_used Vendor-estimated percentage of device life used."
  echo "# TYPE node_nvme_percentage_used gauge"
  echo "node_nvme_percentage_used $percentage_used"
  echo "# HELP node_nvme_available_spare_percent Percentage of spare blocks available."
  echo "# TYPE node_nvme_available_spare_percent gauge"
  echo "node_nvme_available_spare_percent $available_spare"
  echo "# HELP node_nvme_available_spare_threshold_percent Spare threshold below which the device warns."
  echo "# TYPE node_nvme_available_spare_threshold_percent gauge"
  echo "node_nvme_available_spare_threshold_percent $available_spare_threshold"
  echo "# HELP node_nvme_data_read_bytes_total Bytes read by the device, from SMART data units."
  echo "# TYPE node_nvme_data_read_bytes_total counter"
  echo "node_nvme_data_read_bytes_total $(( data_units_read * 512000 ))"
  echo "# HELP node_nvme_data_written_bytes_total Bytes written by the device, from SMART data units."
  echo "# TYPE node_nvme_data_written_bytes_total counter"
  echo "node_nvme_data_written_bytes_total $(( data_units_written * 512000 ))"
  echo "# HELP node_nvme_host_reads_total Host read commands completed."
  echo "# TYPE node_nvme_host_reads_total counter"
  echo "node_nvme_host_reads_total $host_reads"
  echo "# HELP node_nvme_host_writes_total Host write commands completed."
  echo "# TYPE node_nvme_host_writes_total counter"
  echo "node_nvme_host_writes_total $host_writes"
  echo "# HELP node_nvme_controller_busy_minutes_total Minutes the controller was busy."
  echo "# TYPE node_nvme_controller_busy_minutes_total counter"
  echo "node_nvme_controller_busy_minutes_total $controller_busy"
  echo "# HELP node_nvme_power_cycles_total Power cycles."
  echo "# TYPE node_nvme_power_cycles_total counter"
  echo "node_nvme_power_cycles_total $power_cycles"
  echo "# HELP node_nvme_power_on_hours_total Power-on hours."
  echo "# TYPE node_nvme_power_on_hours_total counter"
  echo "node_nvme_power_on_hours_total $power_on_hours"
  echo "# HELP node_nvme_unsafe_shutdowns_total Unsafe shutdowns."
  echo "# TYPE node_nvme_unsafe_shutdowns_total counter"
  echo "node_nvme_unsafe_shutdowns_total $unsafe_shutdowns"
  echo "# HELP node_nvme_media_errors_total Unrecovered media/data integrity errors."
  echo "# TYPE node_nvme_media_errors_total counter"
  echo "node_nvme_media_errors_total $media_errors"
  echo "# HELP node_nvme_num_err_log_entries_total Error log entries."
  echo "# TYPE node_nvme_num_err_log_entries_total counter"
  echo "node_nvme_num_err_log_entries_total $num_err_log"
  echo "# HELP node_nvme_critical_warning NVMe critical warning bitmask."
  echo "# TYPE node_nvme_critical_warning gauge"
  echo "node_nvme_critical_warning $critical_warning"
  echo "# HELP node_nvme_smart_status_passed smartctl's overall health verdict."
  echo "# TYPE node_nvme_smart_status_passed gauge"
  if [ "$smart_passed" = "true" ]; then
    echo "node_nvme_smart_status_passed 1"
  else
    echo "node_nvme_smart_status_passed 0"
  fi
  echo "# HELP node_nvme_smart_healthy 1 unless the drive shows a failure signal."
  echo "# TYPE node_nvme_smart_healthy gauge"
  echo "node_nvme_smart_healthy $healthy"
  echo "# HELP node_nvme_selftest_in_progress NVMe self-test running (0 none, 1 short, 2 long)."
  echo "# TYPE node_nvme_selftest_in_progress gauge"
  echo "node_nvme_selftest_in_progress ${in_progress:-0}"
  echo "# HELP node_nvme_selftest_last_result Latest self-test result per type (0 ok, >0 problem, -1 never ran)."
  echo "# TYPE node_nvme_selftest_last_result gauge"
  echo "node_nvme_selftest_last_result{type=\"short\"} $short_result"
  echo "node_nvme_selftest_last_result{type=\"long\"} $long_result"
  echo "# HELP node_nvme_selftest_last_age_hours Power-on hours since the latest test per type (-1 never ran)."
  echo "# TYPE node_nvme_selftest_last_age_hours gauge"
  echo "node_nvme_selftest_last_age_hours{type=\"short\"} $short_age"
  echo "node_nvme_selftest_last_age_hours{type=\"long\"} $long_age"
  echo "# HELP node_nvme_temperature_celsius Composite temperature."
  echo "# TYPE node_nvme_temperature_celsius gauge"
  echo "node_nvme_temperature_celsius $temperature"
  echo "# HELP node_nvme_warning_temp_minutes_total Minutes above the warning temperature."
  echo "# TYPE node_nvme_warning_temp_minutes_total counter"
  echo "node_nvme_warning_temp_minutes_total $warning_temp"
  echo "# HELP node_nvme_critical_comp_time_minutes_total Minutes in critical composite temperature."
  echo "# TYPE node_nvme_critical_comp_time_minutes_total counter"
  echo "node_nvme_critical_comp_time_minutes_total $critical_comp"
} > "$tmp"

mv "$tmp" "$dir/nvme-wear.prom"
