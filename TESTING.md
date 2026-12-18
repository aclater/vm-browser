# Testing

What was tested, where, and the result. Every pull request that changes the script runs ShellCheck, the unit checks in `tests/run.sh` (no VM needed) and the end-to-end test `tests/e2e.sh`, which builds a real Fedora VM on GitHub's runner. The end-to-end test also runs weekly. Running the checks yourself is covered in [CONTRIBUTING.md](CONTRIBUTING.md).

## Sections in the order of a run (readability), tested 2026-12-18

Functions were moved into sections that follow a run (options, messages, host checks, ISO files, VM creation, talking to the VM, network guard, isolation, guest setup, sound, memory, camera, browsers, disposable VMs, launchers, sites, notifications, end of a run, main), and `main` was split into `prepare_vm`, `setup_guest`, `install_browsers`, `write_launchers` and `report_done`. No function body changed: `declare -f` of every function other than `main`, and every variable, is identical to the version before (checked by a script that sources both files), and the sorted lines of the two files differ only by the new headings. The unit checks and ShellCheck pass unchanged, the generated guard rules, helper and VM definitions for the three `--network` modes are byte for byte the same, and `tests/e2e.sh` on GitHub's runner passes with a Fedora 45 and a Fedora 44 guest.

## A failing run says where, and waits end (hardening), tested 2026-12-18

`tests/test_robust.sh` has 6 checks: a command that fails unhandled in a run is reported with the line, the step (the last heading printed) and the command, and ends the run; a failure that its caller handles, or that happens in a subshell, prints nothing; a VM that shuts down ends the wait at once; one that does not ends the run after `SHUTDOWN_WAIT` and says what stays unchanged. The three copies of that wait are one function. ShellCheck now also runs the optional checks quote-safe-variables and add-default-case (`.shellcheckrc`). The guard rules, the helper and the new-VM definitions were captured for the three `--network` modes before and after and are identical. `tests/e2e.sh` on GitHub's runner covers the shutdown paths through its whole run.

## Changing a VM's definition with virt-xml (--audio, --camera, --network), tested 2026-12-18

The script used to edit the stored domain XML of an existing VM with sed. It now reads it with `virsh dumpxml --xpath` and changes it with `virt-xml` (package virt-install).

| Scenario | How | Result |
|---|---|---|
| `--audio duplex`, `out`, `off`; `--camera 1d6b:fffe` and `off`; isolating a VM and giving it the default network back | `switch_audio`, `switch_camera` and `redefine_net` run against a throwaway, never started VM definition in a libvirt user session on a Fedora 45 desktop (libvirt 12.6, virt-install 5.1), which was removed afterwards | pass: the sound card and the PipeWire backend, the optional USB device, the qemu arguments and the passt card with its port forward and MAC come out as in a new VM; `--audio off` leaves libvirt's empty backend |
| The same switches, compared with the devices `domain_xml` gives a new VM | 19 checks in `tests/test_vmxml.sh`, which run the real `virt-xml` and `virsh --xpath` against libvirt's test driver | pass |
| A sound card, a host device or a network card the script did not make is refused; a definition that is not a KVM domain is refused | the same checks | pass |

The generated guard rules (the guest's `vm-browser-netguard` and the desktop's `isolate-net` with its nftables table) were captured before and after the change for `--network guarded`, `lan`, `isolated` and `isolated` with `--allow-port`, and are byte for byte the same, as are the new-VM definitions.

Not tested: a running VM through these switches on a RHEL 10 desktop (virt-install 5.0).

## Fedora 45 as the default guest, tested 2026-12-18

| Scenario | How | Result |
|---|---|---|
| A new Fedora 45 guest (Cloud image downloaded, its checksum signed by the pinned Fedora 45 key), then every check of `tests/e2e.sh` that needs no sound or Sway: Firefox 162.0, the network guard in all three modes, `--isolate` and back, a restore from a saved memory state with the clock right afterwards, `--camera` with an unplugged camera, `--update`, disposable mode | `tests/e2e.sh` on a Fedora 45 desktop (libvirt 12.6 user session, passt, no root) | pass (25 checks) |
| The same guest, with the default release and with `--version 44` | `tests/e2e.sh` on GitHub's runner, from Fedora 45 and Fedora 44 containers | the Fedora 44 guest passes everything; the Fedora 45 guest passes everything except the restore: under the runner's nested KVM it restarts right after the restore, so `E2E_RESTORE_MAY_RESTART` skips only that check there |

Not tested: a Fedora 45 guest restored from a saved state on a nested KVM host, and RHEL guests.

## Notifications, site launchers and the end of a run (#30, #31, #45, #48), tested 2026-12-17

`tests/e2e.sh` on GitHub's runner, with a Fedora 44 guest from the cloud image, Firefox 162.0 and the distribution's Chromium, shown on a headless Sway. `notify-send` and `gdbus` on the desktop side are stand-ins that record how they are called.

| Scenario | Result |
|---|---|
| `--notify text`: a page in the VM's Firefox sends a notification; it arrives under Firefox's launcher, with its markup as plain text, and goes away when the page closes it | pass |
| The same in Chromium while Firefox is open, so one launcher relays for both: it arrives under Chromium's launcher | pass |
| The notification service in the VM ends with the launchers; `--notify off` is written into the launcher | pass |
| `--site`: the site's launcher opens an app window with the app ID its menu entry names (`chrome-localhost__n.html-Default`); the site's notification arrives under that launcher; `--remove-site` removes it | pass |
| A run with no browser open shuts the VM down; a run with one open leaves it alone | pass |
| The compressed swap is in use after a restart and after a run of the script on the running VM | pass; before the fix such a run turned it off |

The guest's notification service was also run twice at once on a private D-Bus on a Fedora 45 desktop: the second one waited and took over when the first ended.

Not tested: how a real desktop shows the notifications, RHEL guests, Chrome, Brave and Prisma Access Browser with `--notify` or `--site`, and a site that has an icon of its own.

## A VM that restarts under the launcher (#46), tested 2026-12-09

On a Fedora 45 desktop (GNOME), with a new Fedora 44 VM built by the changed script (OpenSSH 10 in the guest, default `PerSourcePenalties`):

| Scenario | Result |
|---|---|
| The new VM has `reboot = never` in `/etc/dnf/automatic.conf` and a journal on disk | pass |
| A real `sudo shutdown -r +5` in the guest (`/run/nologin` appears at once); 15 s later the launcher is started with `--version` | it printed "VM is restarting; waiting for it", showed the desktop notification, waited 298 s through the restart and then ran Firefox (`Mozilla Firefox 161.0`, exit 0) |
| The guest's journal of that boot, read after the restart | 19 refused logins of the browser account, 15 s apart; no penalty and no dropped connection from the SSH server |
| The journal of the earlier boots is still there after two more restarts | pass |

Simulated only, with stand-ins for ssh, virsh and notify-send in `tests/run.sh` (9 checks): the notification when a VM never answers, a restart that takes longer than the wait, and the restart of a VM kept running with `VMB_KEEP_RUNNING=1` (in the real guest, `dnf needs-restarting -r` run by the browser account did return 1 when a restart was needed).

Not tested: a real dnf-automatic run that installs an update needing a restart, RHEL guests (dnf 4, `dnf-automatic`), a VM made by an older version taken through `--update`, and a desktop that sleeps with the VM open.

## Finding the camera (`--camera auto`), tested 2026-12-08

| Scenario | How | Result |
|---|---|---|
| One camera: a Logitech C922 on a Fedora 45 desktop, held by a running VM at the time (so the desktop had no video nodes for it) | the script's detection run on the real desktop | found, with its name and ID `046d:085c` |
| No camera; one camera next to other USB devices; three cameras on two buses (first by bus and port, the others listed); the same pick whatever the listing order; an ID shared by two devices left out and reported; every camera sharing its ID; a hostile device name; name and ID shown before the udev rule | faked USB device trees in `tests/run.sh` (11 checks) | pass |
| `--camera auto` on a VM, on a machine with no camera: the run stops and the VM is unchanged | `tests/e2e.sh` on GitHub's runner | pass |

Not tested: a VM made or switched with `--camera auto` on a desktop that has a camera (the pick was run there, the VM steps after it are those of `--camera ID`), and a real desktop with several cameras.

## Camera (`--camera`), tested 2026-12-07

On a Fedora 45 desktop (QEMU 11.1, libvirt 12.6, SELinux enforcing) with a Logitech C922 (USB ID `046d:085c`) behind two USB hubs, after the udev rule the script prints:

| Scenario | Result |
|---|---|
| Before the rule: the camera's USB node is root's, and its video nodes are the user's | as expected |
| A new Fedora 44 VM created with `--camera 046d:085c firefox`: the desktop loses the camera, the guest has it as a video device and a USB sound card, and the browser account is in the `video` group | pass |
| The browser account captures MJPEG from it in the guest for 6 s: 1280x720 at 15.0 frames a second, 1920x1080 at 14.8, no damaged frames, longest gap 68 ms (the camera was asked for 30) | pass |
| The launcher run with `--version`, twice: the VM shuts down after each and the desktop has the camera again | pass |
| `--camera off` on that VM: the device is gone from the definition and the desktop has the camera | pass |
| The same device attached by hand to a running RHEL 10.3 VM not made by this script: its Chromium-based browser used the camera in a video call | pass |

The first run of the new-VM scenario failed: the guest got its camera driver after the camera was already attached and did not load it. The setup now has udev look at the USB devices again; the result above is from a second new VM with that fix.

`tests/e2e.sh` on GitHub's runner has no camera: it covers a VM given a camera that is not plugged in (it starts, the guest has the driver and the group) and `--camera off`. `tests/run.sh` has 29 unit checks for the option, the VM definition, the check of the USB node and the guest setup.

Not tested: a browser using the camera in a VM made by the script, the camera's microphone, a camera plugged in while the VM runs, two cameras with one ID, other cameras, `--camera` run by the script on a RHEL guest, RHEL desktops, and disposable or isolated VMs with a camera.

## Sound (`--audio`), tested 2026-12-07

`tests/e2e.sh` on GitHub's runner, in a Fedora 44 container (libvirt user session, no root), with a Fedora 44 guest from the cloud image. The "desktop" is a PipeWire the test starts itself, with WirePlumber and one sink that discards what it gets; there is no sound hardware.

| Scenario | Result |
|---|---|
| Existing VM switched with `--audio out`: it starts with a playback-only sound card on PipeWire; the guest gets its sound drivers and PipeWire | pass |
| The guest has a playback device and no recording device; the browser account's sound server lists a sound-card output and no input | pass |
| Noise the browser account plays through the PulseAudio interface arrives at the desktop's sink (recorded there, peak 29640 of 32767), in a stream named `vm-browser <name>` | pass |
| `--audio duplex`: the guest has a recording device, and the browser account's sound server lists it | pass |
| `--audio off`: the sound card is gone from the definition and from the guest | pass |

`tests/run.sh` has 24 unit checks for the option, the VM definition, the switch and the guest setup.

On a Fedora 45 desktop (QEMU 11.1, libvirt 12.6, PipeWire 1.6.12, SELinux enforcing, no root) with a Bluetooth headset as the default output:

| Scenario | Result |
|---|---|
| A new Fedora 44 VM created with `--audio duplex firefox`: the guest has a sound card with playback and recording, the browser account is in the `audio` group, and its playback and recording streams appear on the desktop as `vm-browser <name>`, linked to the headset | pass |
| The same two definition lines added by hand to a RHEL 10.3 VM not made by this script (PipeWire 1.4.11 in the guest): a tone played by the browser account with `pw-play` was heard in the headset | pass |
| The same VM: sound played by its browser (Chromium-based) was heard in the headset | pass |
| The same VM, in a call in its browser: the headset's microphone was heard at the other end and the call's sound in the headset | pass |
| That VM idle, its recording stream connected: the headset stays in its music profile (A2DP). While the guest records, the headset changes to its call profile, and goes back within about 10 s of the recording ending | pass |

Not tested: `--audio` run by the script on a RHEL guest, RHEL desktops, ISO installs, and PipeWire restarting while the VM runs.

## Isolated VMs (`--isolate`), tested 2026-12-03

On a Fedora 45 desktop (libvirt user session, SELinux enforcing, passt 2026-10-02, no root): `tests/e2e.sh` with a Fedora 44 guest, a NAS on the local network as the LAN target and the desktop's libvirt bridge as its second address. RHEL desktops and RHEL guests were not run.

| Scenario | Result |
|---|---|
| Existing VM switched with `--isolate`; root in the guest then removes the guest's own firewall: the desktop's loopback (through the gateway address), the desktop's LAN address, its bridge address and the NAS are unreachable | pass |
| Same VM: HTTPS to the internet works; an IPv6 destination is unreachable | pass |
| `--allow-port` with the NAS's port and a port open on the desktop: the NAS opens on that port; the desktop stays blocked on its port | pass |
| Last launcher closes: the VM shuts down and the helper, its namespace and its listening port are gone | pass |
| The VM started with `virsh start`, no helper: it has no network | pass |
| The launcher starts helper and VM again | pass |
| `--no-isolate`: the default network card is back and the internet works | pass |

A new VM created with `--isolate --allow-port 22 --disposable` installed through the helper and gave the same results from inside (internet and the NAS's SSH open; the NAS's web port, the desktop and the gateway address closed). That run ended with an error after the checks, from a fault that is also on `main` without this change: a new VM created with `--disposable` fails when it saves its installed system. The same design runs on a hand-built RHEL 10.3 VM (not made by this script) with Prisma Access Browser. `tests/run.sh` has 34 unit checks for the options, the VM definition and the table.

A desktop whose only resolver is on loopback: in a namespace set up as the helper does, with pasta's DNS forwarding, names resolved over UDP and TCP through `169.254.1.1` while a direct connection to the resolver's loopback address was refused (Fedora 45, resolver `127.0.0.53`). The first end-to-end run of this on a VM is the one in CI, whose container has only a loopback resolver.

Not tested: an ISO install with `--isolate`, and desktops whose only resolver is on IPv6.
## Clock after a pause or a restore, tested 2026-12-03

A Fedora 44 guest built by `vm-browser.sh` (chrony 4.9) on a Fedora 45 host. The offset is the guest's clock minus the host's, read over SSH about once a second.

| Scenario | Result |
|---|---|
| Control, chronyd stopped: `virsh suspend` for 60 s, resume | 60 s behind, and it stays there |
| chrony with the desktop's clock device and `makestep 1 -1`, no clock service: suspend 90 s | still 90 s behind after 12 s |
| Same: `virsh managedsave`, 120 s, start | still 212 s behind after 4 minutes (chrony: "Root distance of PHC0 exceeds maxdistance"); `chronyc reset sources` did not help; restarting chronyd set it within 5 s |
| With the clock service: suspend 90 s, resume | right (2 ms) after about 6 s |
| With the clock service: `managedsave`, 150 s, then the launcher with `--version` | the VM was restored, not booted; 152 s behind at first; the launcher waited two rounds (about 4 s) and started Firefox with the clock right; the whole launch took 5.6 s |
| Existing VM without the service, `vm-browser.sh --name VM --update` | chrony configured, service installed and active; no SELinux denials |

Not tested: a desktop that really sleeps (only `virsh suspend`), pauses of hours or days, RHEL guests, RHEL desktops, and a guest without `/dev/ptp_kvm`.

## File chooser in the VM, tested 2026-11-25

A Fedora 44 guest built by `vm-browser.sh` (weak dependencies off), Chromium 158, shown through waypipe on GNOME's mutter running headless on a Fedora 45 host. RHEL 10 and Prisma Access Browser were not run.

| Scenario | Result |
|---|---|
| No portal in the guest, no `libglvnd-gles`: click a file input | the browser aborts (SIGABRT in libepoxy, from GTK 4's own chooser) |
| Same, after installing `libglvnd-gles` | the "Open File" window appears; browser stays up |
| Existing VM without the package, `vm-browser.sh --name VM chromium` | the package is installed |
| Portal and its GTK backend installed, old launcher | no window; the backend is skipped for want of `WAYLAND_DISPLAY` |
| Same, new launcher | the backend starts and its "Open File" window appears |
| A second session after the first ended (new socket name) | the backend is restarted on the new display and its window appears |

Selecting a file in the chooser was not driven. The owner's own VM (RHEL 10.3, hand-built, not made by this script) showed the same missing-display failure, and the dialog appeared after setting `WAYLAND_DISPLAY` there by hand.

## Agent guidance, tested 2026-11-16

The two commands in AGENTS.md are the `shellcheck` and `tests` jobs of the `ci` workflow (Fedora 44 container), which passed on the pull request that added the file.

`tests/test_agentfiles.sh` has 49 unit checks. They feed the agent-file check hostile copies and it refuses each: a zero-width character, a right-to-left override, an escape sequence, a carriage return, an HTML comment, five forms of `@` import, a file over 60 lines, extra text in CLAUDE.md, and CLAUDE.md as a symlink. It also refuses fifteen other agent files, each both in a plain directory and tracked in a git checkout: `CLAUDE.local.md`, `AGENTS.override.md`, nested `CLAUDE.md` and `AGENTS.md`, `.mcp.json`, settings, rules and commands under `.claude/` (including `settings.local.json` and `.Claude/`), names with a double quote or a non-ASCII byte, and `.claude` as a symlink. Untracked local settings in a git checkout pass.

## RHEL 10 desktop, tested 2026-11-16

A RHEL 10.2 VM (KVM, registered, BaseOS and AppStream only) stood in for the desktop: libvirt 12.5, passt, xorriso 1.5.6, waypipe 0.8.6, and GNOME's mutter 49 running headless as the compositor. The quick start's `dnf install` line installed everything without EPEL.

| Scenario | Result |
|---|---|
| `tests/e2e.sh`, Fedora 44 cloud image (downloaded and verified): all checks, including the hostile `~/.ssh/config`, `--lan`, disposable mode, `--update` and `--persistent` | pass (17 checks) |
| `tests/e2e.sh`, RHEL 10.2 KVM image with an activation key: all checks, including the activation key found nowhere in the VM | pass (17 checks) |
| Fedora 45 netinstall ISO (`--version 45`): kernel and initrd read from the ISO with xorriso, installed through the metalink | pass |
| Firefox opened through the launcher on mutter: it ran with the forwarded Wayland display for over 6 minutes; closing it ended the launcher and shut the VM down | pass |

RHEL's waypipe 0.8 starts the VM's waypipe 0.11 only if the browser user's SSH sessions have `XDG_RUNTIME_DIR`, which needs `systemd-pam` in the guest; guests install it, and `tests/e2e.sh` checks for it. RHEL 9 desktops have the same packages (checked against CentOS Stream 9) but weren't run.

## Disposable mode, tested 2026-11-14

On GitHub's runner (Fedora 44 container with KVM), `tests/e2e.sh` makes the e2e VM disposable and checks:

- that its disk becomes a read-only base under an empty overlay;
- that a session's files, written as the browser user and as root, are gone in the next session, along with root disabling the network guard;
- that a script run refuses while the VM runs, and that its changes reach later sessions;
- `--update` and `--persistent`.

Result: pass. `tests/run.sh` has 26 unit checks for the overlay and maintenance logic, including interrupted saves and launchers closing during a run.

## Security changes, tested 2026-11-14

Tested on a Fedora 45 desktop (GNOME 51, libvirt user session, passt, waypipe 0.11.2), and on GitHub's runner (Fedora 44 container with KVM, headless Sway). `tests/e2e.sh` builds a VM, then checks:

- the launcher and the unprivileged `browser` login;
- the network guard: the desktop's loopback, the LAN, and the desktop's other addresses even with `--lan`, each with a control that the address opens without the guard;
- the pinned host key and the separate keys;
- that a hostile RPM gets no launcher;
- the shutdown after the last window closes, and the restart.

`tests/run.sh` runs 148 unit checks that need no VM.

| Scenario | Where | Result |
|---|---|---|
| Fedora 44 cloud image, downloaded and verified against the pinned key: Firefox, all e2e checks, LAN checks against a NAS and the desktop's libvirt bridge | desktop | pass |
| The same, plus a hostile `~/.ssh/config` and Firefox opened through the launcher on a headless Sway (window seen with security context `vm-browser.<vm>`) | GitHub runner | pass |
| RHEL 10.2 boot ISO with activation key (kickstart): Firefox 153 ESR, all e2e checks, and the activation key found nowhere in the VM | desktop | pass |
| Fedora 45 netinstall ISO (metalink): Firefox. 447 of 448 installed packages are signed by the Fedora 45 key; the other is the key itself | desktop | pass |
| GNOME 51: the launcher's probe finds no `wp_security_context_v1`, and waypipe runs without `--secctx` | desktop | pass |
| Fedora 44: Chrome 157, Chromium 156 and Brave 1.99 in one VM, Prisma Access Browser 157.19 in its own. Launchers built from each package (name, icon, window class), each browser started through its launcher. Run before the review fixes | desktop | pass |

## Browsers, tested 2026-11-13

On a Fedora 45 desktop (libvirt user session, passt, waypipe 0.11). Every scenario completed unattended. Each launcher's command was then run as the `browser` user over its own SSH settings. These runs predate the security changes above.

| Scenario | Result | Disk file | Browser versions |
|---|---|---|---|
| Fedora 44 cloud image: Chrome, Chromium, Brave, Firefox, Prisma | pass | 4.5 GB | Chrome 157, Chromium 156, Brave 1.99, Firefox 160, Prisma 157.19 |
| RHEL 10 KVM image + activation key: Firefox, Chromium (EPEL) | pass | 4.3 GB | Firefox 153 ESR, Chromium 156 |
| Fedora 44 Server DVD ISO (kickstart): Firefox | pass | 2.5 GB | Firefox 160 |
| RHEL 10 DVD ISO (kickstart) + activation key: Prisma from `--rpm` | pass | 4.0 GB | Prisma 157.19; protection service active, SELinux enforcing |
| Fedora 43 downloaded and GPG-verified: Firefox | pass | 2.2 GB | Firefox 159 |

Windows opened on the desktop for Prisma Access Browser (Fedora and RHEL guests) and Google Chrome (Fedora guest). Chrome felt somewhat slower than a native browser because it renders on the VM's CPU. Chromium, Brave and Firefox were checked with `--version`.
