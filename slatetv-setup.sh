#!/usr/bin/env bash
# Slate TV Home setup for macOS and Linux.
# Instructions: https://stasisstate.com/slatetv-setup.html
#
#   bash slatetv-setup.sh                 set Slate TV as Home (asks how to connect)
#   bash slatetv-setup.sh --restore       turn the stock launcher back on
#   bash slatetv-setup.sh --status        show what Home opens; changes nothing
#
# Connect options (otherwise you are asked):
#   --connect IP[:PORT]     network debugging (port 5555 if omitted), or the
#                           address on the Wireless debugging screen
#   --pair IP:PORT          pair first (Wireless debugging), then use --connect
#   --serial SERIAL         a device "adb devices" already lists
#   --apk FILE              install this APK if Slate TV is missing
#
# Set ADB=/path/to/adb if adb is not on your PATH.
set -euo pipefail

SLATE=com.stasisstate.slatetv
ACTIVITY="$SLATE/.ui.HomeActivity"
STOCK_ATV=com.google.android.tvlauncher
STOCK_GTV=com.google.android.apps.tv.launcherx
# Only ever re-enabled, never disabled: turning this off took a Chromecast HD offline.
SETUPWRAITH=com.google.android.tungsten.setupwraith
RESOLVE_HOME="cmd package resolve-activity --brief --user current --query-flags 65536 -a android.intent.action.MAIN -c android.intent.category.HOME"
QUERY_HOME="cmd package query-activities --brief --user current -a android.intent.action.MAIN -c android.intent.category.HOME"

MODE=setup
SERIAL=""
CONNECT=""
PAIR=""
APK=""

die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }
usage() { sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; }

ask() { # ask PROMPT -> REPLY
  [ -t 0 ] || die "This step needs you to type an answer. Download the script and run it in a terminal (do not pipe it into bash)."
  printf '%s ' "$1"
  read -r REPLY || die "No input."
}

while [ $# -gt 0 ]; do
  case "$1" in
    --restore) MODE=restore ;;
    --status) MODE=status ;;
    --connect) [ $# -ge 2 ] || die "--connect needs IP[:PORT]"; CONNECT=$2; shift ;;
    --pair) [ $# -ge 2 ] || die "--pair needs IP:PORT"; PAIR=$2; shift ;;
    --serial) [ $# -ge 2 ] || die "--serial needs a value"; SERIAL=$2; shift ;;
    --apk) [ $# -ge 2 ] || die "--apk needs a file"; APK=$2; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1 (try --help)" ;;
  esac
  shift
done

ADB=${ADB:-}
if [ -z "$ADB" ]; then
  if command -v adb >/dev/null 2>&1; then
    ADB=adb
  elif [ -x "$(dirname "$0")/platform-tools/adb" ]; then
    ADB="$(dirname "$0")/platform-tools/adb"
  else
    die "adb not found. See 'Get adb' at https://stasisstate.com/slatetv-setup.html"
  fi
fi
[ -z "$APK" ] || [ -f "$APK" ] || die "APK file not found: $APK"

# Start the server first: its "daemon starting" notice would otherwise mix into replies.
"$ADB" start-server >/dev/null 2>&1 </dev/null || die "adb could not start."

# Every device command goes to one named device.
tv() { "$ADB" -s "$SERIAL" shell "$1" </dev/null 2>&1 | tr -d '\r'; }

connect_to() {
  local address=$1 out
  case "$address" in *:*) ;; *) address="$address:5555" ;; esac
  out=$("$ADB" connect "$address" </dev/null 2>&1) || true
  say "$out"
  case "$out" in
    *"connected to"*) SERIAL=$address ;;
    *) die "Could not connect to $address. Check the IP and port, that debugging is on, and that both devices are on the same network. Wireless debugging needs pairing first (--pair)." ;;
  esac
}

pair_with() {
  local address=$1 out
  case "$address" in *:*) ;; *) die "Pairing needs IP:PORT from the 'Pair device with pairing code' screen." ;; esac
  ask "6-digit pairing code shown on the TV:"
  out=$("$ADB" pair "$address" "$REPLY" </dev/null 2>&1) || true
  say "$out"
  case "$out" in *"Successfully paired"*) ;; *) die "Pairing failed. Open 'Pair device with pairing code' again for a new code and port." ;; esac
}

choose_target() {
  [ -z "$PAIR" ] || pair_with "$PAIR"
  if [ -n "$CONNECT" ]; then
    connect_to "$CONNECT"
  elif [ -z "$SERIAL" ]; then
    say "How do you want to connect?"
    say "  1) Wireless debugging: pair with a code (first time)"
    say "  2) IP address (network debugging, or already paired)"
    say "  3) A device adb already lists (USB)"
    ask "Choose 1, 2 or 3:"
    case "$REPLY" in
      1) ask "IP:PORT on the PAIRING screen:"; pair_with "$REPLY"
         ask "IP:PORT on the main Wireless debugging screen (a different port):"; connect_to "$REPLY" ;;
      2) ask "TV IP address (add :PORT if it is not 5555):"; connect_to "$REPLY" ;;
      3) "$ADB" devices -l </dev/null; ask "Serial of your TV (first column):"; SERIAL=$REPLY ;;
      *) die "Choose 1, 2 or 3." ;;
    esac
  fi
  [ -n "$SERIAL" ] || die "No device chosen."
  local state tries=0
  while :; do
    state=$("$ADB" -s "$SERIAL" get-state </dev/null 2>&1 | tr -d '\r') || true
    [ "$state" = device ] && break
    tries=$((tries + 1))
    [ $tries -le 3 ] || die "The TV is not ready ($state)."
    ask "Accept 'Allow debugging?' on the TV, then press Enter."
  done
  say ""
  say "TV: $(tv 'getprop ro.product.manufacturer') $(tv 'getprop ro.product.model'), Android $(tv 'getprop ro.build.version.release') ($SERIAL)"
}

# Output is captured before matching: grep -q quitting early would fail the pipe.
has_package() { local out; out=$(tv "pm list packages --user current $1"); grep -qx "package:$1" <<<"$out"; }
is_disabled() { local out; out=$(tv "pm list packages -d --user current $1"); grep -qx "package:$1" <<<"$out"; }

home_component() { local out; out=$(tv "$RESOLVE_HOME"); grep '/' <<<"$out" | tail -n 1 | tr -d ' ' || true; }
home_package() { local c; c=$(home_component); printf '%s' "${c%%/*}"; }

# The TV writes on/off changes to storage a little later; restarting first loses them.
wait_for_save() { say "Waiting 20 seconds while the TV saves the change..."; sleep 20; }

enable_cmd() { printf '%s -s %s shell pm enable --user current %s' "$ADB" "$SERIAL" "$1"; }

# True when pressing Home really lands on Slate TV.
verify_home() {
  [ "$(home_package)" = "$SLATE" ] || return 1
  tv 'input keyevent KEYCODE_HOME' >/dev/null || return 1
  sleep 4
  local out
  out=$(tv 'dumpsys window') || return 1
  grep -q "mCurrentFocus=.*$SLATE/" <<<"$out"
}

ensure_installed() {
  if ! has_package "$SLATE"; then
    [ -n "$APK" ] || die "Slate TV is not installed on this TV. Install it from Google Play on the TV, then run this again. (Or pass --apk FILE if you have an APK.) Nothing was changed."
    ask "Slate TV is not installed. Install $APK? [y/N]"
    case "$REPLY" in y|Y|yes) ;; *) die "Not installed. Nothing was changed." ;; esac
    "$ADB" -s "$SERIAL" install "$APK" </dev/null || die "Install failed."
    has_package "$SLATE" || die "That APK did not install $SLATE."
  fi
  ! is_disabled "$SLATE" || die "Slate TV is disabled on this TV. Turn it on under Settings > Apps first."
  local out
  out=$(tv "am start -W -n $ACTIVITY") || die "Could not start Slate TV."
  case "$out" in
    *"Status: ok"*) say "Slate TV is installed and starts." ;;
    *) say "$out"; die "Slate TV did not start. Nothing else was changed." ;;
  esac
}

do_status() {
  if has_package "$SLATE"; then say "Slate TV: installed"; else say "Slate TV: not installed"; fi
  say "Home opens: $(home_component)"
  local p
  for p in "$STOCK_ATV" "$STOCK_GTV" "$SETUPWRAITH"; do
    if is_disabled "$p"; then say "Turned off: $p"; fi
  done
}

do_setup() {
  ensure_installed
  say "Setting Slate TV as Home..."
  tv "cmd package set-home-activity --user current $ACTIVITY" || true
  sleep 2
  if verify_home; then
    say ""
    say "DONE: Home opens Slate TV. This run did not turn anything off."
    return 0
  fi

  local current
  current=$(home_package)
  say ""
  say "Home still opens: ${current:-unknown}"
  case "$current" in
    "$STOCK_ATV") ;;
    "$STOCK_GTV")
      say "This is Google TV. It ignores the Home setting, and turning its launcher off"
      say "opens a Google setup-recovery screen instead of Slate TV. This script will not"
      say "do that. Slate TV still works when you open it from the apps list."
      return 2 ;;
    *)
      say "This script only turns off Google's Android TV launcher ($STOCK_ATV),"
      say "so it is leaving this TV's launcher alone."
      return 2 ;;
  esac

  say ""
  say "The only way left on this TV is to turn off the stock Android TV launcher."
  say "It is not uninstalled. Its home screen rows and ads stop while it is off."
  say ""
  say "To undo at any time:"
  say "  bash slatetv-setup.sh --restore --serial $SERIAL"
  say "  or: $(enable_cmd "$STOCK_ATV")"
  say ""
  ask "Type DISABLE to turn it off, or press Enter to leave it on:"
  if [ "$REPLY" != DISABLE ]; then
    say "Left the stock launcher on. Home is unchanged."
    return 2
  fi

  # From here on, any failure or Ctrl-C turns the stock launcher back on.
  trap 'say "Turning the stock launcher back on..."; tv "pm enable --user current $STOCK_ATV" || say "Run: $(enable_cmd "$STOCK_ATV")"' EXIT
  tv "pm disable-user --user current $STOCK_ATV" || die "Could not turn off the stock launcher."
  sleep 2
  # Some TVs forget the choice when the old launcher goes away.
  tv "cmd package set-home-activity --user current $ACTIVITY" >/dev/null || true
  sleep 2
  verify_home || die "Home does not open Slate TV even with the stock launcher off."
  trap - EXIT
  wait_for_save
  say ""
  say "DONE: Home opens Slate TV. Undo with: bash slatetv-setup.sh --restore --serial $SERIAL"
  say "Wait a minute before restarting or unplugging the TV, so it saves the change."
}

do_restore() {
  local p stock="" component changed=0
  for p in "$STOCK_ATV" "$STOCK_GTV" "$SETUPWRAITH"; do
    if has_package "$p" && is_disabled "$p"; then
      say "Turning on $p"
      tv "pm enable --user current $p" || die "Could not turn it on. Run: $(enable_cmd "$p")"
      changed=1
    fi
  done
  for p in "$STOCK_GTV" "$STOCK_ATV"; do
    if has_package "$p"; then stock=$p; break; fi
  done
  if [ -z "$stock" ]; then
    say "No Google launcher found. Choose your launcher under Settings on the TV."
    return 2
  fi
  component=$(tv "$QUERY_HOME" | tr -d ' ' | grep "^$stock/" | head -n 1 || true)
  [ -n "$component" ] || die "$stock is on but offers no Home screen. Restart the TV."
  tv "cmd package set-home-activity --user current $component" || true
  sleep 2
  tv 'input keyevent KEYCODE_HOME' >/dev/null || true
  [ "$changed" = 0 ] || wait_for_save
  if [ "$(home_package)" = "$stock" ]; then
    say "DONE: Home opens the stock launcher again."
    say "Wait a minute before restarting or unplugging the TV, so it saves the change."
  else
    say "The stock launcher is on, but Home opens $(home_component). Restart the TV."
    return 2
  fi
}

choose_target
case "$MODE" in
  setup) do_setup ;;
  restore) do_restore ;;
  status) do_status ;;
esac
