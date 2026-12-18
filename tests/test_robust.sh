# shellcheck shell=bash disable=SC2016  # the checks are bash -c scripts, expanded when they run
# How a run ends when something goes wrong: the failing step is named, and a VM that does not
# shut down ends the run instead of waiting for ever.

# failing_run: a run that sets the report up as the script does, then fails a command nobody handles.
failing_run() {
  bash -c 'source ./vm-browser.sh; MAIN_PID=$BASHPID; trap '"'"'on_error "$LINENO" "$BASH_COMMAND"'"'"' ERR
           log "Preparing the VM" >/dev/null; mkdir /nonexistent/x/y 2>/dev/null; echo not reached' 2>&1
}
export -f failing_run
check "an unhandled failure in the run is reported with the step and the command, and ends the run" \
  bash -c 'out=$(failing_run); rc=$?; [ "$rc" != 0 ] && [[ $out == *"ERROR: stopped at line "*" while: Preparing the VM. The command that failed: mkdir /nonexistent/x/y"* ]] && [[ $out != *"not reached"* ]]'
check "a failure that its caller handles is not reported" \
  bash -c 'source ./vm-browser.sh; MAIN_PID=$BASHPID; trap '"'"'on_error "$LINENO" "$BASH_COMMAND"'"'"' ERR; x=$(false) || true; ( false ) || true; false || true; echo fine' 2>&1 \
  | grep -qx fine
check "nothing but that is printed in that case" \
  bash -c 'source ./vm-browser.sh; MAIN_PID=$BASHPID; trap '"'"'on_error "$LINENO" "$BASH_COMMAND"'"'"' ERR; ( false ) || true; x=$(false) || true' 2>&1 \
  | wc -c | grep -qx 0
check "a VM that shuts down ends the wait at once" \
  bash -c 'source ./vm-browser.sh; NAME=t; sleep() { echo slept; }; virsh() { case $1 in domstate) echo "shut off";; *) ;; esac; }; [ -z "$(shut_down "x")" ]'
check "a VM that does not shut down ends the run after SHUTDOWN_WAIT, saying what is unchanged" \
  bash -c 'source ./vm-browser.sh; NAME=t; SHUTDOWN_WAIT=6; sleep() { :; }; virsh() { case $1 in domstate) echo running;; *) ;; esac; }; rc=0; out=$( (shut_down "its network is unchanged") 2>&1) || rc=$?; [ "$rc" != 0 ] && [ "$out" = "ERROR: VM t did not shut down; its network is unchanged" ]'
check "the wait is one constant and one loop, used by every shutdown" \
  bash -c '[ "$(grep -c "die \"VM .NAME did not shut down" vm-browser.sh)" = 1 ] && ! grep -q "t -lt 300" vm-browser.sh && [ "$(grep -c "^SHUTDOWN_WAIT=" vm-browser.sh)" = 1 ]'
