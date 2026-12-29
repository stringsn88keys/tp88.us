#!/bin/bash
## Show a Mac's battery manufacture date (when exposed) and Mac manufacture date (decoded from older serials)
#
# macOS only. Usage: ./mac_dates.sh
#
# Notes:
#  - Battery: older Macs expose "ManufactureDate" in ioreg (packed int).
#    Newer Apple Silicon Macs often don't; we then show serial, cycles and health.
#  - Mac: serials before ~2021 (12 chars) encode year/week. Newer randomized
#    serials can't be decoded; we fall back to the earliest OS install date,
#    which is only an upper bound on when the Mac was first set up.

set -u
[ "$(uname)" = "Darwin" ] || { echo "macOS only" >&2; exit 1; }

batt=$(ioreg -rn AppleSmartBattery)
if [ -z "$batt" ]; then
  echo "Battery: none found (desktop Mac?)"
else
  field() { echo "$batt" | grep -E "^\s*\|?\s*\"$1\" =" | head -1 | sed -E 's/.*= //; s/"//g'; }
  echo "== Battery =="
  md=$(field ManufactureDate)
  if [ -n "$md" ]; then
    # Packed: day (bits 0-4) | month (bits 5-8) | (year-1980) (bits 9-15)
    printf "Manufacture date: %04d-%02d-%02d\n" $(( (md >> 9) + 1980 )) $(( (md >> 5) & 15 )) $(( md & 31 ))
  else
    echo "Manufacture date: not exposed by this battery"
  fi
  echo "Serial:           $(field Serial)"
  cycles=$(field CycleCount);       echo "Cycle count:      ${cycles:-?} (design $(field DesignCycleCount9C))"
  design=$(echo "$batt" | grep -o '"DesignCapacity"=[0-9]*' | head -1 | cut -d= -f2)
  raw=$(echo "$batt" | grep -o '"AppleRawMaxCapacity"=[0-9]*' | head -1 | cut -d= -f2)
  if [ -n "${design:-}" ] && [ -n "${raw:-}" ] && [ "$design" -gt 0 ]; then
    echo "Health:           $(( raw * 100 / design ))% (${raw}/${design} mAh)"
  fi
fi

echo
echo "== Mac =="
hw=$(system_profiler SPHardwareDataType)
model=$(echo "$hw" | awk -F': ' '/Model Name/{print $2}')
serial=$(echo "$hw" | awk -F': ' '/Serial Number \(system\)/{print $2}')
echo "Model:  ${model:-?}"
echo "Serial: ${serial:-?}"

if [ "${#serial}" -eq 12 ]; then
  # Old scheme: chars 4-5 = year/week-of-production codes (3rd = year, 4th = week)
  years="CDFGHJKLMNPQRSTVWXYZ"   # 2010.. (each letter = a half-year)
  y=${serial:3:1}; w=${serial:4:1}
  weeks="123456789CDFGHJKLMNPQRSTVWXY"
  yi=${years%%$y*}; yi=${#yi}
  wi=${weeks%%$w*}; wi=${#wi}
  if [ "$yi" -lt 20 ] && [ "$wi" -lt 28 ]; then
    year=$(( 2010 + yi / 2 )); week=$(( (yi % 2) * 26 + wi + 1 ))
    echo "Manufactured: ~${year}, week ${week} (decoded from serial)"
  else
    echo "Manufactured: could not decode serial"
  fi
else
  echo "Manufactured: serial is randomized (post-2021 style), date can't be decoded"
fi

first=$(system_profiler SPInstallHistoryDataType 2>/dev/null \
  | awk -F': ' '/Install Date/{print $2}' | sed 's/,.*//' | head -200 | \
  while read -r d; do date -j -f "%m/%d/%y" "$d" +%Y-%m-%d 2>/dev/null; done | sort | head -1)
[ -n "${first:-}" ] && echo "Earliest install on record: $first (Mac is at least this old)"
exit 0
