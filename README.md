# vm-browser

[![CI](https://github.com/aclater/vm-browser/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/aclater/vm-browser/actions/workflows/ci.yml)
[![CodeQL](https://github.com/aclater/vm-browser/actions/workflows/codeql.yml/badge.svg?branch=main)](https://github.com/aclater/vm-browser/actions/workflows/codeql.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/aclater/vm-browser/badge)](https://scorecard.dev/viewer/?uri=github.com/aclater/vm-browser)

vm-browser runs web browsers inside a dedicated KVM virtual machine and shows their windows on your Wayland desktop. It is a single Bash script for Fedora and RHEL desktops. It builds a small Fedora or RHEL guest in your own libvirt session (no root on the desktop), installs the browsers you choose from their vendors' repositories, and adds them to your app menu.

A launcher starts the VM when you open a browser, connects over SSH on the loopback interface with a pinned host key, and forwards the browser's windows with [waypipe](https://gitlab.freedesktop.org/mstoeckl/waypipe). When the last browser window closes, the VM shuts down.

**What keeps the browser apart from your desktop:**

- **System changes stay in the VM:** root services, kernel hooks and repository jobs that a browser's installer brings.
- **Accounts:** the browser runs as a guest user without `sudo`. Administration uses a separate account and key.
- **Network:** your desktop and local network are blocked, by default from inside the VM, or with `--network isolated` from your desktop, where root in the guest can't change it.
- **Guest data is hostile:** names, commands, icons and notification text from the VM are validated before they reach your desktop.
- **Devices are opt-in:** sound, microphone and a USB camera only when you ask for them.
- **Disposable sessions:** with `--disposable on`, every session's changes are discarded when the VM stops.

Browsers in one VM can read each other's data, so use one VM per trust level, for example `work` and `personal`. A focused browser window can still read your clipboard: see [Notes and limitations](docs/guide.md#notes-and-limitations).

**Supports:** Google Chrome, Chromium, Brave, Firefox, Prisma Access Browser, or any browser RPM (`--rpm`), on a Fedora or RHEL guest. About 3–5 GB of disk and 1 GB of RAM with a few tabs open. The VM installs OS and browser updates daily.

## Quick start

You need a Fedora or RHEL 10 desktop on Wayland, with KVM, 8 GB of free memory and 5 GB of free disk.

```bash
sudo dnf install -y git libvirt-client libvirt-daemon-kvm qemu-kvm qemu-img passt waypipe xorriso openssh-clients curl gnupg2 iproute virt-install
git clone https://github.com/aclater/vm-browser.git && cd vm-browser
./vm-browser.sh --name personal firefox
```

The script downloads Fedora 45, checks its signature, builds the VM and installs Firefox, which takes several minutes. Then open **Firefox (personal)** from your app menu.

## Usage

```bash
./vm-browser.sh --name personal chrome brave             # add browsers to a VM
./vm-browser.sh --name work --network isolated prisma    # work browsing, network limits enforced on the desktop
./vm-browser.sh --name personal --disposable on          # forget every session
./vm-browser.sh --name work --audio duplex --camera auto # sound, microphone and camera for calls
./vm-browser.sh --name personal --notify text            # the browsers' notifications on your desktop
./vm-browser.sh --name personal --site "Chat=https://chat.example.com/"  # a site as its own app
./vm-browser.sh --name personal --update                 # install updates now
```

A run on an existing VM only adds or changes what you name. Settings stay until you change them. Each browser gets a menu entry **"Browser (VM)"** and a launcher in `~/.local/bin/vmb-<vm>-<package>`.

## Options

| Option | Values (default first) | |
|---|---|---|
| `--name` | `<os><version>-browsers` | VM name; one per trust level |
| `--os` / `--version` | `fedora` 45, `rhel` 10 | Guest distribution and release |
| `--image` | downloaded (Fedora) | A `.qcow2` cloud image or an installer `.iso` |
| `--rhsm` | | RHEL registration file (`org=…`, `key=…`), see [RHEL guests](docs/guide.md#rhel-guests) |
| `--rpm` | | A browser from a local RPM (repeatable) |
| `--memory` / `--cpus` / `--disk` | 8 / 4 / 12G | VM size; `--memory` also resizes an existing VM |
| `--port` | first free from 2230 | Local SSH port |
| `--network` | `guarded`, `lan`, `isolated` | What the VM may reach, see [Network](docs/guide.md#network) |
| `--allow-port` | | With `isolated`: LAN ports to allow, such as `22,5353/udp` |
| `--disposable` | `off`, `on` | Discard each session's changes, see [Disposable VMs](docs/guide.md#disposable-vms) |
| `--audio` | `off`, `out`, `duplex` | Sound through your desktop's PipeWire, see [Sound](docs/guide.md#sound) |
| `--camera` | `off`, `auto`, a USB ID | Hand a USB camera to the VM, see [Camera](docs/guide.md#camera) |
| `--notify` | `off`, `generic`, `text` | Browser notifications on your desktop, see [Notifications](docs/guide.md#notifications) |
| `--site NAME=URL` / `--remove-site NAME` | | A web site with its own menu entry and window, see [Sites](docs/guide.md#sites) |
| `--update` | | Install the guest's updates now |
| `--diagnose` | | Print the running VM's memory state, see [Memory](docs/guide.md#memory) |

Switching into or out of `isolated`, and changing `--disposable`, `--audio`, `--camera` or `--memory`, restarts the VM, so close its browsers first. The older spellings `--lan`, `--isolate`, `--no-isolate` and `--persistent` still work.

## More

- [docs/guide.md](docs/guide.md): daily use, removing a VM, each setting in detail, how it works, and limitations.
- [TESTING.md](TESTING.md): what was tested, where and when. Every pull request runs ShellCheck, the unit checks and an end-to-end test that builds a real Fedora VM.
- [SECURITY.md](SECURITY.md) for reporting vulnerabilities privately, and [CONTRIBUTING.md](CONTRIBUTING.md) for changes.

## License

GNU General Public License, version 3 or (at your option) any later version ([LICENSE](LICENSE)).
