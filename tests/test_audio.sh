# shellcheck shell=bash disable=SC2016,SC2034  # the checks are bash -c scripts, expanded when they run; audio_env sets vm-browser.sh's variables
# --audio: the option, the sound card in the VM definition, and switching an existing definition.

# audio_env [MODE]: a VM folder, with the mode file of a VM that has sound, for a check that has
# sourced vm-browser.sh.
audio_env() {
  NAME=snd-test DIR=$T/snd; rm -rf "$DIR"; mkdir -p "$DIR"; PORT=2231 MEM=4 CPUS=2 OS=fedora VER=44
  export XDG_RUNTIME_DIR=$T/snd-run; mkdir -p "$XDG_RUNTIME_DIR"
  [ -z "${1:-}" ] || echo "$1" > "$DIR/audio"
}
export -f audio_env

for m in off out duplex; do
  check "--audio $m is parsed, and is enough for an existing VM" bash -c 'source ./vm-browser.sh; parse_args --audio "$1"; [ "$AUDIO" = "$1" ]' _ "$m"
done
for bad in on in OUT 'out duplex' "out'/><x" 'out;id' '$(id)' ''; do
  fails "--audio refuses $(printf '%q' "$bad")" bash -c 'source ./vm-browser.sh; parse_args --audio "$1" firefox' _ "$bad"
done
fails "--audio without a value is refused" bash -c 'source ./vm-browser.sh; parse_args firefox --audio'
check "a VM has no sound card unless it was asked for" \
  bash -c 'source ./vm-browser.sh; audio_env; x=$(domain_xml "" ""); ! grep -qE "<sound|<audio" <<< "$x" && [ "$(audio_mode)" = off ]'
check "out: a playback-only codec, connected to this desktop's PipeWire, named after the VM" \
  bash -c 'source ./vm-browser.sh; audio_env out; x=$(domain_xml "" ""); grep -q "<sound model=.ich9.><codec type=.output./><audio id=.1./></sound>" <<< "$x" && ! grep -q duplex <<< "$x" && grep -q "<audio id=.1. type=.pipewire. runtimeDir=.$XDG_RUNTIME_DIR.><input streamName=.vm-browser snd-test./><output streamName=.vm-browser snd-test./></audio>" <<< "$x"'
check "duplex: a codec that also records" \
  bash -c 'source ./vm-browser.sh; audio_env duplex; x=$(domain_xml "" ""); grep -q "<codec type=.duplex./>" <<< "$x" && ! grep -q "type=.output." <<< "$x"'
check "the installer runs without the sound card" \
  bash -c 'source ./vm-browser.sh; audio_env duplex; x=$(domain_xml "" "" noaudio); ! grep -qE "<sound|<audio" <<< "$x"'
check "a mode file changed by hand into something else means off" \
  bash -c 'source ./vm-browser.sh; audio_env "duplex'"'"'/><qemu:arg"; [ "$(audio_mode)" = off ] && ! domain_xml "" "" | grep -qE "<sound|qemu:arg"'
if command -v xmllint >/dev/null; then
  check "the definition with sound is well-formed XML" bash -c 'source ./vm-browser.sh; audio_env duplex; domain_xml "" "" | xmllint --noout -'
fi
fails "a runtime folder that would break the definition is refused" \
  bash -c 'source ./vm-browser.sh; audio_env; XDG_RUNTIME_DIR="$T/a'"'"'b"; audio_runtime_dir'
# What libvirt prints for a VM: with no sound, with a card on one line, and with ours.
check "switching removes libvirt's empty backend and any earlier card, and nothing else" \
  bash -c 'source ./vm-browser.sh; out=$(printf "%s\n" "  <devices>" "    <audio id='"'"'1'"'"' type='"'"'none'"'"'/>" "    <sound model='"'"'ich9'"'"'>" "      <codec type='"'"'duplex'"'"'/>" "      <audio id='"'"'1'"'"'/>" "      <address type='"'"'pci'"'"' slot='"'"'0x1b'"'"'/>" "    </sound>" "    <sound model='"'"'ac97'"'"'/>" "    <audio id='"'"'1'"'"' type='"'"'pipewire'"'"' runtimeDir='"'"'/run/user/1000'"'"'>" "      <input streamName='"'"'vm-browser x'"'"'/>" "      <output streamName='"'"'vm-browser x'"'"'/>" "    </audio>" "    <memballoon model='"'"'virtio'"'"'/>" "  </devices>" | strip_audio_xml); [ "$out" = "$(printf "%s\n" "  <devices>" "    <memballoon model='"'"'virtio'"'"'/>" "  </devices>")" ]'
check "the guest gets the sound drivers, PipeWire with its PulseAudio interface, and the audio group for the browser account" \
  bash -c 'source ./vm-browser.sh; audio_env out; out=$(vmsh() { cat; }; setup_audio); grep -q "dnf -y -q install pipewire pipewire-pulseaudio wireplumber" <<< "$out" && grep -q "usermod -aG audio browser" <<< "$out" && grep -q "kernel-modules-\$(uname -r)" <<< "$out"'
check "a VM without sound gets none of that" \
  bash -c 'source ./vm-browser.sh; audio_env; out=$(vmsh() { echo called; cat; }; setup_audio); [ -z "$out" ]'
check "a guest that needs a newer kernel for its sound drivers is restarted" \
  bash -c 'source ./vm-browser.sh; audio_env out; vmsh() { cat >/dev/null; return 42; }; reboot_vm() { echo rebooted; }; setup_audio | grep -qx rebooted'
fails "a failed sound setup in the guest stops the run" \
  bash -c 'source ./vm-browser.sh; audio_env out; vmsh() { cat >/dev/null; return 1; }; setup_audio'
