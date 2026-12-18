# shellcheck shell=bash disable=SC2016  # the checks are bash -c scripts, expanded when they run
# Notifications (--notify): what the VM sends is hostile input. notify_relay must pass on
# only cleaned, capped text, never more than the rate limit, and withdrawals for known ids.

# Stubs: notify-send prints an increasing id and records its arguments; gdbus records its own.
mkdir -p "$T/nstubs"
cat > "$T/nstubs/notify-send" <<'STUB'
#!/bin/bash
n=$(cat "$T/nid" 2>/dev/null || echo 100); n=$((n+1)); echo "$n" > "$T/nid"
printf '%s\n' notify-send "$@" -- >> "$T/ncalls"
echo "$n"
STUB
printf '#!/bin/bash\nprintf "%%s\\n" gdbus "$@" -- >> "$T/ncalls"\n' > "$T/nstubs/gdbus"
chmod +x "$T/nstubs/notify-send" "$T/nstubs/gdbus"
b64() { printf '%s' "$1" | base64 -w0; }
export -f b64
# relay MODE: feeds stdin to notify_relay with the stubs first in PATH; calls are in $T/ncalls.
relay() { mkdir -p "$T/nd"; rm -f "$T/ncalls" "$T/nid"; PATH="$T/nstubs:$PATH" bash -c 'source ./vm-browser.sh; DIR=$T/nd; notify_relay "$1" "App (vm)" vmb-vm-pkg' _ "$1"; }
export -f relay

check "generic mode shows a fixed line and none of the VM's text" \
  bash -c 'printf "notify 1 %s %s\n" "$(b64 "Secret title")" "$(b64 "Secret body")" | relay generic && grep -qx "New notification" $T/ncalls && ! grep -q -e Secret $T/ncalls && grep -qx -e "--hint=string:desktop-entry:vmb-vm-pkg" $T/ncalls && grep -qx "App (vm)" $T/ncalls'
check "text mode shows the cleaned title and body" \
  bash -c 'printf "notify 1 %s %s\n" "$(b64 "Hello")" "$(b64 "World")" | relay text && grep -qx Hello $T/ncalls && grep -qx World $T/ncalls'
check "text mode removes control characters, markup, direction overrides and invalid UTF-8" \
  bash -c 'printf "notify 1 %s %s\n" "$(b64 $'"'"'Ti\e[31mtle\n\x07<b>x</b>‮\xff\u0085'"'"')" "$(b64 "a <a href=\"http://x\">l</a> &amp; b")" | relay text; t=$(sed -n "/^--\$/,\$!p" $T/ncalls | grep -c .); ! grep -aP "[\x00-\x08\x0b-\x1f\x7f<>]|\xe2\x80\xae|\xff|\xc2\x85" $T/ncalls && grep -qx "Ti[31mtle" $T/ncalls || grep -q "Ti.*tle" $T/ncalls; ! grep -aq "<" $T/ncalls && ! grep -aq "&amp" $T/ncalls'
check "text mode caps the title at 80 bytes and the body at 300" \
  bash -c 'printf "notify 1 %s %s\n" "$(b64 "$(printf "t%.0s" $(seq 200))")" "$(b64 "$(printf "b%.0s" $(seq 600))")" | relay text; [ "$(grep -c "^t\{80\}\$" $T/ncalls)" = 1 ] && [ "$(grep -c "^b\{300\}\$" $T/ncalls)" = 1 ]'
check "an empty title in text mode gets a fixed one" \
  bash -c 'printf "notify 1 - %s\n" "$(b64 body)" | relay text; grep -qx Notification $T/ncalls'
check "a title that starts with a dash is not an option" \
  bash -c 'printf "notify 1 %s -\n" "$(b64 "--hint=x")" | relay text; awk "/^--\$/{f=1;next} f&&/hint=x/{ok=1} END{exit !ok}" $T/ncalls'
check "a replaced notification is replaced on the desktop (-r with the desktop id)" \
  bash -c 'printf "notify 1 %s -\nnotify 1 %s -\n" "$(b64 A)" "$(b64 B)" | relay text; grep -qx -- -r $T/ncalls && grep -qx 101 $T/ncalls'
check "a withdrawal closes the desktop notification with the id notify-send printed" \
  bash -c 'printf "notify 7 %s -\nclose 7\n" "$(b64 A)" | relay text; grep -qx org.freedesktop.Notifications.CloseNotification $T/ncalls && awk "/^gdbus/{g=1} g&&/^101\$/{ok=1} END{exit !ok}" $T/ncalls'
check "a withdrawal for an unknown id does nothing" \
  bash -c 'printf "close 5\nclose x\n" | relay text; [ ! -e $T/ncalls ]'
check "more than the rate limit in a window are dropped" \
  bash -c 'for i in $(seq 30); do echo "notify $i - -"; done | VMB_NOTIFY_RATE=3 relay generic; [ "$(grep -c "^notify-send\$" $T/ncalls)" = 3 ]'
check "bad kinds, ids, base64 and extra fields are ignored" \
  bash -c 'printf "%s\n" "action 1 - -" "notify x - -" "notify 1 !! -" "notify 1 - ***" "notify 1 - - - extra" "notify 1 - - !!" "notify 12345678901 - -" "" "ping" | relay text; [ ! -e $T/ncalls ]'
check "an overlong line is dropped and the next line still works" \
  bash -c '{ head -c 5000 /dev/zero | tr "\0" a; echo; printf "notify 1 %s -\n" "$(b64 ok)"; } | relay text; grep -qx ok $T/ncalls && [ "$(grep -c "^notify-send\$" $T/ncalls)" = 1 ]'
check "an endless line without a newline ends at EOF without memory growth" \
  bash -c 'head -c 3000000 /dev/zero | tr "\0" a | relay text; [ ! -e $T/ncalls ]'
check "no more open notifications than the cap are tracked" \
  bash -c 'for i in $(seq 12); do echo "notify $i - -"; done | VMB_NOTIFY_MAX=5 relay generic; [ "$(grep -c "^notify-send\$" $T/ncalls)" = 5 ]'

# Options and the guest service.
for m in off generic text; do check "--notify $m is accepted" bash -c 'source ./vm-browser.sh; parse_args --notify "$1" firefox; [ "$NOTIFY" = "$1" ]' _ "$m"; done
fails "--notify with another mode is refused" bash -c 'source ./vm-browser.sh; parse_args --notify full firefox'
fails "--notify without a value is refused" bash -c 'source ./vm-browser.sh; parse_args firefox --notify'
check "--notify alone is enough for an existing VM" bash -c 'source ./vm-browser.sh; parse_args --notify text'
if command -v python3 >/dev/null; then
  check "the guest service is valid Python" bash -c 'source ./vm-browser.sh; notifyd_source | python3 -I -c "import ast,sys; ast.parse(sys.stdin.read())"'
else echo "skip the guest service is valid Python: no python3 here"; fi
mode_launcher() {
  rm -rf "${T:?}/home"; mkdir -p "$T/home"
  HOME=$T/home bash -c 'source ./vm-browser.sh; NOTIFY=$1 NAME=testvm DIR=$T/home KEYF=$T/key BKEYF=$T/bkey KH=$T/kh PORT=2299
    vmsh() { cat >/dev/null; printf "Test\n/usr/bin/firefox\n\nfirefox\n"; }; make_launcher testpkg' _ "$1" >/dev/null
}
export -f mode_launcher
check "the launcher carries the mode and the relay, and names the VM's service" \
  bash -c 'mode_launcher text && f=$T/home/.local/bin/vmb-testvm-testpkg && grep -q "^NOTIFY=text " $f && grep -q "^notify_relay ()" $f && grep -q "vm-browser-notifyd" $f && bash -n $f'
check "without --notify the launcher is set to off" \
  bash -c 'mode_launcher "" && grep -q "^NOTIFY=off " $T/home/.local/bin/vmb-testvm-testpkg'

# What the browsers really send (#30): an escaped body, and who they are, in the last field.
check "an escaped body is shown as text, with no markup left and nothing decoded twice" \
  bash -c 'printf "notify 1 %s %s -\n" "$(b64 T)" "$(b64 "<a href=\"https://x/\">x.com</a>

&lt;b&gt;Tom &amp;amp; Ann&lt;/b&gt; &quot;hi&quot; it&#39;s")" | relay text; grep -qx "x.com ‹b›Tom ＆amp; Ann‹/b› \"hi\" it'"'"'s" $T/ncalls && ! grep -q "[<>&]" $T/ncalls'
mapped() { mkdir -p "$T/nd"; printf 'chromium-browser\tvmb-vm-chromium\tChromium (vm)\nfirefox\tvmb-vm-firefox\tFirefox (vm)\n' > "$T/nd/notify.map"; }
export -f mapped
check "a notification is shown under the launcher of the browser that sent it, whichever launcher relays it" \
  bash -c 'mapped; printf "notify 1 %s - %s\n" "$(b64 A)" "$(b64 $'"'"'chromium-browser\nChromium'"'"')" | relay text; grep -qx -e "--hint=string:desktop-entry:vmb-vm-chromium" $T/ncalls && grep -qx "Chromium (vm)" $T/ncalls; r=$?; rm -f $T/nd/notify.map; exit $r'
check "a sender is found by its name too, in any case; the generic mode uses it as well" \
  bash -c 'mapped; printf "notify 1 - - %s\n" "$(b64 $'"'"'org.mozilla.firefox\nFirefox'"'"')" | relay generic; grep -qx -e "--hint=string:desktop-entry:vmb-vm-firefox" $T/ncalls; r=$?; rm -f $T/nd/notify.map; exit $r'
check "an unknown or hostile sender falls back to the launcher that relays" \
  bash -c 'mapped; for a in "x" ".*" "vmb-other" "$(printf "\tfirefox")" "--help"; do printf "notify 1 %s - %s\n" "$(b64 A)" "$(b64 "$a")" | relay text; grep -qx -e "--hint=string:desktop-entry:vmb-vm-pkg" $T/ncalls || { echo "for $a"; exit 1; }; done; rm -f $T/nd/notify.map'
check "the map has one set of lines per launcher, in lower case, and a new run replaces them" \
  bash -c 'source ./vm-browser.sh; DIR=$T/nm; rm -rf $DIR; mkdir -p $DIR; notify_map vmb-a-x "X (a)" x-pkg Xclass xexe; notify_map vmb-a-y "Y (a)" y; notify_map vmb-a-x "X2 (a)" x-pkg
    [ "$(wc -l < $DIR/notify.map)" = 2 ] && grep -qx "$(printf "x-pkg\tvmb-a-x\tX2 (a)")" $DIR/notify.map && grep -q "^y" $DIR/notify.map'
check "the guest service offers what Firefox and Chromium ask for before they send anything" \
  bash -c 'source ./vm-browser.sh; s=$(notifyd_source); for c in actions body body-markup icon-static persistence; do grep -q "GetCapabilities" <<< "$s" && grep -q "\"$c\"" <<< "$s" || exit 1; done'
