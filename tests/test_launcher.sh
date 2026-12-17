# shellcheck shell=bash disable=SC2016  # the checks are bash -c scripts, expanded when they run
# Launchers (#1): what the VM reports about a package (.desktop Name, Exec, Icon,
# StartupWMClass) is hostile input. It must never become a command on the desktop.

# A fake desktop: HOME under $T, and stubs for virsh, ssh and waypipe that record their
# arguments, one per line, in $T/calls.
mkdir -p "$T/stubs"
for c in virsh ssh waypipe scp gtk-update-icon-cache; do
  printf '#!/bin/bash\nprintf "%%s\\n" "%s" "$@" "--" >> "$T/calls"\n[ "%s" != virsh ] || [ "$1" != domstate ] || echo running\n' "$c" "$c" > "$T/stubs/$c"
  chmod +x "$T/stubs/$c"
done
export PATH="$T/stubs:$PATH"
export VMB_SHUTDOWN_WAIT=1   # the stub VM never stops by itself: keep the wait before a forced stop short
# ssh answers "no update running" to the launcher's check before it stops the VM (#9).
cat > "$T/stubs/ssh" <<'STUB'
#!/bin/bash
printf '%s\n' ssh "$@" -- >> "$T/calls"
case "${*: -1}" in *is-active*) exit "${UPDATE_RUNNING:-1}";; esac
# The launcher's memory check (GUEST_MEMINFO) and its probe of a VM whose link dropped (PROBE_EXIT).
case "${*: -1}" in *meminfo*) if [ -n "${GUEST_MEMINFO_FILE:-}" ]; then cat "$GUEST_MEMINFO_FILE"; else printf '%s\n' "${GUEST_MEMINFO-}"; fi; exit 0;; true) exit "${PROBE_EXIT:-0}";; esac
# The launcher's clock check: GUEST_CLOCK is what the VM answers ("now" = the desktop's time).
case "$*" in *" date +%s") [ "${GUEST_CLOCK-}" != now ] || GUEST_CLOCK=$(date +%s); printf '%s\n' "${GUEST_CLOCK-}";; esac
STUB

# launcher_for EXE [NAME] [WM] [VM-NAME]: runs make_launcher with a stubbed VM that reports
# these values for package "testpkg", in a fresh HOME. Prints nothing; files land in $T/home.
launcher_for() {
  rm -rf "${T:?}/home" "${T:?}/calls"; mkdir -p "$T/home"
  HOME=$T/home bash -c '
    source ./vm-browser.sh
    NAME=${4:-testvm} DIR=$T/home KEYF=$T/key BKEYF=$T/bkey KH=$T/kh PORT=2299 R_EXE=$1 R_NAME=${2:-Test Browser} R_WM=${3:-}
    vmsh() { cat >/dev/null; printf "%s\n%s\n\n%s\n" "$R_NAME" "$R_EXE" "$R_WM"; }
    make_launcher testpkg' _ "$@"
}
export -f launcher_for
L='$T/home/.local/bin/vmb-testvm-testpkg'
D='$T/home/.local/share/applications/vmb-testvm-testpkg.desktop'

# The guest's shell parses the command line ssh sends: it must give back the same arguments.
# The remote command is a short script that sets up the display for the guest's portal, then runs
# the browser: sh -c SCRIPT sh BROWSER ARGS...; the guest's shell must give back the same arguments.
check "the launcher runs the command in the VM with its arguments quoted (#7)" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls && $L 'https://example.test/?a=1&b=\$(id);c' \"two words\" && cmd=\$(grep '^sh -c ' \$T/calls) && eval \"set -- \$cmd\" && [ \$# = 7 ] && [ \"\$5\" = /usr/bin/firefox ] && [ \"\$6\" = 'https://example.test/?a=1&b=\$(id);c' ] && [ \"\$7\" = 'two words' ]"
check "started with no arguments (from the menu), the VM gets the browser alone, not an empty argument" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls && $L && cmd=\$(grep '^sh -c ' \$T/calls) && eval \"set -- \$cmd\" && [ \$# = 5 ] && [ \"\$5\" = /usr/bin/firefox ]"
# The script runs as the guest's shell would run it, with stubs for systemctl and busctl.
prep_run() {
  launcher_for /usr/bin/firefox; rm -f "$T/calls"; "$T/home/.local/bin/vmb-testvm-testpkg" 'two words' 2>/dev/null
  local cmd; cmd=$(grep '^sh -c ' "$T/calls"); [[ $cmd != *"\$'"* ]] || return 1   # no bash-only $'...' quoting
  eval "set -- $cmd"
  mkdir -p "$T/gstubs"; rm -f "$T/gcalls"
  for c in systemctl busctl; do printf '#!/bin/bash\nprintf "%%s\\n" "%s $*" >> "%s/gcalls"\n' "$c" "$T" > "$T/gstubs/$c"; chmod +x "$T/gstubs/$c"; done
  printf '#!/bin/bash\nprintf "ran %%s|%%s\\n" "$1" "$2" >> "%s/gcalls"\n' "$T" > "$T/gstubs/browser"; chmod +x "$T/gstubs/browser"
  PATH="$T/gstubs:$PATH" WAYLAND_DISPLAY=wayland-abc123 sh -c "$3" sh "$T/gstubs/browser" "two words" "x"
  grep -Fqx 'systemctl --user import-environment WAYLAND_DISPLAY' "$T/gcalls" \
    && grep -q 'busctl --user call org.freedesktop.DBus .* UpdateActivationEnvironment a{ss} 1 WAYLAND_DISPLAY wayland-abc123' "$T/gcalls" \
    && grep -Fqx 'systemctl --user reset-failed xdg-desktop-portal*.service' "$T/gcalls" \
    && grep -Fqx 'systemctl --user try-restart xdg-desktop-portal-gtk.service' "$T/gcalls" \
    && [ "$(tail -1 "$T/gcalls")" = "ran two words|x" ]
}
export -f prep_run
check "the browser starts after the guest's systemd and D-Bus learn this connection's display (file chooser portal)" prep_run
check "the launcher logs in with the browser key, not the admin key (#7)" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls && $L && grep -qx \$T/bkey \$T/calls && ! grep -qx \$T/key \$T/calls && grep -qx StrictHostKeyChecking=yes \$T/calls"
for evil in '/usr/bin/firefox;touch${IFS}/tmp/pwned' '$(touch /tmp/pwned)' '`touch /tmp/pwned`' \
            '/usr/bin/a|sh' '/usr/bin/a&&id' 'firefox"' "firefox'" '../../bin/sh' 'fire fox' \
            '-A' '-oProxyCommand=id' '/usr/bin/-x' 'bin/-X' '.hidden/x' '/usr//bin/x'; do
  check "a start command with shell characters is refused: $(printf '%q' "$evil")" \
    bash -c '! out=$(launcher_for "$1" 2>&1) && grep -q "refusing the start command" <<< "$out"' _ "$evil"
  check "  ...and no launcher is written" bash -c "[ ! -e $L ]"
done
# The VM answers one value per line, so a newline in a value shifts the rest: the shifted
# values are still checked.
check "an extra line from the VM shifts the values, and the shifted command is refused" \
  bash -c "! out=\$(launcher_for /usr/bin/firefox \$'Evil\nExec=/bin/sh -c pwned' 2>&1) && grep -q 'refusing the start command' <<< \"\$out\" && [ ! -e $L ]"
check "a name with control characters (escape sequences, CR, tab) is cleaned in the menu entry" \
  bash -c "launcher_for /usr/bin/firefox \$'Evil\033]0;x\a\r\tName' && grep -qx 'Name=Evil]0;xName (testvm)' $D && [ \$(wc -l < $D) = 9 ]"
check "a window class with shell characters falls back to the command's name" \
  bash -c "launcher_for /usr/bin/firefox Firefox 'x;y' && grep -qx StartupWMClass=firefox $D"
check "the menu entry's Exec is the launcher, quoted for the .desktop format" \
  bash -c "launcher_for /usr/bin/firefox && grep -qx \"Exec=\\\"\$T/home/.local/bin/vmb-testvm-testpkg\\\"\" $D"
check "desktop_quote escapes quotes, backslashes, backticks and dollars" \
  bash -c 'source ./vm-browser.sh; [ "$(desktop_quote "/a b/\"\\\`\$x")" = "\"/a b/\\\"\\\\\\\`\\\$x\"" ]'
check "the launcher's VM name is a quoted value, not code" \
  bash -c 'launcher_for /usr/bin/firefox "" "" "a b'"'"'\$(id)" && bash -n "$T/home/.local/bin/vmb-a b'"'"'\$(id)-testpkg" && rm -f "$T/calls" && "$T/home/.local/bin/vmb-a b'"'"'\$(id)-testpkg" && grep -qx "a b'"'"'\$(id)" "$T/calls"'
fails "a package name with shell characters is refused" \
  bash -c 'source ./vm-browser.sh; NAME=t; make_launcher "x;id"'
check "clean_text drops control characters and newlines" \
  bash -c 'source ./vm-browser.sh; [ "$(printf "a\033[2Jb\nc" | clean_text)" = "a[2Jbc" ]'
check "clean_text drops C1 controls (8-bit CSI) but keeps other UTF-8 text" \
  bash -c 'source ./vm-browser.sh; [ "$(printf "a\xc2\x9b2Jb\xc3\xa9" | clean_text)" = "$(printf "a2Jb\xc3\xa9")" ]'
check "plain command paths are accepted" \
  bash -c 'source ./vm-browser.sh; for p in /usr/bin/firefox /opt/google/chrome/google-chrome brave-browser /usr/lib64/c++/x_y.sh; do safe_path "$p" || exit 1; done'

# waypipe --secctx (#3). Whether the compositor offers wp_security_context_v1 is probed on the
# desktop with a local "waypipe client". The stub fails that probe like waypipe on GNOME when
# NOSECCTX is set; otherwise its probe stays up with its socket, like waypipe on Sway.
cat > "$T/stubs/waypipe" <<'STUB'
#!/bin/bash
printf '%s\n' waypipe "$@" -- >> "$T/calls"
if [ "${*: -1}" = client ]; then
  [ -z "${NOSECCTX:-}" ] || { echo 'Error: "src/secctx.rs:56: Compositor did not provide wp_security_context_manager_v1 global"' >&2; exit 1; }
  while [ $# -gt 0 ]; do [ "$1" = -s ] && touch "$2"; shift; done; echo $$ > "$T/probe-pid"; exec sleep 30
fi
[ -z "${VM_SAYS:-}" ] || echo "$VM_SAYS" >&2   # what the VM prints on the ssh connection
exit "${BROWSER_EXIT:-0}"
STUB
# runs: the waypipe calls that ran the browser (not the probe), one line each.
runs() { awk '/^waypipe$/{c=""; r=1; next} /^--$/{if(r) print c; r=0; next} {c=c" "$0}' "$T/calls" | grep -v ' client$'; }
export -f runs
check "the launcher asks for a security context named after the VM where the compositor offers one" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls && $L && [ \$(runs | wc -l) = 1 ] && runs | grep -q -- ' --secctx vm-browser.testvm '"
check "without the protocol (GNOME) the launcher runs waypipe once, without --secctx" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls && NOSECCTX=1 $L && [ \$(runs | wc -l) = 1 ] && ! runs | grep -q -- --secctx"
check "a VM that prints waypipe's no-secctx error and fails gets no second run without --secctx" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls && ! VM_SAYS='Error: \"src/secctx.rs:56: Compositor did not provide wp_security_context_manager_v1 global\"' BROWSER_EXIT=1 $L 2>/dev/null && [ \$(runs | wc -l) = 1 ] && runs | grep -q -- --secctx"
check "a browser that exits with an error is not started a second time" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls && ! BROWSER_EXIT=3 $L && [ \$(runs | wc -l) = 1 ]"
check "a browser that crashes is reported once, with its exit code; a normal close says nothing" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls \$T/desktop-calls && ! BROWSER_EXIT=134 $L 2>/dev/null && [ \$(grep -c abnormally \$T/desktop-calls) = 1 ] && grep -q 'Exit code 134' \$T/desktop-calls && rm -f \$T/desktop-calls && $L && [ ! -e \$T/desktop-calls ]"
check "an ssh failure (255) is reported as an unreachable VM, not as a browser crash" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls \$T/desktop-calls && ! BROWSER_EXIT=255 $L 2>/dev/null && grep -q 'Could not reach VM' \$T/desktop-calls && ! grep -q abnormally \$T/desktop-calls"
check "the probe's local waypipe client is stopped" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls \$T/probe-pid && $L && [ -s \$T/probe-pid ] && ! kill -0 \$(cat \$T/probe-pid) 2>/dev/null"

# Stopping the VM when the last launcher closes (#9). The stub waypipe can keep a "window"
# open for BROWSER_SECONDS.
cat > "$T/stubs/waypipe" <<'STUB'
#!/bin/bash
printf '%s\n' waypipe "$@" -- >> "$T/calls"
[ "${*: -1}" != client ] || exit 1   # the --secctx probe: a compositor without it
sleep "${BROWSER_SECONDS:-0}"
STUB
check "closing the only browser shuts the VM down" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls && XDG_RUNTIME_DIR=\$T/run1 $L && grep -A1 -x virsh \$T/calls | grep -qx shutdown"
check "closing one of two browsers leaves the VM running; closing the second stops it" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls && export XDG_RUNTIME_DIR=\$T/run2 && (BROWSER_SECONDS=3 $L &) && sleep 1 && $L && ! grep -qx shutdown \$T/calls && sleep 4 && [ \$(grep -cx shutdown \$T/calls) = 1 ]"
check "a launcher that died doesn't keep the VM running" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls && mkdir -p -m 700 \$T/run3/vm-browser-testvm && touch \$T/run3/vm-browser-testvm/session.999999 && XDG_RUNTIME_DIR=\$T/run3 $L && grep -qx shutdown \$T/calls"
check "VMB_KEEP_RUNNING=1 leaves the VM running" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls && XDG_RUNTIME_DIR=\$T/run4 VMB_KEEP_RUNNING=1 $L && ! grep -qx shutdown \$T/calls"
check "a running update (oneshot: activating) keeps the VM up until it finishes" \
  bash -c "launcher_for /usr/bin/firefox && grep -q 'activating|active' \$T/home/.local/bin/vmb-testvm-testpkg"

# A guest that ignores the shutdown request is switched off (#9). The stub virsh always says
# "running", so after the (shortened) wait the launcher must call destroy; with another
# launcher open it must not.
check "a VM that ignores the shutdown is switched off after the wait" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls && XDG_RUNTIME_DIR=\$T/run5 $L 2>/dev/null && grep -A1 -x virsh \$T/calls | grep -qx destroy"
check "...but not while another launcher of the VM is open" \
  bash -c "launcher_for /usr/bin/firefox && rm -f \$T/calls && export XDG_RUNTIME_DIR=\$T/run6 && (BROWSER_SECONDS=4 $L 2>/dev/null &) && sleep 1 && $L 2>/dev/null && ! grep -qx destroy \$T/calls && ! grep -qx shutdown \$T/calls"

desktop_isolated() {
  local c
  for c in notify-send zenity kdialog; do [ "$(command -v "$c")" = "$T/desktop-stubs/$c" ] || return 1; done
  [ -z "${DBUS_SESSION_BUS_ADDRESS:-}${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]
}
export -f desktop_isolated
check "the desktop tools the checks can reach are the recording stubs, and no session bus or display is set" desktop_isolated


# A stale guest clock (the VM was paused, or restored from a saved state): the launcher waits
# for the guest to correct it, then warns and starts the browser anyway. What the VM answers to
# the clock check is hostile input and is only ever read as a number.
clock_run() {   # clock_run ANSWER: runs the launcher with a VM that answers ANSWER; stderr in $T/err
  launcher_for /usr/bin/firefox; rm -f "$T/calls" "$T/desktop-calls"
  GUEST_CLOCK=$1 VMB_CLOCK_WAIT=0 "$T/home/.local/bin/vmb-testvm-testpkg" 2> "$T/err"
}
export -f clock_run
check "a right guest clock: the browser starts with no warning" \
  bash -c 'clock_run now && grep -q "^sh -c " $T/calls && ! grep -q clock $T/err'
check "a stale guest clock: a warning, and the browser still starts" \
  bash -c 'clock_run 1700000000 && grep -q "clock differs" $T/err && grep -q "^sh -c " $T/calls'
check "a guest clock in the future is reported too" \
  bash -c 'clock_run 4000000000 && grep -q "clock differs" $T/err'
check "a small difference is left alone" \
  bash -c 'clock_run $(( $(date +%s) - 5 )) && ! grep -q clock $T/err'
check "shell code as the clock answer is never run and counts as no answer" \
  bash -c "clock_run 'a[\$(touch \$T/pwned)]' && [ ! -e \$T/pwned ] && ! grep -q clock \$T/err && grep -q '^sh -c ' \$T/calls"
check "an overlong number as the clock answer counts as no answer" \
  bash -c 'clock_run 99999999999999999999999999 && ! grep -q clock $T/err'
check "setup_clock lets chrony step at any time from the desktop clock device" \
  bash -c 'source ./vm-browser.sh; vmsh() { cat; }; out=$(setup_clock) && grep -q "makestep 1 -1" <<< "$out" && grep -q "refclock PHC /dev/ptp_kvm" <<< "$out" && grep -q "^echo ptp_kvm\|ptp_kvm > /etc/modules-load.d" <<< "$out"'

# #46: a VM that is going down refuses logins; the launcher waits for it, says so on the desktop,
# and says so too when it gives up. REFUSE is the number of logins the stub VM refuses first,
# with pam_nologin's text; DEAD=1 makes it never answer.
restart_env() {
  launcher_for /usr/bin/firefox; rm -f "$T/calls" "$T/notes" "$T/refused"
  cat > "$T/stubs/notify-send" <<'STUB'
#!/bin/bash
printf '%s|' "$@" >> "$T/notes"; echo >> "$T/notes"
STUB
  chmod +x "$T/stubs/notify-send"
  cat > "$T/rstubs-ssh" <<'STUB'
#!/bin/bash
printf '%s\n' ssh "$@" -- >> "$T/calls"
case "${*: -1}" in *is-active\ dnf*) exit 1;; *needs-restarting*) exit "${NEEDS_RESTART:-0}";; esac
case "$*" in
  *"is-active --quiet vm-browser-netguard.service")
    [ -z "${DEAD:-}" ] || { echo "ssh: connect to host 127.0.0.1 port 2299: Connection refused" >&2; exit 255; }
    n=$(cat "$T/refused" 2>/dev/null || echo 0)
    if [ "$n" -lt "${REFUSE:-0}" ]; then
      echo $((n+1)) > "$T/refused"
      printf 'System is going down. Unprivileged users are not permitted to log in anymore. For technical details, see pam_nologin(8).\n\033]0;x\007$(touch %s/pwned)\n' "$T" >&2
      exit 255
    fi;;
  *" date +%s") date +%s;;
esac
STUB
  chmod +x "$T/rstubs-ssh"; mkdir -p "$T/rstubs"; cp "$T/rstubs-ssh" "$T/rstubs/ssh"
}
export -f restart_env
check "a VM that refuses logins because it is going down is waited for, with one notice on the desktop, and the browser then starts" \
  bash -c "restart_env && PATH=\$T/rstubs:\$PATH REFUSE=3 VMB_RESTART_POLL=0 $L 2>\$T/err && grep -q '^sh -c ' \$T/calls && [ \"\$(grep -c 'is restarting' \$T/notes)\" = 1 ] && grep -q 'is restarting; waiting' \$T/err && [ ! -e \$T/pwned ]"
check "while the VM refuses logins the launcher asks every 15 s, not every 2 (no penalty from the VM's SSH server)" \
  bash -c "restart_env && grep -q 'pause=\${VMB_RESTART_POLL:-15}' $L && s=\$SECONDS && PATH=\$T/rstubs:\$PATH REFUSE=2 VMB_RESTART_POLL=3 $L 2>/dev/null && [ \$((SECONDS-s)) -ge 6 ]"
check "the wait for a restarting VM is longer than the wait for one that does not answer" \
  bash -c "restart_env && s=\$SECONDS; PATH=\$T/rstubs:\$PATH REFUSE=4 VMB_START_WAIT=2 VMB_RESTART_POLL=1 $L 2>/dev/null && [ \$((SECONDS-s)) -ge 4 ] && grep -q '^sh -c ' \$T/calls"
check "a VM that never answers ends the launcher with an error and a notice on the desktop, and no browser" \
  bash -c "restart_env; PATH=\$T/rstubs:\$PATH DEAD=1 VMB_START_WAIT=3 $L 2>\$T/err; rc=\$?; [ \$rc = 1 ] && grep -q 'Could not start the browser in VM testvm' \$T/notes && grep -q 'not reachable' \$T/err && ! grep -q '^sh -c ' \$T/calls && ! grep -q 'is restarting' \$T/notes && ! compgen -G \"\$T/home/vm-browser-testvm/session.*\" >/dev/null"
check "a VM that was restarting and did not come back says that" \
  bash -c "restart_env; PATH=\$T/rstubs:\$PATH REFUSE=999 VMB_RESTART_WAIT=2 VMB_RESTART_POLL=1 $L 2>/dev/null; [ \$? = 1 ] && grep -q 'was restarting and did not come back' \$T/notes"
check "a VM that is kept running is restarted when its last browser closes, if it needs a restart" \
  bash -c "restart_env && PATH=\$T/rstubs:\$PATH VMB_KEEP_RUNNING=1 NEEDS_RESTART=1 $L 2>/dev/null && grep -qx reboot \$T/calls && ! grep -qx shutdown \$T/calls"
check "a VM that is kept running and needs no restart is left alone; so is one that could not be asked" \
  bash -c "restart_env && PATH=\$T/rstubs:\$PATH VMB_KEEP_RUNNING=1 NEEDS_RESTART=0 $L 2>/dev/null && ! grep -qxE 'reboot|shutdown' \$T/calls && rm -f \$T/calls && PATH=\$T/rstubs:\$PATH VMB_KEEP_RUNNING=1 NEEDS_RESTART=255 $L 2>/dev/null; ! grep -qxE 'reboot|shutdown' \$T/calls"
check "a VM that is shut down when its last browser closes is not restarted first" \
  bash -c "restart_env && PATH=\$T/rstubs:\$PATH NEEDS_RESTART=1 $L 2>/dev/null && grep -qx shutdown \$T/calls && ! grep -qx reboot \$T/calls"
check "automatic updates never restart a VM themselves, persistent or disposable, and the guest keeps its journal" \
  bash -c 'source ./vm-browser.sh; UPDATE=0; for w in 0 1; do WANT_DISPOSABLE=$w; out=$(vmsh() { cat; }; setup_updates); grep -q "reboot = never" <<< "$out" && ! grep -q when-needed <<< "$out" && grep -q "Storage=persistent" <<< "$out" && grep -q "SystemMaxUse=100M" <<< "$out" || exit 1; done'

# The guest's clock watcher (written by setup_clock): it restarts chronyd when chrony's reading of
# the desktop's clock (source PHC0) is more than a second off. What chronyc prints is read only as
# a number. Run here with stub chronyc, systemctl, logger and sleep; the stub sleep ends the loop
# on its second call.
watch_run() {   # watch_run OFFSET: runs the watcher once; $T/watch/calls lists systemctl and logger calls
  rm -rf "${T:?}/watch"; mkdir -p "$T/watch/bin"
  bash -c 'source ./vm-browser.sh; vmsh() { cat; }; setup_clock' | sed -n "/<<'WATCH'/,/^WATCH\$/p" | sed '1d;$d' > "$T/watch/watcher"
  [ -s "$T/watch/watcher" ] || return 1
  printf '#!/bin/bash\nprintf "%%s\\n" "$OFFSET_LINE"\n' > "$T/watch/bin/chronyc"
  printf '#!/bin/bash\necho "$(basename "$0") $*" >> "%s/watch/calls"\n' "$T" > "$T/watch/bin/systemctl"
  cp "$T/watch/bin/systemctl" "$T/watch/bin/logger"
  printf '#!/bin/bash\nn=$(cat "%s/watch/n" 2>/dev/null || echo 0); echo $((n+1)) > "%s/watch/n"; [ "$n" -lt 1 ]\n' "$T" "$T" > "$T/watch/bin/sleep"
  chmod +x "$T"/watch/bin/*
  : > "$T/watch/calls"
  OFFSET_LINE=$1 PATH="$T/watch/bin:$PATH" bash "$T/watch/watcher" || true   # the stub sleep ends the loop with a failure
}
export -f watch_run
check "the clock watcher restarts chronyd when the desktop clock reading is off by more than a second" \
  bash -c 'watch_run "#,*,PHC0,0,0,377,0,-3600.5,0.0" && grep -q "^systemctl restart chronyd" $T/watch/calls && grep -q "^logger " $T/watch/calls'
check "the clock watcher restarts chronyd for an offset far in the future too" \
  bash -c 'watch_run "#,*,PHC0,0,0,377,0,86400,0.0" && grep -q "^systemctl restart chronyd" $T/watch/calls'
check "the clock watcher leaves a small offset alone" \
  bash -c 'watch_run "#,*,PHC0,0,0,377,0,0.4,0.0" && [ ! -s $T/watch/calls ]'
check "the clock watcher ignores an offset reported by another source" \
  bash -c 'watch_run "^,*,time.example,2,6,377,0,-3600,0.0" && [ ! -s $T/watch/calls ]'
check "the clock watcher never acts on text that is not a number" \
  bash -c "watch_run '#,*,PHC0,0,0,377,0,a[\$(touch \$T/pwned)],0.0' && [ ! -e \$T/pwned ] && [ ! -s \$T/watch/calls ]"
