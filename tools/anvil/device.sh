#!/usr/bin/env bash
# Read-only: run in parallel with an export, stop with Ctrl-C.
set -euo pipefail
soc=$(adb shell getprop ro.soc.model | tr -d '\r')
abi=$(adb shell getprop ro.product.cpu.abi | tr -d '\r')
printf 'SoC=%s ABI=%s\n' "$soc" "$abi"
[[ "$abi" = arm64-v8a ]] || { echo "ARM64 required" >&2; exit 1; }
case "$soc" in SM8650) echo "V75 candidate";; SM8750) echo "V79 candidate";; *) echo "Vulkan only";; esac
adb logcat -T 1 -v time -s BakaAnvil:I '*:S' &
log=$!
trap 'kill "$log" 2>/dev/null || true' EXIT
while true; do
  date -u '+%FT%TZ'
  adb shell dumpsys battery | grep 'temperature:' || true
  adb shell dumpsys thermalservice | grep -E 'Thermal Status|Temperature\{' || true
  sleep 2
done
