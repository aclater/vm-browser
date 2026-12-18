# shellcheck shell=bash disable=SC2016,SC2034,SC2329  # the checks are bash -c scripts, expanded when they run; vx_env sets vm-browser.sh's variables; the stand-in functions are called by it
# Changing an existing VM's definition (--audio, --camera, --network): the script reads it with
# virsh --xpath and changes it with virt-xml. Both run here for real, against libvirt's test
# driver loaded from a file: vx_* below stand in for the two commands and keep the definition
# in $T/vx/state.xml between calls. Each check compares the result with what domain_xml gives a
# new VM, so a switched VM and a new VM end up with the same devices.

# The real commands, found without the stand-ins other test files put first in PATH.
VX_PATH=$(printf '%s' "$PATH" | tr ':' '\n' | grep -v "^$T/" | paste -sd:)
VX_VIRSH=$(PATH=$VX_PATH command -v virsh || true) VX_VIRTXML=$(PATH=$VX_PATH command -v virt-xml || true)
export VX_VIRSH VX_VIRTXML
if [ -n "$VX_VIRSH" ] && [ -n "$VX_VIRTXML" ] && command -v python3 >/dev/null; then

# Prints the devices a check compares (sound, audio, camera, network card, qemu arguments) of the
# definition in file $1, one canonical line each: attributes and children sorted, libvirt's own
# additions (addresses, aliases, MAC addresses libvirt picks) left out.
mkdir -p "$T/vx"
cat > "$T/vx/norm.py" <<'PY'
import sys, xml.etree.ElementTree as ET
KEEP = {"sound", "audio", "hostdev", "interface", "commandline"}
def canon(e):
    tag = e.tag.split("}")[-1]
    kids = sorted(canon(c) for c in e if c.tag.split("}")[-1] not in ("address", "alias", "target", "mac"))
    return "<%s %s>%s</%s>" % (tag, " ".join("%s=%s" % kv for kv in sorted(e.attrib.items())), "".join(kids), tag)
root = ET.parse(sys.argv[1]).getroot()
out = []
for e in root.iter():
    if e.tag.split("}")[-1] in KEEP:
        out.append(canon(e))
print("\n".join(sorted(out)))
PY

# vx_env [MODE...]: a stored definition made as a new VM is made, with the settings in $DIR.
# vx_env audio MODE | camera ID | isolated | plain.
vx_env() {
  NAME=vx-test DIR=$T/vx/dir; rm -rf "$DIR"; mkdir -p "$DIR"; PORT=2231 MEM=4 CPUS=2 OS=fedora VER=44
  export XDG_RUNTIME_DIR=$T/vx/run; mkdir -p "$XDG_RUNTIME_DIR"
  VX_URI=test:///$T/vx/node.xml
  vx_new "$@"; cp "$T/vx/new.xml" "$T/vx/state.xml"
  cp "$T/vx/newdir/"* "$DIR/" 2>/dev/null || true   # the settings files, as the VM's folder has them
  run_dir() { :; }; open_sessions() { return 1; }; net_down() { :; }; log() { :; }
  virsh() { vx_virsh "$@"; }; virt-xml() { vx_virt_xml "$@"; }
  # The test driver drops qemu:commandline when it loads a definition (real libvirt keeps it), so
  # the question "are there qemu arguments" is answered from the definition kept in state.xml.
  vm_xpath() { if [[ $1 == *commandline* ]]; then ! grep -q "qemu:arg" "$T/vx/state.xml" || echo "<qemu:commandline/>"; else virsh dumpxml --inactive "$NAME" --xpath "$1"; fi; }
}
# vx_new KIND [ARG]: the definition domain_xml gives a VM with that setting, in $T/vx/new.xml.
vx_new() {
  local save=$DIR; DIR=$T/vx/newdir; rm -rf "$DIR"; mkdir -p "$DIR"
  case ${1:-plain} in
    audio) echo "$2" > "$DIR/audio";;
    camera) echo "$2" > "$DIR/camera";;
    isolated) ALLOW_TCP="" ALLOW_UDP=""; echo 2231 > "$DIR/port"; write_isolation 52:54:00:12:34:56;;
    *) ;;
  esac
  domain_xml "" "" > "$T/vx/new.xml"; DIR=$save
}
vx_node() { { echo "<node>"; cat "$T/vx/state.xml"; echo "</node>"; } > "$T/vx/node.xml"; }
vx_virsh() {
  case $1 in
    dumpxml) vx_node; "$VX_VIRSH" -c "$VX_URI" "$@";;
    domstate) echo "shut off";;
    shutdown|managedsave-remove) ;;
    *) echo "unexpected: virsh $*" >&2; return 1;;
  esac
}
# virt-xml NAME OPTION...: the real one, printing the new definition instead of storing it.
vx_virt_xml() {
  local out; vx_node
  printf '%s\n' "$*" >> "$T/vx/calls"
  out=$("$VX_VIRTXML" --connect "$VX_URI" "$@" --print-xml 2>"$T/vx/err") || { cat "$T/vx/err" >&2; return 1; }
  [ -z "$out" ] || printf '%s\n' "$out" > "$T/vx/state.xml"
}
# vx_same: the devices that matter are those of a new VM with the same settings.
vx_same() {
  vx_new "$@"
  diff <(python3 -I "$T/vx/norm.py" "$T/vx/state.xml") <(python3 -I "$T/vx/norm.py" "$T/vx/new.xml")
}
export -f vx_env vx_new vx_node vx_virsh vx_virt_xml vx_same

for m in out duplex; do
  check "--audio $m on a VM without sound gives it the card and backend a new VM gets" \
    bash -c 'source ./vm-browser.sh; vx_env plain; AUDIO=$1 switch_audio; vx_same audio "$1"' _ "$m"
done
check "--audio duplex on a VM with playback only changes the codec, leaving one card and one backend" \
  bash -c 'source ./vm-browser.sh; vx_env audio out; AUDIO=duplex switch_audio; vx_same audio duplex && [ "$(grep -c "<sound" "$T/vx/state.xml")" = 1 ] && [ "$(grep -c "<audio" "$T/vx/state.xml")" = 2 ]'
check "--audio off takes the card and the backend out and leaves the rest as it was" \
  bash -c 'source ./vm-browser.sh; vx_env audio duplex; AUDIO=off switch_audio; vx_same plain && ! grep -qE "<sound|pipewire" "$T/vx/state.xml" && [ ! -e "$DIR/audio" ]'
check "--audio on a VM with libvirt's empty backend uses that backend, and leaves one" \
  bash -c 'source ./vm-browser.sh; vx_env plain; sed -i "s|</devices>|<audio id=\"1\" type=\"none\"/></devices>|" "$T/vx/state.xml"; AUDIO=duplex switch_audio; vx_same audio duplex && [ "$(grep -c "<audio id=\"1\" type" "$T/vx/state.xml")" = 1 ]'
check "--audio off leaves libvirt's empty backend alone" \
  bash -c 'source ./vm-browser.sh; vx_env audio out; AUDIO=off switch_audio; sed -i "s|</devices>|<audio id=\"1\" type=\"none\"/></devices>|" "$T/vx/state.xml"; cp "$T/vx/state.xml" "$T/vx/before"; vx_env audio out; true; cp "$T/vx/before" "$T/vx/state.xml"; echo > "$DIR/audio"; AUDIO=off switch_audio; ! grep -q "<sound" "$T/vx/state.xml" && grep -q "type=\"none\"" "$T/vx/state.xml"'
check "--audio writes the mode file only after the definition changed" \
  bash -c 'source ./vm-browser.sh; vx_env plain; virt-xml() { return 1; }; ! (AUDIO=out switch_audio) 2>/dev/null; [ ! -e "$DIR/audio" ]'
fails "--audio refuses a VM whose sound card this script did not make" \
  bash -c 'source ./vm-browser.sh; vx_env plain; virt-xml "$NAME" --add-device --sound ac97 >/dev/null; AUDIO=out switch_audio'
check "--audio takes the PipeWire folder and the stream name from the script's own values" \
  bash -c 'source ./vm-browser.sh; vx_env plain; AUDIO=out switch_audio; grep -q "runtimeDir=\"$XDG_RUNTIME_DIR\"" "$T/vx/state.xml" && grep -q "streamName=\"vm-browser vx-test\"" "$T/vx/state.xml"'

check "--camera ID on a VM without one gives it the optional USB device a new VM gets" \
  bash -c 'source ./vm-browser.sh; vx_env plain; VMB_SYS_USB=$T/none; check_camera() { :; }; CAMERA=1d6b:fffe switch_camera; vx_same camera 1d6b:fffe && [ "$(cat "$DIR/camera")" = 1d6b:fffe ]'
check "--camera with another ID replaces the device" \
  bash -c 'source ./vm-browser.sh; vx_env camera 1d6b:fffe; check_camera() { :; }; CAMERA=046d:085c switch_camera; vx_same camera 046d:085c && [ "$(grep -c "<hostdev" "$T/vx/state.xml")" = 1 ]'
check "--camera off takes the device out and leaves the rest as it was" \
  bash -c 'source ./vm-browser.sh; vx_env camera 1d6b:fffe; CAMERA=off switch_camera; vx_same plain && ! grep -q "<hostdev" "$T/vx/state.xml" && [ ! -e "$DIR/camera" ]'
fails "--camera refuses a VM with a host device this script did not give it" \
  bash -c 'source ./vm-browser.sh; vx_env plain; virt-xml "$NAME" --add-device --hostdev "type=usb,xpath1.set=./@mode,xpath1.value=subsystem,xpath2.set=./source/vendor/@id,xpath2.value=0x1234,xpath3.set=./source/product/@id,xpath3.value=0x5678" >/dev/null; check_camera() { :; }; CAMERA=1d6b:fffe switch_camera'
fails "--camera refuses a PCI device whatever the camera setting was" \
  bash -c 'source ./vm-browser.sh; vx_env camera 1d6b:fffe; sed -i "s|</devices>|<hostdev mode=\"subsystem\" type=\"pci\"><source><address domain=\"0\" bus=\"1\" slot=\"0\" function=\"0\"/></source></hostdev></devices>|" "$T/vx/state.xml"; CAMERA=off switch_camera'

check "isolating a VM: the passt card goes, the qemu arguments a new isolated VM has come" \
  bash -c 'source ./vm-browser.sh; vx_env plain; mac=$(vm_nic_mac); echo 2231 > "$DIR/port"; ALLOW_TCP="" ALLOW_UDP=""; write_isolation 52:54:00:12:34:56; redefine_net 1 "$mac"; ! grep -q "<interface" "$T/vx/state.xml" && grep -q "xmlns:qemu" "$T/vx/state.xml" && vx_same isolated'
check "an isolated VM that gets other ports keeps exactly one set of qemu arguments: libvirt's virt-xml adds to the ones there, so they are cleared first" \
  bash -c 'source ./vm-browser.sh; vx_env isolated; rm -f "$T/vx/calls"; redefine_net 1 52:54:00:12:34:56; redefine_net 1 52:54:00:12:34:56; [ "$(grep -c "clearxml=yes" "$T/vx/calls")" = 2 ] && [ "$(grep -c "qemu:arg" "$T/vx/state.xml")" = 4 ] && [ "$(grep -c "<qemu:commandline" "$T/vx/state.xml")" = 1 ] && vx_same isolated'
check "giving an isolated VM the default network back: the qemu arguments go, the passt card comes with the port forward and the old MAC" \
  bash -c 'source ./vm-browser.sh; vx_env isolated; redefine_net 0 52:54:00:12:34:56; ! grep -q "qemu:arg" "$T/vx/state.xml" && grep -q "52:54:00:12:34:56" "$T/vx/state.xml" && grep -q "start=\"2231\" to=\"22\"" "$T/vx/state.xml" && grep -q "backend type=\"passt\"" "$T/vx/state.xml"'
check "a new VM's card and the switched VM's card are the same, apart from the MAC libvirt picks" \
  bash -c 'source ./vm-browser.sh; vx_env isolated; redefine_net 0 ""; vx_new plain; a=$(python3 -I "$T/vx/norm.py" "$T/vx/state.xml"); b=$(python3 -I "$T/vx/norm.py" "$T/vx/new.xml"); [ "$a" = "$b" ]'
check "the card's MAC is read from the stored definition" \
  bash -c 'source ./vm-browser.sh; vx_env plain; sed -i "s|<interface type=.user.>|&<mac address=\"52:54:00:aa:bb:cc\"/>|" "$T/vx/state.xml"; [ "$(vm_nic_mac)" = 52:54:00:aa:bb:cc ]'
fails "a network card this script did not make is not changed" \
  bash -c 'source ./vm-browser.sh; vx_env plain; sed -i "s|<interface type=.user.>|<interface type=\"network\"><source network=\"default\"/></interface>&|" "$T/vx/state.xml"; redefine_net 1 ""'
fails "a definition that is not a KVM domain with devices is refused" \
  bash -c 'source ./vm-browser.sh; vx_env plain; sed -i "s|type=.kvm.|type=\"qemu\"|" "$T/vx/state.xml"; vm_definition_ok'
fi
