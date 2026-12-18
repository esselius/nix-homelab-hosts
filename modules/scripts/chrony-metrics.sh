#!/usr/bin/env bash
set -euo pipefail

dir=/run/node_exporter/textfile
install -d -m 0755 "$dir"
tmp="$dir/.chrony.prom.$$"

write_unsupported() {
  {
    echo "# HELP node_chrony_supported Whether chrony offset/drift data is available."
    echo "# TYPE node_chrony_supported gauge"
    echo "node_chrony_supported 0"
  } > "$tmp"
  mv "$tmp" "$dir/chrony.prom"
  exit 0
}

tracking=$(chronyc tracking 2>/dev/null) || write_unsupported
[ -n "$tracking" ] || write_unsupported

# negate 3.45 -> -3.45 (awk only; no bc in the collector path).
negate() { awk -v m="$1" 'BEGIN { print -m }'; }

# "System time : 0.000012345 seconds fast of NTP time" -> signed offset.
# "fast of NTP time" means the local clock runs ahead: negative offset.
line=$(printf '%s\n' "$tracking" | awk -F: '/^System time/ { print $2; exit }')
[ -n "$line" ] || write_unsupported
magnitude=$(printf '%s\n' "$line" | sed -n 's/.* \([0-9.eE+-]*\) seconds.*/\1/p')
case "$line" in
*fast*) offset=$(negate "$magnitude") ;;
*) offset="$magnitude" ;;
esac

# "Frequency : 12.345 ppm fast" -> signed ppm, same convention as above.
freq_line=$(printf '%s\n' "$tracking" | awk -F: '/^Frequency/ { print $2; exit }')
freq_magnitude=$(printf '%s\n' "$freq_line" | sed -n 's/.* \([0-9.eE+-]*\) ppm.*/\1/p')
case "$freq_line" in
*fast*) freq=$(negate "$freq_magnitude") ;;
*) freq="$freq_magnitude" ;;
esac

stratum=$(printf '%s\n' "$tracking" | awk -F: '/^Stratum/ { gsub(/ /, "", $2); print $2 }')

# Source reachability from `chronyc sources` (data rows start at line 3,
# after the header and the separator): '*' synced, '+' candidate and '-'
# excess are reachable; 'x' falseticker and '?' unreachable are not. LastRx
# (column 6) of the synced source is the age of the most recent accepted
# measurement.
read -r sources_total sources_online sources_synced last_rx <<EOF
$(chronyc sources 2>/dev/null | awk '
  NR > 2 && $1 ~ /^\^/ {
    total++
    mark = substr($1, 2, 1)
    if (mark == "*" || mark == "+" || mark == "-") online++
    if (mark == "*") { synced = 1; lrx = $6 }
  }
  END { print total + 0, online + 0, synced + 0, lrx + 0 }')
EOF
[ -n "$sources_total" ] || write_unsupported

{
  echo "# HELP node_chrony_supported Whether chrony offset/drift data is available."
  echo "# TYPE node_chrony_supported gauge"
  echo "node_chrony_supported 1"
  echo "# HELP node_chrony_system_time_offset_seconds Offset of the system clock from NTP time (negative = fast)."
  echo "# TYPE node_chrony_system_time_offset_seconds gauge"
  echo "node_chrony_system_time_offset_seconds $offset"
  echo "# HELP node_chrony_stratum Stratum of the current time source."
  echo "# TYPE node_chrony_stratum gauge"
  echo "node_chrony_stratum $stratum"
  echo "# HELP node_chrony_frequency_ppm Estimated frequency error of the system clock in ppm (negative = fast)."
  echo "# TYPE node_chrony_frequency_ppm gauge"
  echo "node_chrony_frequency_ppm $freq"
  echo "# HELP node_chrony_last_measurement_age_seconds Seconds since the last accepted measurement from the synced source."
  echo "# TYPE node_chrony_last_measurement_age_seconds gauge"
  echo "node_chrony_last_measurement_age_seconds $last_rx"
  echo "# HELP node_chrony_sources_online Sources currently reachable (synced, candidate or excess)."
  echo "# TYPE node_chrony_sources_online gauge"
  echo "node_chrony_sources_online $sources_online"
  echo "# HELP node_chrony_sources_synced Whether at least one source is synced (1/0)."
  echo "# TYPE node_chrony_sources_synced gauge"
  echo "node_chrony_sources_synced $sources_synced"
  echo "# HELP node_chrony_sources_total Configured sources known to chronyd."
  echo "# TYPE node_chrony_sources_total gauge"
  echo "node_chrony_sources_total $sources_total"
} > "$tmp"

mv "$tmp" "$dir/chrony.prom"
