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

# --camera auto (#42). cam_usb NAME VENDOR PRODUCT BUS DEV CLASS [PRODUCT-TEXT]: a plugged-in USB
# device this user may hand over, with one interface of that USB class (0e is video).
cam_usb() {
  cam_plug "$1" "$2" "$3" "$4" "$5" 600; mkdir -p "$VMB_SYS_USB/$1:1.0"; echo "$6" > "$VMB_SYS_USB/$1:1.0/bInterfaceClass"
  [ -z "${7:-}" ] || printf '%s\n' "$7" > "$VMB_SYS_USB/$1/product"
  if [ "$6" = 0e ]; then mkdir -p "$VMB_SYS_USB/$1:1.1"; echo 0e > "$VMB_SYS_USB/$1:1.1/bInterfaceClass"; fi   # cameras have two video interfaces
}
export -f cam_usb
check "--camera auto is parsed, and is enough for an existing VM" bash -c 'source ./vm-browser.sh; parse_args --camera auto; [ "$CAMERA" = auto ]'
fails "auto: no camera on the desktop stops the run" \
  bash -c 'source ./vm-browser.sh; cam_env; cam_usb 1-1 046d c53d 1 30 03 Keyboard; pick_camera 2>/dev/null'
check "auto: the message for no camera says what to do" \
  bash -c 'source ./vm-browser.sh; cam_env; out=$( (pick_camera) 2>&1) && exit 1; grep -q "no USB camera found" <<< "$out" && grep -q lsusb <<< "$out"'
check "auto: one camera is used, by its ID, with its name; its two video interfaces count once; other devices are ignored" \
  bash -c 'source ./vm-browser.sh; cam_env; cam_usb 1-1 046d c53d 1 30 03 Keyboard; cam_usb 3-2.1 046d 085c 3 12 0e "C922 Pro Stream Webcam"; [ "$(usb_cameras)" = "046d:085c C922 Pro Stream Webcam" ] && out=$(pick_camera; echo "CAMERA=$CAMERA") && grep -qx "Camera found: C922 Pro Stream Webcam (046d:085c)" <<< "$out" && grep -qx "CAMERA=046d:085c" <<< "$out" && ! grep -q "first of" <<< "$out"'
check "auto: with several cameras the first by bus and port is used, and the others are listed with how to choose them" \
  bash -c 'source ./vm-browser.sh; cam_env; cam_usb 3-10 1111 000a 3 20 0e Ten; cam_usb 3-2.1 2222 000b 3 12 0e Two; cam_usb 1-4 3333 000c 1 9 0e Built-in; out=$(pick_camera; echo "CAMERA=$CAMERA") && grep -qx "CAMERA=3333:000c" <<< "$out" && grep -q "first of 3 by USB port" <<< "$out" && grep -q -- "--camera with its ID" <<< "$out" && [ "$(grep "^  " <<< "$out")" = "$(printf "  Two (2222:000b)\n  Ten (1111:000a)")" ]'
check "auto: the same camera is picked whatever order the desktop lists them in" \
  bash -c 'source ./vm-browser.sh; cam_env; cam_usb 3-2.1 2222 000b 3 12 0e Two; cam_usb 3-10 1111 000a 3 20 0e Ten; a=$(pick_camera); a=$(sed -n 1p <<< "$a"); cam_env; cam_usb 3-10 1111 000a 3 20 0e Ten; cam_usb 3-2.1 2222 000b 3 12 0e Two; b=$(pick_camera); b=$(sed -n 1p <<< "$b"); [ "$a" = "$b" ] && [ "$a" = "Camera found: Two (2222:000b)" ]'
check "auto: an ID that two plugged-in devices share is left out and reported; the next camera is used" \
  bash -c 'source ./vm-browser.sh; cam_env; cam_usb 1-1 1111 000a 1 5 0e Twin; cam_usb 1-2 1111 000a 1 6 0e Twin; cam_usb 3-2 2222 000b 3 12 0e Single; out=$(pick_camera 2>&1; echo "CAMERA=$CAMERA") && grep -qx "CAMERA=2222:000b" <<< "$out" && grep -q "left out.*1111:000a" <<< "$out" && ! grep -q "first of" <<< "$out"'
check "auto: when every camera shares its ID the run stops and says why" \
  bash -c 'source ./vm-browser.sh; cam_env; cam_usb 1-1 1111 000a 1 5 0e Twin; cam_usb 1-2 1111 000a 1 6 0e Twin; out=$( (pick_camera) 2>&1) && exit 1; grep -q "shares its ID" <<< "$out"'
check "auto: a camera's own name is cleaned before it is shown, and an ID that is not one is left out" \
  bash -c 'source ./vm-browser.sh; cam_env; cam_usb 1-1 2222 000b 1 5 0e "$(printf "Cam\033[31m\$(id)\x60x\x60;<a>\nmore")"; cam_usb 1-2 "../x" 000c 1 6 0e Bad; out=$(usb_cameras) && [ "$out" = "2222:000b Cam31m(id)xamore" ]'
if [ "$(id -u)" != 0 ]; then
  check "auto: the camera's name and ID are shown before the udev rule for it" \
    bash -c 'source ./vm-browser.sh; cam_env; cam_usb 3-2 046d 085c 3 12 0e "C922 Pro Stream Webcam"; chmod 400 "$VMB_DEV_USB/003/012"; out=$( (pick_camera; check_camera "$CAMERA") 2>&1) && exit 1; [ "$(grep -n "Camera found: C922 Pro Stream Webcam (046d:085c)" <<< "$out" | cut -d: -f1)" -lt "$(grep -n uaccess <<< "$out" | cut -d: -f1)" ]'
fi
check "auto: the VM keeps the ID that was found, not the word auto" \
  bash -c 'source ./vm-browser.sh; grep -q "\[ \"\$CAMERA\" != auto \] || pick_camera" vm-browser.sh && cam_env; cam_usb 3-2 046d 085c 3 12 0e Cam; pick_camera >/dev/null; is_usb_id "$CAMERA"'
