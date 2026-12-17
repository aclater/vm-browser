# vm-browser

[![CI](https://github.com/aclater/vm-browser/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/aclater/vm-browser/actions/workflows/ci.yml)
[![CodeQL](https://github.com/aclater/vm-browser/actions/workflows/codeql.yml/badge.svg?branch=main)](https://github.com/aclater/vm-browser/actions/workflows/codeql.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/aclater/vm-browser/badge)](https://scorecard.dev/viewer/?uri=github.com/aclater/vm-browser)

vm-browser runs web browsers inside a dedicated KVM virtual machine and shows their windows on your Wayland desktop. It is a single Bash script for Fedora and RHEL desktops. It creates a small Fedora or RHEL guest in your own libvirt session, so the VM runs without root on the desktop, installs the browser you choose from its vendor's or distribution's repository, and writes a launcher and an app menu entry for it.

The launcher starts the VM if it isn't running, connects to it over SSH on the loopback interface with a pinned host key, and forwards the browser's Wayland windows with [waypipe](https://gitlab.freedesktop.org/mstoeckl/waypipe), so they sit next to your other windows. When the last browser window closes, the VM shuts down.

**What keeps the browser apart from your desktop:**

- **System changes stay in the VM:** root services, kernel hooks, repository jobs and whatever else a browser's installer brings. That suits enterprise browsers with their own protection services as well as everyday browsing.
- **Accounts:** the browser runs as an unprivileged guest user with no `sudo`. Administration uses a separate account with its own SSH key.
- **Network:** nftables rules in the guest block your desktop and your local network. [`--isolate`](#isolated-vms) enforces this on the desktop instead, where even root in the guest can't change it.
- **Guest data is treated as hostile:** application names, commands and icons the VM reports are validated before they reach a file or a command on the desktop.
- **Devices are opt-in:** [sound](#sound) goes through your desktop's PipeWire, and a [USB camera](#camera) is passed through only if you ask for it.
- **Disposable sessions:** with [`--disposable`](#disposable-vms), each session runs on a temporary qcow2 overlay over a read-only base image, and its changes are discarded when the VM stops.

Browsers in one VM share an account and can read each other's data, so keep work and personal browsing in [separate VMs](#one-vm-per-trust-level). A focused browser window can still read your clipboard: see [Notes and limitations](#notes-and-limitations). [How it works](#how-it-works) has the details.

**What it supports:**

- **Browsers:** Google Chrome, Chromium, Brave, Firefox and Prisma Access Browser, or any browser RPM you pass with `--rpm`.
- **Guest OS:** Fedora or RHEL, from a cloud/KVM image or an unattended install from an installer ISO.
- **Footprint:** about 3–5 GB of disk and roughly 1 GB of RAM with a few tabs open.
- **Updates:** while it runs, the VM installs OS and browser updates daily.

## Quick start

You need a Fedora or RHEL 10 desktop running Wayland, with KVM, 8 GB of free memory (the VM's default size, see [Memory](#memory)) and 5 GB of free disk space. On RHEL, every package comes from the standard BaseOS and AppStream repositories.

1. Install the packages and get the script:

   ```
   sudo dnf install -y git libvirt-client libvirt-daemon-kvm qemu-kvm qemu-img passt waypipe xorriso openssh-clients curl gnupg2 iproute
   git clone https://github.com/aclater/vm-browser.git
   cd vm-browser
   ```

2. Make a VM named `personal` with Firefox in it:

   ```
   ./vm-browser.sh --name personal firefox
   ```

   The script downloads Fedora 44, checks its signature, builds the VM and installs Firefox. The first run takes several minutes.

3. Open **Firefox (personal)** from your app menu. The VM starts with it and shuts down when you close the last window.

| If you want to | Go to |
|---|---|
| Add Chrome, Brave or Chromium | [Usage](#usage) |
| Keep work and personal browsing apart | [One VM per trust level](#one-vm-per-trust-level) |
| Run RHEL in the VM | [RHEL guests](#rhel-guests) |
| Throw away everything a session changed | [Disposable VMs](#disposable-vms) |
| Let the VM reach your local network | `--lan` under [Options](#options) |
| Enforce the network limits outside the VM | [Isolated VMs](#isolated-vms) |
| Hear the VM's browsers, or use a microphone in them | [Sound](#sound) |
| Use a camera in the VM's browsers | [Camera](#camera) |
| See the browsers' notifications on your desktop | [Notifications](#notifications) |
| Give one web site its own app menu entry and window | [Sites](#sites) |
| Stop a VM from freezing in a video call, or give it more memory | [Memory](#memory) |
| Remove a VM | [Daily use](#daily-use) |

## Usage

```bash
# Add Chrome and Brave to the VM "personal"
./vm-browser.sh --name personal chrome brave

# Work browsing in its own VM
./vm-browser.sh --name work prisma

# Install from a Fedora installer ISO instead of the cloud image (unattended kickstart install)
./vm-browser.sh --name fedora-dvd --image ~/Downloads/Fedora-Server-dvd-x86_64-44-1.7.iso firefox

# A browser from a local RPM
./vm-browser.sh --name personal --rpm ~/Downloads/some-browser.x86_64.rpm
```

Each browser gets a menu entry called **"&lt;Browser name&gt; (&lt;VM name&gt;)"** and a script in `~/.local/bin/vmb-<vm>-<package>`. Run the script again with more browsers to add them to an existing VM. Such a run never reinstalls the VM: it only adds what is missing, and says so before each step that downloads something in the VM, which can take a few minutes.

### One VM per trust level

All browsers in a VM run as the same `browser` user, so a browser that gets compromised can read the other browsers' profiles, cookies and signed-in sessions. Keep work browsing (for example Prisma Access Browser and its corporate sessions) and personal browsing in separate VMs with `--name`. The script warns when Prisma Access Browser and other browsers would share a VM.

### RHEL guests

RHEL guests need a Red Hat account: an [activation key and org ID](https://console.redhat.com/insights/connector/activation-keys), and the RHEL KVM guest image or an installer ISO from [access.redhat.com](https://access.redhat.com/downloads). Put the org ID and key in a file only you can read, and pass it with `--rhsm`:

```bash
printf 'org=1234567\nkey=my-activation-key\n' > ~/.config/rhsm-activation && chmod 600 ~/.config/rhsm-activation
./vm-browser.sh --name work --os rhel --image ~/Downloads/rhel-10.2-x86_64-kvm.qcow2 --rhsm ~/.config/rhsm-activation prisma
```

The script registers the VM with the key.

### Options

| Option | Default | Meaning |
|---|---|---|
| `--os fedora\|rhel` | `fedora` | Guest distribution |
| `--version N` | 44 (Fedora), 10 (RHEL) | Release |
| `--image PATH` | Fedora: downloaded | A `.qcow2` cloud/KVM image or an installer `.iso` |
| `--rhsm FILE` | — | RHEL registration file (`org=…` and `key=…`) |
| `--rpm FILE` | — | Install a browser from a local RPM (repeatable) |
| `--name NAME` | `<os><version>-browsers` | VM name (letters, digits and hyphens); use different names for separate VMs |
| `--port N` | first free from 2230 | Local SSH port |
| `--memory GiB` / `--cpus N` / `--disk SIZE` | 8 / 4 / 12G | VM size (the disk is thin-provisioned). `--memory` also resizes an existing VM (see [Memory](#memory)) |
| `--lan` | off | Let the VM reach your local network. Your desktop's loopback and its own addresses stay blocked. Applies to this run: a later run without it blocks the LAN again |
| `--isolate` | off | Enforce the network limits on your desktop, outside the VM: internet only (see [Isolated VMs](#isolated-vms)). Stays on for later runs |
| `--allow-port LIST` | — | With `--isolate`: ports the VM may also reach on local-network addresses, such as `22` or `22,8443/tcp,5353/udp` (TCP unless `/udp`). Repeatable. A later run with `--allow-port` replaces the list |
| `--no-isolate` | — | Give the VM the default network again |
| `--disposable` | off | Start every session from the installed system and discard the session's changes when the VM stops (see [Disposable VMs](#disposable-vms)). Stays on for later runs |
| `--persistent` | on | Keep the VM's disk between sessions again |
| `--audio off\|out\|duplex` | `off` | Sound for the VM's browsers through your desktop's PipeWire: playback only, or playback and microphone (see [Sound](#sound)). Stays for later runs |
| `--camera auto\|ID\|off` | `off` | Hand one USB camera of your desktop to the VM while it runs: `auto` finds it, or name it by its USB ID such as `046d:085c` (see [Camera](#camera)). Stays for later runs |
| `--notify off\|generic\|text` | `off` | Show the browsers' notifications on your desktop (see [Notifications](#notifications)). Stays for later runs |
| `--site NAME=URL` | — | Give one web site its own app menu entry, window and notifications (see [Sites](#sites)). Repeatable. Stays for later runs |
| `--remove-site NAME` | — | Remove that entry again. Repeatable |
| `--update` | — | Install the guest's updates now. Needs no browser |
| `--diagnose` | — | Print the running VM's memory state: `free`, swap, the kernel's memory-pressure counters, memory messages from the journal (see [Memory](#memory)). Changes nothing |

## Daily use

- **Open a browser:** use its menu entry. The VM starts automatically.
- **Close it:** when the last browser window of a VM closes, the VM shuts down, after any update running in it has finished (a disposable VM doesn't wait: it loses the update anyway). A VM that hasn't shut down two minutes after being asked is switched off, since a compromised VM could ignore the request. To keep it running, start the launcher with `VMB_KEEP_RUNNING=1`, and stop it by hand with `virsh -c qemu:///session shutdown <vm>`.
- **After a run of the script** the VM is shut down too, unless one of its browsers is open, so an idle VM isn't online and doesn't keep your camera or microphone. `VMB_KEEP_RUNNING=1 ./vm-browser.sh …` leaves it running. The last lines of a run say which it is.
- **Update a VM by hand:** `./vm-browser.sh --name <vm> --update`.
- **Admin shell:** `ssh -F none -i ~/.local/share/vm-browser/<vm>/id_ed25519 -o UserKnownHostsFile=~/.local/share/vm-browser/<vm>/known_hosts -p <port> admin@127.0.0.1` (the port is in `~/.local/share/vm-browser/<vm>/port`).
- **Remove a VM:**
  ```bash
  virsh -c qemu:///session destroy <vm> 2>/dev/null; virsh -c qemu:///session undefine <vm>
  rm -rf ~/.local/share/vm-browser/<vm> ~/.local/bin/vmb-<vm>-* ~/.local/share/applications/vmb-<vm>-*.desktop
  ```

## Disposable VMs

By default a VM keeps its disk, so anything that compromises it stays until you remove the VM and create it again. With `--disposable`, nothing a session changes is kept:

```bash
./vm-browser.sh --name personal --disposable firefox   # a new VM, or an existing one that is shut off
./vm-browser.sh --name personal --update               # now and then: updates into the installed system
```

- **How it works:** the installed system is kept read-only in `~/.local/share/vm-browser/<vm>/base.qcow2`. Each session runs on an empty overlay, `disk.qcow2`. The launcher makes a new overlay before it starts the VM, and again after the VM stops, so a session's changes are discarded, even changes made as root.
- **What you lose:** downloads, browser profiles, bookmarks, saved passwords and sign-ins. Every session starts like a fresh install. This suits personal or one-off browsing, and suits a work browser you sign into every day less well: Prisma Access Browser needs you to sign in again in each session.
- **Updates:** a session installs the day's updates as usual but loses them at shutdown, and never reboots for them. Run `--update` to install them into the installed system. The launcher shows a desktop notification when that is more than a week old.
- **Script runs** (adding a browser, `--update`, `--lan`, `--isolate`) change the installed system. They need the VM shut off with no browser open, and launchers refuse to start until the run has finished. If a run fails, its changes are discarded. If it is interrupted while saving them into the installed system, launchers refuse to start until the next run (for example `--update`) has finished the save.
- **An existing VM** made disposable keeps its current disk as the installed system, including anything a past session left there. To start clean, remove the VM and create it again with `--disposable`.
- `--persistent` makes the VM keep its disk again.

## Notifications

A browser in the VM can't show a notification on its own: the VM has no notification service. With `--notify`, a small service in the VM takes what the browser sends, the launcher reads it over its SSH connection and shows each notification on your desktop under the launcher's own desktop entry. The desktop lists it with the launcher's icon, and docks that show unread counts can badge that icon.

```
./vm-browser.sh --name personal --notify generic firefox   # when creating the VM
./vm-browser.sh --name personal --notify text              # on any later run
./vm-browser.sh --name personal --notify off               # back to the default
```

| Mode | What your desktop shows | What the VM can make it show |
|---|---|---|
| `off` (default) | Nothing | Nothing. No notification service runs in the VM |
| `generic` | A fixed line, "New notification", under the launcher's name | That a notification happened, and when |
| `text` | The notification's own title (80 bytes) and body (300 bytes), cleaned | Any text of that size. A compromised browser can show misleading text, such as a fake security warning, under the launcher's name and icon |

- **Applied on the desktop:** the mode is kept in `~/.local/share/vm-browser/<vm>/notify.mode` and written into each launcher, so nothing in the VM can change it. Launchers are written again on every run.
- **Guest text is hostile:** control characters, markup characters, invisible direction marks and invalid UTF-8 are removed, escaped text is shown as plain text, all of it is capped, and at most 10 new notifications are shown per 10 seconds and 200 are tracked at once. Markup, images, links, sounds and action buttons are never passed on.
- **Withdrawals** are forwarded: a notification the site retracts goes away on the desktop, so counts stay right.
- **No site filter here:** the browser's own per-site permission decides what notifies, and your desktop's notification settings decide how it is shown.
- **Needs** `notify-send` (libnotify) and `gdbus` on the desktop. The VM installs `python3-gobject-base` on the run that turns it on.
- **Several browsers open in one VM:** each notification is shown under the launcher of the browser that sent it. The VM says which one that was, so a compromised browser can only pass its notifications off as another browser's of the same VM.
- **A click** on a notification does what your desktop does with the launcher's entry. It is not passed on to the site.
- **Tested with** Firefox and Chromium on Fedora. Prisma Access Browser is not tested, and its managed policy may restrict notifications.

## Sites

`--site` gives one web site, such as a chat or mail service, its own entry in your app menu. It opens in a window of its own without tabs, which your desktop treats as a separate application, with its own icon and, with [`--notify`](#notifications), its own notifications.

```
./vm-browser.sh --name personal --site "Chat=https://chat.example.com/"
./vm-browser.sh --name personal --remove-site Chat
```

- **Browser:** the site opens in a Chromium-based browser of the VM: the one named in the same run, otherwise the first one installed. Firefox has no equivalent.
- **Same profile:** it is the browser you already use in that VM, with its sign-ins. It adds no isolation between sites: use [separate VMs](#one-vm-per-trust-level) for that.
- **Browser already open:** the running browser opens the site's window, so it stays open as long as that browser's launcher does.
- **Icon:** the site's `apple-touch-icon.png`, fetched by the VM and accepted only as a PNG of at most 512 KiB, otherwise the browser's icon.
- **Notifications:** the VM says which site one came from. A false claim can only move a notification to another launcher of the same VM.
- **Tested with** Chromium on Fedora. The window class of Chrome, Brave and Prisma Access Browser is assumed to follow the same pattern. If it doesn't, the window works but is listed without the site's icon.

## Memory

A VM with too little memory does not crash: it slows to a stop and stops answering, and some minutes later the display link hangs up and every browser window closes with it, which looks as if the VM had died. Video calls are the usual trigger. In one case a call with several tabs left the browser's processes holding about 4.5 GiB, which a VM of 6 GiB without swap could not carry. So:

- **Size:** new VMs get 8 GiB (`--memory GiB` for another size). Plan on 8 GiB for a call with a few tabs, and more (12 or 16) for many tabs or several calls; your desktop only lends the memory while the VM runs, and the VM shuts down when the last browser closes.
- **Changing an existing VM:** `./vm-browser.sh --name <vm> --memory 12`. The VM is shut down (so no browser may be open), its stored definition is changed and it boots again with the new size: the size only ever takes effect at a full boot, never from a saved state, so a memory state saved by libvirt is dropped. Nothing else changes.
- **Swap in the VM:** the VM gets compressed swap in RAM (zram, through `zram-generator`, half of the VM's RAM), so a memory spike makes the VM slower instead of freezing it. Every run of the script sets this up, so an existing VM gets it from its next run, for example `./vm-browser.sh --name <vm> --update`. If the guest can't install the package, the script says so and goes on.
- **Dropped link:** the launcher's SSH connection to the VM has a keepalive (every 15 s, given up after 12 missed answers, 3 minutes), and when a session of at least 20 seconds ends because the link dropped, the launcher shows a notification: the VM no longer answers (out of memory is the usual cause), or the link dropped and the VM answers again. waypipe can't reconnect after a hang-up (its log says "no reconnection link"), so the windows are closed either way; start the browser again.
- **Low memory:** when the VM starts and then every 30 seconds while a browser is open, the launcher reads the VM's available memory. Under 512 MiB or 5% it shows a notification, once per low spell. Close tabs or the call, or give the VM more memory.
- **After the fact:** `./vm-browser.sh --name <vm> --diagnose` prints the running VM's `free -m`, swap, the kernel's memory-pressure counters since boot (fast-growing `allocstall*` and `pgscan_direct` with `pswpin`/`pswpout` at zero mean it was thrashing; `oom_kill` counts killed processes), the biggest processes and memory messages from the journal, this boot and the previous one. The browser's own account can't read the journal, the admin account can. The launcher shuts the VM down when the last window closes, so run it while the VM is up: open a browser, then run it, and it still shows the previous boot's messages. A disposable VM loses its journal with each session.
- **Not done:** `systemd-oomd` or a similar guard that kills one tab before the guest stalls, and a larger default when the desktop has more memory, are not part of this.

## Isolated VMs

By default a firewall inside the VM keeps the browser away from your desktop and your local network (see [How it works](#how-it-works)). It stops the browser, but someone who gains root in the VM could remove it. `--isolate` enforces the limits on your desktop instead, where nothing in the VM can change them. It needs no root on the desktop.

```
# Internet only
./vm-browser.sh --name work --isolate prisma

# Internet, plus SSH to machines on your local network
./vm-browser.sh --name work --isolate --allow-port 22

# Back to the default network
./vm-browser.sh --name work --no-isolate
```

It needs two more packages on the desktop: `sudo dnf install -y nftables util-linux`.

- **Allowed:** the internet over IPv4, and DNS to the resolvers your desktop uses.
- **Blocked:** your desktop (its loopback and all its own addresses), every private, shared and link-local range (`10/8`, `172.16/12`, `192.168/16`, `100.64/10`, `169.254/16` and other reserved ranges), multicast, broadcast and all IPv6. The VM gets no IPv6 address.
- **`--allow-port`:** opens the listed ports to local-network addresses. Your desktop stays blocked on those ports too. The ports are not tied to one host: any address is reachable on them.
- **Into the VM:** only your desktop's `127.0.0.1` reaches the VM's SSH, as without `--isolate`.
- **Switching** an existing VM with `--isolate`, `--no-isolate` or a new `--allow-port` list shuts the VM down and starts it again, so close its browsers first. The setting stays until you change it. `--lan` does not apply to an isolated VM.
- **Start the VM with its launchers or the script.** They start its network helper first. A VM started with a plain `virsh start` has no network at all: shut it down and use a launcher.
- **Your desktop's resolvers and addresses** are read each time the VM starts. If they change while it runs (a new VPN, another network), restart the VM.
- **A resolver on your desktop only** (`127.0.0.1` or `127.0.0.53` with no upstream listed in `/run/systemd/resolve/resolv.conf` or `/etc/resolv.conf`): the VM reaches it for DNS, and only DNS, through a forwarding address (`169.254.1.1`). It can then look up whatever names that resolver answers, local ones included, as a VM on the default network can. A resolver reachable only over IPv6 is not supported.

How it works: a helper started with the VM makes a user namespace with its own network namespace, connects it to the outside with `pasta`, loads an nftables table inside it and only then starts `passt` there. The VM's network card is connected to that `passt`, so all its traffic passes the table. The helper and its namespace are removed when the VM stops. The firewall inside the VM stays as a second layer.

## How it works

```
your desktop (Wayland)                             VM (libvirt user session)
┌──────────────────────┐   waypipe over SSH     ┌──────────────────────────────┐
│ app menu → launcher  │ ───────────────────▶  │ user "browser" (no sudo)     │
│ browser window       │ ◀───────────────────  │   └─ chrome / firefox / …    │
└──────────────────────┘   127.0.0.1:<port>     │ user "admin" (sudo, key only)│
                                                └──────────────────────────────┘
```

- **Networking:** the VM uses `passt`. Its SSH is forwarded to `127.0.0.1` only, so it isn't reachable from your network.
- **Network guard:** passt hands the VM's traffic for its gateway address to your desktop's `127.0.0.1`, and its traffic for your desktop's other addresses (libvirt and container bridges, VPNs, other interfaces) to the desktop itself, past its firewall. Without a guard that would expose every service listening there: printing (CUPS), keyboard and mouse sharing, other VMs' SSH ports, development servers. A firewall inside the VM (an nftables table) rejects:
  - **always:** the gateway, your desktop's own addresses, multicast and broadcast;
  - **unless you pass `--lan`:** private, shared and link-local ranges (`10/8`, `172.16/12`, `192.168/16`, `100.64/10`, `169.254/16`, `fc00::/7`, `fe80::/10`) and the VM's on-link networks, including the LAN's global IPv6 prefix, so your LAN, router and NAS are out of reach.

  DNS, DHCP, IPv6 neighbour discovery and the internet work. The table is loaded at every boot before the VM's SSH server starts, and again when the VM's network changes, and launchers start a browser only once it is active. Until the VM has a gateway, it rejects all IPv4 but DHCP. Your desktop's addresses are taken when you run `vm-browser.sh` and can change later (a new VPN, a new IPv6 temporary address): run the script again for the VM to refresh them. The rules are enforced inside the VM: they stop the browser, which has no root rights, but a root compromise of the VM could remove them. `--isolate` enforces them on your desktop instead (see [Isolated VMs](#isolated-vms)).
- **Users:** the browser runs as an unprivileged `browser` user, which the launchers reach with their own SSH key. Admin work uses a separate `admin` account with a different key and no password.
- **Host key:** the script makes the VM's SSH host key itself and pins it in `known_hosts` before the VM first boots. Nothing else that might be listening on the local port is trusted with commands or credentials.
- **SSH:** every connection to the VM, including the launchers', uses `ssh -F none`, so your `~/.ssh/config` and `/etc/ssh/ssh_config.d` don't apply. A `Host *` block there can't forward your SSH agent or X11 display into the VM.
- **Repositories:** each browser comes from its vendor's signed repository (Google, Brave, Palo Alto Networks), or from Fedora/EPEL for Chromium and Firefox.
- **File chooser:** the VM has no desktop session, so the launcher's start command first tells the VM user's systemd and D-Bus which display this connection uses (the name changes with every connection), clears a failed file chooser portal service and restarts a running one. Without that, a portal installed in the VM can't show its window, and the browser's attach dialogs never appear. The VM also gets `libglvnd-gles`: without it a browser without a portal aborts when it opens its own file chooser. Existing VMs get the package on their next run of `vm-browser.sh` (`--update` included). With two browsers open in one VM, the newest start decides which window the portal's dialogs use; closing that one while the other stays open leaves the dialogs unavailable until the next start. If a browser ends with an error, the launcher says so in a notification.
- **Clock:** a VM that was paused wakes with its clock where it stopped: when your desktop slept with a browser open, or when libvirt saved the VM's memory at shutdown and restored it at the next start. Sign-ins and secure pages then fail. The VM's time service (chrony) therefore reads your desktop's clock directly, through KVM's clock device (`ptp_kvm`), with no network needed, and a small service in the VM (`vm-browser-clock`) restarts chrony when the two differ by more than a second, which sets the clock at once. The clock is right again within about 15 seconds. Launchers wait for that, up to 30 seconds, before they start the browser, and warn in a notification if the clock is still wrong. Existing VMs get this on their next run of `vm-browser.sh` (`--update` included). Where the desktop can't offer the clock device, chrony keeps its network time sources, which correct a stale clock slowly or not at all.
- **Launchers:** each is built from the package's own `.desktop` file (name, command, icon and window class), so it appears in your app menu with the browser's real icon. The VM's answers are treated as hostile: the start command must be a plain path (letters, digits and `._+-/`) or the launcher isn't written, it goes into the launcher as a quoted value rather than code, and names are stripped of control characters.

## Sound

A VM has no sound by default. `--audio` gives it a sound card whose output, and if you choose so its input, goes through your desktop's PipeWire. Your desktop decides where the sound plays (speakers, a Bluetooth headset) and lists the VM in its mixer as the stream `vm-browser <name>`, like any other program. No device of your desktop is handed to the VM.

```
# Playback only
./vm-browser.sh --name personal --audio out

# Playback and your microphone, for calls
./vm-browser.sh --name work --audio duplex

# No sound again
./vm-browser.sh --name work --audio off
```

It needs one more package on the desktop: `sudo dnf install -y qemu-audio-pipewire`.

- **`out`:** the VM's sound card has a playback part only. The VM has nothing to record from, and nothing in the VM can change that: the mode is part of the VM's definition on your desktop.
- **`duplex`:** the VM also gets a microphone input. While the VM runs, anything in it, a compromised browser included, can record what your desktop's default microphone hears, whether or not a call is open. Your desktop's mixer shows the recording stream and can mute it.
- **Switching** the mode on an existing VM shuts it down and starts it again, so close its browsers first. The setting stays until you change it.
- **PipeWire must be running** on your desktop when the VM starts. A VM with sound does not start without it.
- **Bluetooth headsets** play in their music profile while nothing in the VM records. When something in a `duplex` VM records, the desktop changes the headset to its call profile, as it does for any program, and back shortly after the recording ends.
- **In the VM** the script installs PipeWire, its PulseAudio interface, the kernel's sound drivers (`kernel-modules`) and adds the browser account to the `audio` group.

## Camera

A VM has no camera by default. `--camera` hands it one USB camera of your desktop, as a USB device, for as long as the VM runs. Launchers shut the VM down when its last browser closes, so your desktop has the camera back whenever no browser of that VM is open.

```bash
./vm-browser.sh --name work --camera auto          # give the VM "work" this desktop's camera
./vm-browser.sh --name work --camera 046d:085c     # or name the camera by its USB ID (see lsusb)
./vm-browser.sh --name work --camera off           # take it away again
```

- **`auto`** looks for USB cameras on your desktop and prints the name and ID of the one it takes, before it prints any udev rule commands, so you see what you would be granting. With several it takes the first by USB bus and port, which is the same one on every run while they stay plugged where they are, and lists the others with their IDs so you can name one instead. With none it stops. The VM keeps the ID that was found, so it does not change cameras when you plug in another; run `--camera auto` again for a new search.
- **One-time rule on your desktop:** the VM opens the camera's raw USB node, which belongs to root. A udev rule gives it to whoever is logged in at the desktop, for that camera model only. The script prints the two commands (they need `sudo`) and stops until they have been run; it never runs `sudo` itself.
- **Your desktop can't use the camera** while the VM has it, and neither can another VM.
- **A microphone built into the camera goes with it,** whatever `--audio` says: it is part of the same USB device. Anything in the VM, a compromised browser included, can use the camera and that microphone while the VM runs. The camera's own light still shows when it records, if it has one.
- **Unplugged camera:** the VM starts without it. Plug it in before you open the VM's first browser.
- **Two devices with the same ID** plugged in at once: the VM does not start. A VM can take a camera only if it is the one device with its ID, and `auto` leaves such cameras out and says so.
- **Frame rate:** video passes through the VM's emulated USB controller. A Logitech C922 gave about 15 frames a second at 720p and 1080p, half of what it gives the desktop. That was fine in a video call.
- **Switching** the camera on an existing VM shuts it down and starts it again, so close its browsers first.
- **In the VM** the script adds the browser account to the `video` group and installs the kernel's camera driver (`kernel-modules`) if it is missing.

## Notes and limitations

- **Windows and the clipboard:** the browser's windows reach your desktop through waypipe, as an ordinary Wayland client. While one of them has focus it can read your clipboard, including a password you've just copied, and it can draw any window, so a compromised browser could imitate a login or system dialog. Launchers ask for a security context (`waypipe --secctx vm-browser.<vm>`), so compositors that support it, such as Sway and Hyprland, can identify these windows and withhold privileged protocols: screen capture, virtual keyboards and clipboard managers. Each launch first checks, on your desktop and without asking the VM, whether the compositor offers the protocol. GNOME (checked on GNOME 51) doesn't, so launchers there run without it. RHEL's waypipe (0.8) has no `--secctx` at all, so on RHEL launchers always run without it. GNOME doesn't give those privileged protocols to ordinary windows either, which leaves the clipboard and look-alike windows.
- **Images and RPMs you supply aren't verified by the script:** `--image` files (all RHEL images, and Fedora ISOs) and `--rpm` packages are used as they are. Check them first, for example against the vendor's published SHA-256 checksum (`sha256sum FILE`) or with `rpm -K FILE` for an RPM signed with a key you have imported.
- **Fedora image downloads** are used only if the release's `CHECKSUM` file is signed by that release's key, and only the signed part of the file is read. The key fingerprints for Fedora 42–47 are pinned in the script (`FEDORA_KEYS`). For any other release, the script stops: pass `--image` with an image you've verified, or add the release's key.
- **Prisma Access Browser** installs a root service that loads eBPF hooks to protect the browser's processes. If the kernel's security-module list lacks `bpf`, its installer rewrites the boot command line in a way that drops SELinux. The script checks for `bpf` first and refuses to continue without it. Current Fedora and RHEL kernels include it.
- **Chromium on RHEL** comes from EPEL, so the script enables CodeReady Builder and EPEL.
- **ISO installs** boot the installer kernel straight from the ISO and supply a kickstart on a second virtual disc labelled `OEMDRV`, so `virt-install` isn't needed. DVD ISOs install from the disc. Fedora netinstall ISOs use Fedora's mirrors through a metalink, which pins the hash of the repository metadata (and so of every package), and RHEL boot ISOs register with the activation key during installation. The install files that hold the key are deleted however the install ends, and the copies Anaconda leaves in the VM are removed during setup.
- **Automatic updates** use `dnf5-automatic` on Fedora and `dnf-automatic` on RHEL. Because the VM is off while no browser is open, a daily run it missed happens within an hour of its next start, or the moment your desktop wakes if the VM was open while it slept. Updates never restart the VM themselves: a restart would close your browsers. An update that needs a restart (a new kernel, a new C library) takes effect the next time the VM starts, which is after you have closed its last browser. So it waits as long as you keep a browser of that VM open, with no upper limit: close the VM's browsers now and then, at least after a day's work. With `VMB_KEEP_RUNNING=1` the launcher restarts the VM when its last browser closes, if it needs it.
- **A VM that is restarting or shutting down** when you open a browser is waited for, up to 15 minutes, with a desktop notification saying so; the browser opens when the VM is back. If the VM can't be reached at all, a notification says that too.
- **VMs made by an older version** restarted themselves five minutes after such an update, closing the open browsers. Run `./vm-browser.sh --name <vm> --update` once (with the VM's browsers closed) to give an existing VM the new setting and new launchers.
- **Memory:** see [Memory](#memory) for the VM's size, its swap, what happens when the link drops and `--diagnose`.
- **The guest's journal** is kept across restarts, at most 100 MB, so `sudo journalctl -b -1` in the admin shell shows what happened before the last restart.
- **Display:** the browser renders on the VM's CPU, since there's no GPU passthrough. That's fine for documents and web apps, but not for games or heavy video.

## Testing

Every pull request that changes the script runs ShellCheck, 367 unit checks that need no VM, and an end-to-end test that builds a real Fedora VM on GitHub's runner. [TESTING.md](TESTING.md) lists what was tested on a desktop and on the runner, with dates and results.

## Security and contributing

Report vulnerabilities privately, as described in [SECURITY.md](SECURITY.md). Changes and their tests are covered in [CONTRIBUTING.md](CONTRIBUTING.md).

## License

vm-browser is licensed under the GNU General Public License, version 3 or (at your option) any later version ([LICENSE](LICENSE)).
