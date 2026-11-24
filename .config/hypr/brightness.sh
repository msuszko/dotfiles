#!/bin/sh
# Adjust brightness of the focused monitor. Usage: brightness.sh up|down
# eDP-* -> brightnessctl (backlight); external -> ddcutil (DDC/CI).
#
# DDC/CI is slow (~150ms/write), so key repeats must not each spawn ddcutil:
# every keypress only updates a target value, and a single background worker
# writes the latest target until it catches up (no queue, no read-before-write).
step=5
mon=$(hyprctl monitors -j | python3 -c 'import json,sys;print(next(m["name"] for m in json.load(sys.stdin) if m["focused"]))')

case $mon in
  eDP*)
    [ "$1" = up ] && brightnessctl -e4 -n2 set ${step}%+ || brightnessctl -e4 -n2 set ${step}%-
    exit
    ;;
esac

dir=${XDG_RUNTIME_DIR:-/tmp}/brightness-$mon
mkdir -p "$dir"
ddc="ddcutil --sleep-multiplier .1 --skip-ddc-checks --noverify"

# NVIDIA exposes no sysfs ddc link; ask ddcutil once per monitor and cache the I2C bus
if [ ! -s "$dir/bus" ]; then
  ddcutil detect --brief 2>/dev/null | awk -v m="card[0-9]+-$mon$" '
    /I2C bus:/ {b=$NF; sub(".*/i2c-","",b)} /DRM connector:/ && $NF ~ m {print b; exit}' > "$dir/bus"
fi
bus=$(cat "$dir/bus")
[ -n "$bus" ] || exit 1

# update target under a lock. The target is what we last wrote (this monitor reads back a
# nonlinear value, so reading it again would make the next press jump); read only if unset.
(
  flock 8
  t=$(cat "$dir/target" 2>/dev/null)
  if [ -z "$t" ]; then
    t=$($ddc --bus "$bus" getvcp 10 --brief | awk '{print $4}')
    [ -n "$t" ] || exit 1
  fi
  if [ "$1" = up ]; then t=$((t + step)); else t=$((t - step)); fi
  [ "$t" -gt 100 ] && t=100
  [ "$t" -lt 0 ] && t=0
  echo "$t" > "$dir/target"
) 8>"$dir/lock" || exit 1

# single worker: write the latest target until it matches what was applied
(
  flock -n 9 || exit 0
  applied=
  for _ in 1 2; do          # second pass (after a short pause) catches a press that raced the exit
    while t=$(cat "$dir/target"); [ "$t" != "$applied" ]; do
      $ddc --bus "$bus" setvcp 10 "$t" >/dev/null 2>&1
      applied=$t
    done
    sleep 0.15
  done
) 9>"$dir/worker" &
