# shellcheck shell=bash disable=SC2016,SC2034,SC2329  # the checks are bash -c scripts, expanded when they run; mem_env sets vm-browser.sh's variables
# Memory pressure (#48): the default size, --memory on an existing VM, zram swap in the guest,
# the launcher's keepalive, its notices when the link drops or the VM runs low, and --diagnose.

check "a new VM gets 8 GiB unless told otherwise" \
  bash -c 'source ./vm-browser.sh; parse_args firefox; [ "$MEM" = 8 ] && [ -z "$MEM_SET" ]; NAME=m DIR=$T/m PORT=2231 CPUS=2 OS=fedora VER=44; domain_xml "" "" | grep -q "<memory unit=.GiB.>8</memory>"'
check "--memory sets the size and counts as asked for; alone it is enough for an existing VM" \
  bash -c 'source ./vm-browser.sh; parse_args --memory 12; [ "$MEM" = 12 ] && [ "$MEM_SET" = 1 ]'
check "--diagnose alone is enough for an existing VM" bash -c 'source ./vm-browser.sh; parse_args --diagnose; [ "$DIAGNOSE" = 1 ]'
for bad in "--memory 8;id" "--memory 1G" "--memory -4" "--memory 8.5" "--memory 1000"; do
  # shellcheck disable=SC2086  # split into option and value on purpose
  fails "refused: $bad" bash -c 'source ./vm-browser.sh; parse_args "$@" firefox' _ $bad
done

# switch_memory against a stub virsh that records what it is asked to change. KIB is the size the
# stub VM reports (Max memory).
mem_env() {
  NAME=mem-test DIR=$T/mem; mkdir -p "$DIR"; rm -f "$T/mem-calls"
  KIB=${1:-4194304}
  virsh() { printf '%s\n' "$*" >> "$T/mem-calls"; [ "$1" != dominfo ] || printf 'Name: x\nMax memory:     %s KiB\nUsed memory:    %s KiB\n' "$KIB" "$KIB"; }
  run_dir() { :; }
  open_sessions() { return 1; }
  stopped_definition() { echo "shutdown $1" >> "$T/mem-calls"; echo "<domain/>"; }
}
export -f mem_env
check "a larger size raises the maximum first, then the current size, in the stored definition, after a shutdown" \
  bash -c 'source ./vm-browser.sh; mem_env 4194304; MEM=8 MEM_SET=1; switch_memory >/dev/null; [ "$(grep -v ^dominfo "$T/mem-calls")" = "$(printf "%s\n" "shutdown memory size" "setmaxmem mem-test 8GiB --config" "setmem mem-test 8GiB --config")" ]'
check "a smaller size lowers the current size first, then the maximum" \
  bash -c 'source ./vm-browser.sh; mem_env 16777216; MEM=6 MEM_SET=1; switch_memory >/dev/null; [ "$(grep -v ^dominfo "$T/mem-calls")" = "$(printf "%s\n" "shutdown memory size" "setmem mem-test 6GiB --config" "setmaxmem mem-test 6GiB --config")" ]'
check "the size it already has changes nothing, and the VM is not shut down" \
  bash -c 'source ./vm-browser.sh; mem_env 8388608; MEM=8 MEM_SET=1; switch_memory; ! grep -qE "setmem|setmaxmem|shutdown" "$T/mem-calls"'
check "without --memory an existing VM keeps its size" \
  bash -c 'source ./vm-browser.sh; mem_env 4194304; MEM=8 MEM_SET=""; switch_memory; [ ! -e "$T/mem-calls" ]'
fails "a browser that is open stops the change before anything is shut down or changed" \
  bash -c 'source ./vm-browser.sh; mem_env 4194304; open_sessions() { return 0; }; MEM=8 MEM_SET=1; switch_memory; rc=$?; ! grep -qE "setmem|setmaxmem|shutdown" "$T/mem-calls"; exit $rc'
fails "a failed change is an error, not a silent keep" \
  bash -c 'source ./vm-browser.sh; mem_env 4194304; virsh() { [ "$1" != setmaxmem ]; }; MEM=8 MEM_SET=1; switch_memory'
fails "an unreadable size is an error" \
  bash -c 'source ./vm-browser.sh; mem_env 4194304; KIB=""; MEM=8 MEM_SET=1; virsh() { echo "Max memory: lots KiB"; }; switch_memory'

# zram in the guest, for every run of the script (new VMs and old ones).
check "the guest gets zram-generator with a swap of half its RAM, and a swappiness for it" \
  bash -c 'source ./vm-browser.sh; NAME=z; out=$(vmsh() { cat; }; setup_zram) && grep -q "dnf -y -q install zram-generator" <<< "$out" && grep -q "zram-size = ram / 2" <<< "$out" && grep -q "vm.swappiness" <<< "$out" && grep -q "systemd-zram-setup@zram0" <<< "$out"'
check "a guest without the package is warned about, and the run goes on" \
  bash -c 'source ./vm-browser.sh; NAME=z; vmsh() { cat >/dev/null; return 42; }; err=$(setup_zram 2>&1) && grep -q "no swap" <<< "$err"'
check "zram that is configured but not active yet is said so, and the run goes on" \
  bash -c 'source ./vm-browser.sh; NAME=z; vmsh() { cat >/dev/null; return 43; }; err=$(setup_zram 2>&1) && grep -q "next boot" <<< "$err"'
check "every run sets zram up, after the clock and before sound" \
  bash -c 'grep -n "^  setup_clock$\|^  setup_zram$\|^  setup_audio$" vm-browser.sh | cut -d: -f2 | tr "\n" " " | grep -qx "  setup_clock   setup_zram   setup_audio "'

# --diagnose: what the guest prints is hostile text for the terminal.
check "--diagnose prints the guest's memory state with control characters removed" \
  bash -c 'source ./vm-browser.sh; NAME=d; virsh() { case "$1" in domstate) echo running;; dominfo) echo "Max memory: 8388608 KiB";; esac; }; load_port() { :; }; vmsh() { cat >/dev/null; printf "MemTotal ok\n\033]0;pwned\007\033[2Jallocstall_movable 12\n"; }; out=$(diagnose) && grep -q "8192 MiB" <<< "$out" && grep -q allocstall_movable <<< "$out" && ! grep -q "$(printf "\033")" <<< "$out" && ! grep -q "$(printf "\007")" <<< "$out"'
check "--diagnose asks for the counters and the journal" \
  bash -c 'source ./vm-browser.sh; NAME=d; virsh() { case "$1" in domstate) echo running;; dominfo) echo "Max memory: 8388608 KiB";; esac; }; load_port() { :; }; out=$(vmsh() { cat; }; diagnose) && for w in "free -m" allocstall pgscan_direct workingset_refault pswpin oom_kill journalctl "zramctl"; do grep -q -- "$w" <<< "$out" || exit 1; done'
fails "--diagnose on a VM that is not running says so" \
  bash -c 'source ./vm-browser.sh; NAME=d; virsh() { echo "shut off"; }; diagnose'
check "--diagnose output is capped" \
  bash -c 'source ./vm-browser.sh; [ "$(head -c 500000 /dev/zero | tr "\0" a | diagnose_filter | wc -c)" = 60000 ]'

# The launcher: keepalive on its ssh, a notice when the link drops, and a low-memory notice.
mem_launcher() {   # runs the launcher with a stub waypipe that stays up BROWSER_SECONDS and exits BROWSER_EXIT
  launcher_for /usr/bin/firefox; rm -f "$T/calls" "$T/notes"
  cat > "$T/stubs/notify-send" <<'STUB'
#!/bin/bash
printf '%s|' "$@" >> "$T/notes"; echo >> "$T/notes"
STUB
  cat > "$T/stubs/waypipe" <<'STUB'
#!/bin/bash
printf '%s\n' waypipe "$@" -- >> "$T/calls"
[ "${*: -1}" != client ] || exit 1
sleep "${BROWSER_SECONDS:-0}"; exit "${BROWSER_EXIT:-0}"
STUB
  chmod +x "$T/stubs/notify-send" "$T/stubs/waypipe"
  XDG_RUNTIME_DIR=$T/runm "$T/home/.local/bin/vmb-testvm-testpkg" 2>/dev/null
}
export -f mem_launcher
check "the launcher's ssh to the VM has a keepalive: a stalled link ends in 3 minutes" \
  bash -c 'mem_launcher; grep -qx ServerAliveInterval=15 $T/calls && grep -qx ServerAliveCountMax=12 $T/calls'
check "the VM running but not answering after a session: one notice that it stopped responding, naming --diagnose" \
  bash -c 'export VMB_DROP_MIN=1 BROWSER_SECONDS=1 BROWSER_EXIT=255 PROBE_EXIT=255; ! mem_launcher; [ $(grep -c "stopped responding" $T/notes) = 1 ] && grep -q -- "--diagnose" $T/notes && ! grep -q "Could not reach" $T/notes'
check "a link that dropped while the VM answers again is told apart" \
  bash -c 'export VMB_DROP_MIN=1 BROWSER_SECONDS=1 BROWSER_EXIT=255 PROBE_EXIT=0; ! mem_launcher; grep -q "Display link to VM testvm dropped" $T/notes && ! grep -q "stopped responding" $T/notes'
check "an ssh failure at once (no session) is still reported as unreachable" \
  bash -c 'export BROWSER_EXIT=255 PROBE_EXIT=255; ! mem_launcher; grep -q "Could not reach VM testvm" $T/notes && ! grep -q "stopped responding" $T/notes'
check "a browser that crashes while the VM answers is still reported as a crash" \
  bash -c 'export VMB_DROP_MIN=1 BROWSER_SECONDS=1 BROWSER_EXIT=134 PROBE_EXIT=0; ! mem_launcher; grep -q "ended abnormally" $T/notes && ! grep -q "dropped" $T/notes'
check "a normal close says nothing and does not probe the VM" \
  bash -c 'export BROWSER_SECONDS=1 BROWSER_EXIT=0 PROBE_EXIT=255; mem_launcher; [ ! -s $T/notes ]'
LOW=$'MemTotal:        8000000 kB\nMemFree: 90000 kB\nMemAvailable:     200000 kB'
check "low memory at the start: a notice with the numbers and the way to give the VM more" \
  bash -c 'export GUEST_MEMINFO="$1"; mem_launcher; [ $(grep -c "low on memory" $T/notes) = 1 ] && grep -q "195 of 7812 MiB" $T/notes && grep -q -- "--memory" $T/notes' _ "$LOW"
check "enough memory: no notice" \
  bash -c 'export GUEST_MEMINFO=$'"'"'MemTotal: 8000000 kB\nMemAvailable: 3000000 kB'"'"'; mem_launcher; ! grep -q "low on memory" $T/notes'
check "under 5% of a large VM is low even above 512 MiB" \
  bash -c 'export GUEST_MEMINFO=$'"'"'MemTotal: 32000000 kB\nMemAvailable: 1500000 kB'"'"'; mem_launcher; grep -q "low on memory" $T/notes'
check "what the VM says about memory is read as numbers only: code, junk and overlong values count as no answer" \
  bash -c 'for v in "MemAvailable: \$(touch \$T/pwned) kB" "MemAvailable: 1 MB" "MemAvailable: 99999999999999999999 kB" "MemAvailable: -5 kB"; do export GUEST_MEMINFO="MemTotal: 8000000 kB"$'"'"'\n'"'"'"$v"; mem_launcher; ! grep -q "low on memory" $T/notes || exit 1; done; [ ! -e $T/pwned ]'
check "while the windows are open memory is checked again, and a low spell is told once" \
  bash -c 'export VMB_MEM_POLL=1 BROWSER_SECONDS=6 GUEST_MEMINFO_FILE=$T/meminfo; printf "MemTotal: 8000000 kB\nMemAvailable: 6000000 kB\n" > $T/meminfo; (sleep 2; printf "MemTotal: 8000000 kB\nMemAvailable: 100000 kB\n" > $T/meminfo) & mem_launcher; [ $(grep -c "low on memory" $T/notes) = 1 ]'
