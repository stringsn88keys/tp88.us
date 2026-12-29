#!/bin/bash
## Show a Mac's battery manufacture date (when exposed) and Mac manufacture date (decoded from older serials)
#
# macOS only. Usage: ./mac_dates.sh
#
# Notes:
#  - Battery: older Macs expose a top-level 16-bit packed "ManufactureDate" int.
#    Apple Silicon Macs nest "ManufactureDate" inside "BatteryData" (often under
#    the child AppleSmartBatteryPack node) as a 48-bit int holding reversed
#    ASCII YYMMDD with year = 1992 + YY, or as a hex byte blob.
#  - Mac: serials before ~2021 (12 chars) encode year/week. Newer randomized
#    serials can't be decoded; we fall back to the earliest OS install date,
#    which is only an upper bound on when the Mac was first set up.

set -u
[ "$(uname)" = "Darwin" ] || { echo "macOS only" >&2; exit 1; }

decode_mfg_date() {
  local raw="$1" hex="" ascii="" rev="" i byte y m d s
  case "$raw" in
    ""|*[!0-9]*)
      case "$raw" in
        \<*\>)
          hex=${raw#<}; hex=${hex%>}
          case "$hex" in ""|*[!0-9a-fA-F]*) return 1 ;; esac
          ;;
        *) return 1 ;;
      esac
      ;;
    *)
      if [ "$raw" -eq 0 ]; then
        return 1
      elif [ "$raw" -le 65535 ]; then
        # Legacy SMBus 16-bit packed: day (bits 0-4) | month (bits 5-8) | (year-1980) (bits 9-15)
        y=$(( (raw >> 9) + 1980 ))
        m=$(( (raw >> 5) & 15 ))
        d=$(( raw & 31 ))
        if [ "$m" -ge 1 ] && [ "$m" -le 12 ] && [ "$d" -ge 1 ] && [ "$d" -le 31 ]; then
          printf "%04d-%02d-%02d\n" "$y" "$m" "$d"
          return 0
        fi
        return 1
      fi
      # Modern Apple Silicon BatteryData: integer holding reversed ASCII YYMMDD
      hex=$(printf '%x' "$raw")
      ;;
  esac

  [ $(( ${#hex} % 2 )) -eq 1 ] && hex="0$hex"
  for (( i = 0; i < ${#hex}; i += 2 )); do
    byte=$(( 0x${hex:i:2} ))
    [ "$byte" -ge 48 ] && [ "$byte" -le 57 ] || return 1
    ascii+="$(( byte - 48 ))"
  done

  if [ "${#ascii}" -eq 8 ]; then
    rev=$(printf '%s' "$ascii" | rev)
    for s in "$ascii" "$rev"; do
      y=$(( 10#${s:0:4} )); m=$(( 10#${s:4:2} )); d=$(( 10#${s:6:2} ))
      if [ "$y" -ge 1990 ] && [ "$y" -le 2100 ] && [ "$m" -ge 1 ] && [ "$m" -le 12 ] && [ "$d" -ge 1 ] && [ "$d" -le 31 ]; then
        printf "%04d-%02d-%02d\n" "$y" "$m" "$d"
        return 0
      fi
    done
  elif [ "${#ascii}" -eq 6 ]; then
    # Reversed ASCII YYMMDD with 1992 base year (e.g. 039023 -> 320930 -> 2024-09-30)
    rev=$(printf '%s' "$ascii" | rev)
    for s in "$rev" "$ascii"; do
      y=$(( 1992 + 10#${s:0:2} )); m=$(( 10#${s:2:2} )); d=$(( 10#${s:4:2} ))
      if [ "$m" -ge 1 ] && [ "$m" -le 12 ] && [ "$d" -ge 1 ] && [ "$d" -le 31 ]; then
        printf "%04d-%02d-%02d\n" "$y" "$m" "$d"
        return 0
      fi
    done
  fi
  return 1
}

# -l -w 0 includes child AppleSmartBatteryPack nodes without 80-col truncation
batt=$(ioreg -r -l -w 0 -c AppleSmartBattery)
if [ -z "$batt" ]; then
  echo "Battery: none found (desktop Mac?)"
else
  field() { echo "$batt" | grep -E "^\s*\|?\s*\"$1\" =" | head -1 | sed -E 's/.*= //; s/"//g'; }
  echo "== Battery =="
  md=$(echo "$batt" | grep -oE '"ManufactureDate" *= *(<[^>]*>|[0-9]+)' | head -1 | sed -E 's/.*= *//')
  if [ -n "$md" ] && decoded=$(decode_mfg_date "$md"); then
    echo "Manufacture date: $decoded"
  elif [ -n "$md" ]; then
    echo "Manufacture date: could not decode ($md)"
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
