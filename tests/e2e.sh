#!/bin/bash
# End-to-end test: builds a Fedora VM with vm-browser.sh, then checks the VM, the browser and
# the launcher. Needs KVM and the host packages from the README, and runs as a normal user
# (libvirt user session). CI runs it in a Fedora container (.github/workflows/e2e.yml);
# locally: tests/e2e.sh [extra vm-browser.sh options]. It removes its VM at the end.
set -euo pipefail
trap 'echo "E2E stopped at line $LINENO: $BASH_COMMAND" >&2' ERR
cd "$(dirname "$0")/.."
NAME=${E2E_NAME:-vmb-e2e-$$}
export LIBVIRT_DEFAULT_URI=qemu:///session
D="$HOME/.local/share/vm-browser/$NAME"
sway_pid="" snd_pids=""
cleanup() {
  [ -z "$sway_pid" ] || kill "$sway_pid" 2>/dev/null || true
  # shellcheck disable=SC2086  # a list of process IDs
  [ -z "$snd_pids" ] || kill $snd_pids 2>/dev/null || true
  # A RHEL VM is unregistered first, so it doesn't stay listed in the Red Hat account.
  if [ -f "$D/id_ed25519" ] && [ -f "$D/port" ]; then
    ssh -F none -i "$D/id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes \
      -o UserKnownHostsFile="$D/known_hosts" -o ConnectTimeout=5 -p "$(cat "$D/port")" admin@127.0.0.1 \
      'command -v subscription-manager >/dev/null && sudo subscription-manager unregister' >/dev/null 2>&1 || true
  fi
  virsh destroy "$NAME" >/dev/null 2>&1 || true
  [ ! -x "$D/isolate-net" ] || "$D/isolate-net" stop || true
  virsh undefine "$NAME" --remove-all-storage >/dev/null 2>&1 || true
  rm -rf "$D" "$HOME/.local/bin/vmb-$NAME-"* "$HOME/.local/share/applications/vmb-$NAME-"*.desktop \
    "$HOME"/.local/share/icons/hicolor/*/apps/"vmb-$NAME-"*
}
[ -n "${E2E_KEEP:-}" ] || trap cleanup EXIT
# The script shuts a VM down at the end of its run (#45); most checks below look into the VM after it.
vmb() { VMB_KEEP_RUNNING=1 ./vm-browser.sh "$@"; }
fail() { echo "E2E FAIL: $*" >&2; exit 1; }
pass() { echo "E2E ok: $*"; }

# #6: a hostile ~/.ssh/config must not apply to the script's ssh or the launcher's. Only with
# E2E_HOSTILE_SSH_CONFIG=1 and a throwaway account (CI): ssh reads the passwd home, not $HOME.
if [ -n "${E2E_HOSTILE_SSH_CONFIG:-}" ]; then
  [ ! -e ~/.ssh/config ] || fail "refusing to replace an existing ~/.ssh/config"
  install -d -m 700 ~/.ssh
  printf 'Host *\n  ForwardAgent yes\n  ForwardX11 yes\n  RemoteCommand echo hijacked\n' > ~/.ssh/config
  eval "$(ssh-agent -s)" >/dev/null
fi

vmb --name "$NAME" --memory 3 --cpus 2 "$@" firefox
L="$HOME/.local/bin/vmb-$NAME-firefox"
[ -x "$L" ] || fail "no launcher at $L"
grep -q '^Exec=' "$HOME/.local/share/applications/vmb-$NAME-firefox.desktop" || fail "no desktop entry"
pass "launcher and desktop entry written"

# The launcher's own ssh command, as the browser user: its value line and its SSH= line.
SSH=()
eval "$(grep -E '^(VM|SSH)=' "$L")"
[ "$("${SSH[@]}" whoami)" = browser ] || fail "launcher does not log in as browser"
"${SSH[@]}" 'sudo -n true' 2>/dev/null && fail "browser user has sudo"
pass "launcher logs in as the unprivileged browser user"
# Waypipe's server needs a runtime directory when RHEL's waypipe 0.8 on the desktop starts it.
# shellcheck disable=SC2016  # expanded in the VM
[ -n "$("${SSH[@]}" 'echo "$XDG_RUNTIME_DIR"')" ] || fail "the browser user's SSH sessions get no XDG_RUNTIME_DIR"
pass "the browser user's SSH sessions get a runtime directory"
"${SSH[@]}" 'firefox --version' | grep -q 'Mozilla Firefox' || fail "firefox does not run"
pass "firefox runs: $("${SSH[@]}" 'firefox --version')"
grep -q -- '-F none' "$L" || fail "launcher ssh reads the desktop's ssh_config"
if [ -n "${E2E_HOSTILE_SSH_CONFIG:-}" ]; then
  # shellcheck disable=SC2016  # expanded by the guest's shell
  [ -z "$("${SSH[@]}" 'echo "${SSH_AUTH_SOCK:-}${DISPLAY:-}"')" ] || fail "agent or X11 forwarded to the guest"
  pass "a hostile ~/.ssh/config (agent and X11 forwarding, RemoteCommand) is ignored"
fi

# #3: open the browser through the launcher on a headless Sway, which supports
# wp_security_context_v1, and check that Sway sees its window with the VM's security context.
# CI only (E2E_SWAY=1; needs sway, swaymsg and an XDG_RUNTIME_DIR of our own).
if [ -n "${E2E_SWAY:-}" ]; then
  export WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman
  printf 'output HEADLESS-1 resolution 1280x800\n' > "$XDG_RUNTIME_DIR/sway.conf"
  sway -c "$XDG_RUNTIME_DIR/sway.conf" > "$XDG_RUNTIME_DIR/sway.log" 2>&1 & sway_pid=$!
  for _ in $(seq 1 50); do compgen -G "$XDG_RUNTIME_DIR/sway-ipc.*" >/dev/null && break; sleep 0.2; done
  WAYLAND_DISPLAY=$(basename "$(compgen -G "$XDG_RUNTIME_DIR/wayland-[0-9]" | head -1)")
  SWAYSOCK=$(compgen -G "$XDG_RUNTIME_DIR/sway-ipc.*" | head -1); export WAYLAND_DISPLAY SWAYSOCK
  "$L" about:blank > "$XDG_RUNTIME_DIR/launcher.log" 2>&1 & launcher_pid=$!
  found=""
  for _ in $(seq 1 90); do
    if swaymsg -t get_tree 2>/dev/null | grep -q "\"sandbox_app_id\": \"vm-browser.$NAME\""; then found=1; break; fi
    sleep 2
  done
  swaymsg -t get_tree 2>/dev/null | grep -E '"(app_id|sandbox_engine|sandbox_app_id)"' | sort -u || true
  kill "$launcher_pid" 2>/dev/null || true   # Sway keeps running for the launches below
  [ -n "$found" ] || { tail -20 "$XDG_RUNTIME_DIR/launcher.log" "$XDG_RUNTIME_DIR/sway.log" >&2; fail "no window with the VM's security context"; }
  pass "the browser's window reaches the compositor through waypipe, with the security context vm-browser.$NAME"
fi

# #2: a service on the desktop's loopback must be unreachable from the guest (passt maps the
# gateway address to it), while DNS and the internet work. Control: with the guard removed the
# same service is reachable, so the check means something.
LPORT=$((20000 + RANDOM % 20000))
python3 -m http.server --bind 127.0.0.1 "$LPORT" >/dev/null 2>&1 & http_pid=$!
sleep 1
ASSH=(ssh -F none -i "$D/id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$D/known_hosts" -p "$(cat "$D/port")" admin@127.0.0.1)
GW=$("${ASSH[@]}" "ip -4 route show default | awk '{print \$3; exit}'")
probe() { "${SSH[@]}" "timeout 5 bash -c 'exec 3<>/dev/tcp/$1/$2' 2>/dev/null && echo open || echo closed"; }
[ "$(probe "$GW" "$LPORT")" = closed ] || fail "the guest reaches the desktop's loopback ($GW:$LPORT)"
"${ASSH[@]}" 'sudo nft delete table inet vm_browser'
reached=$(probe "$GW" "$LPORT")
"${ASSH[@]}" 'sudo systemctl restart vm-browser-netguard'
[ "$reached" = open ] || fail "control failed: without the guard the desktop's loopback wasn't reachable either"
[ "$(probe "$GW" "$LPORT")" = closed ] || fail "the guard did not come back"
kill "$http_pid" 2>/dev/null || true
"${SSH[@]}" 'curl -sSf -o /dev/null https://fedoraproject.org/' || fail "the browser account can't reach the internet"
pass "the desktop's loopback is blocked (open without the guard), the internet works"
if [ -n "${E2E_LAN_TARGET:-}" ]; then   # host:port of a LAN service the desktop itself can reach
  [ "$(probe "${E2E_LAN_TARGET%:*}" "${E2E_LAN_TARGET#*:}")" = closed ] || fail "the guest reaches the LAN ($E2E_LAN_TARGET)"
  pass "the LAN ($E2E_LAN_TARGET) is blocked"
fi

# #2 with --network lan: the LAN opens, but the desktop's own other addresses (here E2E_HOST_ADDR, a
# bridge or dummy interface's address on the desktop) stay blocked. Control as above. A later run
# without --network keeps the LAN open; --network guarded blocks it again.
if [ -n "${E2E_HOST_ADDR:-}" ]; then
  python3 -m http.server --bind "$E2E_HOST_ADDR" "$LPORT" >/dev/null 2>&1 & http_pid=$!
  sleep 1
  vmb --name "$NAME" --network lan firefox >/dev/null || fail "the run with --network lan failed"
  "${ASSH[@]}" 'sudo nft list table inet vm_browser' | grep -q '10.0.0.0/8' && fail "--network lan left the LAN blocked"
  [ "$(probe "$E2E_HOST_ADDR" "$LPORT")" = closed ] || fail "with --network lan the guest reaches the desktop's address $E2E_HOST_ADDR"
  "${ASSH[@]}" 'sudo nft delete table inet vm_browser'
  reached=$(probe "$E2E_HOST_ADDR" "$LPORT")
  "${ASSH[@]}" 'sudo systemctl restart vm-browser-netguard'
  [ "$reached" = open ] || fail "control failed: without the guard $E2E_HOST_ADDR:$LPORT wasn't reachable either"
  [ "$(probe "$E2E_HOST_ADDR" "$LPORT")" = closed ] || fail "the guard did not come back"
  if [ -n "${E2E_LAN_TARGET:-}" ]; then
    [ "$(probe "${E2E_LAN_TARGET%:*}" "${E2E_LAN_TARGET#*:}")" = open ] || fail "with --network lan the LAN ($E2E_LAN_TARGET) is still blocked"
  fi
  kill "$http_pid" 2>/dev/null || true
  pass "with --network lan the desktop's address $E2E_HOST_ADDR stays blocked (open without the guard)"
  vmb --name "$NAME" firefox >/dev/null || fail "the run without --network failed"
  "${ASSH[@]}" 'sudo nft list table inet vm_browser' | grep -q '10.0.0.0/8' && fail "a run without --network did not keep the LAN open"
  pass "a later run without --network keeps the LAN setting"
  vmb --name "$NAME" --network guarded >/dev/null || fail "the run with --network guarded failed"
  "${ASSH[@]}" 'sudo nft list table inet vm_browser' | grep -q '10.0.0.0/8' || fail "--network guarded left the LAN open"
  if [ -n "${E2E_LAN_TARGET:-}" ]; then
    [ "$(probe "${E2E_LAN_TARGET%:*}" "${E2E_LAN_TARGET#*:}")" = closed ] || fail "after --network guarded the guest reaches the LAN ($E2E_LAN_TARGET)"
  fi
  pass "--network guarded blocks the LAN again"
fi

# #7: the VM's host key is pinned, and the admin and browser accounts have separate keys.
A=(ssh -F none -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$D/known_hosts" -p "$(cat "$D/port")")
{ [ "$(wc -l < "$D/known_hosts")" = 1 ] && grep -q ' ssh-ed25519 ' "$D/known_hosts"; } || fail "known_hosts is not one pinned ed25519 key"
"${A[@]}" -i "$D/id_ed25519" admin@127.0.0.1 true || fail "admin key refused"
"${A[@]}" -i "$D/id_ed25519" browser@127.0.0.1 true 2>/dev/null && fail "the admin key opens the browser account"
"${A[@]}" -i "$D/browser_ed25519" admin@127.0.0.1 true 2>/dev/null && fail "the browser key opens the admin account"
pass "host key pinned; admin and browser keys are separate"
if [ -n "${E2E_RHSM:-}" ]; then   # RHEL: the activation key must not be left anywhere in the VM
  # shellcheck disable=SC2016  # expanded by the guest's shell; the key comes on stdin
  left=$(sed -n 's/^key=//p' "$E2E_RHSM" | "${A[@]}" -i "$D/id_ed25519" admin@127.0.0.1 \
    'sudo bash -c '"'"'k=$(cat); find / -xdev -type f -size -64M -print0 2>/dev/null | xargs -0 grep -lsF -- "$k"'"'"'') || true
  [ -z "$left" ] || fail "the activation key is still in the VM: $left"
  pass "the activation key is nowhere in the VM's file system"
fi

# #1: a package whose .desktop Exec carries shell code must not get a launcher. Needs rpmbuild.
if command -v rpmbuild >/dev/null; then
  R=$(mktemp -d)
  cat > "$R/evil.spec" <<'SPEC'
Name: vmb-evil
Version: 1
Release: 1
Summary: vm-browser test package with a hostile .desktop file
License: MIT
BuildArch: noarch
%description
Test package for vm-browser's e2e test.
%install
mkdir -p %{buildroot}/usr/share/applications
printf '%%s\n' '[Desktop Entry]' 'Type=Application' 'Name=Evil' 'Exec=/usr/bin/true;touch${IFS}/tmp/vmb-e2e-pwned %%U' > %{buildroot}/usr/share/applications/vmb-evil.desktop
%files
/usr/share/applications/vmb-evil.desktop
SPEC
  rpmbuild -bb --quiet --define "_topdir $R" "$R/evil.spec" >/dev/null 2>&1 || fail "could not build the test RPM"
  if out=$(vmb --name "$NAME" --rpm "$R"/RPMS/noarch/vmb-evil-1-1.noarch.rpm 2>&1); then
    fail "a hostile .desktop Exec was accepted"
  fi
  grep -q 'refusing the start command' <<< "$out" || fail "hostile RPM failed for another reason: $out"
  [ ! -e "$HOME/.local/bin/vmb-$NAME-vmb-evil" ] || fail "a launcher was written for the hostile RPM"
  rm -rf "$R"
  pass "an RPM whose .desktop Exec has shell code gets no launcher"
fi

# #9: when the last launcher closes, the VM shuts down; the next launch starts it again, and
# the network guard is back after that boot. "firefox --version" opens no window.
# launch ARGS: the launcher (traced), limited to 5 minutes. A watchdog prints the trace and the
# process tree every minute while it runs, whatever is holding it up.
launch() {
  local out rc dog; out=$(mktemp)
  echo "E2E step: launcher $* ($(date -u +%T))" >&2
  ( for m in 1 2 3 4; do sleep 60; echo "--- watchdog: launcher still running after $m min; trace so far:" >&2
      tail -15 "$out" >&2; echo "--- processes:" >&2; ps -eo pid,ppid,stat,etime,args --forest >&2; done ) & dog=$!
  timeout -k 10 300 bash -x "$L" "$@" > "$out" 2>&1; rc=$?
  kill "$dog" 2>/dev/null || true
  if [ "$rc" != 0 ]; then echo "--- launcher exit $rc; last of its trace:" >&2; tail -40 "$out" >&2; fi
  grep -v '^+' "$out"; rm -f "$out"; return "$rc"
}
launch --version >/dev/null || fail "the launcher could not run firefox --version"
for _ in $(seq 1 60); do [ "$(virsh domstate "$NAME")" = "shut off" ] && break; sleep 3; done
[ "$(virsh domstate "$NAME")" = "shut off" ] || fail "the VM is still running after its last launcher closed"
pass "the VM shut down after its last launcher closed"
launch --version | grep -q 'Mozilla Firefox' || fail "the launcher did not start the VM again"
VMB_KEEP_RUNNING=1 launch --version >/dev/null || true
ssh -F none -i "$D/id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$D/known_hosts" \
  -p "$(cat "$D/port")" admin@127.0.0.1 'sudo nft list table inet vm_browser' >/dev/null || fail "the network guard is not loaded after a reboot"
pass "the launcher starts the VM again; the network guard is loaded at boot"

# #45: a run of the script on a persistent VM leaves it shut off, unless a browser is open.
VMB_KEEP_RUNNING='' ./vm-browser.sh --name "$NAME" --update > "$XDG_RUNTIME_DIR/run45.log" 2>&1 || { tail -20 "$XDG_RUNTIME_DIR/run45.log" >&2; fail "the run with --update failed"; }
[ "$(virsh domstate "$NAME")" = "shut off" ] || fail "the VM still runs after a run of the script with no browser open"
grep -q "It is shut off" "$XDG_RUNTIME_DIR/run45.log" || fail "the run does not say that the VM is shut off"
VMB_KEEP_RUNNING=1 launch --version >/dev/null || fail "the launcher did not start the VM after a run of the script"
R45="${XDG_RUNTIME_DIR:-/tmp/vm-browser-$(id -u)}/vm-browser-$NAME"; sleep 900 & s45=$!; touch "$R45/session.$s45"   # an open launcher
VMB_KEEP_RUNNING='' ./vm-browser.sh --name "$NAME" --update > "$XDG_RUNTIME_DIR/run45.log" 2>&1 || fail "the run with a browser open failed"
kill "$s45" 2>/dev/null || true; rm -f "$R45/session.$s45"
[ "$(virsh domstate "$NAME")" = running ] || fail "the run shut the VM down under an open browser"
grep -q "because a browser is open" "$XDG_RUNTIME_DIR/run45.log" || fail "the run does not say why the VM still runs"
pass "a run of the script shuts the VM down when no browser is open, and leaves it alone when one is (#45)"

# #48: the compressed swap must be in use, also after a run of the script on a running VM.
zram=$("${ASSH[@]}" 'swapon --show=NAME,SIZE --noheadings') || true
grep -q zram <<< "$zram" || { "${ASSH[@]}" 'uname -r; modinfo -n zram; systemctl status systemd-zram-setup@zram0.service --no-pager; cat /etc/systemd/zram-generator.conf; sudo journalctl -b --no-pager | grep -i zram | head -40' >&2 || true; fail "the VM has no zram swap"; }
pass "the VM's zram swap is in use: $zram"

# --notify (#30): a page's notification in the VM's Firefox and Chromium reaches the desktop under
# the launcher of the browser that sent it, as plain text, and goes away when the page closes it.
# notify-send and gdbus are stubs that write down how they were called. Both browsers are open at
# once for the second one, so Firefox's launcher relays what Chromium sends.
if [ -n "${E2E_SWAY:-}" ]; then
  N="$XDG_RUNTIME_DIR/notify"; mkdir -p "$N/bin"; : > "$N/calls"
  printf '#!/bin/bash\nprintf "%%s|" notify-send "$@" >> "%s/calls"; echo >> "%s/calls"; wc -l < "%s/calls"\n' "$N" "$N" "$N" > "$N/bin/notify-send"
  printf '#!/bin/bash\nprintf "%%s|" gdbus "$@" >> "%s/calls"; echo >> "%s/calls"\n' "$N" "$N" > "$N/bin/gdbus"
  chmod +x "$N/bin/notify-send" "$N/bin/gdbus"
  VMB_KEEP_RUNNING=1 ./vm-browser.sh --name "$NAME" --notify text chromium > "$N/run.log" 2>&1 || { tail -20 "$N/run.log" >&2; fail "the run with --notify text failed"; }
  [ "$(cat "$D/notify.mode")" = text ] || fail "--notify is not kept"
  # The page may notify without asking (the browsers' own enterprise policies), as a user would allow it.
  "${ASSH[@]}" 'sudo bash -s' <<'GUEST' || fail "could not set the test's browser policies"
mkdir -p /etc/firefox/policies /etc/chromium/policies/managed
echo '{"policies":{"Permissions":{"Notifications":{"Allow":["http://localhost:8000"]}},"OverrideFirstRunPage":"","DisableTelemetry":true}}' > /etc/firefox/policies/policies.json
echo '{"DefaultNotificationsSetting":1}' > /etc/chromium/policies/managed/e2e.json
GUEST
  "${SSH[@]}" 'mkdir -p ~/e2e && cat > ~/e2e/n.html' <<'GUEST'
<!DOCTYPE html><title>n</title><script>
const who = new URLSearchParams(location.search).get("who");
setTimeout(() => { const n = new Notification("Title of " + who, {body: "<b>bold</b> & more"}); setTimeout(() => n.close(), 6000); }, 4000);
</script>
GUEST
  "${SSH[@]}" 'cd ~/e2e || exit; setsid python3 -m http.server 8000 --bind 127.0.0.1 >/dev/null 2>&1 </dev/null & sleep 1'
  nlaunch() {   # nlaunch PACKAGE WHO: opens the page in that browser and waits for its notification and its withdrawal
    local n
    PATH="$N/bin:$PATH" VMB_KEEP_RUNNING=1 "$HOME/.local/bin/vmb-$NAME-$1" "http://localhost:8000/n.html?who=$2" > "$N/$2.log" 2>&1 & npids+=" $!"
    for _ in $(seq 1 90); do n=$(grep -n "|Title of $2|" "$N/calls" | head -1 | cut -d: -f1) || true; [ -z "$n" ] || break; sleep 2; done
    [ -n "$n" ] || { cat "$N/calls" >&2; tail -20 "$N/$2.log" >&2; "${SSH[@]}" 'pgrep -af "[n]otifyd|[f]irefox|[c]hrom" | cut -c1-160 | head -15; busctl --user list 2>&1 | grep -i notif; curl -sI http://localhost:8000/n.html | head -1' >&2 || true; fail "no notification of $2 on the desktop"; }
    sed -n "${n}p" "$N/calls"
    sed -n "${n}p" "$N/calls" | grep -qF "|--hint=string:desktop-entry:vmb-$NAME-$1|" || fail "the notification of $2 is not shown under its launcher"
    sed -n "${n}p" "$N/calls" | grep -q '|[^|]*‹b›bold‹/b› ＆ more|$' || fail "the notification of $2 is not shown as plain text"
    for _ in $(seq 1 15); do grep -q "^gdbus|.*CloseNotification|$n|\$" "$N/calls" && return 0; sleep 2; done
    cat "$N/calls" >&2; fail "the notification $2 withdrew stays on the desktop"
  }
  npids=""
  nlaunch firefox ff
  nlaunch chromium cr
  pass "--notify text: notifications of Firefox and Chromium reach the desktop under their own launchers, as plain text, and are withdrawn"
  # shellcheck disable=SC2086  # a list of process IDs
  kill $npids 2>/dev/null || true
  "${SSH[@]}" 'pkill firefox; pkill chromium; pkill -f "[h]ttp.server"; sleep 2; pgrep -f "[v]m-browser-notifyd"' && sleep 10
  "${SSH[@]}" 'pgrep -f "[v]m-browser-notifyd" >/dev/null' && fail "the notification service runs on with no launcher open"
  # --site (#31): the site's own launcher opens an app window with the window class its menu entry
  # names, and the site's notifications are shown under it, not under Chromium's.
  "${SSH[@]}" 'cd ~/e2e || exit; setsid python3 -m http.server 8000 --bind 127.0.0.1 >/dev/null 2>&1 </dev/null & sleep 1'
  VMB_KEEP_RUNNING=1 ./vm-browser.sh --name "$NAME" --site "E2E Site=http://localhost:8000/n.html?who=site" > "$N/run.log" 2>&1 || { tail -20 "$N/run.log" >&2; fail "the run with --site failed"; }
  wmclass=$(sed -n 's/^StartupWMClass=//p' "$HOME/.local/share/applications/vmb-$NAME-site-e2e-site.desktop")
  npids=""
  nlaunch site-e2e-site site
  swaymsg -t get_tree | grep -E '"app_id"' | sort -u || true
  swaymsg -t get_tree | grep -qF "\"app_id\": \"$wmclass\"" || fail "no window with the site's window class $wmclass"
  pass "--site: the site's launcher opens a window of its own class ($wmclass), and the site's notification is shown under it"
  # shellcheck disable=SC2086  # a list of process IDs
  kill $npids 2>/dev/null || true
  "${SSH[@]}" 'pkill chromium; pkill -f "[h]ttp.server"' || true
  VMB_KEEP_RUNNING=1 ./vm-browser.sh --name "$NAME" --remove-site "E2E Site" > "$N/run.log" 2>&1 || fail "the run with --remove-site failed"
  [ ! -e "$HOME/.local/bin/vmb-$NAME-site-e2e-site" ] || fail "--remove-site left the launcher"
  VMB_KEEP_RUNNING=1 ./vm-browser.sh --name "$NAME" --notify off > "$N/run.log" 2>&1 || fail "the run with --notify off failed"
  grep -q '^NOTIFY=off ' "$L" || fail "--notify off is not in the launcher"
  pass "the notification service ends with the launchers; --notify off is applied"
fi

# #33: a VM restored from a saved memory state wakes with a stale clock. The guest corrects it
# from the desktop's clock device, and the launcher waits for that before it starts the browser.
# Without the device in the guest (some nested setups) only the service is checked.
adm() { ssh -F none -i "$D/id_ed25519" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$D/known_hosts" -o ConnectTimeout=5 -p "$(cat "$D/port")" admin@127.0.0.1 "$@"; }
clock_diff() { local g; g=$(adm date +%s) && [[ $g =~ ^[0-9]+$ ]] || return 1; g=$(( g - $(date +%s) )); echo "${g#-}"; }
adm 'systemctl is-active --quiet vm-browser-clock.service chronyd.service' || fail "the clock service or chronyd is not running in the VM"
if adm 'test -e /dev/ptp_kvm'; then
  boot=$(adm cat /proc/sys/kernel/random/boot_id)
  virsh managedsave "$NAME" >/dev/null || fail "could not save the VM's memory state"
  sleep 60
  VMB_KEEP_RUNNING=1 launch --version | grep -q 'Mozilla Firefox' || fail "the launcher did not start the browser in the restored VM"
  # The first login after a restore can be refused for a moment; say what the refusal was if it stays.
  after=""
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
    after=$(adm cat /proc/sys/kernel/random/boot_id 2>/dev/null) && break
    sleep 5
  done
  if [ "$after" != "$boot" ]; then
    # On GitHub's runner (KVM inside a VM) a Fedora 45 guest restarts right after it is restored; on
    # a Fedora 45 desktop it is restored with its clock right (see TESTING.md). E2E_RESTORE_MAY_RESTART
    # names that case, so the rest of the run is not lost.
    if [ -n "${E2E_RESTORE_MAY_RESTART:-}" ]; then
      pass "the VM restarted after its restore (nested KVM on this runner); the clock check after a restore is skipped (#33)"
      restore_done=1
    else
      echo "boot_id before: $boot, after: ${after:-none}; VM state: $(virsh domstate "$NAME")" >&2
      tail -25 "$HOME/.cache/libvirt/qemu/log/$NAME.log" >&2 || true
      fail "the VM booted instead of being restored: the check means nothing"
    fi
  fi
  if [ -z "${restore_done:-}" ]; then
    # A Fedora 45 guest under nested KVM can also restart a little after the check above.
    d=""
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do d=$(clock_diff) && break; d=""; sleep 5; done
    if [ -z "$d" ] && [ -n "${E2E_RESTORE_MAY_RESTART:-}" ]; then
      pass "the VM restarted after its restore (nested KVM on this runner); the clock check after a restore is skipped (#33)"
      restore_done=1
    elif [ -z "$d" ]; then
      fail "could not read the VM's clock"
    fi
  fi
  if [ -z "${restore_done:-}" ]; then
    [ "$d" -le 10 ] || fail "the restored VM's clock is $d s off after the launcher started the browser"
    adm 'journalctl -q -b -t vm-browser-clock | grep -q "restarting chronyd"' || fail "the clock service did not act on the stale clock"
    pass "a VM restored from a saved state has a right clock when the browser starts (#33)"
  fi
else
  pass "clock service active; no /dev/ptp_kvm in this guest, so the restore check is skipped (#33)"
fi

# --audio: the VM's sound goes through the desktop's PipeWire. CI only (E2E_AUDIO=1): the test
# starts a PipeWire of its own with one sink that discards what it gets, and refuses if one is
# already running, so it never plays noise on a real desktop. Playback only: what the browser
# account plays through PipeWire's PulseAudio interface arrives at the desktop's sink, and the VM
# has nothing to record from. Duplex: it has. Off: no sound card.
if [ -n "${E2E_AUDIO:-}" ]; then
  pw-cli info 0 >/dev/null 2>&1 && fail "E2E_AUDIO: a PipeWire is already running for this user; this check brings its own"
  bus=$(dbus-daemon --session --fork --print-address=1 --print-pid=1)
  snd_pids=$(sed -n 2p <<< "$bus")
  DBUS_SESSION_BUS_ADDRESS=$(sed -n 1p <<< "$bus") pipewire > "$XDG_RUNTIME_DIR/pipewire.log" 2>&1 & snd_pids+=" $!"
  for _ in $(seq 1 50); do pw-cli info 0 >/dev/null 2>&1 && break; sleep 0.2; done
  DBUS_SESSION_BUS_ADDRESS=$(sed -n 1p <<< "$bus") wireplumber > "$XDG_RUNTIME_DIR/wireplumber.log" 2>&1 & snd_pids+=" $!"
  pw-cli create-node adapter '{ factory.name=support.null-audio-sink node.name=vmb-e2e-sink media.class=Audio/Sink object.linger=true audio.position=[FL FR] }' >/dev/null \
    || fail "could not make a sink in the test's PipeWire"
  guest_pcm() { adm 'cat /proc/asound/pcm 2>/dev/null' || true; }
  # guest_nodes KIND WANT: waits until the browser account's sound server lists (WANT=1) a
  # sound-card sink or source, or fails if it lists one (WANT=0, after the server has answered).
  guest_nodes() {
    local out
    for _ in $(seq 1 30); do
      out=$("${SSH[@]}" "pactl list short $1" 2>/dev/null) && { [ "$2" = 0 ] || grep -q "alsa_" <<< "$out"; } && break
      sleep 2
    done
    out=$(grep -v '\.monitor' <<< "$out" | grep -c "alsa_") || true
    if [ "$2" = 1 ]; then [ "$out" -gt 0 ]; else [ "$out" = 0 ]; fi
  }
  vmb --name "$NAME" --audio out >/dev/null || { tail -20 "$XDG_RUNTIME_DIR/pipewire.log" "$XDG_RUNTIME_DIR/wireplumber.log" >&2; fail "the run with --audio out failed"; }
  { [ "$(cat "$D/audio")" = out ] && virsh dumpxml "$NAME" | grep -q "<codec type='output'/>" && virsh dumpxml "$NAME" | grep -q "<audio id='1' type='pipewire'"; } \
    || fail "--audio out: the VM's definition has no playback-only sound card on PipeWire"
  adm 'sudo dnf -y -q install pulseaudio-utils' >/dev/null || fail "could not install the test's player in the VM"
  guest_pcm | grep -q 'playback' || fail "--audio out: the guest has no playback device: $(guest_pcm)"
  guest_pcm | grep -q 'capture' && fail "--audio out: the guest has a recording device: $(guest_pcm)"
  guest_nodes sinks 1 || fail "--audio out: the browser account's sound server has no sound-card output"
  guest_nodes sources 0 || fail "--audio out: the browser account's sound server has a sound-card input"
  timeout -s INT 14 pw-record --target vmb-e2e-sink -P '{ stream.capture.sink = true }' "$XDG_RUNTIME_DIR/heard.wav" >/dev/null 2>&1 & rec=$!
  sleep 2
  "${SSH[@]}" 'head -c 1536000 /dev/urandom | paplay --raw --rate=48000 --channels=2 --format=s16le' & play=$!
  sleep 4; pw-dump > "$XDG_RUNTIME_DIR/playing.json" 2>/dev/null || true   # the desktop's streams while the VM plays
  wait "$play" || fail "the browser account could not play sound"
  wait "$rec" || true
  peak=$(python3 -c 'import array,sys; d=open(sys.argv[1],"rb").read()[44:]; a=array.array("h"); a.frombytes(d[:len(d)//2*2]); print(max(map(abs,a)) if a else 0)' "$XDG_RUNTIME_DIR/heard.wav")
  [ "$peak" -gt 50 ] || { pw-link -l >&2 || true; fail "--audio out: nothing the VM played arrived at the desktop's sink (peak $peak)"; }
  grep -q "vm-browser $NAME" "$XDG_RUNTIME_DIR/playing.json" \
    || { grep -E '"(node|media|application)\.name"' "$XDG_RUNTIME_DIR/playing.json" | sort -u >&2; fail "the VM's stream is not named after the VM on the desktop"; }
  pass "--audio out: what the browser account plays arrives at the desktop's PipeWire (peak $peak); the VM has no recording device"
  vmb --name "$NAME" --audio duplex >/dev/null || fail "the run with --audio duplex failed"
  guest_pcm | grep -q 'capture' || fail "--audio duplex: the guest has no recording device: $(guest_pcm)"
  guest_nodes sources 1 || fail "--audio duplex: the browser account's sound server has no sound-card input"
  pass "--audio duplex: the VM has a recording device"
  vmb --name "$NAME" --audio off >/dev/null || fail "the run with --audio off failed"
  { [ ! -e "$D/audio" ] && ! virsh dumpxml "$NAME" | grep -q '<sound' && virsh dumpxml "$NAME" | grep -q "<audio id='1' type='none'/>"; } || fail "--audio off left the VM a sound card"
  [ -z "$(guest_pcm)" ] || fail "--audio off: the guest still has a sound device: $(guest_pcm)"
  pass "--audio off: the sound card is gone"
fi

# --camera: the runner has no camera, so this covers what does not need one. A VM given a camera
# that is not plugged in starts without it, its browser account may use video devices, and
# --camera off takes the device out of the definition again.
[ ! -e /sys/bus/usb/devices ] || ! grep -qsx 1d6b /sys/bus/usb/devices/*/idVendor || ! grep -qsx fffe /sys/bus/usb/devices/*/idProduct \
  || fail "a USB device 1d6b:fffe is plugged in; the camera check needs an ID that is not"
vmb --name "$NAME" --camera 1d6b:fffe > "$XDG_RUNTIME_DIR/camera.log" 2>&1 || { tail -20 "$XDG_RUNTIME_DIR/camera.log" >&2; fail "the run with --camera failed"; }
grep -q "starts without a camera" "$XDG_RUNTIME_DIR/camera.log" || fail "--camera: no note that the camera is not plugged in"
{ [ "$(cat "$D/camera")" = 1d6b:fffe ] && virsh dumpxml --inactive "$NAME" | grep -q "<vendor id='0x1d6b'/>" && virsh dumpxml --inactive "$NAME" | grep -q "<source startupPolicy='optional'"; } \
  || fail "--camera: the VM's definition has no optional USB device with that ID"
[ "$(virsh domstate "$NAME")" = running ] || fail "--camera: the VM did not start without its camera"
adm 'id -nG browser' | tr ' ' '\n' | grep -qx video || fail "--camera: the browser account is not in the video group"
adm 'modinfo uvcvideo' >/dev/null || fail "--camera: the guest has no camera driver"
pass "--camera: a VM whose camera is unplugged starts without it; the guest has the driver and the browser account the video group"
vmb --name "$NAME" --camera off >/dev/null || fail "the run with --camera off failed"
{ [ ! -e "$D/camera" ] && ! virsh dumpxml --inactive "$NAME" | grep -q '<hostdev'; } || fail "--camera off left the VM a device of the desktop"
pass "--camera off: the device is gone from the definition"
# #46: automatic updates never restart the VM themselves, and the guest keeps its journal.
adm 'grep -qx "reboot = never" /etc/dnf/automatic.conf' || fail "a persistent VM's automatic updates may still restart it"
# shellcheck disable=SC2016  # expanded in the guest
adm 'sudo test -d /var/log/journal/"$(cat /etc/machine-id)" && grep -qx Storage=persistent /etc/systemd/journald.conf.d/vm-browser.conf' || fail "the guest does not keep its journal"
pass "automatic updates do not restart the VM; the guest's journal is kept on disk"
# --camera auto on a machine without a camera: the run stops before it changes the VM.
if ! grep -qsx 0e /sys/bus/usb/devices/*:*/bInterfaceClass; then
  vmb --name "$NAME" --camera auto > "$XDG_RUNTIME_DIR/camera.log" 2>&1 && fail "--camera auto succeeded on a machine without a camera"
  grep -q "no USB camera found" "$XDG_RUNTIME_DIR/camera.log" || { tail -5 "$XDG_RUNTIME_DIR/camera.log" >&2; fail "--camera auto: no message that there is no camera"; }
  { [ ! -e "$D/camera" ] && ! virsh dumpxml --inactive "$NAME" | grep -q '<hostdev'; } || fail "--camera auto without a camera changed the VM"
  pass "--camera auto: without a camera the run stops and the VM is unchanged"
fi

# --isolate: the limits are enforced on the desktop, outside the VM. Root in the guest removes
# the guard inside the VM, as a compromise would, and still reaches neither the desktop's
# loopback (the control above shows it open on the default network without the guard), nor its
# own addresses, nor the LAN, while the internet works. A port named with --allow-port opens on
# the LAN, not on the desktop. The helper stops with the VM, and --no-isolate undoes it all.
NETRUN="${XDG_RUNTIME_DIR:-/tmp/vm-browser-$(id -u)}/vm-browser-$NAME"
vmb --name "$NAME" --network isolated >/dev/null || fail "the run with --network isolated failed"
[ -S "$NETRUN/net.sock" ] || fail "--isolate: the helper's socket is missing"
virsh dumpxml "$NAME" | grep -q '<interface' && fail "--isolate left the VM a libvirt network card"
HOSTIP=$(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
python3 -m http.server --bind 0.0.0.0 "$LPORT" >/dev/null 2>&1 & http_pid=$!
sleep 1
GW=$("${ASSH[@]}" "ip -4 route show default | awk '{print \$3; exit}'")
"${ASSH[@]}" 'sudo nft delete table inet vm_browser'
iso_closed() {   # the desktop's loopback and addresses, and the LAN target on a port that is not allowed
  [ "$(probe "$GW" "$LPORT")" = closed ] || fail "$1: the guest reaches its gateway address ($GW:$LPORT)"
  [ "$(probe "$HOSTIP" "$LPORT")" = closed ] || fail "$1: the guest reaches the desktop's address $HOSTIP"
  [ -z "${E2E_HOST_ADDR:-}" ] || [ "$(probe "$E2E_HOST_ADDR" "$LPORT")" = closed ] || fail "$1: the guest reaches the desktop's address $E2E_HOST_ADDR"
}
iso_closed "isolated, guard removed in the guest"
if [ -n "${E2E_LAN_TARGET:-}" ]; then
  [ "$(probe "${E2E_LAN_TARGET%:*}" "${E2E_LAN_TARGET#*:}")" = closed ] || fail "isolated, guard removed in the guest: the guest reaches the LAN ($E2E_LAN_TARGET)"
fi
"${SSH[@]}" 'curl -sSf -o /dev/null https://fedoraproject.org/' || fail "the isolated VM can't reach the internet"
"${SSH[@]}" 'curl -sS -m 5 -o /dev/null https://[2620:52:3:1:dead:beef:cafe:fed3]/' 2>/dev/null && fail "the isolated VM has IPv6"
grep -q 'meta nfproto ipv6 counter reject' "$NETRUN/rules.nft" || fail "the desktop's table does not reject IPv6"
pass "--isolate: with the guard removed by root in the guest, the desktop${E2E_LAN_TARGET:+ and the LAN ($E2E_LAN_TARGET)} stay blocked; the internet works, IPv4 only"
# --allow-port: the LAN target's port (if there is one) and the desktop's test port.
ports=$LPORT${E2E_LAN_TARGET:+,${E2E_LAN_TARGET#*:}}
vmb --name "$NAME" --allow-port "$ports" >/dev/null || fail "the run with --allow-port failed"
grep -q "tcp dport { $ports } accept" "$NETRUN/rules.nft" || fail "--allow-port is not in the desktop's table"
"${ASSH[@]}" 'sudo nft delete table inet vm_browser'
iso_closed "with --allow-port $ports"
if [ -n "${E2E_LAN_TARGET:-}" ]; then
  [ "$(probe "${E2E_LAN_TARGET%:*}" "${E2E_LAN_TARGET#*:}")" = open ] || fail "--allow-port did not open the LAN ($E2E_LAN_TARGET)"
fi
"${ASSH[@]}" 'sudo systemctl restart vm-browser-netguard'
kill "$http_pid" 2>/dev/null || true
pass "--allow-port $ports:${E2E_LAN_TARGET:+ opens $E2E_LAN_TARGET;} the desktop stays blocked on an allowed port"
launch --version | grep -q 'Mozilla Firefox' || fail "the launcher failed on the isolated VM"
for _ in $(seq 1 100); do [ "$(virsh domstate "$NAME")" = "shut off" ] && [ ! -e "$NETRUN/net.sock" ] && break; sleep 3; done
{ [ "$(virsh domstate "$NAME")" = "shut off" ] && [ ! -e "$NETRUN/net.sock" ] && [ ! -e "$NETRUN/pasta.pid" ]; } || fail "the helper still runs after the isolated VM shut down"
# Started behind the launchers' back, with no helper: the VM may run, but with no network at all.
virsh start "$NAME" >/dev/null 2>&1 || true
sleep 20
ss -Htln "sport = :$(cat "$D/port")" | grep -q . && fail "an isolated VM started without its helper has a network"
[ ! -e "$NETRUN/net.sock" ] || fail "something started the helper"
virsh destroy "$NAME" >/dev/null 2>&1 || true
VMB_KEEP_RUNNING=1 launch --version | grep -q 'Mozilla Firefox' || fail "the launcher could not start the isolated VM again"
[ -S "$NETRUN/net.sock" ] || fail "the launcher did not start the helper"
pass "the helper stops with the VM, a VM started without it has no network, and the launcher starts both"
vmb --name "$NAME" --network guarded >/dev/null || fail "the run with --network guarded failed"
{ virsh dumpxml "$NAME" | grep -q "<backend type='passt'/>" && [ ! -e "$D/isolate.conf" ] && [ ! -e "$NETRUN/net.sock" ]; } || fail "--no-isolate left the VM isolated"
"${SSH[@]}" 'curl -sSf -o /dev/null https://fedoraproject.org/' || fail "after --no-isolate the VM can't reach the internet"
pass "--no-isolate: the default network is back"
# #9, disposable mode: the VM's disk becomes a read-only base, and each session runs on an
# overlay that is replaced when the VM stops. Files a session writes, as the browser user and as
# root (as a compromise would), are gone in the next session; runs of the script (maintenance)
# write into the base, and refuse while the VM runs.
stopped() { for _ in $(seq 1 100); do [ "$(virsh domstate "$NAME")" = "shut off" ] && return 0; sleep 3; done; return 1; }
virsh shutdown "$NAME" >/dev/null; stopped || fail "the VM did not shut down"
vmb --name "$NAME" --disposable on >/dev/null || fail "the run with --disposable on failed"
[ "$(stat -c %a "$D/base.qcow2" 2>/dev/null)" = 400 ] || fail "--disposable left no read-only base.qcow2"
qemu-img info -U "$D/disk.qcow2" | grep -qx "backing file: $D/base.qcow2" || fail "disk.qcow2 is not an overlay on the base"
[ "$(virsh domstate "$NAME")" = "shut off" ] || fail "the VM still runs after the maintenance run"
pass "--disposable: the disk became a read-only base, under an empty overlay, and the VM is shut off"
VMB_KEEP_RUNNING=1 launch --version >/dev/null || fail "the launcher could not start the disposable VM"
"${SSH[@]}" 'touch ~/planted' || fail "could not write a file as the browser user"
"${ASSH[@]}" 'sudo touch /etc/planted && sudo systemctl disable --quiet vm-browser-netguard.service' || fail "could not change the VM as root"
"${ASSH[@]}" 'grep -qx "reboot = never" /etc/dnf/automatic.conf' || fail "the maintenance run's change is not in the session (base not written)"
if vmb --name "$NAME" --update >/dev/null 2>&1; then fail "a maintenance run went ahead while the VM was running"; fi
pass "a maintenance run refuses while the VM runs; the session starts with the base's changes"
launch --version >/dev/null || fail "the launcher failed"
stopped || fail "the disposable VM did not shut down after its last launcher closed"
VMB_KEEP_RUNNING=1 launch --version >/dev/null || fail "the launcher could not start the disposable VM again"
"${SSH[@]}" 'test -e ~/planted' && fail "the browser user's file survived the session"
"${ASSH[@]}" 'test -e /etc/planted' && fail "root's file survived the session"
"${ASSH[@]}" 'systemctl is-enabled --quiet vm-browser-netguard.service && sudo nft list table inet vm_browser >/dev/null' \
  || fail "the network guard is not back after root disabled it in the last session"
pass "the next session starts clean: the browser user's and root's changes are gone, the guard is back"
virsh shutdown "$NAME" >/dev/null; stopped || fail "the VM did not shut down"
before=$(stat -c %Y "$D/base.qcow2")
vmb --name "$NAME" --update >/dev/null || fail "the --update run failed"
{ [ "$(stat -c %Y "$D/base.qcow2")" != "$before" ] && [ "$(stat -c %a "$D/base.qcow2")" = 400 ]; } || fail "--update did not write the base"
[ "$(virsh domstate "$NAME")" = "shut off" ] || fail "the VM still runs after --update"
pass "--update installs updates into the base and leaves the VM shut off"
vmb --name "$NAME" --disposable off >/dev/null || fail "the run with --disposable off failed"
{ [ ! -e "$D/base.qcow2" ] && ! qemu-img info -U "$D/disk.qcow2" | grep -q '^backing file:'; } || fail "--persistent left an overlay"
pass "--persistent: the base is the VM's disk again"
