#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# vm-browser: run web browsers in a small, isolated Fedora or RHEL VM and show them on this desktop (Wayland, via waypipe).
# Runs as your normal user (libvirt user session). See README.md.
# Layout, in the order a run uses it (search for "# ----------"):
#   options and their checks > messages and errors > host checks > ISO files > VM creation >
#   talking to the VM > network guard > host-enforced isolation > guest setup > sound, memory
#   and camera (each: the VM's setting, then what the guest needs) > browsers > disposable VMs >
#   launchers > site launchers > notifications > the end of a run > main.
set -Eeuo pipefail

usage() { cat <<'EOF'
Usage: vm-browser.sh [options] [BROWSER...]

Browsers: chrome  chromium  brave  firefox  prisma
  Run again with more browsers to add them to an existing VM. Browsers in one VM can read
  each other's data: use one --name per trust level.

The VM:
  --name NAME          VM name (default: <os><version>-browsers)
  --os fedora|rhel     Guest distribution (default: fedora)
  --version N          Release (default: fedora 45, rhel 10)
  --image PATH         .qcow2 cloud image or installer .iso (Fedora: downloaded if omitted)
  --rhsm FILE          RHEL registration file: lines org=ORG_ID and key=ACTIVATION_KEY
  --rpm FILE           Install a browser from a local RPM (repeatable)
  --memory GiB         RAM, also for an existing VM (default 8)
  --cpus N             CPUs (default 4)
  --disk SIZE          Disk, thin-provisioned (default 12G)
  --port N             Local SSH port (default: first free from 2230)

Settings, kept until you change them (the VM must have no browser open):
  --network MODE       guarded (default): the VM reaches the internet; your desktop and LAN
                       are blocked by a firewall inside the VM
                       lan: like guarded, but the LAN is allowed
                       isolated: internet only, enforced on this desktop, outside the VM
  --allow-port LIST    With --network isolated: LAN ports to allow, e.g. 22,5353/udp
  --disposable on|off  Discard each session's changes when the VM stops (default off)
  --audio MODE         off (default), out (playback) or duplex (playback and microphone)
  --camera MODE        off (default), auto, or a USB ID such as 046d:085c
  --notify MODE        off (default), generic (a fixed line) or text (title and body)
  --site NAME=URL      Give a web site its own app menu entry and window (repeatable)
  --remove-site NAME   Remove that entry (repeatable)

Actions:
  --update             Install the guest's updates now
  --diagnose           Print the running VM's memory state; changes nothing
  -h, --help           This text. Details: README.md and docs/guide.md
EOF
}

# ---------- options and their checks ----------
# Defaults first; parse_args fills them from the command line and check_options refuses what is not plain.
OS=fedora VER="" IMAGE="" RHSM="" NAME="" PORT="" MEM=8 MEM_SET="" CPUS=4 DISK=12G LAN=0 DISPOSABLE="" UPDATE=0 DIAGNOSE=0 ISOLATE="" LAN_SET="" ALLOW_PORTS="" ALLOW_SET="" AUDIO=""
BROWSERS=() RPMS=() AUDIO_SET="" CAMERA="" CAMERA_SET="" NOTIFY="" SITES=() DROP_SITES=()
parse_args() {
while [ $# -gt 0 ]; do
  case "$1" in
    --os) OS=$2; shift 2;; --version) VER=$2; shift 2;; --image) IMAGE=$(realpath "$2"); shift 2;;
    --rhsm) RHSM=$(realpath "$2"); shift 2;; --rpm) RPMS+=("$(realpath "$2")"); shift 2;;
    --name) NAME=$2; shift 2;; --port) PORT=$2; shift 2;; --memory) MEM=$2; MEM_SET=1; shift 2;;
    --cpus) CPUS=$2; shift 2;; --disk) DISK=$2; shift 2;; -h|--help) usage; exit 0;;
    --network) case ${2:-} in
        guarded) ISOLATE=0 LAN=0;; lan) ISOLATE=0 LAN=1;; isolated) ISOLATE=1 LAN=0;;
        *) die "--network: guarded, lan or isolated";;
      esac; LAN_SET=1; shift 2;;
    # Older spellings, still accepted: --lan, --isolate, --no-isolate, --persistent, bare --disposable.
    --lan) LAN=1 LAN_SET=1; shift;; --isolate) ISOLATE=1; shift;; --no-isolate) ISOLATE=0; shift;;
    --allow-port) ALLOW_PORTS+="${ALLOW_PORTS:+,}${2:-}"; ALLOW_SET=1; shift 2;;
    --audio) AUDIO=${2:-}; AUDIO_SET=1; shift 2;;
    --camera) CAMERA=${2:-}; CAMERA_SET=1; shift 2;;
    --site) [ $# -ge 2 ] || die "--site: NAME=URL"; SITES+=("$2"); shift 2;;
    --remove-site) [ $# -ge 2 ] || die "--remove-site: the NAME of a site"; DROP_SITES+=("$2"); shift 2;;
    --notify) [ $# -ge 2 ] && [ -n "$2" ] || die "--notify: off, generic or text"; NOTIFY=$2; shift 2;;
    --disposable) case ${2:-} in on) DISPOSABLE=1; shift 2;; off) DISPOSABLE=0; shift 2;; *) DISPOSABLE=1; shift;; esac;;
    --persistent) DISPOSABLE=0; shift;; --update) UPDATE=1; shift;; --diagnose) DIAGNOSE=1; shift;;
    chrome|chromium|brave|firefox|prisma) BROWSERS+=("$1"); shift;;
    *) echo "Unknown argument: $1"; usage; exit 1;;
  esac
done
case "$OS" in fedora) VER=${VER:-45};; rhel) VER=${VER:-10};; *) echo "--os must be fedora or rhel"; exit 1;; esac
NAME=${NAME:-$OS$VER-browsers}
[ ${#BROWSERS[@]} -gt 0 ] || [ ${#RPMS[@]} -gt 0 ] || [ -n "$DISPOSABLE" ] || [ "$UPDATE" = 1 ] || [ "$DIAGNOSE" = 1 ] || [ -n "$MEM_SET" ] || [ -n "$ISOLATE" ] || [ -n "$LAN_SET" ] || [ -n "$ALLOW_SET" ] || [ -n "$AUDIO_SET" ] || [ -n "$CAMERA_SET" ] || [ -n "$NOTIFY" ] || [ $((${#SITES[@]} + ${#DROP_SITES[@]})) -gt 0 ] \
  || { echo "Choose at least one browser or --rpm, or for an existing VM a setting or action (see below)."; usage; exit 1; }
check_options
}

# The options go into file paths, the domain XML, cloud-init and kickstart files: plain values only.
check_options() {
  [[ $NAME =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ]] || die "--name: letters, digits and hyphens, at most 63, starting with a letter or digit"
  [[ $VER =~ ^[0-9]{1,3}$ ]] || die "--version: a release number such as 45 or 10"
  [ -z "$PORT" ] || { [[ $PORT =~ ^[0-9]{4,5}$ ]] && [ "$PORT" -ge 1024 ] && [ "$PORT" -le 65535 ]; } || die "--port: a number from 1024 to 65535"
  [[ $MEM =~ ^[1-9][0-9]{0,2}$ ]] || die "--memory: whole GiB, such as 4"
  [[ $CPUS =~ ^[1-9][0-9]{0,2}$ ]] || die "--cpus: a number, such as 4"
  [[ $DISK =~ ^[1-9][0-9]{0,4}[MGT]?$ ]] || die "--disk: a size such as 12G"
  [ -z "$ALLOW_SET" ] || [ "$ISOLATE" != 0 ] || die "--allow-port works only with --network isolated"
  [ "$ISOLATE" != 1 ] || [ "$LAN" = 0 ] || die "--network isolated and lan exclude each other; name single LAN ports with --allow-port"
  [ -z "$AUDIO_SET" ] || is_audio_mode "$AUDIO" || die "--audio: off, out or duplex"
  [ -z "$CAMERA_SET" ] || [ "$CAMERA" = off ] || [ "$CAMERA" = auto ] || is_usb_id "$CAMERA" || die "--camera: auto, a USB ID as lsusb prints it (for example 046d:085c), or off"
  [ -z "$NOTIFY" ] || [[ $NOTIFY =~ ^(off|generic|text)$ ]] || die "--notify: off, generic or text"
  local e
  for e in "${SITES[@]}"; do
    { [[ $e == *=* ]] && is_site_name "${e%%=*}"; } || die "--site: NAME=URL, with a NAME of letters, digits, spaces and . _ - (at most 40)"
    is_site_url "${e#*=}" || die "--site: a plain http or https address such as https://chat.example.com/ (no user name; other characters percent-encoded)"
  done
  for e in "${DROP_SITES[@]}"; do is_site_name "$e" || die "--remove-site: the NAME of a site"; done
  ALLOW_TCP="" ALLOW_UDP=""
  [ -z "$ALLOW_SET" ] || split_ports "$ALLOW_PORTS" || die "--allow-port: ports from 1 to 65535, such as 22 or 22,8443/tcp,5353/udp"
}
# split_ports LIST: sets ALLOW_TCP and ALLOW_UDP (comma-separated numbers) from a list of
# PORT, PORT/tcp and PORT/udp entries. Fails on anything else.
split_ports() {
  local e n; ALLOW_TCP="" ALLOW_UDP=""
  [ -n "$1" ] && [[ $1 != ,* && $1 != *, && $1 != *,,* ]] || return 1
  local IFS=,
  for e in $1; do
    [[ $e =~ ^([1-9][0-9]{0,4})(/(tcp|udp))?$ ]] || return 1
    n=${BASH_REMATCH[1]}; [ "$n" -le 65535 ] || return 1
    if [ "${BASH_REMATCH[3]}" = udp ]; then ALLOW_UDP+="${ALLOW_UDP:+,}$n"; else ALLOW_TCP+="${ALLOW_TCP:+,}$n"; fi
  done
}

# ---------- messages, errors and the VM's stored definition ----------
# What every step uses: the headings, the way a run ends, and how an existing VM's definition is read and changed.

# Constants (seconds unless said otherwise); the VMB_* variables named in the code override some.
SHUTDOWN_WAIT=300      # a VM asked to shut down is given this long before the script gives up
STEP="starting"        # the last heading printed by log(), named when a command fails
log() { STEP=$*; printf '\n== %s\n' "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
# on_error LINE COMMAND: runs when a command fails and nothing handles it (set -e is about to end
# the run), and says where, so a failure is never just a silent exit. Only the main shell reports:
# a failure in a subshell that its caller handles is not an error of the run.
on_error() {
  [ "$BASHPID" = "$MAIN_PID" ] || return 0
  echo "ERROR: stopped at line $1 while: $STEP. The command that failed: $2" >&2
}

# The stored definition of an existing VM, read with virsh and changed with virt-xml (from
# virt-install). Neither goes through text: no sed or awk on the XML.
# vm_xpath XPATH: the nodes of the stored definition that match; nothing if there are none.
vm_xpath() { virsh dumpxml --inactive "$NAME" --xpath "$1"; }
# edit_vm VIRT-XML-OPTION...: changes the stored definition. The VM must be shut off.
edit_vm() {
  local err; err=$(virt-xml "$NAME" "$@" 2>&1 >/dev/null) || { echo "$err" >&2; return 1; }
}
need_virt_xml() { command -v virt-xml >/dev/null || die "changing an existing VM needs virt-xml. Install: sudo dnf install virt-install"; }
# vm_definition_ok: the stored definition is a KVM domain with devices, as this script makes.
vm_definition_ok() {
  [[ $(vm_xpath '/domain/@type') == *'type="kvm"'* && -n $(vm_xpath '/domain/devices') ]] || die "unexpected definition of VM $NAME"
}
# vm_nic_mac: the MAC address of the VM's network card.
vm_nic_mac() {
  local a; a=$(vm_xpath '/domain/devices/interface/mac/@address' | head -1)
  [[ $a =~ address=\"([0-9a-f:]+)\" ]] && echo "${BASH_REMATCH[1]}" || true
}

# ---------- host checks and the VM's folder ----------
# Everything on this desktop that must be there before anything starts.

# State folder, keys and host tools. Separate from parse_args so the tests can source this file.
setup() {
  export LIBVIRT_DEFAULT_URI=qemu:///session
  DIR="$HOME/.local/share/vm-browser/$NAME"
  mkdir -p "$DIR"; chmod 700 "$DIR"
  # Separate keys for the admin account (sudo) and the browser account the launchers use, and
  # the VM's own SSH host key, made here so known_hosts is pinned before the VM first boots.
  KEYF="$DIR/id_ed25519"; BKEYF="$DIR/browser_ed25519"; HKEYF="$DIR/ssh_host_ed25519_key"; KH="$DIR/known_hosts"
  for c in virsh qemu-img passt waypipe xorriso xorrisofs ssh scp curl gpgv gpg ip; do
    command -v "$c" >/dev/null || die "missing $c. Install: sudo dnf install libvirt-client libvirt-daemon-kvm qemu-kvm qemu-img passt waypipe xorriso openssh-clients curl gnupg2 iproute"
  done
  if [ "${AUDIO:-off}" != off ] && ! compgen -G '/usr/lib64/qemu*/audio-pipewire.so' >/dev/null; then
    echo "WARNING: --audio needs qemu's PipeWire module, which was not found. If the VM does not start: sudo dnf install qemu-audio-pipewire" >&2
  fi
  if [ "$ISOLATE" = 1 ] || { [ -z "$ISOLATE" ] && is_isolated; }; then
    for c in pasta nft unshare nsenter flock setsid; do
      command -v "$c" >/dev/null || die "--network isolated: missing $c. Install: sudo dnf install passt nftables util-linux"
    done
  fi
}

# ---------- ISO files (xorriso, which Fedora and RHEL both ship) ----------
# make_iso OUT LABEL FILE...: a small ISO (Joliet and Rock Ridge) with FILE... at its root.
make_iso() {
  local out=$1 label=$2 msg; shift 2
  msg=$(xorrisofs -quiet -o "$out" -V "$label" -J -r "$@" 2>&1) || die "could not make $out: $msg"
}
# iso_label ISO: the volume label.
iso_label() { xorriso -indev "$1" -pvd_info 2>/dev/null | sed -n 's/^Volume Id *: //p'; }
# iso_has_packages ISO: true for a DVD that carries its own package repository.
iso_has_packages() { xorriso -indev "$1" -find / -maxdepth 2 -type d 2>/dev/null | grep -qxE "'/(BaseOS/repodata|repodata|Packages)'"; }
# iso_extract ISO PATH OUT: copies PATH out of the ISO. Only a regular file is accepted: an ISO
# can hold a symlink there, which xorriso would recreate pointing at a file on this desktop, or
# a directory, which it would copy whole. The type is checked in the ISO first and on disk after.
iso_extract() {
  rm -f "$3"
  xorriso -indev "$1" -find "$2" -maxdepth 0 -type f 2>/dev/null | grep -qxF "'$2'" || return 1
  xorriso -osirrox on -indev "$1" -extract "$2" "$3" >/dev/null 2>&1 && [ ! -L "$3" ] && [ -f "$3" ] && return
  if [ -d "$3" ] && [ ! -L "$3" ]; then chmod -R u+w "$3"; fi
  rm -rf "$3"; return 1
}

# ---------- VM creation (skipped if the VM already exists) ----------
create_vm() {
  [ -f "$KEYF" ] || ssh-keygen -q -t ed25519 -N '' -C "vm-browser-$NAME-admin" -f "$KEYF"
  [ -f "$BKEYF" ] || ssh-keygen -q -t ed25519 -N '' -C "vm-browser-$NAME-browser" -f "$BKEYF"
  rm -f "$HKEYF" "$HKEYF.pub"; ssh-keygen -q -t ed25519 -N '' -C "$NAME" -f "$HKEYF"
  local key; key=$(cat "$KEYF.pub")
  if [ -z "$PORT" ]; then   # first port that is neither listening nor assigned to another vm-browser VM
    PORT=2230; while ss -Htln "sport = :$PORT" | grep -q . || cat "$HOME"/.local/share/vm-browser/*/port 2>/dev/null | grep -qx "$PORT"; do PORT=$((PORT+1)); done
  fi
  echo "$PORT" > "$DIR/port"
  # Only this host key is accepted on the port, so a listener another local user starts there
  # first gets no commands and no credentials.
  printf '[127.0.0.1]:%s %s\n' "$PORT" "$(cut -d' ' -f1,2 "$HKEYF.pub")" > "$KH"

  if [ -z "$IMAGE" ]; then
    [ "$OS" = fedora ] || die "RHEL images need a Red Hat login. Download the KVM guest image or DVD ISO from access.redhat.com and pass --image."
    fetch_fedora_cloud
  fi
  case "$IMAGE" in
    *.iso) install_from_iso "$key";;
    *.qcow2|*.img) install_from_cloud_image "$key";;
    *) die "--image must be a .qcow2 or .iso";;
  esac
  rm -f "$HKEYF"   # the VM has it now
}

# Fedora release keys: the primary key fingerprint per release. A Fedora image is used only if
# its CHECKSUM file is signed by the key pinned here for that release. Taken from the
# fedora-gpg-keys package (verified by rpm) and checked against https://fedoraproject.org/security/.
# Add each new release here.
declare -A FEDORA_KEYS=(
  [42]=B0F4950458F69E1150C6C5EDC8AC4916105EF944
  [43]=C6E7F081CF80E13146676E88829B606631645531
  [44]=36F612DCF27F7D1A48A835E4DBFCF71C6D9F90A6
  [45]=4F50A6114CD5C6976A7F1179655A4B02F577861E
  [46]=D924B10D3E810DABDD8B56B596E7E91491211FCE
  [47]=B2E766FA50CA6FA2D5ED06FC09D879E09488FB64
)

# verify_signed FILE KEYRING FINGERPRINT: prints only the signed text of the clearsigned FILE,
# and only if it carries a good signature by the key with FINGERPRINT (primary key). gpgv
# accepts unsigned text around the signed block, so nothing outside the block may be trusted.
verify_signed() {
  local f=$1 keyring fpr=$3 tmp status
  keyring=$(realpath "$2")   # gpgv looks for a bare name in ~/.gnupg
  tmp=$(mktemp -d)
  if ! status=$(gpgv --status-fd 1 --keyring "$keyring" --output "$tmp/signed" "$f" 2>"$tmp/err"); then
    cat "$tmp/err" >&2; rm -rf "$tmp"; return 1
  fi
  # VALIDSIG <signing key> ... <primary key>: the last field is the primary key's fingerprint.
  if ! grep -Eq "^\[GNUPG:\] VALIDSIG [0-9A-F]+ .* $fpr\$" <<< "$status"; then
    echo "signature is good but not by the expected key $fpr" >&2; rm -rf "$tmp"; return 1
  fi
  cat "$tmp/signed"; rm -rf "$tmp"
}

# fedora_cloud_entry VERSION < CHECKSUM text: prints "IMAGE SHA256" for the Cloud Base Generic image.
fedora_cloud_entry() {
  sed -nE "s/^SHA256 \((Fedora-Cloud-Base-Generic-$1-[0-9.]+\.x86_64\.qcow2)\) = ([0-9a-f]{64})\$/\1 \2/p" | head -1
}

fetch_fedora_cloud() {
  local base="https://dl.fedoraproject.org/pub/fedora/linux/releases/$VER/Cloud/x86_64/images"
  local fpr=${FEDORA_KEYS[$VER]:-}
  [ -n "$fpr" ] || die "no pinned signing key for Fedora $VER in this script. Pass --image with an image you have verified, or add the release's key to FEDORA_KEYS."
  log "Finding the Fedora $VER Cloud image"
  local sumf; sumf=$(curl -fsSL "$base/" | grep -oE "Fedora-Cloud-$VER-[0-9.]+-x86_64-CHECKSUM" | sort -uV | tail -1)
  [ -n "$sumf" ] || die "no Fedora $VER Cloud image found at $base"
  curl -fsSL -o "$DIR/CHECKSUM" "$base/$sumf"
  # Any keyring will do: only a signature by the pinned fingerprint is accepted.
  curl -fsSL https://fedoraproject.org/fedora.gpg | gpg --dearmor > "$DIR/fedora.gpg"
  local entry img sum
  entry=$(verify_signed "$DIR/CHECKSUM" "$DIR/fedora.gpg" "$fpr" | fedora_cloud_entry "$VER") || true
  [ -n "$entry" ] || die "CHECKSUM ($sumf) is not signed by the Fedora $VER key $fpr, or lists no Cloud image"
  read -r img sum <<< "$entry"
  log "Downloading $img"
  curl -fL -o "$DIR/$img" "https://download.fedoraproject.org/pub/fedora/linux/releases/$VER/Cloud/x86_64/images/$img"
  [ "$(sha256sum < "$DIR/$img" | cut -d' ' -f1)" = "$sum" ] || { rm -f "$DIR/$img"; die "image checksum mismatch: $img"; }
  IMAGE="$DIR/$img"; DOWNLOADED=1
}

domain_xml() {  # $1 = extra <os> lines, $2 = extra devices, $3 = non-empty: no sound card (the installer)
  cat <<EOF
<domain type='kvm'$(is_isolated && echo " xmlns:qemu='$QEMU_NS'")>
  <name>$NAME</name>
  <description>vm-browser: $OS $VER</description>
  <memory unit='GiB'>$MEM</memory>
  <vcpu>$CPUS</vcpu>
  <os><type arch='x86_64' machine='q35'>hvm</type>$1<boot dev='hd'/></os>
  <features><acpi/><apic/></features>
  <cpu mode='host-passthrough'/>
  <on_reboot>restart</on_reboot>
  <devices>
    <disk type='file' device='disk'><driver name='qemu' type='qcow2' discard='unmap'/><source file='$DIR/disk.qcow2'/><target dev='vda' bus='virtio'/></disk>
    $2
$(is_isolated || nic_xml "")
$([ -n "${3:-}" ] || audio_xml "$(audio_mode)")
$([ -n "${3:-}" ] || camera_xml "$(camera_id)")
    <serial type='pty'/><console type='pty'/>
    <rng model='virtio'><backend model='random'>/dev/urandom</backend></rng>
    <memballoon model='virtio'/>
  </devices>
$(is_isolated && isolated_nic_xml)
</domain>
EOF
}
# nic_xml MAC: the default network card. passt, started by libvirt, with the SSH port forward.
nic_xml() {
  echo "    <interface type='user'>"
  [ -z "$1" ] || echo "      <mac address='$1'/>"
  echo "      <backend type='passt'/>"
  echo "      <portForward proto='tcp' address='127.0.0.1'><range start='$PORT' to='22'/></portForward>"
  echo "      <model type='virtio'/>"
  echo "    </interface>"
}

# nic_spec MAC: the same card as virt-xml's --network option; MAC may be empty.
nic_spec() {
  printf 'type=user,backend.type=passt,model=virtio,portForward.proto=tcp,portForward.address=127.0.0.1,portForward.range.start=%s,portForward.range.to=22%s' \
    "$PORT" "${1:+,mac=$1}"
}

install_from_cloud_image() {
  log "Creating the VM from $(basename "$IMAGE")"
  if [ "${DOWNLOADED:-0}" = 1 ]; then mv "$IMAGE" "$DIR/disk.qcow2"; else cp --sparse=always "$IMAGE" "$DIR/disk.qcow2"; fi
  chmod 600 "$DIR/disk.qcow2"   # the copy keeps the image's mode, and a read-only one can't be resized
  qemu-img resize -q "$DIR/disk.qcow2" "$DISK"
  ( umask 077; cat > "$DIR/user-data" <<EOF
#cloud-config
hostname: $NAME
ssh_pwauth: false
users:
  - name: admin
    groups: [wheel]
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    lock_passwd: true
    ssh_authorized_keys: ["$1"]
ssh_keys:
  ed25519_private: |
$(sed 's/^/    /' "$HKEYF")
  ed25519_public: $(cut -d' ' -f1,2 "$HKEYF.pub")
EOF
  )
  printf 'instance-id: %s\nlocal-hostname: %s\n' "$NAME" "$NAME" > "$DIR/meta-data"
  ( umask 077; make_iso "$DIR/seed.iso" cidata "$DIR/user-data" "$DIR/meta-data" )
  rm -f "$DIR/user-data"   # it holds the host key; the seed disc keeps a copy for cloud-init
  domain_xml "" "<disk type='file' device='cdrom'><driver name='qemu' type='raw'/><source file='$DIR/seed.iso'/><target dev='sda' bus='sata'/><readonly/></disk>" > "$DIR/domain.xml"
  net_up
  virsh define "$DIR/domain.xml" >/dev/null && virsh start "$NAME" >/dev/null
}

install_from_iso() {
  log "Installing $OS $VER from $(basename "$IMAGE") (unattended; 10-30 minutes)"
  local label src="" lesc
  label=$(iso_label "$IMAGE")
  # The label goes into the VM's definition and the installer's command line: plain text only.
  [[ $label =~ ^[A-Za-z0-9._\ -]+$ ]] || die "unexpected volume label in $IMAGE"
  lesc=$(printf '%s' "$label" | sed 's/ /\\x20/g')
  { iso_extract "$IMAGE" /images/pxeboot/vmlinuz "$DIR/vmlinuz" && iso_extract "$IMAGE" /images/pxeboot/initrd.img "$DIR/initrd.img" \
    && [ -s "$DIR/vmlinuz" ] && [ -s "$DIR/initrd.img" ]; } || die "no installer kernel in $IMAGE"
  if iso_has_packages "$IMAGE"; then src="cdrom"
  elif [ "$OS" = fedora ]; then
    # A metalink, not a mirrorlist: it comes over TLS from Fedora and carries the hash of the
    # repository metadata, which in turn hashes every package, so a mirror can't swap packages.
    src="url --metalink=https://mirrors.fedoraproject.org/metalink?repo=fedora-$VER&arch=x86_64"
  else
    [ -n "$RHSM" ] || die "this RHEL boot ISO has no packages; pass --rhsm so the installer can use the Red Hat CDN"
    src="rhsm --organization=$(sed -n 's/^org=//p' "$RHSM") --activation-key=$(sed -n 's/^key=//p' "$RHSM")"
  fi
  mkdir -p "$DIR/ks"; ( umask 077; cat > "$DIR/ks/ks.cfg" <<EOF
text
$src
lang en_US.UTF-8
keyboard us
timezone UTC --utc
network --bootproto=dhcp --hostname=$NAME
rootpw --lock
user --name=admin --groups=wheel --lock
sshkey --username=admin "$1"
selinux --enforcing
firstboot --disable
zerombr
clearpart --all --initlabel
autopart --type=plain --nohome
bootloader --timeout=1
poweroff
%packages --exclude-weakdeps
@core
%end
%post
echo 'admin ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/admin && chmod 440 /etc/sudoers.d/admin
umask 077
cat > /etc/ssh/ssh_host_ed25519_key <<'KEY'
$(cat "$HKEYF")
KEY
echo '$(cut -d' ' -f1,2 "$HKEYF.pub")' > /etc/ssh/ssh_host_ed25519_key.pub
chmod 644 /etc/ssh/ssh_host_ed25519_key.pub; restorecon /etc/ssh/ssh_host_ed25519_key*
%end
EOF
  )
  # The install files hold the host key and, for boot ISOs, the activation key: removed however
  # the install ends.
  trap 'virsh destroy "$NAME" >/dev/null 2>&1; net_down; rm -rf "$DIR/ks" "$DIR/oemdrv.iso" "$DIR/vmlinuz" "$DIR/initrd.img" "$DIR/install.xml"' EXIT
  ( umask 077; make_iso "$DIR/oemdrv.iso" OEMDRV "$DIR/ks" ); rm -rf "$DIR/ks"
  qemu-img create -q -f qcow2 "$DIR/disk.qcow2" "$DISK"
  local cds="<disk type='file' device='cdrom'><driver name='qemu' type='raw'/><source file='$IMAGE'/><target dev='sda' bus='sata'/><readonly/></disk>
    <disk type='file' device='cdrom'><driver name='qemu' type='raw'/><source file='$DIR/oemdrv.iso'/><target dev='sdb' bus='sata'/><readonly/></disk>"
  domain_xml "<kernel>$DIR/vmlinuz</kernel><initrd>$DIR/initrd.img</initrd><cmdline>inst.stage2=hd:LABEL=$lesc inst.ks=hd:LABEL=OEMDRV:/ks.cfg inst.text console=ttyS0</cmdline>" "$cds" noaudio > "$DIR/install.xml"
  net_up
  virsh create "$DIR/install.xml" >/dev/null       # transient: gone after the installer powers off
  local t=0; while virsh domstate "$NAME" >/dev/null 2>&1; do sleep 15; t=$((t+15)); [ "$t" -lt 3600 ] || die "installer did not finish within an hour (virsh console $NAME)"; done
  rm -f "$DIR/oemdrv.iso" "$DIR/vmlinuz" "$DIR/initrd.img" "$DIR/install.xml"; trap - EXIT
  domain_xml "" "" > "$DIR/domain.xml"
  net_up
  virsh define "$DIR/domain.xml" >/dev/null && virsh start "$NAME" >/dev/null
}

# ---------- helpers for talking to the VM ----------
# Every ssh and scp to the VM uses -F none: the desktop's ~/.ssh/config and ssh_config.d are not
# read, so a "Host *" block there can't forward the SSH agent or X11, or add a ProxyCommand.
# The VM's host key is pinned in known_hosts when it is created: StrictHostKeyChecking=yes.
SSHOPT=(-F none -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o HostKeyAlgorithms=ssh-ed25519)
load_port() { PORT=$(cat "$DIR/port"); SSH=(ssh "${SSHOPT[@]}" -i "$KEYF" -o ConnectTimeout=5 -o UserKnownHostsFile="$KH" -p "$PORT"); }
vm()   { "${SSH[@]}" admin@127.0.0.1 "$@"; }
vmsh() { "${SSH[@]}" admin@127.0.0.1 "sudo bash -s $(printf '%q ' "$@")"; }   # run a root script from stdin, args quoted
SSH=()
# guest_has COMMAND: true if COMMAND succeeds in the VM. slow_step TEXT: the heading before a step
# that installs packages in the VM; the steps print it only when they have something to install
# (#44: without it a download of minutes looks like a hang).
guest_has() { vm "$1" >/dev/null 2>&1; }
slow_step() { log "$* (this can take a few minutes)"; }
# wait_vm: until the VM has finished booting, up to 30 minutes (VMB_BOOT_WAIT, in seconds; the
# first boot of a new VM sets it up). Says so if the VM isn't ready at once, then every 30 s.
wait_vm() {
  local began=$SECONDS told=0
  guest_has 'systemctl is-system-running | grep -qxE "running|degraded"' && return 0
  log "Waiting for VM $NAME to start"
  while [ $((SECONDS - began)) -lt "${VMB_BOOT_WAIT:-1800}" ]; do
    # The limit ends a question the VM takes too long over, so the line below keeps coming.
    timeout 25 "${SSH[@]}" admin@127.0.0.1 'systemctl is-system-running --wait >/dev/null 2>&1; echo READY' 2>/dev/null | grep -q READY && return 0
    if [ $((SECONDS - began - told)) -ge 30 ]; then told=$((SECONDS - began)); echo "   still waiting ($told s)"; fi
    sleep "${VMB_BOOT_POLL:-5}"
  done
  die "VM did not come up (virsh console $NAME)"
}
reboot_vm() { vm 'sudo systemctl reboot' >/dev/null 2>&1 || true; sleep 20; wait_vm; }

# ---------- network guard ----------
# passt hands the guest's traffic for the gateway address to the desktop's 127.0.0.1, and its
# traffic for any of the desktop's other addresses (libvirt and container bridges, VPNs, other
# interfaces) to the desktop itself, past the desktop's firewall. Without a guard the browser
# could reach every service listening there: CUPS, keyboard sharing, other VMs' SSH ports, dev
# servers. An nftables table in the guest rejects:
#   - always: the gateway, the desktop's own addresses (taken here, at setup), multicast and
#     broadcast;
#   - unless --lan: private, shared and link-local ranges, and the guest's on-link networks
#     (the LAN, including its global IPv6 prefix).
# DNS, DHCP, IPv6 neighbour discovery and the internet stay open. It is loaded at boot before
# sshd, so no browser starts without it, and again when the network changes. With no gateway
# yet it rejects all IPv4 but DHCP and fails, so systemd retries it: it fails closed. Root in
# the guest could remove it; the browser runs without root.
# host_addrs: the desktop's own addresses, IPv4 and IPv6, except loopback.
host_addrs() {
  ip -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 \
    | grep -E '^[0-9A-Fa-f.:]+$' | grep -vE '^(127\.|::1$)' | sort -u | tr '\n' ' '
}
setup_netguard() {
  local addrs; addrs=$(host_addrs)
  log "Network guard (desktop loopback and own addresses blocked; LAN $([ "$LAN" = 1 ] && echo allowed || echo blocked))"
  local tcp="" udp=""
  if is_isolated; then tcp=$(conf_get ALLOW_TCP); udp=$(conf_get ALLOW_UDP); fi
  guest_has 'rpm -q nftables' || slow_step "Network guard: installing nftables in the VM"
  vmsh "$LAN" "$addrs" "$tcp" "$udp" <<'EOF'
set -e
rpm -q nftables >/dev/null 2>&1 || dnf -y -q install nftables
install -d /etc/vm-browser
printf 'ALLOW_LAN=%q\nHOST_ADDRS=%q\nALLOW_TCP=%q\nALLOW_UDP=%q\n' "$1" "$2" "$3" "$4" > /etc/vm-browser/netguard.conf
cat > /usr/local/sbin/vm-browser-netguard <<'GUARD'
#!/bin/bash
# vm-browser network guard: see setup_netguard in vm-browser.sh. Rejects the guest's traffic to
# the gateway (passt maps it to the desktop's loopback), to the desktop's own addresses, to
# multicast and broadcast and, unless ALLOW_LAN=1, to the LAN. DNS, DHCP and neighbour
# discovery pass. Exits non-zero, with all IPv4 but DHCP rejected, while there is no gateway.
# ALLOW_TCP and ALLOW_UDP (--isolate with --allow-port): ports that stay open to the LAN ranges;
# the desktop enforces the same list outside the VM.
set -euo pipefail
ALLOW_LAN=0 HOST_ADDRS="" ALLOW_TCP="" ALLOW_UDP=""; . /etc/vm-browser/netguard.conf
ports='^[0-9]+(,[0-9]+)*$'
[[ $ALLOW_TCP =~ $ports ]] || ALLOW_TCP=""; [[ $ALLOW_UDP =~ $ports ]] || ALLOW_UDP=""
addr='^[0-9A-Fa-f.:]+(/[0-9]+)?$'
gw4=$(ip -4 route show default | awk '{print $3; exit}')
gw6=""
for _ in $(seq 1 10); do   # IPv6 routes come from router advertisements, maybe a little later
  gw6=$(ip -6 route show default | awk '{print $3; exit}'); [ -n "$gw6" ] && break; sleep 1
done
[[ -z $gw4 || $gw4 =~ $addr ]] || gw4=""; [[ -z $gw6 || $gw6 =~ $addr ]] || gw6=""
host4=() host6=() net4=() net6=()
for a in $HOST_ADDRS; do [[ $a =~ $addr ]] || continue; if [[ $a == *:* ]]; then host6+=("$a"); else host4+=("$a"); fi; done
# The guest's on-link networks (not link-local, which is rejected as a range).
while read -r n; do [[ $n =~ $addr ]] && net4+=("$n"); done < <(ip -4 route show scope link | awk '{print $1}' | sort -u)
while read -r n; do [[ $n =~ $addr && $n != fe80:* ]] && net6+=("$n"); done < <(ip -6 route show | awk '$1 != "default" {print $1}' | sort -u)
# rules [LOCKDOWN]: the ruleset. One rule per address or network, so overlaps can't break it.
# With LOCKDOWN, everything but loopback, DHCP and neighbour discovery is rejected.
rules() {
  local a
  echo 'table inet vm_browser'; echo 'delete table inet vm_browser'
  echo 'table inet vm_browser {'
  echo ' chain out {'
  echo '  type filter hook output priority 0; policy accept;'
  echo '  oif "lo" accept'
  echo '  ct state established,related accept'
  echo '  meta l4proto udp udp dport { 67, 547 } accept'
  echo '  meta l4proto ipv6-icmp icmpv6 type { nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert, mld-listener-report, mld2-listener-report } accept'
  if [ -n "${1:-}" ]; then echo '  counter reject'; echo ' }'; echo '}'; return; fi
  [ -n "$gw4" ] || echo '  meta nfproto ipv4 counter reject'
  [ -n "$gw6" ] || echo '  meta nfproto ipv6 counter reject'
  # DNS may go to the gateway: passt forwards it to the desktop's resolver.
  echo '  meta l4proto { udp, tcp } th dport 53 accept'
  echo '  ip daddr { 224.0.0.0/4, 255.255.255.255 } counter drop'
  echo '  ip6 daddr ff00::/8 counter drop'
  [ -z "$gw4" ] || echo "  ip daddr $gw4 counter reject"
  [ -z "$gw6" ] || echo "  ip6 daddr $gw6 counter reject"
  for a in "${host4[@]}"; do echo "  ip daddr $a counter reject"; done
  for a in "${host6[@]}"; do echo "  ip6 daddr $a counter reject"; done
  if [ "$ALLOW_LAN" != 1 ]; then
    [ -z "$ALLOW_TCP" ] || echo "  ip daddr != { 224.0.0.0/4, 255.255.255.255 } tcp dport { $ALLOW_TCP } accept"
    [ -z "$ALLOW_UDP" ] || echo "  ip daddr != { 224.0.0.0/4, 255.255.255.255 } udp dport { $ALLOW_UDP } accept"
    echo '  ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10 } counter reject'
    echo '  ip6 daddr { fc00::/7, fe80::/10 } counter reject'
    for a in "${net4[@]}"; do echo "  ip daddr $a counter reject"; done
    for a in "${net6[@]}"; do echo "  ip6 daddr $a counter reject"; done
  fi
  echo ' }'
  echo '}'
}
# If the ruleset doesn't load, nothing but loopback, DHCP and neighbour discovery gets out.
if ! rules | nft -f -; then
  rules lockdown | nft -f -
  echo "vm-browser-netguard: the ruleset didn't load; all outgoing traffic is rejected" >&2; exit 1
fi
[ -n "$gw4" ] || { echo "vm-browser-netguard: no IPv4 gateway yet; all IPv4 but DHCP is rejected until there is" >&2; exit 1; }
GUARD
chmod 755 /usr/local/sbin/vm-browser-netguard
cat > /etc/systemd/system/vm-browser-netguard.service <<'UNIT'
[Unit]
Description=vm-browser: block the desktop's loopback and own addresses, and the LAN
Wants=network-online.target
After=network-online.target
Before=sshd.service
StartLimitIntervalSec=0

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/vm-browser-netguard
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
# Network changes (a new address, a router advertisement, DHCP) load it again.
if [ -d /etc/NetworkManager/dispatcher.d ]; then
  cat > /etc/NetworkManager/dispatcher.d/90-vm-browser-netguard <<'HOOK'
#!/bin/sh
case "$2" in up|dhcp4-change|dhcp6-change|connectivity-change) systemctl restart --no-block vm-browser-netguard.service;; esac
HOOK
  chmod 755 /etc/NetworkManager/dispatcher.d/90-vm-browser-netguard
fi
restorecon /usr/local/sbin/vm-browser-netguard /etc/systemd/system/vm-browser-netguard.service \
  /etc/NetworkManager/dispatcher.d/90-vm-browser-netguard 2>/dev/null || true
systemctl daemon-reload
systemctl enable vm-browser-netguard.service >/dev/null 2>&1
systemctl restart vm-browser-netguard.service
nft list table inet vm_browser >/dev/null
EOF
}

# ---------- host-enforced isolation (--isolate) ----------
# The network guard above runs inside the guest, where root could remove it. An isolated VM has
# its limits enforced on this desktop instead, still without root: a helper ($DIR/isolate-net)
# makes a user namespace with a network namespace of its own, connects that to the outside with
# pasta, loads an nftables table inside it, and only then starts passt there. qemu's network
# card is connected to that passt, so everything the guest sends passes the table:
#   allowed: the internet; DNS to this desktop's resolvers; the --allow-port ports on
#            local-network addresses
#   blocked: this desktop (loopback and its own addresses), private, shared and link-local
#            ranges, multicast, broadcast and all IPv6 (the guest gets IPv4 only)
#   inbound: 127.0.0.1:PORT on this desktop to the guest's SSH, as without --isolate
# The helper is started before the VM and stopped after it; the namespace and its rules go with
# it. No helper, no network: a VM started without it has a card connected to nothing. The guard inside the VM
# stays as a second layer. $DIR/isolate.conf (MAC and the allowed ports) marks an isolated VM.
QEMU_NS=http://libvirt.org/schemas/domain/qemu/1.0
is_isolated() { [ -f "${DIR:-/nonexistent}/isolate.conf" ]; }
conf_get() { [ ! -f "$DIR/isolate.conf" ] || sed -n "s/^$1=//p" "$DIR/isolate.conf" | head -1; }
random_mac() { printf '52:54:00:%02x:%02x:%02x\n' $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)); }
net_up() { ! is_isolated || "$DIR/isolate-net" start || die "could not start the isolated network of VM $NAME"; }
net_down() { [ ! -x "$DIR/isolate-net" ] || "$DIR/isolate-net" stop || true; }
# The helper's socket, in the launchers' folder for this VM. The path goes into a qemu option.
net_socket() {
  local s="${XDG_RUNTIME_DIR:-/tmp/vm-browser-$(id -u)}/vm-browser-$NAME/net.sock"
  [[ $s =~ ^/[A-Za-z0-9._/-]+$ ]] || die "--isolate: unexpected runtime folder: $s"
  echo "$s"
}
# The network card of an isolated VM: passed to qemu directly, because libvirt can only start
# passt itself. It sits on the root bus; libvirt puts its own devices behind root ports.
isolated_nic_args() {
  local sock; sock=$(net_socket) || exit 1
  printf '%s\n' -netdev "stream,id=vmbnet0,server=off,addr.type=unix,addr.path=$sock" \
    -device "virtio-net-pci,netdev=vmbnet0,id=vmbnic0,mac=$(conf_get MAC),bus=pcie.0,addr=0x10"
}
isolated_nic_xml() {
  local a args; mapfile -t args < <(isolated_nic_args) || exit 1
  echo "  <qemu:commandline>"
  for a in "${args[@]}"; do echo "    <qemu:arg value='$a'/>"; done
  echo "  </qemu:commandline>"
}
# write_isolation MAC: writes isolate.conf (with ALLOW_TCP and ALLOW_UDP as they are set) and
# the helper. Both are replaced by renaming, so a running helper keeps reading its old file.
write_isolation() {
  [[ $1 =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ ]] || die "unexpected MAC address for VM $NAME"
  printf 'MAC=%s\nALLOW_TCP=%s\nALLOW_UDP=%s\n' "$1" "$ALLOW_TCP" "$ALLOW_UDP" > "$DIR/isolate.conf.new"
  {
    echo '#!/bin/bash'
    echo "# vm-browser: the isolated network of one VM (--isolate). Generated; rerun vm-browser.sh to change it."
    printf 'VM=%q DIR=%q\n' "$NAME" "$DIR"
    cat <<'NETHELPER'
# Usage: isolate-net start|stop. See "host-enforced isolation" in vm-browser.sh.
set -euo pipefail
BASE="${XDG_RUNTIME_DIR:-/tmp/vm-browser-$(id -u)}"; RUN="$BASE/vm-browser-$VM"
mkdir -p -m 700 "$BASE" "$RUN"
[ -O "$BASE" ] && [ -O "$RUN" ] && [ ! -L "$BASE" ] && [ ! -L "$RUN" ] || { echo "vm-browser: $RUN is not ours" >&2; exit 1; }
addr4='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'; ports='^[0-9]+(,[0-9]+)*$'
conf() { sed -n "s/^$1=//p" "$DIR/isolate.conf" | head -1; }
# The running helper holds a lock on net.lock for as long as it lives.
running() { ! flock -n "$RUN/net.lock" true 2>/dev/null; }
# stop_pid FILE NAME: ends the process whose ID is in FILE, if it is ours and is a NAME.
stop_pid() {
  local p; p=$(cat "$1" 2>/dev/null) || return 0
  if [[ $p =~ ^[0-9]+$ ]] && [ -O "/proc/$p" ] && [[ $(cat "/proc/$p/comm" 2>/dev/null) == "$2"* ]]; then kill "$p" 2>/dev/null || true; fi
  rm -f "$1"
}
# rules RESOLVERS DESKTOP_ADDRESSES: the table. One rule per address, so overlaps can't break it.
rules() {
  local a tcp udp; tcp=$(conf ALLOW_TCP); udp=$(conf ALLOW_UDP)
  [[ -z $tcp || $tcp =~ $ports ]] && [[ -z $udp || $udp =~ $ports ]] || { echo "vm-browser: bad port list in $DIR/isolate.conf" >&2; return 1; }
  echo 'table inet vm_browser_isolate {'
  echo ' chain out {'
  echo '  type filter hook output priority 0; policy accept;'
  echo '  oif "lo" accept'
  echo '  ct state established,related accept'
  echo '  meta nfproto ipv6 counter reject'
  for a in $1; do [[ $a =~ $addr4 ]] && echo "  ip daddr $a meta l4proto { tcp, udp } th dport 53 accept"; done
  echo '  ip daddr { 224.0.0.0/4, 255.255.255.255 } counter drop'
  for a in $2; do [[ $a =~ $addr4 ]] && echo "  ip daddr $a counter reject"; done
  [ -z "$tcp" ] || echo "  tcp dport { $tcp } accept"
  [ -z "$udp" ] || echo "  udp dport { $udp } accept"
  echo '  ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 240.0.0.0/4 } counter reject'
  echo ' }'
  echo '}'
}
case "${1:-}" in
  start)
    if ! running; then
      stop_pid "$RUN/pasta.pid" pasta; stop_pid "$RUN/passt.pid" passt; rm -f "$RUN/net.sock"
      # Without the callers' lock files (8 and 9): the helper outlives them.
      setsid "$0" run </dev/null >"$RUN/net.log" 2>&1 8>&- 9>&- &
    fi
    for _ in $(seq 1 150); do
      [ -S "$RUN/net.sock" ] && running && exit 0
      sleep 0.1
    done
    echo "vm-browser: the isolated network of $VM did not start:" >&2; tail -5 "$RUN/net.log" >&2 || true
    "$0" stop; exit 1;;
  stop)
    stop_pid "$RUN/net.pid" isolate-net
    for _ in $(seq 1 50); do running || break; sleep 0.1; done
    stop_pid "$RUN/pasta.pid" pasta; stop_pid "$RUN/passt.pid" passt; rm -f "$RUN/net.sock";;
  rules) rules "${2:-}" "${3:-}";;
  run)
    exec 7>"$RUN/net.lock"; flock -n 7 || exit 0
    echo $$ > "$RUN/net.pid"
    # This desktop's resolvers and its own addresses, as they are now (IPv4; the guest has no IPv6).
    dns=$(awk '$1=="nameserver"{print $2}' /run/systemd/resolve/resolv.conf /etc/resolv.conf 2>/dev/null \
          | grep -E "$addr4" | grep -v '^127\.' | sort -u | tr '\n' ' ') || true
    hosts=$(ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -E "$addr4" | grep -v '^127\.' | sort -u | tr '\n' ' ') || true
    # A desktop whose only resolver is on its loopback (a local caching resolver with no upstream
    # list, a container): pasta forwards DNS, and only DNS, from this link-local address to it.
    fwd=""; [ -n "$dns" ] || { fwd=169.254.1.1; dns=$fwd; }
    rules "$dns" "$hosts" > "$RUN/rules.nft"
    ns=""
    cleanup() { [ -z "$ns" ] || kill "$ns" 2>/dev/null || true; stop_pid "$RUN/pasta.pid" pasta; stop_pid "$RUN/passt.pid" passt; rm -f "$RUN/net.sock" "$RUN/net.pid"; }
    trap cleanup EXIT; trap 'exit 0' TERM INT
    # A user and mount namespace that keeps this user's ID (passt refuses to run as root) and
    # has the capabilities to make a network namespace and load rules into it.
    unshare -U -m --map-user="$(id -u)" --map-group="$(id -g)" --keep-caps --kill-child \
      /bin/bash "$0" inside "$dns" "$fwd" 7>&- &
    ns=$!; wait "$ns";;
  inside)
    port=$(cat "$DIR/port"); [[ $port =~ ^[0-9]{4,5}$ ]] || { echo "vm-browser: bad port in $DIR/port"; exit 1; }
    : > "$RUN/netns"
    unshare -n /bin/bash -c 'mount --bind /proc/self/ns/net "$1"' _ "$RUN/netns"
    # pasta connects the namespace to the outside. --no-map-gw: the gateway's address means the
    # real gateway, never this desktop's loopback. -T/-U none: nothing in the namespace reaches
    # the desktop's loopback ports. Only 127.0.0.1:PORT leads in.
    fargs=(); [ -z "${3:-}" ] || fargs=(--dns-forward "$3")
    pasta -4 --config-net --no-map-gw -t "127.0.0.1/$port" -u none -T none -U none "${fargs[@]}" \
      --netns "$RUN/netns" --log-file "$RUN/pasta.log" --pid "$RUN/pasta.pid"
    in=(nsenter "--net=$RUN/netns")
    # passt starts only once the table is loaded.
    "${in[@]}" nft -f "$RUN/rules.nft"
    "${in[@]}" nft list table inet vm_browser_isolate >/dev/null
    dargs=(); for d in $2; do dargs+=(-D "$d"); done
    exec "${in[@]}" passt --foreground -4 --no-map-gw -a 10.0.2.15 -n 24 -g 10.0.2.2 "${dargs[@]}" \
      -t "$port:22" -u none --socket "$RUN/net.sock" --pid "$RUN/passt.pid" --log-file "$RUN/passt.log";;
  *) echo "Usage: $0 start|stop" >&2; exit 2;;
esac
NETHELPER
  } > "$DIR/isolate-net.new"
  chmod 755 "$DIR/isolate-net.new"
  mv -f "$DIR/isolate-net.new" "$DIR/isolate-net"; mv -f "$DIR/isolate.conf.new" "$DIR/isolate.conf"
}
# redefine_net ISOLATED MAC: gives the existing VM the other kind of network card. The old card
# goes first, so a step that fails leaves the VM with no network, not with the wrong one.
redefine_net() {
  local isolated=$1 mac=$2
  virsh managedsave-remove "$NAME" >/dev/null 2>&1 || true
  vm_definition_ok
  [ -z "$(vm_xpath "/domain/devices/interface[@type!='user']")" ] || die "VM $NAME has a network card vm-browser didn't make; not changing it"
  if [ "$isolated" = 1 ]; then
    [ -z "$(vm_xpath '/domain/devices/interface')" ] || edit_vm --remove-device --network all
    # --edit adds to the qemu arguments that are there (new ports on an isolated VM): clear them first.
    [ -z "$(vm_xpath "/domain/*[local-name()='commandline']")" ] || edit_vm --edit --qemu-commandline clearxml=yes
    edit_vm --edit --qemu-commandline "$(isolated_nic_args | tr '\n' ' ')" || die "could not change the network card of VM $NAME"
  else
    [ -z "$(vm_xpath "/domain/*[local-name()='commandline']")" ] || edit_vm --edit --qemu-commandline clearxml=yes
    edit_vm --add-device --network "$(nic_spec "$mac")" || die "could not change the network card of VM $NAME"
  fi
}
# switch_isolation: applies --isolate, --no-isolate and --allow-port to an existing VM. The VM
# is shut down for it, so no browser may be open.
switch_isolation() {
  local cur=0 want mac
  if is_isolated; then cur=1; fi
  want=${ISOLATE:-$cur}
  [ "$want" = 1 ] || [ -z "$ALLOW_SET" ] || die "--allow-port works only with --network isolated"
  [ "$want" = 0 ] || [ "$LAN" = 0 ] || die "VM $NAME is isolated, so lan does not apply: name single LAN ports with --allow-port, or pass --network lan alone"
  if [ "$want" = 1 ] && [ "$cur" = 1 ] && [ -z "$ALLOW_SET" ]; then ALLOW_TCP=$(conf_get ALLOW_TCP); ALLOW_UDP=$(conf_get ALLOW_UDP); fi
  if [ "$cur" = "$want" ]; then
    [ "$want" = 1 ] || return 0
    if [ "$ALLOW_TCP" = "$(conf_get ALLOW_TCP)" ] && [ "$ALLOW_UDP" = "$(conf_get ALLOW_UDP)" ]; then
      write_isolation "$(conf_get MAC)"; return 0   # this version's helper
    fi
  fi
  run_dir
  if open_sessions; then die "VM $NAME has a browser open. Close its browsers and run this again"; fi
  need_virt_xml
  if [ "$cur" != "$want" ]; then
    log "$([ "$want" = 1 ] && echo "Isolating VM $NAME on this desktop" || echo "Giving VM $NAME the default network again")"
    # The network card moves to another slot and gets another name in the guest: its network
    # profiles must not be tied to the old name.
    if [ "$(virsh domstate "$NAME")" != running ]; then net_up; virsh start "$NAME" >/dev/null; fi
    load_port; wait_vm
    vmsh <<'EOF'
command -v nmcli >/dev/null || exit 0
nmcli -t -f UUID,TYPE connection show | awk -F: '$2 == "802-3-ethernet" {print $1}' | while read -r u; do
  nmcli connection modify "$u" connection.interface-name "" || true
done
EOF
  fi
  if [ "$(virsh domstate "$NAME")" != "shut off" ]; then
    shut_down "its network is unchanged"
  fi
  net_down
  PORT=$(cat "$DIR/port")
  mac=$(conf_get MAC)
  [ -n "$mac" ] || mac=$(vm_nic_mac)
  if [ "$want" = 1 ]; then write_isolation "$mac"; else rm -f "$DIR/isolate.conf" "$DIR/isolate-net"; fi
  redefine_net "$want" "$mac"
}

# ---------- guest setup ----------
# What every run makes sure of in the VM, new or old: packages, the browser account's key, updates, the clock.

# VMs set up before base_setup installed these packages get them on their next run.
# systemd-pam: see base_setup. libglvnd-gles: without it the browser's file chooser (GTK 4, no
# portal in the VM) aborts the whole browser when it opens, because GTK needs libGLESv2.
GUEST_PKGS="systemd-pam libglvnd-gles"
ensure_guest_packages() {
  guest_has "rpm -q $GUEST_PKGS" && return 0
  slow_step "Installing missing packages in the VM"
  vmsh <<< "dnf -y -q install $GUEST_PKGS"
}

base_setup() {
  log "Preparing the VM (updates, display support, automatic updates)"
  if [ "$OS" = rhel ]; then
    [ -n "$RHSM" ] || die "RHEL needs --rhsm FILE for registration and updates"
    { printf 'o=%q\nk=%q\n' "$(sed -n 's/^org=//p' "$RHSM")" "$(sed -n 's/^key=//p' "$RHSM")"
      # shellcheck disable=SC2016  # expanded by the guest's shell, from the o= and k= lines above
      echo 'subscription-manager status >/dev/null 2>&1 || subscription-manager register --org "$o" --activationkey "$k" >/dev/null'
      # A boot ISO install had the key in its kickstart: Anaconda keeps copies of that and logs.
      # shellcheck disable=SC2016  # expanded by the guest's shell
      echo 'grep -rlsF -- "$k" /root /var/log/anaconda /var/log/anaconda.* 2>/dev/null | xargs -r shred -u'; } | vmsh
  fi
  local auto_pkg=dnf5-plugin-automatic auto_timer=dnf5-automatic.timer
  [ "$OS" = rhel ] && auto_pkg=dnf-automatic auto_timer=dnf-automatic.timer
  vmsh "$auto_pkg" "$auto_timer" "$(cat "$BKEYF.pub")" <<'EOF'
set -e
grep -q '^install_weak_deps' /etc/dnf/dnf.conf || echo 'install_weak_deps=False' >> /etc/dnf/dnf.conf
dnf -y -q upgrade
# systemd-pam: SSH logins get a runtime directory (XDG_RUNTIME_DIR), which waypipe's server needs
# when an older waypipe on the desktop (RHEL's 0.8) starts it. Fedora leaves it out of minimal installs.
# libglvnd-gles: the browser's file chooser needs libGLESv2 (see ensure_guest_packages).
dnf -y -q install waypipe systemd-pam google-noto-sans-fonts libglvnd-gles mesa-libEGL mesa-dri-drivers glibc-langpack-en "$1"
printf '[commands]\nupgrade_type = default\ndownload_updates = yes\napply_updates = yes\nreboot = when-needed\n' > /etc/dnf/automatic.conf
systemctl enable "$2" >/dev/null
id browser >/dev/null 2>&1 || useradd -c 'Browser (no admin rights)' browser
install -d -m 700 -o browser -g browser /home/browser/.ssh
echo "$3" > /home/browser/.ssh/authorized_keys
chown browser: /home/browser/.ssh/authorized_keys; chmod 600 /home/browser/.ssh/authorized_keys
restorecon -R /home/browser 2>/dev/null || true
touch /var/lib/vm-browser-base
EOF
  reboot_vm
}

# VMs made by older versions let the launchers in with the admin key: give the browser account
# its own key, and rewrite their launchers below as browsers are (re)installed.
ensure_browser_key() {
  [ -f "$BKEYF" ] && [ -f "$DIR/browser-key-installed" ] && return 0
  [ -f "$BKEYF" ] || ssh-keygen -q -t ed25519 -N '' -C "vm-browser-$NAME-browser" -f "$BKEYF"
  vmsh "$(cat "$BKEYF.pub")" <<'EOF'
set -e
printf '%s\n' "$1" > /home/browser/.ssh/authorized_keys
chown browser: /home/browser/.ssh/authorized_keys; chmod 600 /home/browser/.ssh/authorized_keys
restorecon -R /home/browser/.ssh 2>/dev/null || true
EOF
  : > "$DIR/browser-key-installed"
}

# setup_updates: automatic updates never reboot the VM themselves (#46). dnf-automatic's reboot is
# "shutdown -r +5" with a warning nobody sees: for five minutes no browser could be started, then
# the open ones were killed. And its timer, due while the desktop slept, fires the moment the
# desktop wakes. A VM is shut down when its last browser closes, so an update that needs a
# restart takes effect at the next start; a VM that is kept running (VMB_KEEP_RUNNING) is
# restarted by the launcher then, if it needs it. Every run sets this, so a VM made by an older
# version gets it from its next vm-browser.sh run.
# The guest also keeps its journal across restarts, at most 100 MB, so a failure can be read
# after the restart that followed it.
setup_updates() {
  vmsh <<'EOF'
sed -i "s/^reboot = .*/reboot = never/" /etc/dnf/automatic.conf
if [ ! -f /etc/systemd/journald.conf.d/vm-browser.conf ]; then
  mkdir -p /etc/systemd/journald.conf.d
  printf '[Journal]\nStorage=persistent\nSystemMaxUse=100M\n' > /etc/systemd/journald.conf.d/vm-browser.conf
  systemctl restart systemd-journald && journalctl --flush || true
fi
EOF
  if [ "$UPDATE" = 1 ]; then slow_step "Installing updates in the VM"; vmsh <<< 'dnf -y -q upgrade'; fi
}

# setup_clock: a VM that was paused (the desktop slept, or libvirt saved the VM's memory at
# shutdown and restored it at the next start) wakes up with the clock where it stopped, hours
# or days back, and sign-ins and TLS fail. chrony alone does not repair that: by default it
# steps the clock only in its first three updates after it starts. So chrony reads the desktop's
# clock through KVM's clock device (ptp_kvm) every second, with no network involved, and may
# step the guest's clock at any time. Even so, a running chronyd distrusts a source that jumps
# and stays wrong for minutes (measured: chrony 4.9), while a restarted one steps within
# seconds. A small service in the guest therefore watches chrony's reading of the desktop's
# clock and restarts chronyd when the two differ by more than a second. The launcher waits for
# the result before it starts the browser.
setup_clock() {
  guest_has 'rpm -q chrony' || slow_step "Clock: installing chrony in the VM"
  vmsh <<'EOF'
set -e
rpm -q chrony >/dev/null 2>&1 || dnf -y -q install chrony
c=/etc/chrony.conf
echo ptp_kvm > /etc/modules-load.d/vm-browser-clock.conf
modprobe ptp_kvm 2>/dev/null || true   # not on every desktop: chrony then keeps its network sources
if ! grep -q '^# vm-browser clock$' "$c"; then
  sed -i 's/^makestep /#&/' "$c"
  printf '%s\n' '# vm-browser clock' 'makestep 1 -1' 'refclock PHC /dev/ptp_kvm poll 0 dpoll -1 offset 0' >> "$c"
  systemctl enable chronyd >/dev/null 2>&1
  systemctl restart chronyd
fi
cat > /usr/local/sbin/vm-browser-clock <<'WATCH'
#!/bin/bash
# vm-browser: restarts chronyd when this VM's clock differs from the desktop's by more than a
# second (the VM was paused or restored). PHC0 is chrony's name for the desktop's clock device.
while sleep 2; do
  o=$(chronyc -c sources 2>/dev/null | awk -F, '$3 == "PHC0" { print $8; exit }')
  [[ $o =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || continue
  if awk -v o="$o" 'BEGIN { exit !(o > 1 || o < -1) }'; then
    logger -t vm-browser-clock "clock differs from the desktop's by $o s: restarting chronyd"
    systemctl restart chronyd; sleep 10
  fi
done
WATCH
chmod 755 /usr/local/sbin/vm-browser-clock
restorecon /usr/local/sbin/vm-browser-clock 2>/dev/null || true
cat > /etc/systemd/system/vm-browser-clock.service <<'UNIT'
[Unit]
Description=vm-browser: keep the clock in step with the desktop after a pause
After=chronyd.service
[Service]
ExecStart=/usr/local/sbin/vm-browser-clock
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable vm-browser-clock.service >/dev/null 2>&1
systemctl restart vm-browser-clock.service
EOF
}

# ---------- sound (--audio) ----------
# The VM gets a sound card of its own, and qemu, which runs as this user, plays and records
# through this desktop's PipeWire like any other program. The desktop decides where the sound
# goes (speakers, a Bluetooth headset) and shows the VM as one stream in its mixer. No device of
# the desktop is handed to the VM, and the VM never talks to the desktop's sound server itself.
# The mode is part of the VM's definition on this desktop, where the guest can't change it:
#   out     a card with a playback codec only: the VM has nothing to record from
#   duplex  playback and recording: the VM hears what this desktop's microphone hears
# $DIR/audio holds the mode of a VM that has sound; no file means off.
is_audio_mode() { [[ $1 == off || $1 == out || $1 == duplex ]]; }
audio_mode() {
  local m=""; [ ! -f "${DIR:-/nonexistent}/audio" ] || m=$(head -c 16 "$DIR/audio")
  if [ "$m" = out ] || [ "$m" = duplex ]; then echo "$m"; else echo off; fi
}
# audio_runtime_dir: where this desktop's PipeWire listens. The path goes into the VM's definition.
audio_runtime_dir() {
  local d="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  [[ $d =~ ^/[A-Za-z0-9._/-]+$ ]] || die "--audio: unexpected runtime folder: $d"
  echo "$d"
}
# audio_xml MODE: the sound card and its connection to PipeWire; nothing for off.
audio_xml() {
  local codec=output rd
  case "$1" in out) ;; duplex) codec=duplex;; *) return 0;; esac
  rd=$(audio_runtime_dir) || exit 1
  echo "    <sound model='ich9'><codec type='$codec'/><audio id='1'/></sound>"
  echo "    <audio id='1' type='pipewire' runtimeDir='$rd'><input streamName='vm-browser $NAME'/><output streamName='vm-browser $NAME'/></audio>"
}
# stopped_definition WHAT: shuts the VM down for a change to its stored definition, and checks
# that it is one this script made.
stopped_definition() {
  if [ "$(virsh domstate "$NAME")" != "shut off" ]; then
    shut_down "its $1 is unchanged"
  fi
  net_down
  virsh managedsave-remove "$NAME" >/dev/null 2>&1 || true
  vm_definition_ok
}
# switch_audio: applies --audio to an existing VM. The VM is shut down for it, so no browser
# may be open. The same card and backend as audio_xml, added with virt-xml.
switch_audio() {
  local cur want codec=output rd
  cur=$(audio_mode); want=${AUDIO:-$cur}
  [ "$cur" != "$want" ] || return 0
  [ "$want" = off ] || audio_runtime_dir >/dev/null
  run_dir
  if open_sessions; then die "VM $NAME has a browser open. Close its browsers and run this again"; fi
  log "Sound for VM $NAME: $want"
  need_virt_xml
  stopped_definition "sound setting"
  [ "$cur" != off ] || [ -z "$(vm_xpath '/domain/devices/sound')" ] || die "VM $NAME has a sound card vm-browser didn't make; not changing it"
  # libvirt keeps an audio backend of type none for a VM without sound, and puts it back when it is
  # removed, so only a real backend is removed, and the one that is there is edited, not added to.
  if [ -n "$(vm_xpath '/domain/devices/sound')" ]; then edit_vm --remove-device --sound all || die "could not change the sound card of VM $NAME"; fi
  if [ "$want" = off ]; then
    if [ -n "$(vm_xpath "/domain/devices/audio[@type!='none']")" ]; then edit_vm --remove-device --audio all || die "could not change the sound card of VM $NAME"; fi
  else
    [ "$want" != duplex ] || codec=duplex
    rd=$(audio_runtime_dir) || exit 1
    local backend="id=1,type=pipewire,xpath1.set=./@runtimeDir,xpath1.value=$rd,xpath2.set=./input/@streamName,xpath2.value=vm-browser $NAME,xpath3.set=./output/@streamName,xpath3.value=vm-browser $NAME"
    if [ -n "$(vm_xpath '/domain/devices/audio')" ]; then edit_vm --edit --audio "clearxml=yes,$backend" || die "could not change the sound card of VM $NAME"
    else edit_vm --add-device --audio "$backend" || die "could not change the sound card of VM $NAME"; fi
    edit_vm --add-device --sound "model=ich9,codec.type=$codec,audio.id=1" || die "could not change the sound card of VM $NAME"
  fi
  if [ "$want" = off ]; then rm -f "$DIR/audio"; else echo "$want" > "$DIR/audio"; fi
}
# setup_audio: what the guest needs to use the card. The sound drivers are in kernel-modules,
# which minimal installs and cloud images leave out. PipeWire runs for the browser account, with
# its PulseAudio interface, which is what the browsers use. That account's logins come over SSH
# and have no seat, so it gets the sound devices through the audio group.
setup_audio() {
  [ "$(audio_mode)" != off ] || return 0
  local rc=0
  guest_has 'rpm -q pipewire pipewire-pulseaudio wireplumber && modinfo snd_hda_intel' || slow_step "Sound: installing PipeWire and the sound driver in the VM"
  vmsh <<'EOF' || rc=$?
set -e
rpm -q pipewire pipewire-pulseaudio wireplumber >/dev/null 2>&1 || dnf -y -q install pipewire pipewire-pulseaudio wireplumber
id -nG browser | tr ' ' '\n' | grep -qx audio || usermod -aG audio browser
if ! modinfo snd_hda_intel >/dev/null 2>&1; then
  # The running kernel's modules, if the repositories still have them; otherwise the newest
  # kernel with its modules, and a restart into it (exit code 42).
  dnf -y -q install kernel-modules "kernel-modules-$(uname -r)" 2>/dev/null || { dnf -y -q install kernel-core kernel-modules; exit 42; }
  modinfo snd_hda_intel >/dev/null 2>&1 || exit 42
fi
modprobe snd_hda_intel
EOF
  case $rc in 0) ;; 42) log "Restarting the VM into a kernel with sound drivers"; reboot_vm;; *) die "could not set up sound in VM $NAME";; esac
}

# ---------- memory (--memory, zram, --diagnose) ----------
# A guest with too little memory and no swap does not crash: it thrashes in direct reclaim, stops
# answering, and the display link to the desktop eventually hangs up with every window on it.
# So new VMs get 8 GiB (--memory changes it), a compressed swap in RAM (zram) that makes a spike
# slow instead of fatal, and --diagnose reads the guest's memory state afterwards.
# vm_memory_kib: the VM's configured (maximum) memory in KiB, from its stored definition.
vm_memory_kib() { virsh dominfo "$NAME" 2>/dev/null | awk '/^Max memory:/ { print $3; exit }'; }
# switch_memory: applies --memory to an existing VM. The VM is shut down for it (no browser may be
# open), which also drops a saved memory state: a restore would bring back the old size. The
# stored definition changes (virsh --config), and the VM boots with the new size when this run
# starts it. A size is only ever taken at a full boot, never while a VM runs or is restored.
switch_memory() {
  [ -n "$MEM_SET" ] || return 0
  local cur want=$((MEM * 1048576))
  cur=$(vm_memory_kib)
  [[ $cur =~ ^[0-9]+$ ]] || die "could not read the memory size of VM $NAME"
  [ "$cur" != "$want" ] || return 0
  run_dir
  if open_sessions; then die "VM $NAME has a browser open. Close its browsers and run this again"; fi
  log "Memory of VM $NAME: $((cur / 1048576)) GiB -> $MEM GiB (the VM is shut down and booted again with it)"
  stopped_definition "memory size" >/dev/null || exit 1
  # The maximum may not be below the current size, so raise it first and lower it last.
  if [ "$want" -gt "$cur" ]; then
    virsh setmaxmem "$NAME" "${MEM}GiB" --config >/dev/null && virsh setmem "$NAME" "${MEM}GiB" --config >/dev/null
  else
    virsh setmem "$NAME" "${MEM}GiB" --config >/dev/null && virsh setmaxmem "$NAME" "${MEM}GiB" --config >/dev/null
  fi || die "could not change the memory of VM $NAME (it keeps its old size)"
}
# setup_zram: swap in compressed RAM (zram-generator), half of the guest's RAM. Without any swap
# the kernel can only drop and re-read file pages under pressure, which is the freeze. Every run
# of this script does this, so a VM made by an older version gets it from its next run (--update
# included). Best effort: a guest whose repositories lack the package, or whose kernel lacks the
# zram module, is told so and goes on without it.
setup_zram() {
  local rc=0
  guest_has 'rpm -q zram-generator' || slow_step "Memory: installing zram-generator in the VM"
  vmsh <<'EOF' || rc=$?
rpm -q zram-generator >/dev/null 2>&1 || dnf -y -q install zram-generator || exit 42
if ! grep -q '^# vm-browser zram$' /etc/systemd/zram-generator.conf 2>/dev/null; then
  printf '%s\n' '# vm-browser zram' '[zram0]' 'zram-size = ram / 2' 'compression-algorithm = zstd' > /etc/systemd/zram-generator.conf
fi
printf 'vm.swappiness = 100\nvm.page-cluster = 0\n' > /etc/sysctl.d/99-vm-browser-zram.conf
# Swap in use is left alone: restarting its setup service takes the swap away and then fails.
if ! swapon --show=NAME --noheadings | grep -q zram; then
  modprobe zram 2>/dev/null || true
  systemctl daemon-reload
  systemctl reset-failed systemd-zram-setup@zram0.service dev-zram0.swap 2>/dev/null || true
  systemctl start dev-zram0.swap 2>/dev/null || true
fi
sysctl -q -p /etc/sysctl.d/99-vm-browser-zram.conf >/dev/null 2>&1 || true
swapon --show=NAME --noheadings | grep -q zram || exit 43
EOF
  case $rc in
    0) ;;
    42) echo "WARNING: VM $NAME: zram-generator could not be installed; the VM has no swap" >&2;;
    43) echo "WARNING: VM $NAME: zram swap is configured but not active yet; it starts at the VM's next boot" >&2;;
    *) echo "WARNING: VM $NAME: could not set up zram swap" >&2;;
  esac
}
# diagnose: prints the running guest's memory state. Everything the guest says is hostile text
# for this terminal: control characters (escape sequences) are removed and the length is capped.
diagnose_filter() { LC_ALL=C tr -d '\000-\010\013-\037\177' | head -c 60000; }
diagnose() {
  [ "$(virsh domstate "$NAME" 2>/dev/null)" = running ] \
    || die "VM $NAME is not running. Open one of its browsers first: --diagnose reads the running guest, and its journal of the previous boot"
  load_port
  echo "VM $NAME, configured memory: $(( $(vm_memory_kib) / 1024 )) MiB"
  vmsh <<'EOF' 2>&1 | diagnose_filter
echo "== uptime"; uptime
echo "== free -m"; free -m
echo "== swap"; swapon --show 2>&1; zramctl 2>&1
echo "== /proc/vmstat (since boot; fast-growing allocstall and pgscan_direct mean thrashing)"
grep -E '^(allocstall|pgscan_direct|pgsteal_direct|pgscan_kswapd|pgsteal_kswapd|workingset_refault|pswpin|pswpout|oom_kill|pgmajfault)' /proc/vmstat
echo "== memory pressure (PSI)"; head -c 400 /proc/pressure/memory 2>&1
echo "== largest processes (RSS in KiB)"; ps -eo rss,comm --sort=-rss 2>&1 | head -n 11
echo "== journal, this boot: memory messages"
journalctl -b --no-pager -q 2>&1 | grep -iE 'out of memory|oom|hung task|blocked for more than|page allocation|soft lockup' | tail -n 40
echo "== journal, previous boot: memory messages"
journalctl -b -1 --no-pager -q 2>&1 | grep -iE 'out of memory|oom|hung task|blocked for more than|page allocation|soft lockup' | tail -n 40
EOF
}

# ---------- camera (--camera) ----------
# One USB camera of this desktop, named by its USB vendor and product ID, is part of the VM's
# definition as a USB device of the host. The VM has it from start to shutdown, and launchers
# shut the VM down when its last browser closes, so the desktop has the camera whenever no
# browser of the VM is open. The whole USB device goes to the VM: a microphone built into the
# camera too, whatever --audio says. A VM whose camera is unplugged starts without it.
# qemu runs as this user and opens the camera's raw USB node, which belongs to root unless a
# udev rule gives it to the logged-in user. The script prints that rule; it never runs sudo.
# $DIR/camera holds the ID of a VM that has a camera; no file means none.
is_usb_id() { [[ $1 =~ ^[0-9a-f]{4}:[0-9a-f]{4}$ ]]; }
camera_id() {
  local c=""; [ ! -f "${DIR:-/nonexistent}/camera" ] || c=$(head -c 9 "$DIR/camera")
  if is_usb_id "$c"; then echo "$c"; else echo off; fi
}
# camera_xml ID: the camera as a USB device of the host; nothing for off.
camera_xml() {
  is_usb_id "$1" || return 0
  echo "    <hostdev mode='subsystem' type='usb' managed='no'><source startupPolicy='optional'><vendor id='0x${1%:*}'/><product id='0x${1#*:}'/></source></hostdev>"
}
# camera_spec ID: the same device as virt-xml's --hostdev option. Its shorthand wants the camera
# plugged in; the options below do not, so a VM keeps a camera that is unplugged.
camera_spec() {
  printf 'type=usb,source.startupPolicy=optional,xpath1.set=./@mode,xpath1.value=subsystem,xpath2.set=./@managed,xpath2.value=no,xpath3.set=./source/vendor/@id,xpath3.value=0x%s,xpath4.set=./source/product/@id,xpath4.value=0x%s' "${1%:*}" "${1#*:}"
}
camera_rule() { # ID
  echo "  echo 'SUBSYSTEM==\"usb\", ENV{DEVTYPE}==\"usb_device\", ATTR{idVendor}==\"${1%:*}\", ATTR{idProduct}==\"${1#*:}\", TAG+=\"uaccess\"' | sudo tee /etc/udev/rules.d/70-vm-browser-camera-${1/:/-}.rules"
  echo "  sudo udevadm control --reload && sudo udevadm trigger --subsystem-match=usb --action=change"
}
# camera_nodes ID: the raw USB nodes of the plugged-in devices with that ID, one per line.
: "${VMB_SYS_USB:=/sys/bus/usb/devices}" "${VMB_DEV_USB:=/dev/bus/usb}"
camera_nodes() {
  local d bus dev
  for d in "$VMB_SYS_USB"/*; do
    [ -f "$d/idVendor" ] && [ -f "$d/idProduct" ] && [ -f "$d/busnum" ] && [ -f "$d/devnum" ] || continue
    [ "$(head -c 4 "$d/idVendor"):$(head -c 4 "$d/idProduct")" = "$1" ] || continue
    bus=$(head -c 8 "$d/busnum" | tr -cd 0-9); dev=$(head -c 8 "$d/devnum" | tr -cd 0-9)
    [ -n "$bus" ] && [ -n "$dev" ] || continue
    printf '%s/%03d/%03d\n' "$VMB_DEV_USB" "$((10#$bus))" "$((10#$dev))"
  done
}
# usb_cameras: the plugged-in USB devices that are cameras (they have an interface of the USB
# video class), one "ID NAME" line each, in the order of their place on the bus (bus number,
# then the ports down to the device), which stays the same from run to run while the cameras
# stay plugged where they are. USB devices are counted, not video nodes: a camera has several
# of those, and none while a VM has it. The name is the device's own text: cleaned before use.
usb_cameras() {
  local i d id name seen=" "
  while IFS= read -r i; do
    d=${i%:*}
    [[ $seen != *" $d "* ]] || continue
    seen+="$d "
    [ -f "$d/idVendor" ] && [ -f "$d/idProduct" ] || continue
    id="$(head -c 4 "$d/idVendor"):$(head -c 4 "$d/idProduct")"
    is_usb_id "$id" || continue
    name=""; [ ! -f "$d/product" ] || name=$(head -c 200 "$d/product" | clean_text | LC_ALL=C tr -cd 'A-Za-z0-9 ._()+-')
    echo "$id ${name:-camera}"
  done < <(for i in "$VMB_SYS_USB"/*:*; do
             [ -f "$i/bInterfaceClass" ] && [ "$(head -c 2 "$i/bInterfaceClass")" = 0e ] && echo "$i"
           done | LC_ALL=C sort -V)
}
# pick_camera: --camera auto. Sets CAMERA to the ID of the first camera that is the only
# plugged-in device with its ID, and says which camera that is before anything asks for rights
# to it. The ID is what the VM keeps, so it does not change cameras when another is plugged in.
pick_camera() {
  local cams=() c id n picked="" pname="" others=() shared=()
  mapfile -t cams < <(usb_cameras)
  [ ${#cams[@]} -gt 0 ] || die "--camera auto: no USB camera found on this desktop. Plug one in, or name it by its USB ID (lsusb)"
  for c in "${cams[@]}"; do
    id=${c%% *}
    n=$(camera_nodes "$id" | wc -l)
    if [ "$n" -gt 1 ]; then [[ " ${shared[*]} " == *" $id "* ]] || shared+=("$id")
    elif [ -z "$picked" ]; then picked=$id pname=${c#* }
    else others+=("${c#* } ($id)"); fi
  done
  [ ${#shared[@]} -eq 0 ] || echo "NOTE: left out, because several plugged-in devices have the same ID: ${shared[*]}" >&2
  [ -n "$picked" ] || die "--camera auto: every camera found shares its ID with another plugged-in device; a VM can take a camera only if it is the one device with its ID"
  echo "Camera found: $pname ($picked)"
  if [ ${#others[@]} -gt 0 ]; then
    echo "It is the first of $(( ${#others[@]} + 1 )) by USB port. For another, use --camera with its ID:"
    printf '  %s\n' "${others[@]}"
  fi
  CAMERA=$picked
}
# check_camera ID: stops if this user can't hand the camera over. A VM with a camera it may not
# open does not start, and neither does one that finds two devices with the camera's ID.
check_camera() {
  local nodes
  mapfile -t nodes < <(camera_nodes "$1")
  if [ ${#nodes[@]} -eq 0 ]; then
    echo "NOTE: no USB device $1 is plugged in. The VM starts without a camera until one is. The camera also needs this rule, once:" >&2
    camera_rule "$1" >&2; return 0
  fi
  [ ${#nodes[@]} -eq 1 ] || die "--camera: ${#nodes[@]} USB devices with the ID $1 are plugged in; a VM can take a camera only if it is the one device with its ID"
  [ ! -w "${nodes[0]}" ] || return 0
  echo "This desktop gives the camera's USB node (${nodes[0]}) to root only. Run this once, then run vm-browser.sh again:" >&2
  camera_rule "$1" >&2
  die "--camera: no access to USB device $1"
}
# switch_camera: applies --camera to an existing VM. The VM is shut down for it, so no browser
# may be open.
switch_camera() {
  local cur want
  cur=$(camera_id); want=${CAMERA:-$cur}
  [ "$want" = off ] || check_camera "$want"
  [ "$cur" != "$want" ] || return 0
  run_dir
  if open_sessions; then die "VM $NAME has a browser open. Close its browsers and run this again"; fi
  log "Camera for VM $NAME: $want"
  need_virt_xml
  stopped_definition "camera setting"
  [ "$cur" != off ] || [ -z "$(vm_xpath '/domain/devices/hostdev')" ] || die "VM $NAME has a host device vm-browser didn't give it; not changing it"
  [ -z "$(vm_xpath "/domain/devices/hostdev[@type!='usb']")" ] || die "VM $NAME has a host device vm-browser didn't give it; not changing it"
  if [ -n "$(vm_xpath '/domain/devices/hostdev')" ]; then edit_vm --remove-device --hostdev all || die "could not change the camera of VM $NAME"; fi
  if [ "$want" != off ]; then edit_vm --add-device --hostdev "$(camera_spec "$want")" || die "could not change the camera of VM $NAME"; fi
  if [ "$want" = off ]; then rm -f "$DIR/camera"; else echo "$want" > "$DIR/camera"; fi
}
# setup_camera: what the guest needs to use the camera. The camera driver is in kernel-modules,
# like the sound drivers. The browser account's logins have no seat, so it gets the camera
# through the video group.
setup_camera() {
  [ "$(camera_id)" != off ] || return 0
  local rc=0
  guest_has 'modinfo uvcvideo' || slow_step "Camera: installing the camera driver in the VM"
  vmsh <<'EOF' || rc=$?
set -e
id -nG browser | tr ' ' '\n' | grep -qx video || usermod -aG video browser
if ! modinfo uvcvideo >/dev/null 2>&1; then
  dnf -y -q install kernel-modules "kernel-modules-$(uname -r)" 2>/dev/null || { dnf -y -q install kernel-core kernel-modules; exit 42; }
  modinfo uvcvideo >/dev/null 2>&1 || exit 42
  # A camera that was there before its driver: let udev see it again, now that it can load one.
  udevadm trigger --subsystem-match=usb --action=add || true
fi
EOF
  case $rc in 0) ;; 42) log "Restarting the VM into a kernel with camera drivers"; reboot_vm;; *) die "could not set up the camera in VM $NAME";; esac
}

# ---------- browsers ----------
# All browsers in a VM run as the same "browser" user, so one that is compromised can read the
# others' profiles, cookies and sessions. Warn when a work browser (Prisma Access Browser) and
# other browsers would end up in the same VM.
warn_mixing() {
  local have=() b
  [ -f "$DIR/browsers" ] && mapfile -t have < "$DIR/browsers"
  for b in "${BROWSERS[@]}"; do [ "$b" = prisma ] && have+=(prisma-access-browser-stable) || have+=("$b"); done
  [ ${#RPMS[@]} -eq 0 ] || have+=(rpm)
  local work=0 other=0
  for b in "${have[@]}"; do [ "$b" = prisma-access-browser-stable ] && work=1 || other=1; done
  if [ "$work" = 1 ] && [ "$other" = 1 ]; then
    echo "WARNING: VM $NAME will hold Prisma Access Browser together with other browsers. They share one" >&2
    echo "  account in the VM, so a compromised browser can read the others' cookies and sessions." >&2
    echo "  Use one VM per trust level, e.g. --name work prisma and --name personal firefox." >&2
  fi
  return 0
}

prisma_prereqs() {
  vmsh <<'EOF'
set -e
grep -qw bpf /sys/kernel/security/lsm || { echo "kernel lacks the bpf LSM; Prisma's installer would rewrite boot settings without SELinux. Not installing."; exit 1; }
dnf -y -q install python3-bcc bcc clang "kernel-devel-$(uname -r)"
EOF
}

install_browser() {
  local b=$1
  slow_step "Installing $b in the VM, or updating it"
  case "$b" in
    chrome) vmsh <<'EOF'
set -e
printf '[google-chrome]\nname=google-chrome\nbaseurl=https://dl.google.com/linux/chrome/rpm/stable/x86_64\nenabled=1\ngpgcheck=1\ngpgkey=https://dl.google.com/linux/linux_signing_key.pub\n' > /etc/yum.repos.d/google-chrome.repo
dnf -y -q install google-chrome-stable
EOF
      PKG=google-chrome-stable;;
    brave) vmsh <<'EOF'
set -e
curl -fsSL -o /etc/yum.repos.d/brave-browser.repo https://brave-browser-rpm-release.s3.brave.com/brave-browser.repo
dnf -y -q install brave-browser
EOF
      PKG=brave-browser;;
    firefox) vmsh <<< 'dnf -y -q install firefox'; PKG=firefox;;
    chromium)
      if [ "$OS" = rhel ]; then vmsh "$VER" <<'EOF'
set -e
subscription-manager repos --enable "codeready-builder-for-rhel-$1-x86_64-rpms" >/dev/null
rpm -q epel-release >/dev/null || dnf -y -q install "https://dl.fedoraproject.org/pub/epel/epel-release-latest-$1.noarch.rpm"
dnf -y -q install chromium
EOF
      else vmsh <<< 'dnf -y -q install chromium'; fi
      PKG=chromium;;
    prisma) prisma_prereqs; vmsh <<'EOF'
set -e
printf '[prisma-access-browser]\nname=Prisma Access Browser\nbaseurl=https://updates.talon-sec.com/linux/prisma-access-browser/rpm/stable/x86_64\ngpgcheck=1\ngpgkey=https://updates.talon-sec.com/linux/prisma-access-browser/linux_signing_key.pub\n' > /etc/yum.repos.d/prisma-access-browser.repo
dnf -y -q install prisma-access-browser-stable
systemctl restart pab-protection
EOF
      PKG=prisma-access-browser-stable;;
    *) die "unknown browser: $b";;
  esac
  make_launcher "$PKG"
}

install_rpm() {
  local f=$1 pkg
  pkg=$(rpm -qp --qf '%{NAME}' "$f" 2>/dev/null) || die "not an RPM: $f"
  safe_word "$pkg" || die "refusing package name $(printf '%q' "$pkg") in $f"
  slow_step "Installing $pkg from $(basename "$f") in the VM"
  [ "$pkg" = prisma-access-browser-stable ] && prisma_prereqs
  # Copied into a new folder only admin can open, not a fixed name in a shared folder, where the
  # browser user could plant a file of its own for root to install. (On disk: /tmp is in RAM.)
  local tmpd; tmpd=$(vm 'mktemp -d -p /var/tmp vm-browser.XXXXXXXX') || tmpd=""
  safe_path "$tmpd" || die "could not make a folder for the RPM in the VM"
  scp -q "${SSHOPT[@]}" -i "$KEYF" -o UserKnownHostsFile="$KH" -P "$PORT" "$f" "admin@127.0.0.1:$tmpd/browser.rpm"
  vmsh "$tmpd" <<'EOF'
set -e
[ "$(stat -c '%U %a' "$1")" = "admin 700" ] || { echo "unexpected owner or mode of $1" >&2; exit 1; }
dnf -y -q install "$1/browser.rpm"; rm -rf "$1"
systemctl list-unit-files pab-protection.service >/dev/null 2>&1 && systemctl restart pab-protection || true
EOF
  make_launcher "$pkg"; PKG=$pkg
}

# ---------- disposable VMs (#9) ----------
# A disposable VM keeps its installed system in base.qcow2, read-only, and runs each session on
# disk.qcow2, an empty overlay on top of it. Its launchers make a new overlay before they start
# the VM and again after it stops, so nothing a session changes survives the session: a
# compromise included. Runs of this script (adding browsers, --update) are maintenance: they
# boot from the base with no browser open, then shut the VM down and write their changes into
# the base. While one runs, launchers refuse to start. While the changes are being written into
# the base, $DIR/committing exists: an interrupted write leaves the base incomplete, and only
# base and overlay together are whole, so nothing replaces the overlay until a run has finished
# the write.
is_disposable() { [ -f "$DIR/base.qcow2" ]; }
# fresh_overlay: replaces disk.qcow2 by an empty overlay on the base. The VM must be shut off.
# A saved memory state (virsh managedsave) is dropped too: it belongs to the old overlay.
fresh_overlay() {
  [ ! -e "$DIR/committing" ] || { echo "the overlay of $NAME holds changes not yet written into its base" >&2; return 1; }
  virsh managedsave-remove "$NAME" >/dev/null 2>&1 || true
  qemu-img create -q -f qcow2 -F qcow2 -b "$DIR/base.qcow2" "$DIR/disk.qcow2.new.$$" \
    && mv -f "$DIR/disk.qcow2.new.$$" "$DIR/disk.qcow2"
}
# commit_overlay: writes the overlay's changes into the base. Run again after an interruption,
# it writes them all again, which completes the base.
commit_overlay() {
  : > "$DIR/committing"
  chmod 600 "$DIR/base.qcow2"
  qemu-img commit -q -d "$DIR/disk.qcow2" || return 1
  chmod 400 "$DIR/base.qcow2"
  rm -f "$DIR/committing"
}
# run_dir: the launchers' folder for this VM (session files and the lock), as they compute it.
run_dir() {
  local base="${XDG_RUNTIME_DIR:-/tmp/vm-browser-$(id -u)}"
  RUN="$base/vm-browser-$NAME"
  [ -d "$base" ] || mkdir -m 700 "$base"; [ -d "$RUN" ] || mkdir -m 700 "$RUN"
  [ -O "$base" ] && [ -O "$RUN" ] && [ ! -L "$base" ] && [ ! -L "$RUN" ] || die "$RUN is not ours"
}
# open_sessions: true if a launcher of this VM is open (files of dead ones don't count).
open_sessions() {
  local f; for f in "$RUN"/session.*; do [ -e "$f" ] && kill -0 "${f##*.}" 2>/dev/null && return 0; done
  return 1
}
# begin_maintenance: for a VM that is, or is becoming, disposable. It must be shut off with no
# browser open; launchers are held off until the run ends. Leaving disposable mode (--persistent)
# makes the base the VM's disk again.
MAINT=""
begin_maintenance() {
  [ "$WANT_DISPOSABLE" = 1 ] || is_disposable || return 0
  run_dir
  exec 8>"$RUN/lock"; flock -w 120 8 || die "could not lock $RUN/lock"
  if open_sessions; then die "VM $NAME has a browser open. Close its browsers (the VM then shuts down) and run this again"; fi
  [ "$(virsh domstate "$NAME" 2>/dev/null)" = "shut off" ] \
    || die "VM $NAME is running. Close its browsers, or run: virsh -c qemu:///session shutdown $NAME. Then run this again"
  echo $$ > "$RUN/maintenance"
  trap abort_maintenance EXIT
  # The lock is held until the overlay is in place, so a launcher that is closing can't replace
  # it under this run (launchers also leave the VM alone while the maintenance file is live).
  if [ -e "$DIR/committing" ]; then
    log "Finishing the interrupted save of VM $NAME's installed system"
    commit_overlay || die "could not write the changes into $DIR/base.qcow2"
  fi
  if [ "$WANT_DISPOSABLE" = 0 ]; then
    log "Making VM $NAME persistent: its disk is kept between sessions again"
    rm -f "$DIR/disk.qcow2"; chmod 600 "$DIR/base.qcow2"; mv "$DIR/base.qcow2" "$DIR/disk.qcow2"
    rm -f "$RUN/maintenance"; trap - EXIT; flock -u 8
    return 0
  fi
  if is_disposable; then fresh_overlay || die "could not make an overlay on $DIR/base.qcow2"; fi
  flock -u 8
  MAINT=1
}
# new_maintenance: for a VM created disposable. The rest of the run is maintenance, as for an
# existing one; the lock file is opened here, for end_maintenance to lock when it saves.
new_maintenance() {
  run_dir
  exec 8>"$RUN/lock"
  echo $$ > "$RUN/maintenance"
  trap abort_maintenance EXIT
  MAINT=1
}

# ---------- launchers ----------
# Everything the VM reports is untrusted: a malicious --rpm, a compromised repository or an
# already compromised VM chooses it. It is validated here before it reaches a file or a
# command on the desktop.

# clean_text: one line of printable text, at most 80 characters, for names shown on the desktop.
# C0 controls and DEL go, and so do C1 controls (U+0080-U+009F, which some terminals obey).
clean_text() { LC_ALL=C tr -d '\000-\037\177' | LC_ALL=C sed 's/\xc2[\x80-\x9f]//g' | head -c 80; }
# safe_path / safe_word STRING: true if STRING is a plain command path, or a plain window class
# or package name: no spaces, quotes or shell characters. No part of a path may start with "-":
# the command follows the host on ssh's command line, where ssh still reads options (-A, -X).
safe_path() { [[ $1 =~ ^(/[A-Za-z0-9._+][A-Za-z0-9._+-]*|[A-Za-z0-9][A-Za-z0-9._+-]*)(/[A-Za-z0-9._+][A-Za-z0-9._+-]*)*$ && $1 != *..* && ${#1} -le 200 ]]; }
safe_word() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && ${#1} -le 100 ]]; }
# desktop_quote STRING: STRING as one argument of a .desktop Exec key (spec: double quotes,
# with \ " ` $ escaped by a backslash).
desktop_quote() { local q=${1//\\/\\\\}; q=${q//\"/\\\"}; q=${q//\`/\\\`}; q=${q//\$/\\\$}; printf '"%s"' "$q"; }

# notify_map DESKTOP-ID NAME WORD...: the line per WORD in $DIR/notify.map by which notify_target
# finds this launcher: WORD, DESKTOP-ID and NAME, separated by tabs. All three are clean here.
notify_map() {
  local id=$1 name=$2 w; shift 2
  { [ ! -f "$DIR/notify.map" ] || awk -F'\t' -v id="$id" '$2 != id' "$DIR/notify.map"
    for w in "$@"; do [ -n "$w" ] || continue; printf '%s\t%s\t%s\n' "${w,,}" "$id" "$name"; done | sort -u; } > "$DIR/notify.map.new"
  mv -f "$DIR/notify.map.new" "$DIR/notify.map"
}

# write_launcher PKG NAME EXE ICON-FILE WM: writes the launcher script and the menu entry from
# validated values. EXE is refused unless it is a plain path; NAME is cleaned; WM falls back to
# EXE's file name. With a URL (checked by is_site_url) as sixth argument it is a site's launcher:
# PKG is then "site-SLUG", and the browser opens the URL in an app window.
write_launcher() {
  local pkg=$1 name exe=$3 iconf=$4 wm=$5 url=${6:-} id bin
  name=$(printf '%s' "$2" | clean_text); [ -n "$name" ] || name=$pkg
  safe_path "$exe" || die "refusing the start command the VM reported for $pkg: $(printf '%q' "$exe")"
  safe_word "$wm" || wm=$(basename "$exe")
  id="vmb-$NAME-$pkg"; bin="$HOME/.local/bin/$id"
  mkdir -p "$HOME/.local/bin" "$HOME/.local/share/applications"
  # The values go in as shell-quoted assignments; the rest of the script is fixed text.
  {
    echo '#!/bin/bash'
    echo "# vm-browser launcher. Generated; rerun vm-browser.sh to change it."
    printf 'VM=%q DIR=%q KEY=%q KH=%q PORT=%q EXE=%q\n' "$NAME" "$DIR" "$BKEYF" "$KH" "$PORT" "$exe"
    printf 'NOTIFY=%q APP=%q DID=%q\n' "${NOTIFY:-off}" "$name ($(printf '%s' "$NAME" | clean_text))" "$id"
    if [ -n "$url" ]; then printf 'ARGS=(%q)\n' "--app=$url"; else echo 'ARGS=()'; fi
    declare -f notify_clean notify_target notify_relay
    cat <<'LAUNCHER'
export LIBVIRT_DEFAULT_URI=qemu:///session
# ServerAlive*: a VM that stops answering ends the connection (and with it the windows) after
# 15 s x 12 = 3 minutes, which the launcher then reports, instead of leaving it hung for good.
SSH=(ssh -F none -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o HostKeyAlgorithms=ssh-ed25519 -o ConnectTimeout=3 -o ServerAliveInterval=15 -o ServerAliveCountMax=12 -o UserKnownHostsFile="$KH" -p "$PORT" browser@127.0.0.1)
# One session file per open launcher, so the VM can be stopped when the last one closes.
BASE="${XDG_RUNTIME_DIR:-/tmp/vm-browser-$(id -u)}"; RUN="$BASE/vm-browser-$VM"
mkdir -p -m 700 "$BASE" "$RUN"
# Only folders of our own: in /tmp another user could have made them first.
[ -O "$BASE" ] && [ -O "$RUN" ] && [ ! -L "$BASE" ] && [ ! -L "$RUN" ] || { echo "vm-browser: $RUN is not ours" >&2; exit 1; }
# A disposable VM (one with a base.qcow2) starts every session on a new, empty overlay, and the
# overlay is replaced again when it stops, so nothing from a session is kept.
# While $DIR/committing exists, the base is incomplete without this overlay (an interrupted
# vm-browser.sh run): nothing starts until a run has finished writing it.
fresh() {
  [ -f "$DIR/base.qcow2" ] || return 0
  [ ! -e "$DIR/committing" ] || { echo "vm-browser: VM $VM's installed system was not saved completely; run vm-browser.sh --name $VM --update" >&2; return 1; }
  virsh managedsave-remove "$VM" >/dev/null 2>&1   # a saved memory state belongs to the old overlay
  qemu-img create -q -f qcow2 -F qcow2 -b "$DIR/base.qcow2" "$DIR/disk.qcow2.new.$$" && mv -f "$DIR/disk.qcow2.new.$$" "$DIR/disk.qcow2"
}
# An isolated VM (--isolate) gets its network from a helper on this desktop, which must be up
# before the VM starts and is stopped with it. Without it the VM has no network.
net_up() { [ ! -f "$DIR/isolate.conf" ] || "$DIR/isolate-net" start; }
net_down() { [ ! -x "$DIR/isolate-net" ] || "$DIR/isolate-net" stop; }
start_vm() {   # with the lock held
  [ "$(virsh domstate "$VM" 2>/dev/null)" = running ] || net_up \
    || { rm -f "$RUN/session.$$"; echo "vm-browser: could not start the isolated network of $VM" >&2; exit 1; }
  case "$(virsh domstate "$VM" 2>/dev/null)" in
    running) ;;
    "shut off") fresh || { rm -f "$RUN/session.$$"; echo "vm-browser: could not make a new overlay for $VM" >&2; exit 1; }
                virsh start "$VM" >/dev/null;;
    # Any other state: a disposable VM is started only from "shut off", on a new overlay (the
    # wait below tries again).
    *) [ -f "$DIR/base.qcow2" ] || virsh start "$VM" >/dev/null 2>&1;;
  esac
}
maintaining() { [ -f "$RUN/maintenance" ] && kill -0 "$(cat "$RUN/maintenance")" 2>/dev/null; }
exec 9>"$RUN/lock"
flock -w 120 9
# vm-browser.sh is updating this VM: a browser started now would run in, and be saved into, the
# installed system.
if maintaining; then
  echo "vm-browser: VM $VM is being updated by vm-browser.sh; try again when it has finished" >&2
  command -v notify-send >/dev/null && notify-send -a vm-browser "VM $VM is being updated" "Try again when vm-browser.sh has finished." 2>/dev/null
  exit 1
fi
touch "$RUN/session.$$"
start_vm
flock -u 9
# A disposable VM's installed system gets updates only from vm-browser.sh --update: remind after a week.
if [ -f "$DIR/base.qcow2" ] && [ -n "$(find "$DIR/base.qcow2" -mtime +7 2>/dev/null)" ] && command -v notify-send >/dev/null; then
  notify-send -a vm-browser "VM $VM: installed system is over a week old" "Each session downloads the updates again. Update it with: vm-browser.sh --name $VM --update" 2>/dev/null || true
fi
# Wait for the VM, and for its network guard to be active: no browser starts without it.
# A VM that is going down (a restart or shutdown started inside it, or the shutdown after
# another launcher closed) refuses the browser account's logins until it is back. That is not
# "unreachable": say so on the desktop once and wait for it, up to 15 minutes (VMB_RESTART_WAIT).
# Each refused login counts against this desktop's address at the VM's SSH server, which stops
# answering after a few in a row: while the VM refuses, ask every 15 s, not every 2.
# What the VM's side sends is only ever searched for those messages.
note() { command -v notify-send >/dev/null && notify-send -a vm-browser "$1" "$2" 2>/dev/null; return 0; }
up="" restart="" end=$((SECONDS + ${VMB_START_WAIT:-180}))
while [ "$SECONDS" -lt "$end" ]; do
  err=$("${SSH[@]}" systemctl is-active --quiet vm-browser-netguard.service 2>&1 >/dev/null) && { up=1; break; }
  pause=2
  if grep -qiE 'System is going down|not permitted to log in|pam_nologin|Not allowed at this time' <<< "${err:0:2000}"; then
    pause=${VMB_RESTART_POLL:-15}
    if [ -z "$restart" ]; then
      restart=1; end=$((SECONDS + ${VMB_RESTART_WAIT:-900}))
      echo "vm-browser: VM $VM is restarting; waiting for it" >&2
      note "VM $VM is restarting" "The browser opens when the VM is back. This can take a few minutes."
    fi
  fi
  # A VM that was still shutting down when this launcher started: start it again.
  if [ "$(virsh domstate "$VM" 2>/dev/null)" = "shut off" ]; then flock -w 120 9; start_vm; flock -u 9; fi
  sleep "$pause"
done
if [ -z "$up" ]; then
  rm -f "$RUN/session.$$"
  if [ -n "$restart" ]; then m="It was restarting and did not come back in time. Try again in a few minutes."
  else m="It did not answer, or its network guard isn't active. Check it with: vm-browser.sh --name $VM --update"; fi
  echo "vm-browser: VM $VM is not reachable. $m" >&2
  note "Could not start the browser in VM $VM" "$m"
  exit 1
fi
# A VM that was paused or restored from a saved state wakes with a stale clock, and sign-ins and
# TLS fail until it is right. The guest corrects it from the desktop's clock within seconds
# (setup_clock in vm-browser.sh): wait for that, up to 30 s (VMB_CLOCK_WAIT). What the VM answers is only ever
# read as a number.
clock_off() {
  local g d
  g=$("${SSH[@]}" date +%s 2>/dev/null | head -c 16); [[ $g =~ ^[0-9]{1,12}$ ]] || return 1
  d=$(( g - $(date +%s) )); [ "${d#-}" -gt "${VMB_CLOCK_TOLERANCE:-10}" ]
}
waited=0
while clock_off; do
  if [ "$waited" -ge "${VMB_CLOCK_WAIT:-30}" ]; then
    echo "vm-browser: VM $VM's clock differs from this desktop's; sign-ins and secure pages may fail (run vm-browser.sh --name $VM --update)" >&2
    command -v notify-send >/dev/null && notify-send -a vm-browser "VM $VM: clock is wrong" "Sign-ins and secure pages may fail. Fix: vm-browser.sh --name $VM --update" 2>/dev/null
    break
  fi
  sleep 2; waited=$((waited+2))
done
# ssh joins its arguments into one command line for the VM's shell: quote each one (URLs).
# The browser starts through a short shell script that first tells the guest user's systemd and
# D-Bus which display this connection has. Without it the portal's GTK backend, which they start
# and not waypipe's server, has no display, exits at once, and the file chooser never appears.
# Each connection has its own socket name, so every start sets it again (a stale name from an
# earlier session would point at a dead socket), clears a backend that failed and restarts one
# still running, so it connects to this display. Failures are ignored: guests without a portal
# have nothing to set up. One line, so that any login shell of the guest user can run it.
PREP='systemctl --user import-environment WAYLAND_DISPLAY >/dev/null 2>&1; busctl --user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus UpdateActivationEnvironment "a{ss}" 1 WAYLAND_DISPLAY "$WAYLAND_DISPLAY" >/dev/null 2>&1; systemctl --user reset-failed "xdg-desktop-portal*.service" >/dev/null 2>&1; systemctl --user try-restart xdg-desktop-portal-gtk.service >/dev/null 2>&1; exec "$@"'
set -- "${ARGS[@]}" "$@"   # a site's launcher: --app=URL
CMD="sh -c $(printf %q "$PREP") sh $EXE"; [ $# -eq 0 ] || CMD+=$(printf ' %q' "$@")   # no arguments: no empty one either
# --secctx marks the VM's windows through the wp_security_context_v1 protocol, so compositors
# that support it (Sway, Hyprland, ...) can tell them apart and withhold privileged protocols.
# GNOME doesn't offer it, and waypipe --secctx stops at once there. Whether it is offered is
# checked here, on the desktop, by a short-lived local waypipe client, never from what comes
# back over the connection to the VM, so the VM can't talk the launcher out of it.
SECCTX=()
probe=$(mktemp -d); trap 'rm -rf "$probe"; kill $mw $spid $rpid 2>/dev/null' EXIT   # the last three: started below
waypipe --secctx "vm-browser.$VM" -s "$probe/s" client 2>/dev/null 9>&- & pp=$!
for i in $(seq 1 60); do   # up to 3 s; on GNOME it fails within milliseconds
  kill -0 "$pp" 2>/dev/null || break
  if [ "$i" -ge 4 ] && [ -e "$probe/s" ]; then SECCTX=(--secctx "vm-browser.$VM"); break; fi
  sleep 0.05
done
kill "$pp" 2>/dev/null; wait "$pp" 2>/dev/null
# Low memory in the VM: a guest that runs out of memory slows to a stop (no OOM kill) and its
# display link then drops. Checked once now and then every VMB_MEM_POLL seconds (30) while the
# windows are open; one notification per low spell. Low is under 512 MiB or 5% available.
# What the VM answers is only ever read as numbers. low_mem: 0 low, 1 not low, 2 no answer.
low_mem() {
  local m
  m=$(timeout 10 "${SSH[@]}" "grep -E '^Mem(Total|Available):' /proc/meminfo" 2>/dev/null | head -c 400) || return 2
  MEM_AVAIL=$(sed -n 's/^MemAvailable: *\([0-9]\{1,12\}\) kB$/\1/p' <<< "$m" | head -1)
  MEM_TOTAL=$(sed -n 's/^MemTotal: *\([0-9]\{1,12\}\) kB$/\1/p' <<< "$m" | head -1)
  [ -n "$MEM_AVAIL" ] && [ -n "$MEM_TOTAL" ] && [ "$MEM_TOTAL" -gt 0 ] || return 2
  [ "$MEM_AVAIL" -lt 524288 ] || [ $((MEM_AVAIL * 100 / MEM_TOTAL)) -lt 5 ]
}
mem_note() {
  echo "vm-browser: VM $VM is low on memory ($((MEM_AVAIL / 1024)) of $((MEM_TOTAL / 1024)) MiB available)" >&2
  note "VM $VM is low on memory" "$((MEM_AVAIL / 1024)) of $((MEM_TOTAL / 1024)) MiB left. It may freeze. Close tabs or a call; for more memory: vm-browser.sh --name $VM --memory GiB"
}
memwatch() {   # $1: 0 when the check above found memory low (already told)
  local told="" sl="" rc
  [ "${1:-1}" -ne 0 ] || told=1
  trap '[ -z "$sl" ] || kill "$sl" 2>/dev/null; exit 0' TERM
  while :; do
    sleep "${VMB_MEM_POLL:-30}" & sl=$!; wait "$sl"
    low_mem; rc=$?
    if [ $rc -eq 0 ]; then [ -n "$told" ] || { told=1; mem_note; }; elif [ $rc -eq 1 ]; then told=""; fi
  done
}
low_mem; first=$?; [ $first -ne 0 ] || mem_note
memwatch $first 9>&- & mw=$!
# Notifications (--notify): the VM's notification service runs for as long as this launcher
# does, and notify_relay shows what it sends. The mode is fixed here, not read from the VM.
if [ "$NOTIFY" != off ] && command -v notify-send >/dev/null; then
  exec 8< <(exec "${SSH[@]}" 'DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus exec /usr/local/bin/vm-browser-notifyd' 2>/dev/null </dev/null 9>&-); spid=$!
  notify_relay "$NOTIFY" "$APP" "$DID" <&8 9>&- & rpid=$!
  exec 8<&-
fi
began=$SECONDS
waypipe "${SECCTX[@]}" --no-gpu "${SSH[@]}" "$CMD" 9>&-; rc=$?
kill "$mw" 2>/dev/null; wait "$mw" 2>/dev/null
[ -z "$spid" ] || { kill "$spid" "$rpid" 2>/dev/null; wait "$rpid" 2>/dev/null; }
# A browser that ends with an error (a crash, not a normal close) is reported once, so it doesn't
# look like a silent shutdown. 255 is ssh's own failure: the VM could not be reached.
# A session of at least 20 s (VMB_DROP_MIN) whose display link then dropped is told apart: a VM that is running
# but does not answer has stopped responding (out of memory is the usual cause); one that
# answers again lost the link only.
if [ $rc -ne 0 ]; then
  answers=1; timeout 10 "${SSH[@]}" true >/dev/null 2>&1 || answers=""
  if [ $((SECONDS - began)) -ge "${VMB_DROP_MIN:-20}" ] && [ -z "$answers" ] && [ "$(virsh domstate "$VM" 2>/dev/null)" = running ]; then
    t="VM $VM stopped responding" m="It is running but does not answer, and its windows closed with the display link. Out of memory? Diagnose: vm-browser.sh --name $VM --diagnose. More memory: --memory GiB."
  elif [ $rc -eq 255 ] && [ $((SECONDS - began)) -ge "${VMB_DROP_MIN:-20}" ]; then
    t="Display link to VM $VM dropped" m="The windows closed with it; the VM answers again. Out of memory? Diagnose: vm-browser.sh --name $VM --diagnose"
  elif [ $rc -eq 255 ]; then t="Could not reach VM $VM" m="The connection to the VM failed (ssh exit 255)."
  else t="Browser in VM $VM ended abnormally" m="Exit code $rc. Details: ssh to the VM, then: sudo coredumpctl list; sudo journalctl -b"; fi
  echo "vm-browser: $t ($m)" >&2
  command -v notify-send >/dev/null && notify-send -a vm-browser "$t" "$m" 2>/dev/null || true
fi
# The last window closed: stop the VM, so it isn't running, online, while nothing uses it.
# An automatic update that is running in a persistent VM finishes first (a disposable VM loses
# it anyway). VMB_KEEP_RUNNING=1 skips this.
others() {   # true if another launcher of this VM is still open (session files of dead ones are removed)
  local f; for f in "$RUN"/session.*; do [ -e "$f" ] && ! kill -0 "${f##*.}" 2>/dev/null && rm -f "$f"; done
  compgen -G "$RUN/session.*" >/dev/null
}
flock -w 120 9; rm -f "$RUN/session.$$"; others; last=$?; flock -u 9
# A VM that is kept running never gets the restart an update may need from being shut down:
# restart it now, while no browser is open, if it says it needs one (dnf's exit code 1; a VM
# that lies about it only gains or loses a restart of itself). Automatic updates never restart
# a VM on their own (setup_updates in vm-browser.sh).
if [ $last -ne 0 ] && [ -n "${VMB_KEEP_RUNNING:-}" ] && [ ! -f "$DIR/base.qcow2" ]; then
  "${SSH[@]}" 'dnf -q needs-restarting -r >/dev/null 2>&1; [ $? -ne 1 ]' 2>/dev/null
  if [ $? -eq 1 ]; then
    flock -w 120 9; others || maintaining || virsh reboot "$VM" >/dev/null 2>&1; flock -u 9
  fi
fi
if [ $last -ne 0 ] && [ -z "${VMB_KEEP_RUNNING:-}" ]; then
  for _ in $(seq 1 120); do   # up to an hour
    [ ! -f "$DIR/base.qcow2" ] || break
    # The update services are oneshot: "activating" while they run, "inactive" after.
    "${SSH[@]}" 'systemctl is-active dnf5-automatic.service dnf-automatic.service | grep -qxE "activating|active|deactivating|reloading"' 2>/dev/null || break
    sleep 30
  done
  flock -w 120 9; others || maintaining || virsh shutdown "$VM" >/dev/null 2>&1; flock -u 9
  # A shutdown is a request the guest carries out; a compromised guest could ignore it. If it is
  # still running after the wait (2 minutes) and no launcher has opened since, switch it off.
  for _ in $(seq 1 "${VMB_SHUTDOWN_WAIT:-120}"); do
    [ "$(virsh domstate "$VM" 2>/dev/null)" != "shut off" ] || break
    sleep 1
  done
  flock -w 120 9
  # A vm-browser.sh run that started after the VM stopped owns it now: leave it alone.
  if ! others && ! maintaining; then
    if [ "$(virsh domstate "$VM" 2>/dev/null)" != "shut off" ]; then
      echo "vm-browser: VM $VM did not shut down; switching it off" >&2; virsh destroy "$VM" >/dev/null 2>&1
    fi
    # A disposable VM: this session's changes are discarded now, not only at the next start.
    if [ "$(virsh domstate "$VM" 2>/dev/null)" = "shut off" ]; then net_down; fresh; fi
  fi
  flock -u 9
fi
exit $rc
LAUNCHER
  } > "$bin"
  chmod 755 "$bin"
  {
    echo '[Desktop Entry]'
    echo 'Type=Application'
    echo "Name=$name ($(printf '%s' "$NAME" | clean_text))"
    echo 'Comment=Runs in an isolated VM'
    echo "Exec=$(desktop_quote "$bin")"
    if [ -n "$iconf" ]; then echo "Icon=$id"; else echo 'Icon=web-browser'; fi
    echo 'Terminal=false'
    echo 'Categories=Network;WebBrowser;'
    echo "StartupWMClass=$wm"
  } > "$HOME/.local/share/applications/$id.desktop"
  if [ -n "$url" ]; then set -- "site:$(url_host "$url")"; else set -- "$pkg" "$wm" "$(basename "$exe")"; fi
  notify_map "$id" "$name ($(printf '%s' "$NAME" | clean_text))" "$@"
  echo "Launcher: '$name ($NAME)' in your app menu ($bin)"
}

# fetch_icon GUEST-PATH ID: copies a PNG icon from the VM to the desktop's icon folder as ID.png.
fetch_icon() {
  local tmp dest="$HOME/.local/share/icons/hicolor/256x256/apps"
  tmp=$(mktemp)
  if vm "head -c 524289 -- $(printf '%q' "$1")" > "$tmp" 2>/dev/null && [ "$(stat -c %s "$tmp")" -le 524288 ] \
     && [ "$(head -c 8 "$tmp" | od -An -tx1 | tr -d ' \n')" = 89504e470d0a1a0a ]; then
    mkdir -p "$dest"; mv "$tmp" "$dest/$2.png"; chmod 644 "$dest/$2.png"
  else
    rm -f "$tmp"; return 1
  fi
}

# guest_app PKG: reads name, exe, icon and wm (variables of the caller) from the package's own
# .desktop file in the VM. They are hostile text: write_launcher and fetch_icon check them.
guest_app() {
  local pkg=$1 info
  safe_word "$pkg" || die "refusing package name $(printf '%q' "$pkg")"
  info=$(vmsh "$pkg" <<'EOF'
d=$(rpm -ql "$1" | grep -E '^/usr/share/applications/[^/]+\.desktop$' | head -1)
[ -n "$d" ] || { echo "no desktop file in $1" >&2; exit 1; }
get() { sed -n "0,/^\[Desktop Entry\]/d; /^\[/q; s/^$1=//p" "$d" | head -1; }
icon=$(get Icon)
case "$icon" in
  /*) p=$icon;;
  *) p=$(ls /usr/share/icons/hicolor/{256x256,512x512,192x192,128x128,96x96,64x64,48x48}/apps/"$icon".png /usr/share/pixmaps/"$icon".png 2>/dev/null | head -1);;
esac
exe=$(get Exec | awk '{print $1}')
wm=$(get StartupWMClass)
echo "$(get Name)"; echo "$exe"; echo "$p"; echo "${wm:-$(basename "$exe")}"
EOF
)
  { read -r name; read -r exe; read -r icon; read -r wm; } <<< "$info" || true   # $(...) drops empty last lines
  [ -n "$exe" ] || die "could not find how to start $pkg"
}
# Builds a browser's launcher: name, command, icon and window class of its package.
make_launcher() {
  local pkg=$1 name exe icon wm id
  guest_app "$pkg"
  id="vmb-$NAME-$pkg"
  # Icons are parsed by the desktop's image loaders, so only PNG files up to 512 KiB are taken
  # (no SVG), checked by their signature, under a file name chosen here.
  if [ -n "$icon" ] && safe_path "$icon" && [[ $icon == *.png ]] && fetch_icon "$icon" "$id"; then :; else icon=""; fi
  write_launcher "$pkg" "$name" "$exe" "$icon" "$wm"
  grep -qx -- "$pkg" "$DIR/browsers" 2>/dev/null || echo "$pkg" >> "$DIR/browsers"
  gtk-update-icon-cache -q -t "$HOME/.local/share/icons/hicolor" 2>/dev/null || true
}

# ---------- launchers for one site (--site) ----------
# A site of its own in the app menu (#31): the VM's Chromium-based browser opens it in an app
# window, whose window class names the site, so the desktop treats it as an application of its own.
# $DIR/sites keeps them, a line each: NAME, URL and the browser's package, separated by tabs.
is_site_name() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]{0,39}$ ]]; }
SITE_URL_RE='^https?://[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:[0-9]{1,5})?(/[A-Za-z0-9._~%/?=&+@:,;!*()#-]*)?$'
is_site_url() { [ ${#1} -le 500 ] && [[ $1 =~ $SITE_URL_RE ]]; }
site_slug() { local l=${1,,}; printf '%s' "${l//[^a-z0-9]/-}"; }
url_host() { local h=${1#*://}; h=${h%%[/?#]*}; printf '%s' "$h"; }   # with its port, if it has one
# site_class PKG URL: the Wayland app ID Chromium gives an app window: "chrome-HOST_PATH-Default",
# where characters that don't belong in a file name are "_". Brave has its own prefix.
site_class() {
  local prefix=chrome host path; [ "$1" != brave-browser ] || prefix=brave
  host=$(url_host "$2"); host=${host%%:*}
  path=${2#*://}; path=${path%%[?#]*}; case "$path" in */*) path=/${path#*/};; *) path=/;; esac
  printf '%s-%s_%s-Default' "$prefix" "$host" "${path//\//_}"
}
# chromium_based: the first Chromium-based browser named in this run, or else installed in the VM.
chromium_based() {
  local b have=()
  [ ! -f "$DIR/browsers" ] || mapfile -t have < "$DIR/browsers"
  for b in "${BROWSERS[@]}" "${have[@]}"; do
    case "$b" in
      chrome|google-chrome-stable) echo google-chrome-stable; return 0;;
      chromium) echo chromium; return 0;;
      brave|brave-browser) echo brave-browser; return 0;;
      prisma|prisma-access-browser-stable) echo prisma-access-browser-stable; return 0;;
      *) ;;
    esac
  done
  return 1
}
# save_sites: brings $DIR/sites up to date with --site and --remove-site, before the VM is touched.
save_sites() {
  local e n name url p pkg=""
  if [ ${#SITES[@]} -gt 0 ]; then
    pkg=$(chromium_based) || die "--site needs a Chromium-based browser in VM $NAME: add chrome, chromium, brave or prisma to this run"
  fi
  touch "$DIR/sites"
  for n in "${DROP_SITES[@]}" "${SITES[@]%%=*}"; do
    e=$(site_slug "$n")
    while IFS=$'\t' read -r name url p; do [ "$(site_slug "$name")" = "$e" ] || printf '%s\t%s\t%s\n' "$name" "$url" "$p"; done < "$DIR/sites" > "$DIR/sites.new"
    mv -f "$DIR/sites.new" "$DIR/sites"
    rm -f "$HOME/.local/bin/vmb-$NAME-site-$e" "$HOME/.local/share/applications/vmb-$NAME-site-$e.desktop" \
      "$HOME/.local/share/icons/hicolor/256x256/apps/vmb-$NAME-site-$e.png"
    notify_map "vmb-$NAME-site-$e" ""
  done
  for e in "${SITES[@]}"; do printf '%s\t%s\t%s\n' "${e%%=*}" "${e#*=}" "$pkg" >> "$DIR/sites"; done
}
# make_site NAME URL PKG: writes the site's launcher. Its icon is the site's own apple-touch-icon,
# which the VM's browser account fetches, or else the browser's; fetch_icon checks it as any other.
make_site() {
  local site=$1 url=$2 pkg=$3 name exe icon wm id dest="$HOME/.local/share/icons/hicolor/256x256/apps"
  guest_app "$pkg"
  id="vmb-$NAME-site-$(site_slug "$site")"; icon=""
  if [ -s "$dest/$id.png" ]; then icon=1
  elif vmsh "${url%%://*}://$(url_host "$url")" <<'EOF' >/dev/null 2>&1 && fetch_icon /var/lib/vm-browser-site-icon.png "$id"; then icon=1
for p in apple-touch-icon.png apple-touch-icon-precomposed.png; do
  runuser -u browser -- curl -fsSL --proto =https,http --max-time 10 --max-filesize 524288 "$1/$p" > /var/lib/vm-browser-site-icon.png && exit 0
done
exit 1
EOF
  elif [ -s "$dest/vmb-$NAME-$pkg.png" ]; then cp -- "$dest/vmb-$NAME-$pkg.png" "$dest/$id.png"; icon=1; fi
  write_launcher "site-$(site_slug "$site")" "$site" "$exe" "$icon" "$(site_class "$pkg" "$url")" "$url"
}

# ---------- notifications (--notify) ----------
# A small service in the VM owns org.freedesktop.Notifications for the browser user and prints
# one line per event on stdout; the launcher reads them over its SSH connection and shows them
# with notify-send under the launcher's own desktop entry. The VM's lines are hostile input:
# notify_relay (below) checks every field, cleans and caps the text, rate limits, and passes on
# no markup, image, link, sound or action. The mode is kept on the desktop ($DIR/notify.mode)
# and written into each launcher, so nothing in the VM can change it.
#
# Line format, fields separated by one space: "notify ID TITLE BODY APP" or "close ID" (ID is a
# number, the others are base64, "-" for empty; APP is the sender's desktop entry and name, one per
# line), and "ping" now and then.
#
# What the browsers need from the service (seen with Firefox 161 and Chromium, #30): they send
# nothing to one that doesn't offer "actions" and markup, so it offers them and drops what comes.
# Because of the markup the body arrives escaped (&lt;), which notify_clean undoes.
#
# One service runs per VM at a time: with several launchers open, the next one waits in D-Bus's
# queue for the name and takes over when the first closes. Whichever runs, a notification is shown
# under the launcher of the browser it names ($DIR/notify.map, written with the launchers).
NOTIFYD=/usr/local/bin/vm-browser-notifyd
notifyd_source() {
  cat <<'PYEOF'
#!/usr/bin/python3
# vm-browser: notification service for the browser user. Prints events on stdout (see vm-browser.sh).
import base64, sys
from gi.repository import Gio, GLib

XML = """<node><interface name="org.freedesktop.Notifications">
<method name="GetCapabilities"><arg direction="out" type="as"/></method>
<method name="Notify"><arg direction="in" type="s"/><arg direction="in" type="u"/><arg direction="in" type="s"/>
<arg direction="in" type="s"/><arg direction="in" type="s"/><arg direction="in" type="as"/>
<arg direction="in" type="a{sv}"/><arg direction="in" type="i"/><arg direction="out" type="u"/></method>
<method name="CloseNotification"><arg direction="in" type="u"/></method>
<method name="GetServerInformation"><arg direction="out" type="s"/><arg direction="out" type="s"/>
<arg direction="out" type="s"/><arg direction="out" type="s"/></method>
<signal name="NotificationClosed"><arg type="u"/><arg type="u"/></signal>
</interface></node>"""
PATH, IFACE = "/org/freedesktop/Notifications", "org.freedesktop.Notifications"
live, state = set(), {"next": 1}
loop = GLib.MainLoop()

def out(line):
    try:
        sys.stdout.write(line + "\n"); sys.stdout.flush()
    except OSError:
        loop.quit()
    return True

def enc(text, cap):
    b = text.encode("utf-8", "replace")[:cap]
    return base64.b64encode(b).decode() if b else "-"

def on_call(conn, sender, path, iface, method, params, inv):
    if method == "GetCapabilities":
        inv.return_value(GLib.Variant("(as)", (["actions", "body", "body-markup", "icon-static", "persistence"],)))
    elif method == "GetServerInformation":
        inv.return_value(GLib.Variant("(ssss)", ("vm-browser", "vm-browser", "1", "1.2")))
    elif method == "Notify":
        app, rid, _icon, title, body, _actions, hints = params.unpack()[:7]
        app = "%s\n%s" % (hints.get("desktop-entry", ""), app)
        if rid in live:
            nid = rid
        else:
            nid = state["next"]; state["next"] += 1; live.add(nid)
        out("notify %d %s %s %s" % (nid, enc(title, 300), enc(body, 900), enc(app, 100)))
        inv.return_value(GLib.Variant("(u)", (nid,)))
    elif method == "CloseNotification":
        nid = params.unpack()[0]
        if nid in live:
            live.discard(nid)
            out("close %d" % nid)
            conn.emit_signal(None, PATH, IFACE, "NotificationClosed", GLib.Variant("(uu)", (nid, 3)))
        inv.return_value(None)

def on_bus(conn, name):
    conn.register_object(PATH, Gio.DBusNodeInfo.new_for_xml(XML).interfaces[0], on_call, None, None)

# With the name taken by another launcher's service, this one waits in the queue for it (then
# "lost" is called with a connection); without a connection there is nothing to wait for.
Gio.bus_own_name(Gio.BusType.SESSION, IFACE, Gio.BusNameOwnerFlags.NONE,
    on_bus, None, lambda c, n: None if c else loop.quit())
GLib.timeout_add_seconds(5, lambda: out("ping"))   # a dead connection shows as a failed write
loop.run()
PYEOF
}

# setup_notify: installs the service in the VM (only when a launcher will use it).
setup_notify() {
  [ "$NOTIFY" != off ] || return 0
  guest_has 'rpm -q python3 python3-gobject-base' || slow_step "Notifications: installing python3-gobject-base in the VM"
  { echo 'rpm -q python3 python3-gobject-base >/dev/null 2>&1 || dnf -y -q install python3 python3-gobject-base'
    printf 'cat > %s <<'"'"'PYEOF'"'"'\n' "$NOTIFYD"; notifyd_source
    echo PYEOF
    printf 'chmod 755 %s; restorecon %s 2>/dev/null || true\n' "$NOTIFYD" "$NOTIFYD"; } | vmsh
}

# notify_clean MAX: text from the VM on stdin: one line of valid UTF-8, tags removed, escaped
# characters (&lt;) turned back, then no control or invisible direction characters and no markup
# characters, at most MAX bytes. The removing comes last, so nothing escaped gets past it.
notify_clean() {
  iconv -f UTF-8 -t UTF-8 -c 2>/dev/null | LC_ALL=C tr '\n\t' '  ' \
    | LC_ALL=C sed -e 's/<[^<>]*>//g' -e 's/&lt;/\xe2\x80\xb9/g' -e 's/&gt;/\xe2\x80\xba/g' -e 's/&quot;/"/g' \
        -e "s/&#39;/'/g" -e "s/&apos;/'/g" -e 's/&amp;/\&/g' -e 's/   */ /g' \
    | LC_ALL=C tr -d '\000-\037\177<>' \
    | LC_ALL=C sed -e 's/\xc2[\x80-\x9f]//g' -e 's/\xe2\x80[\x8b-\x8f\xa8-\xae]//g' -e 's/\xe2\x81[\xa0-\xa9]//g' \
        -e 's/\xef\xbb\xbf//g' -e 's/&/\xef\xbc\x86/g' \
    | head -c "$1" | iconv -f UTF-8 -t UTF-8 -c 2>/dev/null
}

# notify_target APP-FIELD BODY-FIELD: sets app and did (of notify_relay) to the launcher of the site
# (--site) or else of the browser that the VM says sent the notification, if $DIR/notify.map has it. What the VM says is only compared
# with the map's entries: a false claim moves a notification to another launcher of the same VM.
notify_target() {
  local words="" host="" key d n
  [ -r "$DIR/notify.map" ] || return 0
  # Chromium-based browsers put the site's host in the first line of the body.
  [ "$2" = - ] || host=$(printf '%s' "$2" | base64 -d 2>/dev/null | head -1 | LC_ALL=C tr -d '\000' | LC_ALL=C sed 's/<[^<>]*>//g' | head -c 300)
  if [[ $host =~ ^[a-z0-9.-]+(:[0-9]+)?$ ]]; then
    while IFS=$'\t' read -r key d n; do
      if [ "$key" = "site:$host" ]; then app=$n did=$d; return 0; fi
    done < "$DIR/notify.map"
  fi
  [ "$1" = - ] || words=$(printf '%s' "$1" | base64 -d 2>/dev/null | LC_ALL=C tr -d '\000' | LC_ALL=C tr '[:upper:]' '[:lower:]')
  while IFS=$'\t' read -r key d n; do
    if grep -qxF -- "$key" <<< "$words"; then app=$n did=$d; return 0; fi
  done < "$DIR/notify.map"
}
# notify_relay MODE APP DESKTOP-ID: reads the VM's event lines on stdin and shows them with
# notify-send under DESKTOP-ID (the launcher's .desktop file, without ".desktop"). Fixed limits:
# lines of 2000 characters, 10 new notifications per 10 seconds (VMB_NOTIFY_RATE), 200 open ones.
notify_relay() {
  local mode=$1 own_app=$2 own_did=$3 app did line chunk kind id t b a extra title body d
  local -A map=()
  local -i cnt=0 start=$SECONDS
  local -a args
  while :; do
    IFS= read -r -n 2000 line || [ -n "$line" ] || break
    if [ "${#line}" -ge 2000 ]; then
      while IFS= read -r -n 2000 chunk && [ "${#chunk}" -ge 2000 ]; do :; done
      continue
    fi
    kind="" id="" t="" b="" a="" extra=""
    read -r kind id t b a extra <<< "$line" || true
    [[ $id =~ ^[0-9]{1,9}$ ]] || continue
    case "$kind" in
      notify)
        [ -z "$extra" ] || continue
        [[ $t =~ ^(-|[A-Za-z0-9+/]{0,600}={0,2})$ && $b =~ ^(-|[A-Za-z0-9+/]{0,1400}={0,2})$ && $a =~ ^(-|[A-Za-z0-9+/]{0,200}={0,2})$ ]] || continue
        [ -n "${map[$id]:-}" ] || [ "${#map[@]}" -lt "${VMB_NOTIFY_MAX:-200}" ] || continue
        if [ $((SECONDS - start)) -ge 10 ]; then start=$SECONDS cnt=0; fi
        [ "$cnt" -lt "${VMB_NOTIFY_RATE:-10}" ] || continue
        cnt+=1
        title="New notification" body=""
        if [ "$mode" = text ]; then
          title="" body=""
          [ "$t" = - ] || title=$(printf '%s' "$t" | base64 -d 2>/dev/null | notify_clean 80)
          [ "$b" = - ] || body=$(printf '%s' "$b" | base64 -d 2>/dev/null | notify_clean 300)
          [ -n "$title" ] || title="Notification"
        fi
        app=$own_app did=$own_did; notify_target "$a" "$b"
        args=(-a "$app" -p "--hint=string:desktop-entry:$did")
        [ -z "${map[$id]:-}" ] || args+=(-r "${map[$id]}")
        args+=(-- "$title"); [ -z "$body" ] || args+=("$body")
        d=$(notify-send "${args[@]}" 2>/dev/null) || continue
        [[ $d =~ ^[0-9]{1,10}$ ]] && map[$id]=$d
        ;;
      close)
        [ -n "${map[$id]:-}" ] || continue
        gdbus call --session --dest org.freedesktop.Notifications --object-path /org/freedesktop/Notifications \
          --method org.freedesktop.Notifications.CloseNotification "${map[$id]}" >/dev/null 2>&1 || true
        unset "map[$id]"
        ;;
      *) ;;
    esac
  done
}

# load_lan: the LAN setting is kept on the desktop like the others, so a run without --network
# keeps it. An isolated VM never has the LAN open; anything but 0 or 1 in the file means 0.
load_lan() {
  if [ "$ISOLATE" = 1 ]; then LAN=0; elif [ -z "$LAN_SET" ]; then LAN=$(cat "$DIR/lan" 2>/dev/null || true); fi
  [[ $LAN =~ ^[01]$ ]] || LAN=0
}

# ---------- the end of a run ----------
# Shutting the VM down, saving a maintenance run's changes, and saying what state the VM is left in.

# shut_down CONSEQUENCE: asks the VM to shut down and waits for SHUTDOWN_WAIT seconds. A guest
# that ignores the request ends the run, and CONSEQUENCE says what that leaves as it was.
shut_down() {
  local t=0
  virsh shutdown "$NAME" >/dev/null
  until [ "$(virsh domstate "$NAME" 2>/dev/null)" = "shut off" ]; do
    sleep 2; t=$((t+2)); [ "$t" -lt "$SHUTDOWN_WAIT" ] || die "VM $NAME did not shut down; $1"
  done
}

# A run that fails discards what it changed in a disposable VM, unless it failed while writing
# them into the base: then the overlay is kept for the next run to finish the write.
abort_maintenance() {
  if [ -e "$DIR/committing" ]; then
    echo "The installed system of VM $NAME was not saved completely. Run vm-browser.sh --name $NAME --update to finish it; until then its launchers don't start." >&2
  elif is_disposable; then
    virsh destroy "$NAME" >/dev/null 2>&1; net_down; fresh_overlay
  fi
  rm -f "$RUN/maintenance"
}

# end_maintenance: waits for a running automatic update (so it isn't cut off), shuts the VM down
# and writes this run's changes into the base; a VM becoming disposable gets its disk as base.
end_maintenance() {
  [ -n "$MAINT" ] || return 0
  log "Shutting VM $NAME down and saving this run's changes as its installed system"
  wait_updates
  shut_down "this run's changes are discarded"
  net_down
  # A launcher written by an older version doesn't wait for this run: a browser it opened ran
  # in this VM, and its session must not become the installed system.
  flock -w 120 8 || die "could not lock $RUN/lock"
  if open_sessions; then die "a browser of VM $NAME was opened during this run (an older launcher?); this run's changes are discarded"; fi
  if is_disposable; then
    commit_overlay || die "could not write the changes into $DIR/base.qcow2"
  else
    mv "$DIR/disk.qcow2" "$DIR/base.qcow2"; chmod 400 "$DIR/base.qcow2"
  fi
  fresh_overlay || die "could not make an overlay on $DIR/base.qcow2"
  flock -u 8
  rm -f "$RUN/maintenance"; trap - EXIT
}

# wait_updates: waits for an automatic update that is running in the VM, up to an hour, so that a
# shutdown doesn't cut it off.
wait_updates() {
  local i
  for i in $(seq 1 360); do
    vm 'systemctl is-active dnf5-automatic.service dnf-automatic.service | grep -qxE "activating|active|deactivating|reloading"' 2>/dev/null || return 0
    [ $((i % 6)) -ne 1 ] || echo "   the VM is installing its automatic updates; waiting for them"
    sleep "${VMB_UPDATE_POLL:-10}"
  done
}

# end_run: the end of a run on a persistent VM (#45). With no browser open, nothing would ever shut
# the VM down: it would stay online, and hold the camera and the microphone it has. So it is shut
# down here as a launcher does after the last browser closes: under the launchers' lock, after a
# running update, and switched off if it ignores the request for 2 minutes. A VM with a browser
# open is left alone, and VMB_KEEP_RUNNING=1 keeps the VM up, as it does for launchers.
# end_run sets VM_STATE, for the last line of the run: "shut off", "open" or "kept".
end_run() {
  VM_STATE="shut off"
  if [ -n "$MAINT" ]; then end_maintenance; return 0; fi
  if [ -n "${VMB_KEEP_RUNNING:-}" ]; then VM_STATE=kept; return 0; fi
  run_dir
  if open_sessions; then VM_STATE=open; return 0; fi
  log "Shutting VM $NAME down: no browser of it is open"
  wait_updates
  exec 8>"$RUN/lock"; flock -w 120 8 || die "could not lock $RUN/lock"
  if open_sessions; then VM_STATE=open; flock -u 8; return 0; fi
  virsh shutdown "$NAME" >/dev/null 2>&1 || true
  flock -u 8   # a launcher opened from here on waits for the shutdown and starts the VM again
  for _ in $(seq 1 "${VMB_SHUTDOWN_WAIT:-120}"); do
    [ "$(virsh domstate "$NAME" 2>/dev/null)" != "shut off" ] || break
    sleep 1
  done
  flock -w 120 8 || die "could not lock $RUN/lock"
  if open_sessions; then VM_STATE=open
  else
    if [ "$(virsh domstate "$NAME" 2>/dev/null)" != "shut off" ]; then
      echo "WARNING: VM $NAME did not shut down; switching it off" >&2; virsh destroy "$NAME" >/dev/null 2>&1 || true
    fi
    net_down
  fi
  flock -u 8
}

# vm_state_text: VM_STATE in words, with what a running VM holds.
vm_state_text() {
  local held=""
  [ "$(camera_id)" = off ] || held=", holding the camera"
  [ "$(audio_mode)" != duplex ] || held+=", able to record the microphone"
  case "$VM_STATE" in
    "shut off") echo "It is shut off; opening a browser starts it";;
    open) echo "It is running$held, because a browser is open; it shuts down when the last one closes";;
    kept) echo "It is still running$held (VMB_KEEP_RUNNING). To stop it: virsh -c qemu:///session shutdown $NAME";;
    *) ;;
  esac
}

# ---------- main ----------
# main: the run, in the order of this file: options, host checks, the VM (new, or an existing
# one with this run's settings), guest setup, browsers and launchers, the end of the run.
main() {
  parse_args "$@"
  setup
  if [ "$DIAGNOSE" = 1 ]; then
    virsh dominfo "$NAME" >/dev/null 2>&1 || die "VM $NAME doesn't exist"
    diagnose; return 0
  fi
  load_lan
  # --notify is kept on the desktop; a run without it keeps the mode of the earlier runs.
  [ -n "$NOTIFY" ] || NOTIFY=$(cat "$DIR/notify.mode" 2>/dev/null || true)
  [[ $NOTIFY =~ ^(off|generic|text)$ ]] || NOTIFY=off
  if [ $((${#SITES[@]} + ${#DROP_SITES[@]})) -gt 0 ]; then
    virsh dominfo "$NAME" >/dev/null 2>&1 || [ $((${#BROWSERS[@]} + ${#RPMS[@]})) -gt 0 ] || die "VM $NAME doesn't exist yet; name a browser to create it"
    save_sites
  fi
  [ "$CAMERA" != auto ] || pick_camera
  prepare_vm
  if [ "$(virsh domstate "$NAME")" != running ]; then net_up; virsh start "$NAME" >/dev/null; fi
  load_port; wait_vm
  setup_guest
  install_browsers
  write_launchers
  report_done
}
# prepare_vm: creates the VM if there is none; otherwise applies this run's settings to it.
prepare_vm() {
  if ! virsh dominfo "$NAME" >/dev/null 2>&1; then
    [ ${#BROWSERS[@]} -gt 0 ] || [ ${#RPMS[@]} -gt 0 ] || die "VM $NAME doesn't exist yet; name a browser or --rpm to create it"
    [ ! -f "$DIR/disk.qcow2" ] && [ ! -f "$DIR/base.qcow2" ] || die "$DIR has a disk but no VM; remove that folder first"
    WANT_DISPOSABLE=${DISPOSABLE:-0}
    if [ "$ISOLATE" = 1 ]; then write_isolation "$(random_mac)"; fi
    if [ "${AUDIO:-off}" != off ]; then audio_runtime_dir >/dev/null; echo "$AUDIO" > "$DIR/audio"; fi
    if [ "${CAMERA:-off}" != off ]; then check_camera "$CAMERA"; echo "$CAMERA" > "$DIR/camera"; fi
    create_vm
    if [ "$WANT_DISPOSABLE" = 1 ]; then new_maintenance; fi
  else
    if [ -n "$DISPOSABLE" ]; then WANT_DISPOSABLE=$DISPOSABLE; elif is_disposable; then WANT_DISPOSABLE=1; else WANT_DISPOSABLE=0; fi
    begin_maintenance
    switch_isolation
    switch_audio
    switch_camera
    switch_memory
  fi
}
# setup_guest: everything the running VM needs besides the browsers, each step only if it is due.
setup_guest() {
  vm 'test -f /var/lib/vm-browser-base' 2>/dev/null || base_setup
  ensure_browser_key
  ensure_guest_packages
  setup_netguard
  printf '%s\n' "$LAN" > "$DIR/lan"
  setup_clock
  setup_zram
  setup_audio
  setup_camera
  setup_notify
  setup_updates
  warn_mixing
  printf '%s\n' "$NOTIFY" > "$DIR/notify.mode"
}
# install_browsers: the browsers and RPMs of this run; MADE lists their packages.
install_browsers() {
  local b r
  MADE=()
  for b in "${BROWSERS[@]}"; do install_browser "$b"; MADE+=("$PKG"); done
  for r in "${RPMS[@]}"; do install_rpm "$r"; MADE+=("$PKG"); done
}
# write_launchers: the other browsers' launchers are written again too, so they match this
# version and mode; then the launchers of the sites.
write_launchers() {
  local have=() p b url
  [ ! -f "$DIR/browsers" ] || mapfile -t have < "$DIR/browsers"
  for p in "${have[@]}"; do
    [[ " ${MADE[*]} " == *" $p "* ]] || [ ! -e "$HOME/.local/bin/vmb-$NAME-$p" ] || ( make_launcher "$p" ) && continue
    # An old launcher of a disposable VM would never replace its overlay.
    [ "$WANT_DISPOSABLE" = 1 ] && die "could not rewrite the launcher for $p; remove $HOME/.local/bin/vmb-$NAME-$p or the package from $DIR/browsers"
    echo "WARNING: could not rewrite the launcher for $p" >&2
  done
  if [ -s "$DIR/sites" ]; then
    while IFS=$'\t' read -r -u 7 b url p; do ( make_site "$b" "$url" "$p" ) || echo "WARNING: could not write the launcher of site $b" >&2; done 7< "$DIR/sites"
  fi
}
# report_done: ends the run (a persistent VM is shut down unless a browser is open) and says what was made.
report_done() {
  local used; used=$(vm 'df -h / | tail -1' | awk '{print $3" used of "$2}' | clean_text)
  end_run
  [ "$(audio_mode)" = off ] || echo "Sound: $(audio_mode) (through this desktop's PipeWire, as the stream 'vm-browser $NAME')"
  [ "$(camera_id)" = off ] || echo "Camera: USB device $(camera_id), the VM's while the VM runs"
  [ "$NOTIFY" = off ] || echo "Notifications: $NOTIFY"
  if is_disposable; then
    log "Done. VM $NAME is disposable and shut off: each session starts from its installed system ($used; file $(du -h "$DIR/base.qcow2" | cut -f1))"
  else
    log "Done. VM $NAME: $used; disk file $(du -h "$DIR/disk.qcow2" | cut -f1)"
    vm_state_text
  fi
  how_to_open
}
# how_to_open: this script never opens a browser, so it says how to (#44).
how_to_open() {
  local f n; f=$(compgen -G "$HOME/.local/share/applications/vmb-$NAME-*.desktop" | sort) || return 0
  echo "To open a browser, use your app menu, or run:"
  while read -r f; do
    n=$(basename "$f" .desktop); [ -x "$HOME/.local/bin/$n" ] || continue
    printf '  %s  (%s)\n' "$HOME/.local/bin/$n" "$(sed -n 's/^Name=//p' "$f" | head -1 | clean_text)"
  done <<< "$f"
}

# Run only when executed, not when sourced (tests/run.sh sources it to test single functions).
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  MAIN_PID=$BASHPID
  trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR
  main "$@"
fi
