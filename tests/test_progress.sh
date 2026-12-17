# shellcheck shell=bash disable=SC2016  # the checks are bash -c scripts, expanded when they run
# Progress output (#44): a run says what it is waiting for, and only when it waits.

# steps HAS: runs every step that can install packages, in a VM that has them all (HAS=0) or none.
steps() {
  HAS=$1 bash -c 'source ./vm-browser.sh; NAME=p DIR=$T/pdir LAN=0 UPDATE=0 ALLOW_TCP="" ALLOW_UDP=""; mkdir -p "$DIR"
    vm() { return "$HAS"; }; vmsh() { cat >/dev/null; }; host_addrs() { echo 192.0.2.1; }
    audio_mode() { echo out; }; camera_id() { echo 046d:085c; }
    ensure_guest_packages; setup_netguard; setup_clock; setup_zram; setup_audio; setup_camera; setup_updates'
}
export -f steps
check "a step that installs packages in the VM says so first" \
  bash -c 'out=$(steps 1); for w in "missing packages" nftables chrony zram-generator PipeWire "camera driver"; do grep -q "^== .*$w.*few minutes" <<< "$out" || { echo "no heading for $w"; exit 1; }; done'
check "a step with nothing to install prints no such heading" \
  bash -c '! steps 0 | grep "few minutes"'
check "a VM that is up is not waited for, and nothing is said" \
  bash -c 'source ./vm-browser.sh; NAME=p; vm() { return 0; }; [ -z "$(wait_vm)" ]'
check "a VM that is booting: a heading, a line while waiting, and then the run goes on" \
  bash -c 'source ./vm-browser.sh; NAME=p; rm -f $T/asked; vm() { return 1; }; timeout() { echo x >> $T/asked; [ "$(wc -l < $T/asked)" -ge 3 ] && echo READY; }
    sleep() { SECONDS=$((SECONDS+40)); }; out=$(wait_vm) && grep -q "^== Waiting for VM p to start" <<< "$out" && [ "$(grep -c "still waiting (" <<< "$out")" -ge 1 ]'
fails "a VM that never comes up ends the run" \
  bash -c 'source ./vm-browser.sh; NAME=p VMB_BOOT_WAIT=1 VMB_BOOT_POLL=1; vm() { return 1; }; timeout() { return 1; }; wait_vm 2>/dev/null'
check "the end of a run says how to open each browser, with the menu name cleaned" \
  bash -c 'source ./vm-browser.sh; NAME=p HOME=$T/ph; rm -rf "$HOME"; mkdir -p "$HOME/.local/bin" "$HOME/.local/share/applications"
    printf "#!/bin/bash\n" > "$HOME/.local/bin/vmb-p-firefox"; chmod +x "$HOME/.local/bin/vmb-p-firefox"
    printf "[Desktop Entry]\nName=Fire\033[31mfox (p)\n" > "$HOME/.local/share/applications/vmb-p-firefox.desktop"
    out=$(how_to_open) && grep -q "$HOME/.local/bin/vmb-p-firefox  (Fire\[31mfox (p))" <<< "$out"'
