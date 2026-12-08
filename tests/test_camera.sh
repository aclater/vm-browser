# shellcheck shell=bash disable=SC2016,SC2034  # the checks are bash -c scripts, expanded when they run; cam_env sets vm-browser.sh's variables
# --camera: the option, the USB device in the VM definition, the check of the desktop's USB
# node, and switching an existing definition.

# cam_env [ID]: a VM folder, with the camera file of a VM that has one, and an empty stand-in
# for the desktop's USB devices, for a check that has sourced vm-browser.sh.
cam_env() {
  NAME=cam-test DIR=$T/cam; rm -rf "$DIR" "$T/cam-sys" "$T/cam-dev"; mkdir -p "$DIR" "$T/cam-sys" "$T/cam-dev"
  PORT=2232 MEM=4 CPUS=2 OS=fedora VER=44 VMB_SYS_USB=$T/cam-sys VMB_DEV_USB=$T/cam-dev
  [ -z "${1:-}" ] || echo "$1" > "$DIR/camera"
}
# cam_plug NAME VENDOR PRODUCT BUS DEV MODE: a plugged-in USB device and its node.
cam_plug() {
  mkdir -p "$VMB_SYS_USB/$1" "$VMB_DEV_USB/$(printf %03d "$4")"
  echo "$2" > "$VMB_SYS_USB/$1/idVendor"; echo "$3" > "$VMB_SYS_USB/$1/idProduct"
  echo "$4" > "$VMB_SYS_USB/$1/busnum"; echo "$5" > "$VMB_SYS_USB/$1/devnum"
  : > "$VMB_DEV_USB/$(printf %03d "$4")/$(printf %03d "$5")"; chmod "$6" "$VMB_DEV_USB/$(printf %03d "$4")/$(printf %03d "$5")"
}
export -f cam_env cam_plug

for c in off 046d:085c; do
  check "--camera $c is parsed, and is enough for an existing VM" bash -c 'source ./vm-browser.sh; parse_args --camera "$1"; [ "$CAMERA" = "$1" ]' _ "$c"
done
for bad in on 046D:085C 046d 046d:085 046d:085cc '046d:085c 1' "046d:085c'/><x" '046d;id' '$(id)' '../..:0000' ''; do
  fails "--camera refuses $(printf '%q' "$bad")" bash -c 'source ./vm-browser.sh; parse_args --camera "$1" firefox' _ "$bad"
done
fails "--camera without a value is refused" bash -c 'source ./vm-browser.sh; parse_args firefox --camera'
check "a VM has no device of the desktop unless it was asked for" \
  bash -c 'source ./vm-browser.sh; cam_env; ! domain_xml "" "" | grep -q "<hostdev" && [ "$(camera_id)" = off ]'
check "the camera is a USB device of the desktop by its ID, and the VM starts without it when it is unplugged" \
  bash -c 'source ./vm-browser.sh; cam_env 046d:085c; domain_xml "" "" | grep -q "<hostdev mode=.subsystem. type=.usb. managed=.no.><source startupPolicy=.optional.><vendor id=.0x046d./><product id=.0x085c./></source></hostdev>"'
check "the installer runs without the camera" \
  bash -c 'source ./vm-browser.sh; cam_env 046d:085c; ! domain_xml "" "" noaudio | grep -q "<hostdev"'
check "a camera file changed by hand into something else means no camera" \
  bash -c 'source ./vm-browser.sh; cam_env "046d:085c'"'"'/><qemu:arg"; echo "046d:08'"'"'>" > "$DIR/camera"; [ "$(camera_id)" = off ] && ! domain_xml "" "" | grep -qE "<hostdev|qemu:arg"'
if command -v xmllint >/dev/null; then
  check "the definition with a camera is well-formed XML" bash -c 'source ./vm-browser.sh; cam_env 046d:085c; domain_xml "" "" | xmllint --noout -'
fi
check "a camera whose USB node this user may write is accepted" \
  bash -c 'source ./vm-browser.sh; cam_env; cam_plug 3-2 046d 085c 3 12 600; cam_plug 1-1 046d c53d 1 30 600; [ "$(camera_nodes 046d:085c)" = "$VMB_DEV_USB/003/012" ] && check_camera 046d:085c'
if [ "$(id -u)" != 0 ]; then
  check "a camera whose USB node is not this user's is refused, with the udev rule for exactly that ID" \
    bash -c 'source ./vm-browser.sh; cam_env; cam_plug 3-2 046d 085c 3 12 400; out=$( (check_camera 046d:085c) 2>&1) && exit 1; grep -q "ATTR{idVendor}==\"046d\", ATTR{idProduct}==\"085c\", TAG+=\"uaccess\"" <<< "$out" && grep -q "70-vm-browser-camera-046d-085c.rules" <<< "$out"'
fi
fails "two plugged-in devices with the camera's ID are refused" \
  bash -c 'source ./vm-browser.sh; cam_env; cam_plug 3-2 046d 085c 3 12 600; cam_plug 3-3 046d 085c 3 13 600; check_camera 046d:085c 2>/dev/null'
check "an unplugged camera is accepted with a note and the rule" \
  bash -c 'source ./vm-browser.sh; cam_env; out=$(check_camera 046d:085c 2>&1) && grep -q "starts without a camera" <<< "$out" && grep -q uaccess <<< "$out"'
check "bus and device numbers that are not numbers are left out" \
  bash -c 'source ./vm-browser.sh; cam_env; cam_plug 3-2 046d 085c 3 12 600; echo "../../etc" > "$VMB_SYS_USB/3-2/busnum"; [ -z "$(camera_nodes 046d:085c)" ]'
# What libvirt prints for a VM with a USB device of the host, next to a device that is not one.
check "switching removes the VM's USB device of the desktop, and nothing else" \
  bash -c 'source ./vm-browser.sh; q=$(printf "\\047"); in=$(printf "%s\n" "  <devices>" "    <hostdev mode=@subsystem@ type=@usb@ managed=@no@>" "      <source startupPolicy=@optional@>" "        <vendor id=@0x046d@/>" "        <product id=@0x085c@/>" "      </source>" "      <address type=@usb@ bus=@0@ port=@1@/>" "    </hostdev>" "    <hostdev mode=@subsystem@ type=@pci@ managed=@yes@>" "    </hostdev>" "    <memballoon model=@virtio@/>" "  </devices>"); out=$(strip_camera_xml <<< "${in//@/$q}"); want=$(printf "%s\n" "  <devices>" "    <hostdev mode=@subsystem@ type=@pci@ managed=@yes@>" "    </hostdev>" "    <memballoon model=@virtio@/>" "  </devices>"); [ "$out" = "${want//@/$q}" ]'
check "the guest gets the camera driver and the video group for the browser account" \
  bash -c 'source ./vm-browser.sh; cam_env 046d:085c; out=$(vmsh() { cat; }; setup_camera); grep -q "usermod -aG video browser" <<< "$out" && grep -q "modinfo uvcvideo" <<< "$out" && grep -q "kernel-modules-\$(uname -r)" <<< "$out"'
check "a VM without a camera gets none of that" \
  bash -c 'source ./vm-browser.sh; cam_env; out=$(vmsh() { echo called; cat; }; setup_camera); [ -z "$out" ]'
check "a guest that needs a newer kernel for its camera driver is restarted" \
  bash -c 'source ./vm-browser.sh; cam_env 046d:085c; vmsh() { cat >/dev/null; return 42; }; reboot_vm() { echo rebooted; }; setup_camera | grep -qx rebooted'
fails "a failed camera setup in the guest stops the run" \
  bash -c 'source ./vm-browser.sh; cam_env 046d:085c; vmsh() { cat >/dev/null; return 1; }; setup_camera'
