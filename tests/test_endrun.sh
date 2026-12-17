# shellcheck shell=bash disable=SC2016  # the checks are bash -c scripts, expanded when they run
# The end of a run on a persistent VM (#45): shut down when no browser is open, left alone otherwise.

# endrun SETUP: runs end_run with a stubbed virsh (a VM that shuts down when asked, unless
# STUBBORN=1) and vm (no update running, unless UPDATES=n polls). Calls are in $T/er-calls.
endrun() {
  rm -rf "$T/er" "$T/er-calls" "$T/er-state" "$T/er-n"; mkdir -p "$T/er"; echo running > "$T/er-state"
  XDG_RUNTIME_DIR=$T/er bash -c 'source ./vm-browser.sh; NAME=e DIR=$T/er/dir; mkdir -p "$DIR"
    virsh() { echo "$1" >> $T/er-calls; case "$1" in domstate) cat $T/er-state;; shutdown) [ -n "${STUBBORN:-}" ] || echo "shut off" > $T/er-state;; destroy) echo "shut off" > $T/er-state;; esac; }
    vm() { local n; n=$(cat $T/er-n 2>/dev/null || echo 0); echo $((n+1)) > $T/er-n; [ "$n" -lt "${UPDATES:-0}" ]; }
    net_down() { echo net_down >> $T/er-calls; }
    camera_id() { echo "${CAM:-off}"; }; audio_mode() { echo "${AUD:-off}"; }
    run_dir; eval "$1"; end_run; vm_state_text' _ "${1:-:}"
}
export -f endrun
check "with no browser open the VM is shut down, its network helper too, and the run says so" \
  bash -c 'out=$(endrun) && grep -qx shutdown $T/er-calls && grep -qx net_down $T/er-calls && ! grep -qx destroy $T/er-calls && grep -q "It is shut off" <<< "$out"'
check "with a browser open the VM is left alone, and the run says what it holds" \
  bash -c 'out=$(CAM=046d:085c AUD=duplex endrun "touch \$RUN/session.\$\$") && ! grep -qxE "shutdown|destroy|net_down" $T/er-calls && grep -q "holding the camera, able to record the microphone, because a browser is open" <<< "$out"'
check "the session file of a launcher that is gone does not keep the VM up" \
  bash -c 'endrun "touch \$RUN/session.999999999" >/dev/null && grep -qx shutdown $T/er-calls'
check "VMB_KEEP_RUNNING=1 keeps the VM up, and the run says how to stop it" \
  bash -c 'out=$(VMB_KEEP_RUNNING=1 endrun) && ! grep -qxE "shutdown|destroy" $T/er-calls && grep -q "still running (VMB_KEEP_RUNNING)" <<< "$out"'
check "a VM that ignores the shutdown is switched off" \
  bash -c 'STUBBORN=1 VMB_SHUTDOWN_WAIT=1 endrun >/dev/null 2>&1 && grep -qx destroy $T/er-calls'
check "a running automatic update is waited for before the shutdown" \
  bash -c 'out=$(UPDATES=2 VMB_UPDATE_POLL=0 endrun) && grep -q "installing its automatic updates" <<< "$out" && [ "$(cat $T/er-n)" = 3 ] && grep -qx shutdown $T/er-calls'
check "a browser opened while the update was waited for keeps the VM up" \
  bash -c 'VMB_UPDATE_POLL=0 endrun "wait_updates() { touch \$RUN/session.\$\$; }" | grep -q "because a browser is open" && ! grep -qx shutdown $T/er-calls'
check "a browser opened during the shutdown is not switched off" \
  bash -c 'STUBBORN=1 VMB_SHUTDOWN_WAIT=1 endrun "sleep() { touch \$RUN/session.\$\$; }" >/dev/null 2>&1; ! grep -qx destroy $T/er-calls'
