# Using MyOS

MyOS boots to a prompt of its own. Debian's userland is brought in from
there with one command; from the next boot on the prompt is Debian's,
and `apt` installs the rest.

A [release](https://github.com/MattiasHognas/MyOS/releases) has three
files: `myos-<version>.iso` (MyOS alone, nothing of Debian's),
`myos-<version>-kernel.elf` (the kernel, for backtraces) and
`SHA256SUMS`.

## In an emulator

### 1. Start from the ISO

```bash
truncate -s 8G disk.img
qemu-system-x86_64 -machine q35 -enable-kvm -cpu host -m 1G -serial stdio \
  -cdrom myos-<version>.iso -boot d \
  -drive file=disk.img,if=none,id=d,format=raw -device nvme,serial=d1,drive=d \
  -device intel-iommu -netdev user,id=n \
  -device virtio-net-pci,netdev=n,disable-legacy=on,iommu_platform=on
```

Without `/dev/kvm`, use `-cpu max` in place of `-enable-kvm -cpu host`;
it is much slower.

MyOS runs from memory here and says so before the first prompt: nothing
written is kept until it is installed. Its console logs root in by
itself, with no password to type (there is nothing kept to protect):

```
myos login: root (automatic login)
$
```

The prompt is MyOS's own shell, with `ls`, `cat`, `ps`, `nc`, `ping`
and the rest.

### 2. Install onto the virtual disk

```
$ myos-install
```

It lists the disks with their size and model, asks which one, shows
what is on it, and installs only when the disk's name is typed again.
Then it asks for root's password on the installed system, typed twice
without echo; nothing typed leaves it to be chosen at the installed
system's first login. (`--root-password-file FILE` takes it from the
first line of a file, for scripts.)
The whole disk is erased; it needs 3.3 GiB at the least.
`myos-install --list` only lists the disks.

### 3. Boot from the disk

```bash
qemu-system-x86_64 -machine q35 -enable-kvm -cpu host -m 1G -serial stdio \
  -drive file=disk.img,if=none,id=d,format=raw -device nvme,serial=d1,drive=d,bootindex=1 \
  -device intel-iommu -netdev user,id=n \
  -device virtio-net-pci,netdev=n,disable-legacy=on,iommu_platform=on
```

MyOS runs from the disk now and keeps what is written. The console asks
for a login, as a Linux distribution's does; root logs in with the
password given to `myos-install`:

```
myos login: root
Password:
$
```

Where root has no password yet (none was typed at the install), the
first login asks for one to be chosen, typed twice, and keeps it:

```
myos login: root
root has no password yet: choose one now.
New password:
Retype new password:
passwd: password updated successfully
$
```

`exit` logs out, and the login prompt comes back. Go on with
[Debian](#debian).

## On a real machine

MyOS starts through [Limine](https://limine-bootloader.org): from the
ISO, or from an entry in a boot loader that is already there. Secure
Boot must be off; Limine is not signed.

What it drives:

- **Disks**: NVMe, every controller: the disks are `nvme0n1`,
  `nvme1n1`, ... in the order their controllers are found.
- **Network**: Intel e1000e and virtio-net cards, by cable, with an
  address from DHCP.
- **Wi-Fi**: not yet. The RTL8922AE's driver is in the image
  (`/usr/lib/myos/drivers/rtw89`, its firmware in
  `/usr/lib/firmware/rtw89/`) but is not started on its own, and it
  has not yet run on the card: everything it does has met only a model
  of the card in the host tests, and the kernel's side of it a
  stand-in radio in QEMU. It is run by hand, as root
  ([below](#the-rtl8922ae-wi-fi-card)).
- **Keyboards and mice**: USB (through an xHCI controller) and PS/2.
- **Display**: the firmware's framebuffer only; there is no driver for
  a real GPU yet. sway should run on it, drawing with the CPU, as it
  does on QEMU's plain VGA; it has been tried only in QEMU. niri needs
  a GPU and does not run there.
- **NVIDIA's RTX 50 cards (GB20x)**: not yet. Their driver is in the
  image (`/usr/lib/myos/drivers/nvidia`) but has not yet run on a card.
  It brings the card up to NVIDIA's GSP firmware running, checks the
  card's memory, and then serves the card: a render node for Mesa's
  NVK (as Linux's `nouveau`) and the card's HDMI and DisplayPort
  outputs behind MyOS's DRM card. It is run by hand, as root
  ([below](#an-nvidia-card)), on a card that does not hold the screen:
  another GPU holds it, or the card is given to MyOS in QEMU by VFIO.

**Turn the IOMMU on in the firmware first.** Every driver of a device
that reaches memory by DMA is a process, and a device is handed to one
only where an IOMMU holds its DMA (the serial port, the PS/2 keyboard
and mouse and the firmware's framebuffer stay in the kernel). The
firmware's settings call it
"IOMMU", "AMD-Vi", "VT-d", "Intel Virtualization Technology for
Directed I/O" or "SVM/VT-d"; it is often off by default. With it off,
the NVMe disk, the network card and the USB controller are left without
drivers, so the machine has no disk (MyOS runs from the ISO's memory
alone), no network and no USB keyboard or mouse, and the boot
log says so for each such device: `... is left without a driver: no
IOMMU is on. Enable the IOMMU in the firmware settings ...`. A virtual
machine needs one too (QEMU: `-device intel-iommu`), and the DMA of
virtio-net, virtio-gpu and virtio-input must go through it
(`iommu_platform=on`; for virtio-net also `disable-legacy=on`).

It needs 1 GiB of memory at the least: the system's image is held in
memory while it boots.

### From a USB stick

Write the ISO to a stick and start the machine from it:

```bash
sudo dd if=myos-<version>.iso of=/dev/sdX bs=4M conv=fsync   # sdX: the stick, erased
```

MyOS runs from memory, as in the emulator. From there `myos-install`
installs it onto a whole NVMe disk of the machine, which is **erased**;
the machine then starts from that disk, with Limine of its own.

### From an existing Limine

A machine that boots Linux with Limine can start MyOS from memory with
one more entry; nothing on its disks is written. Take three files from
the ISO and put them on the EFI system partition, here in `/myos/`:

```bash
mkdir myos
xorriso -osirrox on -indev myos-<version>.iso \
  -extract /boot/kernel.elf myos/kernel.elf \
  -extract /boot/initrd.tar myos/initrd.tar \
  -extract /boot/system.erofs myos/system.erofs
sudo cp -r myos /boot/efi/          # where the EFI system partition is mounted
```

Then add the entry to `limine.conf`:

```
/MyOS
    protocol: limine
    path: boot():/myos/kernel.elf
    module_path: boot():/myos/initrd.tar
    module_path: boot():/myos/system.erofs
    cmdline: root=boot-image
    kaslr: yes
    randomise_hhdm_base: no
```

The kernel finds the two modules by their names; their order does not
matter.

### From an existing GRUB

GRUB cannot start a kernel of Limine's protocol itself. It starts
Limine's EFI program, which starts MyOS:

1. Copy the three files as above.
2. Copy `EFI/BOOT/BOOTX64.EFI` from the ISO to
   `/boot/efi/EFI/myos/BOOTX64.EFI`.
3. Put a `limine.conf` with the entry above beside it, in
   `/boot/efi/EFI/myos/`.
4. Add to `/etc/grub.d/40_custom`:

   ```
   menuentry "MyOS" {
       insmod chain
       search --no-floppy --file --set=root /EFI/myos/BOOTX64.EFI
       chainloader /EFI/myos/BOOTX64.EFI
   }
   ```

5. Run `sudo update-grub`.

Started this way MyOS runs from memory and keeps nothing, and
`userland install debian` refuses there. An install that keeps what is
written needs a whole NVMe disk of its own: `myos-install` does not
install into free space beside another system.

## Debian

From MyOS installed on a disk:

```
$ userland install debian
...
userland: Debian is installed: 69 packages, by its own dpkg, ...
$ reboot
```

- **What**: Debian 13's smallest tree, 69 packages, about 29 MiB
  fetched.
- **From where**: Debian's own archive, at a fixed snapshot, each
  package checked against the SHA-256 in a list built into MyOS.
- **How**: Debian's own `dpkg` installs and configures every one, as
  `debootstrap` does.
- **If the network drops**: run it again; it keeps what it already
  fetched and checked.
- **Over https**: `userland install debian --archive
  https://snapshot.debian.org/archive/debian/20261120T000000Z/` fetches
  the same packages over TLS. The server is checked against Mozilla's
  root certificates, which MyOS has in
  `/etc/ssl/certs/ca-certificates.crt`; `SSL_CERT_FILE` names another
  bundle, as for curl.

After `reboot` the console asks for a login again, and root's password
is the one it had on MyOS: `userland install debian` carries MyOS's
accounts into Debian's tree, as Debian's installer writes the password
it was given. The prompt is then Debian's, and it is ordinary Debian:

```
# apt update
# apt install curl ca-certificates sudo
```

`/root`, `/home` and `/usr/lib/firmware/updates` (the firmware
`firmware fetch` brings) belong to the disk itself, not to Debian's
tree; everything else (`/etc`, `/var`, `/usr`) is the tree's. Users and
privileges work as on Linux: `useradd` and `chpasswd` make users and
set passwords, `su` changes user with a password, and `sudo` works for
users with a line in `/etc/sudoers.d`. Programs built for Linux x86-64
run unchanged: .NET, Go, Rust and C.

### Logging in as a person

Root's prompt on the console starts a person's session with MyOS's
own `login` (Debian's `login`, PAM and `elogind` are not used):

```
# apt install passwd
# useradd -m -s /bin/bash -G video ana
# echo 'ana:a password' | chpasswd
# profiles load
# login
myos login: ana
Password:
ana@myos:~$
```

- `profiles load` again after a user is made: a person's programs see
  their home by the table of profiles, which knows the homes as they
  were when it was loaded.
- The password is checked against `/etc/shadow` as `passwd` and
  `chpasswd` write it (yescrypt, Debian's default, or SHA-512). A wrong
  one is answered after three seconds; after three tries `login` ends.
- The session: `XDG_RUNTIME_DIR` is `/run/user/<uid>`, in memory, the
  person's alone (mode 0700), at most a tenth of the memory. The
  person's programs may write there, in their home, `/tmp` and
  `/var/tmp`, and not elsewhere in the system's tree.
- `exit` logs out: every program of the session ends, those that left
  for a session of their own too, and the runtime directory goes with
  the person's last session. The prompt is user 0's again (and an `exit`
there brings the console's login back).
- A compositor runs as the person: `seatd -g video` started by user 0
  gives it the display and the input devices, and the person starts
  `sway` from their shell (with `LIBSEAT_BACKEND=seatd`), as below.

### A desktop

Debian's sway, and niri, run in a virtual machine whose display is a
virtio-gpu. On QEMU's `virtio-gpu-gl` both render with OpenGL ES
through virgl, and Vulkan programs go through Venus where the host
has a Vulkan driver. On the plain virtio-gpu, and on the firmware's
framebuffer, sway draws with the CPU; niri has no CPU renderer and
needs the 3D side.

The machine, as in [Boot from the disk](#3-boot-from-the-disk), with a
virtio-gpu with its 3D side, a virtio keyboard and tablet (with the
PS/2 ones alone sway finds no input device and does not start), and a
window that shows it with OpenGL:

```bash
qemu-system-x86_64 -machine q35,memory-backend=mem -enable-kvm -cpu host -m 1G \
  -object memory-backend-memfd,id=mem,size=1G,share=on -serial stdio \
  -drive file=disk.img,if=none,id=d,format=raw -device nvme,serial=d1,drive=d,bootindex=1 \
  -device intel-iommu -netdev user,id=n \
  -device virtio-net-pci,netdev=n,disable-legacy=on,iommu_platform=on \
  -device virtio-gpu-gl-pci,iommu_platform=on,blob=on,hostmem=256M \
  -device virtio-keyboard-pci,iommu_platform=on \
  -device virtio-tablet-pci,iommu_platform=on \
  -display gtk,gl=on
```

QEMU's `sdl,gl=on` did not start virgl where I tried it; `gtk,gl=on`
did.

- The console stays on the VGA QEMU adds beside the card, the desktop
  is on the virtio-gpu's; QEMU's View menu switches between them.
- The memory backend's `size` is the same as `-m`: the guest's memory
  is shared with the host for the GPU's blobs.
- For Vulkan, add `,venus=on` to the card. QEMU then needs a host
  Vulkan driver for the same GPU its OpenGL runs on; on a host with two
  GPUs, name it (`VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/<driver>.json`).
- Without OpenGL on the host, use `-device virtio-gpu-pci,iommu_platform=on`
  and `-display gtk` and leave out the memory backend: sway then draws
  with the CPU. Not `virtio-vga`: the card that holds the firmware's
  framebuffer stays the console's.

Mesa comes from trixie-backports (Mesa 26.1: with trixie's 25.0 a Vulkan
program on Venus, Mesa's Vulkan over virtio-gpu, can stop drawing for
good, which 26.0 fixed). Add it to
apt's sources at the snapshot I test with; its `Release` says it is
valid for a week, which a fixed snapshot outlives, hence
`check-valid-until=no`:

```
# echo 'deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/20261217T000000Z trixie-backports main' >/etc/apt/sources.list.d/backports.list
# apt update
```

Then, as user 0, the packages, Mesa's each named with
`/trixie-backports` (apt takes nothing from backports unless asked;
`--no-install-recommends`: what sway recommends beside is not needed):

```
# B=/trixie-backports
# apt install --no-install-recommends passwd udev sway foot seatd \
    mesa-libgallium$B libgbm1$B libgl1-mesa-dri$B libegl-mesa0$B libegl1 libgles2
# apt install --no-install-recommends mesa-vulkan-drivers$B libvulkan1 vulkan-tools   # for Vulkan
```

Then the devices and the seat, and a person in groups `video` (the
seat's) and `render` (the GPU's render node):

```
# /usr/lib/systemd/systemd-udevd --daemon
# udevadm trigger --type=subsystems --action=add
# udevadm trigger --type=devices --action=add
# udevadm settle
# SEATD_VTBOUND=0 seatd -g video &
# useradd -m -s /bin/bash -G video,render ana
# echo 'ana:a password' | chpasswd
# profiles load
# login
```

`SEATD_VTBOUND=0`: MyOS has no virtual terminals. Then, as the person:

```
$ export LIBSEAT_BACKEND=seatd WLR_RENDERER=gles2 LANG=C.UTF-8
$ sway
```

With the plain virtio-gpu, or on a real machine's framebuffer,
`WLR_RENDERER=pixman` in place of `gles2`. `foot` is sway's terminal
(`Super+Enter`).

One program may hold up to half of the machine's memory in GPU
buffers, and up to half of the GPU's host-visible region in mapped
blobs. Past that, its next buffer is refused and the others' are not.
A profile can narrow it with `limit gpu`, for example in
`/etc/myos/profiles/usr/bin/glmark2-es2-wayland`:

```
use graphical-app
read /dev/dri
limit gpu 256M
```

followed by `profiles load`. `graphical-app` gives no devices, so the
render node is named; a device node a profile lets a program read it
may also open for writing, as on Linux's read-only mounts. A program
whose GPU work goes 10 s without an answer loses its context: its
fences end with an error, its GPU calls fail with `ECANCELED` from
then on, and the other programs keep drawing.

**niri** runs on the same machine, set up with one command:
[niri](#niri).

To take Debian away again:

```
$ userland remove debian
```

It deletes Debian's tree and what was written under `/etc`, `/var`,
`/usr`, `/opt` and `/srv`; `/root`, `/home` and MyOS's own files stay.
It asks first. At MyOS's own prompt it is done at once; under Debian,
at the next boot. `userland install debian` brings Debian back.

If Debian no longer starts (its shell or its C library broken), MyOS
is still there under it. The disk's boot menu shows for a second
before it starts the first entry; pick the second, **MyOS alone (no
userland)** (a key pressed in that second stops the count). That boot
lays nothing of Debian's over the system (`userland=none` on the
kernel's command line), so the prompt is MyOS's own, and from it:

```
$ userland remove debian
```

The next boot from the first entry is then MyOS's own as well.

### niri

niri's desktop, with its bar (waybar), its launcher (fuzzel) and a
terminal (foot), set up by MyOS's `desktop` under Debian, on the machine
of [A desktop](#a-desktop): niri has no CPU renderer and needs the
virtio-gpu's 3D side. Every command here is one I ran, in this order,
typed at MyOS's console.

**1. MyOS on a disk, and Debian**, as in
[Install onto the virtual disk](#2-install-onto-the-virtual-disk) and
[Debian](#debian): `myos-install`, then from the disk, as root:

```
$ userland install debian
$ reboot
```

**2. niri**, as root at Debian's prompt:

```
# desktop install niri
```

It does all of it: niri itself first, fetched over https from MyOS's
release of it and checked against the size and SHA-256 built into
`desktop`, to `/usr/local/bin/niri` (`Ctrl+C` stops the fetch, and
nothing was installed then); trixie-backports in apt's sources at the
snapshot I test with (`/etc/apt/sources.list.d/myos-desktop-niri.list`,
for Mesa 26.1), `apt update`, the packages niri runs with (udev, seatd,
foot, Mesa's from trixie-backports, waybar, fuzzel, a session bus, the
mouse cursor and the fonts: 203 packages with what they need, 101 MB),
with apt asking nothing and no package's scripts starting a service;
niri's default configuration with foot as the terminal of `Super+T`, at
`/etc/niri/config.kdl`; and a boot step that starts udev and seatd at
every boot from then on. It says a line for each package fetched,
unpacked and set up; what apt says is in `/var/log/myos-desktop.log`.
It ends:

```
desktop: 203 packages installed (their names in /var/lib/myos/desktop/niri/packages)
desktop: niri's default configuration, with foot as its terminal, in /etc/niri/config.kdl
desktop: niri is installed. udev and seatd start at every boot from now on (now: `desktop boot`).
```

Where it stops (the network, a package that does not install), it says
where, and the same command goes on from there: niri is kept where it
was fetched, and `--archive` may name another copy of Debian's archive
that time. A `/usr/local/bin/niri` that `desktop` did not put there and
that is another file is not replaced: the command says so and installs
nothing.

niri reads `/etc/niri/config.kdl` where a person has no
`~/.config/niri/config.kdl` of their own, and then writes none into
their home. To change it, copy it there and edit the copy (niri reads
it again when it changes). A `/etc/niri/config.kdl` that `desktop` did
not write is kept as it is.

**3. A person**, in groups `video` (the seat's) and `render` (the GPU's
render node), then a restart, which starts udev and seatd (`desktop
boot` starts them without one):

```
# useradd -m -s /bin/bash -G video,render ana
# echo 'ana:a password' | chpasswd
# reboot -f
```

The boot says `desktop: udev and seatd run` before the login prompt.

**4. niri.** Log in as the person, at `myos login:`, and:

```
$ desktop start niri
desktop: starting niri; its log is /home/ana/.local/state/niri.log. Super+Shift+E leaves it.
```

niri runs in the foreground under its own session bus
(`dbus-run-session`), with what it needs in its environment
(`LIBSEAT_BACKEND=seatd`, and `LANG=C.UTF-8` where none is set); its
log is `$XDG_STATE_HOME/niri.log`. When it ends with an error,
`desktop` shows the log's last lines. It refuses, saying what to do,
where niri is not installed, where udev or seatd does not run, and where
the person is not in both groups (here `bob`, in neither):

```
desktop: you are not in the groups video and render, which niri needs for the seat and the GPU: as root, `usermod -aG video,render bob`, then log in again
```

A `SIGTERM` or `SIGHUP` to `desktop` (the session ending), or `Ctrl+C`
where it runs in the foreground of a terminal, is passed on to niri and
what it started; `desktop` waits for them and says `desktop: niri
ended, stopped by signal 15`.

Switch QEMU's view to `virtio-gpu-gl-pci` (View menu): niri shows its
list of important keys, and waybar runs along the top.

**Using it.** Click in QEMU's window first; if the host's desktop takes
the Super key for itself, QEMU's `Ctrl+Alt+G` gives the keyboard to the
guest (and takes it back).

| Keys | What |
|---|---|
| `Super+T` | a terminal (foot) |
| `Super+D` | the launcher (fuzzel): type a name, `Enter` |
| `Super+Q` | close the window |
| `Super+Left`, `Super+Right` | the window to the left, to the right |
| `Super+Shift+/` | the list of keys |
| `Super+Shift+E` | leave niri (asks first) |

The mouse moves, focuses and clicks as on any desktop.

**Stopping.** `Super+Shift+E` and `Enter` leave niri, and `desktop`
says `desktop: niri ended`; `exit` then ends the person's session. As
root, `poweroff -f`. Under Debian, `poweroff` and `reboot` without `-f`
ask systemd, which does not run, and fail; `poweroff -f` and `reboot -f`
stop the machine at once.

**Taking it away**, as root:

```
# desktop remove niri
desktop: this removes niri: /usr/local/bin/niri, /etc/niri/config.kdl, the 203 packages `desktop install niri` brought (one installed by name since stays, with what it needs), the trixie-backports source it added, and the boot step that starts udev and seatd. A person's own ~/.config/niri stays.
Remove it? [y/N] y
desktop: the boot step is removed: the next boot starts neither udev nor seatd
desktop: seatd is stopped
desktop: udevd is stopped
...
desktop: niri is removed (what apt said is in /var/log/myos-desktop.log)
```

In between it says a line for each purge (`desktop: apt-get purge: ...
packages that nothing else needs`) and for each package removed. Debian
then has the 69 packages it had before, and the next boot starts
neither udev nor seatd (`--yes` leaves the question out, for a script).
`desktop list` says what is installed. With Debian removed (`userland
remove debian`) nothing of niri is left either: all of it is in
Debian's tree.

Only what the install brought goes, and only what nothing else needs.
A package installed since that needs some of its packages stays with
them, and so does one of its packages that was installed by name
since; with grim installed after it (`apt-get install
--no-install-recommends grim`):

```
desktop: 4 of the packages it brought stay: grim, which stays, needs them (`apt-get autoremove --purge` takes them once nothing does)
desktop: niri is removed (what apt said is in /var/log/myos-desktop.log)
```

A package that nothing needed before the install is left as it was.
Each purge is tried first (`apt-get -s`), and is done only where it
takes away nothing but packages of the install's. Where apt will not
purge one of them (a package on hold, say), `desktop` shows what apt
said and stops with status 1; what the install kept and niri's binary
stay, `desktop list` says `partly installed`, and the same command goes
on once the cause is gone. After an install that stopped half way,
`desktop remove niri` takes away what it had installed until then.

**Building niri yourself.** niri is in no Debian release; MyOS's
release of it is built from its pinned source by `tools/niri/build.sh`
(in a container, with podman), which builds the same on any host. On
the host, in a checkout:

```bash
tools/niri/build.sh zig-out/niri
busybox httpd -f -p 8000 -h zig-out/niri
```

The guest reaches the host at `10.0.2.2` through QEMU's user network:

```
# desktop install niri --from http://10.0.2.2:8000/niri
```

The binary must have the SHA-256 built into `desktop`; one built
otherwise is taken with its own given, `--sha256 <its SHA-256>`. Such a
binary may be another version of niri, whose default configuration is
another: `desktop` takes that one out of it where it finds it, and
where it does not it writes no `/etc/niri/config.kdl` and says so (niri
then writes its own default into `~/.config/niri/config.kdl` at its
first start, where the terminal of `Super+T` is set by hand).

**Pasting into the console.** The console does not know the terminal's
size, so a pasted line longer than a row is drawn over itself (what is
run is what was pasted). `stty cols 200 rows 50`, with the numbers of
the host terminal's own size (`stty size` on the host), fixes the
drawing.

### The RTL8922AE Wi-Fi card

The card's driver is a program, `/usr/lib/myos/drivers/rtw89`, run by
hand as root with the card's node as its argument. It brings the card
up to its firmware, tunes and calibrates the radio, and attaches it to
the kernel's station layer as `wlan0`; from then on it scans by the
firmware, sends and receives frames, tells the firmware of the network
the station layer joins (an 802.11a/b/g station: up to 54 Mb/s, on 2.4
and 5 GHz), and looks after the radio every two seconds as Linux's
driver does. WPA2 and WPA3 are the kernel's, in software; the card
holds no keys. It never writes the card's efuse: a write that could is
refused and counted, and the count is in its log.

So far it has run only against a model of the card. The first runs on
the card are meant to be made with the card given to MyOS in QEMU
(VFIO), so that a hang costs nothing. The host needs its IOMMU on, the
card bound to `vfio-pci` in place of the host's driver and alone in
its IOMMU group, and another way onto the network meanwhile (a cable):
the card is the host's no longer. On my machine the card is `0d:00.0`
(`10ec:8922`); it shares its IOMMU group with the chipset's other
devices, and the host's kernel is started with
`pcie_acs_override=downstream,multifunction` to have it in a group of
its own (a kernel built with that override; not tried yet). On the
host, as root:

```bash
modprobe vfio-pci
echo vfio-pci > /sys/bus/pci/devices/0000:0d:00.0/driver_override
echo 0000:0d:00.0 > /sys/bus/pci/devices/0000:0d:00.0/driver/unbind   # if Linux's rtw89 has it
echo 0000:0d:00.0 > /sys/bus/pci/drivers_probe
```

Then, in MyOS's source tree:

```bash
lspci -nnk -s 0d:00.0      # "Kernel driver in use: vfio-pci"
MYOS_DISK_GIB=8 scripts/build.sh   # where there is no disk.img yet: one with room for Debian
sudo scripts/run-qemu.sh --vfio 0d:00.0
```

`--vfio` is the NVIDIA card's below: it refuses a device that is not
bound to `vfio-pci`, and Ctrl+C at its terminal goes to MyOS (Ctrl+A,
then X, ends QEMU). It has not been run with a card yet. The card's
firmware is in every image the build makes; Debian, for
`wpa_supplicant`, needs a `disk.img` larger than the 256 MiB the build
makes by default, which `MYOS_DISK_GIB` gives a new one.

On the machine itself (MyOS booted there, the IOMMU on) what follows is
the same, without QEMU. In MyOS, `ls /dev/bus/pci` lists the
cards' nodes; the Wi-Fi card's is the one `cat
/sys/bus/pci/devices/<address>/vendor` says `0x10ec` for:

```
# /usr/lib/myos/drivers/rtw89 /dev/bus/pci/0000:00:04.0 &
rtw89: stage chip
rtw89: stage power_on
rtw89: stage fw_file
rtw89: stage efuse_map
rtw89: stage power_cycle
rtw89: stage dmac_pre
rtw89: stage pci_pre
rtw89: stage fwdl_wcpu
rtw89: stage fwdl_bbmcu
rtw89: stage fw_ready
rtw89: stage mac_init
rtw89: stage pci_post
rtw89: stage radio_init
rtw89: chip cv 2 acv 1 cid 0x0 aid 0x0; efuse cv 1, thermal 30, secure boot false
rtw89: firmware 0.35.80.3 runs (tries 1), MAC ready; rfe 1, mac 00:e0:4c:xx:xx:xx
rtw89: radio: country 00, table faults 0, RF faults 0; calibrations: notice ok, DACK ok, RX DCK ok
rtw89: stage station
rtw89: stage running
rtw89: radio attached, wiphy 0; paths' commands answered 1 of 1; register writes refused by the efuse guard: 0
```

(The numbers are the card's own; these are an example of the lines'
form, which no card has printed yet.) The last `stage` line says how
far it came: a bring-up that fails ends with `rtw89: error: bring-up
failed in stage <name>: <what>; register writes refused by the efuse
guard: <n>`, the card powered off. With the word `trace` after the
node, every command to the firmware and every message from it is a
line too (`rtw89: h2c cat 1 class 0x8 func 0x4 len 12`, `rtw89: c2h
...`).

Once it says `radio attached`, `wlan0` is there, and a network is
joined with `wpa_supplicant` under Debian (`userland install debian`
and a restart first, then `apt update` and `apt install
wpasupplicant`):

```
# printf 'ctrl_interface=/run/wpa_supplicant\nnetwork={\n ssid="<name>"\n key_mgmt=WPA-PSK\n psk="<passphrase>"\n}\n' >wpa2.conf
# mkdir -p /run/wpa_supplicant
# wpa_supplicant -B -i wlan0 -D nl80211 -c wpa2.conf
# wpa_cli -i wlan0 status
```

For WPA3, `key_mgmt=SAE`, `ieee80211w=2` and `sae_password=` in place
of `key_mgmt=WPA-PSK` and `psk=`. `wpa_cli`'s status says
`wpa_state=COMPLETED` and, once the kernel's DHCP has an address for
`wlan0` beside the cable's, `ip_address=`. The driver says what it did
for the link:

```
rtw89: link: scan 1 started, 0 channels entered so far
rtw89: link: first frame heard on 2437 MHz
rtw89: link: first frame sent and acknowledged (1 sent, 0 given up)
rtw89: link: associated, aid 1 on 2437 MHz, rates 0xfff, beacon interval 100, DTIM 2; signal -48 dBm
```

An access point that falls silent is probed after seven of its beacon
intervals (0.7 s at the usual interval of 102.4 ms) and then four
times more, half a second apart; half a second after the fifth probe
without an answer it is left. That is 3.2 s at that interval; the
kernel's watch looks ten times a second, so each of the six steps can
be late by up to a tenth, and 3.5 s is what is measured.
`wpa_supplicant` then joins again when it is back.

Where the card does not take the network the kernel told it (a
command of the join the firmware did not answer: `rtw89: warning:
network change not taken: ...`), the driver says so to the kernel,
the station leaves that network, and `wpa_supplicant` joins again
from the start.

`kill <pid>` (the driver's process, as `ps` lists it) ends it in
order: the network left, the station taken off the firmware, the card
powered off (`rtw89: stopped: the network left, the card powered
off; ...`), and `wlan0` goes. During the bring-up it ends at the next
stage, the card powered off (`rtw89: stopped after stage <name>: the
card powered off; ...`). An error of the firmware's
that it recovers from with the driver is a line (`rtw89: warning:
firmware error 0x1000: recovering with the firmware`, then `...
recovery recovered`); one it cannot recover from ends the driver with
the card powered off (`rtw89: error: firmware halted: ...`), and
`wlan0` goes with it. Start it again to start over.

A driver built for another version of the kernel's radio entries than
the kernel has is refused when it attaches (`rtw89: error: the
kernel's radio entries are version <n>, this driver's <m>`): the
driver and the kernel are of one build of MyOS.

### An NVIDIA card

The driver of NVIDIA's RTX 50 cards needs NVIDIA's GSP firmware, which
no image of MyOS carries (61 MiB, for one family of cards). `firmware`
fetches it, as root, at MyOS's prompt or under Debian: it finds the
card among the machine's PCI devices and fetches the files its table
has for it, from upstream linux-firmware at the commit MyOS pins, over
https from git.kernel.org (GitLab's official mirror where that fails),
each checked against its SHA-256, with NVIDIA's licence beside them:

```
# firmware list
nvidia-gb20x-gsp: for 0000:01:00.0 (10de:2c05)
  nvidia/gb202/gsp/fmc-570.144.bin: not in place
  nvidia/gb202/gsp/bootloader-570.144.bin: not in place
  nvidia/gb202/gsp/gsp-570.144.bin: not in place
  nvidia/LICENCE.nvidia (licence): not in place
# firmware fetch
firmware: nvidia-gb20x-gsp for 0000:01:00.0 (10de:2c05)
firmware: fetched nvidia/gb202/gsp/fmc-570.144.bin from git.kernel.org
firmware: fetched nvidia/gb202/gsp/bootloader-570.144.bin from git.kernel.org
firmware: fetched nvidia/gb202/gsp/gsp-570.144.bin from git.kernel.org
firmware: fetched nvidia/LICENCE.nvidia from git.kernel.org
firmware: fetched 4, in place already 0, not fetched 0 (in /usr/lib/firmware/updates)
```

The files go to `/usr/lib/firmware/updates`, which is MyOS's own: the
same directory at MyOS's prompt and under Debian, and kept when Debian
is removed. A file that does not come whole, or whose SHA-256 differs,
leaves nothing behind; a second `firmware fetch` keeps what is in place
and fetches the rest. Where MyOS runs from its ISO, it refuses: install
MyOS onto a disk first.

The driver then runs on the card's node, by hand, as root:

```
# /usr/lib/myos/drivers/nvidia [--check | --pattern] [--trace] [--trace-regs] /dev/bus/pci/0000:01:00.0
```

(`ls /dev/bus/pci` lists the cards' nodes.) The memory the card reads
(62 MiB, nearly all the firmware) is counted against the process's
locked-memory limit, as Linux counts it for VFIO. Root at MyOS's
prompt holds `CAP_IPC_LOCK`, which has no limit; a process without it
has the limit raised first (under Debian, `ulimit -l 262144`, which
leaves room for the test picture below; MyOS's own shell has no
`ulimit`). None of what follows has
run on a card yet: the driver has run only against a model of the card
in the host tests, and the lines below are the ones it prints there.

**What the driver says.** Every step it completes is one line, and a
failure says where it stopped, so a log tells how far the card came:

- `STAGE <name> ok`: a step done. In order: `identified` (the chip
  read and known), `files` (the three firmware files read and the
  FMC's signature checked), `fsp_ready` (the card's secure boot done),
  `memory` (the memory the card reads set up), `fmc_booted` (the Chain
  of Trust taken, the FMC started), `gsp_active` (GSP-RM's core runs),
  `running` (GSP-RM answered its first calls), `vram`,
  `vram_round_trip` (VRAM written and read back through BAR 1),
  `channels`, `copy_engine`, `render_node`, then the display's:
  `display.instance_memory`, `display.common`, `display.outputs`,
  `display.hotplug_event`, `display.channels`, `display.core_update`,
  `display.served`; a mode set's: `modeset.sor`, `modeset.dp_link`
  (DisplayPort only), `modeset.methods`, `modeset.core_update`,
  `modeset.shown`; and at the end `released` and `unloaded`.
- `OUTPUT <n>: DisplayPort|TMDS (display id …, connector …): connected,
  EDID <n> bytes, <w>x<h>…` or `…: nothing connected`: each output as
  the card found it; on DisplayPort also the sink's DPCD revision,
  lanes and highest rate. `HOTPLUG the outputs changed` and the
  `OUTPUT` lines again when a monitor comes or goes.
- `FAIL <part>: <error> after STAGE <name>`, then `FAIL last register:
  read|wrote 0x…  = 0x…` and `FAIL last call: <name> what 0x… object
  0x…, answered with status 0x…|not answered (…)`: what failed, the
  last register the driver touched and the last call it made to
  GSP-RM. A bring-up that fails also prints `FAIL LibOS logs written:
  …` (whether GSP-RM got as far as logging) and, where it has one,
  `FAIL the FMC's error (GSP mailbox0): 0x…` or `FAIL the FSP's answer
  to the Chain of Trust: error 0x…`.
- `TIMEOUT register 0x…: waited for (value & 0x…) == 0x…, it holds
  0x…`: a wait for the card that ran out.
- `CALL <name> what 0x… refused: status 0x…`: a call GSP-RM answered
  with an error (some are expected: an output without an EDID).
- `XID <n> (runlist …, channel …): <text>`: an error GSP-RM reports,
  numbered as NVIDIA's own driver numbers them.
- `REFUSED write 0x… = 0x…`: a register write that is not on the
  driver's list of the writes it may make; it was not made.

`--trace` adds a `TRACE call|answer|message …` line for every call to
GSP-RM, every answer and every message from it; `--trace-regs` adds a
`TRACE r|w 0x<register> = 0x<value>` line for every register access as
well (a wait that reads one value again and again is one line).

**Three ways to run it**, from the one that touches least:

1. `--check` reads only: the chip, the firmware files, the card's
   secure boot's state, the framebuffer's size. It writes nothing to
   the card and sets up no DMA. It ends with `CHECK ok: boot0 0x…
   boot42 0x…: GB203 rev …; framebuffer <n> MiB, GSP-RM's heap <n>
   MiB; … RLIMIT_MEMLOCK needed: <n> KiB` and `CHECK BAR 0 at 0x…,
   BAR 1 at 0x… (<n> MiB), BAR 3 at 0x…; nothing was written to the
   card`, or with a `FAIL check: …` line.
2. `--pattern` brings the card up, makes its channels, then shows a
   test picture on every output with a monitor, at the monitor's
   preferred size, without MyOS's DRM card or the render node: eight
   colour bars (white, yellow, cyan, green, magenta, red, blue, black)
   over a grey ramp, with a white line one pixel wide around the edge.
   Each output is one line, `PATTERN output <n>: <w>x<h>: surface ok,
   mode set ok, copy ok, shown at a vblank ok`, and one `MODE output
   <n>: …` line with the mode and, on DisplayPort, the link trained.
   It holds the picture for 15 seconds, says hot-plugs meanwhile, then
   ends as below. Its exit status is 0 only if every monitor showed
   the picture.
3. With neither, it serves the card, one line for each part:
   - `channels: <n> engines; copies by a copy engine`: the GPU's
     engines found and a channel of the driver's own on a copy engine.
   - `render node: /dev/dri/renderD<n>, nouveau 1.4.3, <n> MiB of
     buffers`: the node NVK opens, as Linux's `nouveau`.
   - `display: <n> heads, <n> outputs, served`: the outputs are the
     outputs of MyOS's DRM card (`/dev/dri/card0`), HDMI and
     DisplayPort alike; a DisplayPort monitor's link is trained when a
     mode is set on it. Debian's `modetest -M virtio_gpu -c` lists
     them (the card of a display served by a driver process answers by
     that name), and `modetest -M virtio_gpu -s <connector>:<mode>`
     sets a mode.

   The display is attached only while no program holds
   `/dev/dri/card0` open: a compositor started on the firmware's
   screen is ended first, or the driver logs `FAIL display: the kernel
   took no display` and serves the render node alone.

   When the driver ends, `/dev/dri/card0` is the firmware's card again
   as soon as no program holds it open, and the driver can be run
   again, whatever outputs it then finds. A program that still holds
   the driver's card (a compositor on it) keeps that card: its calls
   that need the driver fail after waiting 5 s for one, until the
   program is ended or the driver is run again and finds the same
   number of outputs.

It serves until the display fails or the driver is told to end:
Ctrl+C at its terminal, `kill <pid>` (`SIGTERM`), or the terminal
closed. It then says `told to end (SIGINT): letting go of the card`,
lets go of everything (`STAGE released ok`), stops the firmware
(`STAGE unloaded ok`, `GSP-RM stopped, its core halted`) and ends.
This takes a moment, and up to some seconds where the card no longer
answers; a second Ctrl+C changes nothing. Told to end while it still
brings the card up, or while it holds the test picture, it stops at
its next step (`the bring-up ended after STAGE <name>`) and unloads
what it had loaded, the same way.

`kill -9` ends the driver at once, with none of this: the firmware
runs on, on memory the process no longer has. So may a run that ends
with `FAIL unload: <error>: the card needs a reset before the next
run`: the firmware did not answer or did not stop in its time. (One
way there is `FAIL GSP-RM's messages: QueueBroken`: a message from
the firmware that could not be read, after which the driver serves
nothing more, lets go and ends.) A card whose firmware runs already is
refused by the next run with `GSP-RM runs already: reset the card (or
the machine) first`: the machine is started again, or, given to QEMU,
QEMU is (below).

The card must not be the one the firmware draws its screen on: MyOS
keeps that card's memory for its console and gives it to no driver. On
a machine with a second GPU, the firmware's setup is set to start on
the other one.

**On the card, given to QEMU.** The card can be tried without
installing MyOS on the machine: the host gives the card to QEMU
(VFIO), and MyOS runs in it with the card as its own. The host needs
its IOMMU on, the card's functions (the GPU and its audio device)
bound to `vfio-pci` in place of the host's driver, and its own screen
on another GPU. On my machine the card is `01:00.0` (`10de:2c05`) with
its audio at `01:00.1` (`10de:22e9`), both in one IOMMU group; it is
also the card the host starts its screen on, so the monitor's cable
goes to the built-in GPU's port for this and the host is started with
the card kept for `vfio-pci` (the kernel's command line:
`vfio-pci.ids=10de:2c05,10de:22e9 modprobe.blacklist=nvidia,nvidia_drm,nvidia_modeset,nvidia_uvm,nouveau,nova_core`).
A monitor is plugged into the card for the display steps.

```bash
lspci -nnk -s 01:00        # both functions: "Kernel driver in use: vfio-pci"
MYOS_NVIDIA_FIRMWARE=1 scripts/build.sh   # the ISO with NVIDIA's firmware in it (61 MiB; never a release)
sudo scripts/run-qemu.sh --vfio 01:00.0 --vfio 01:00.1
```

`--vfio` refuses a device that is not there or not bound to
`vfio-pci`, gives the machine 4 GiB and room for the card's 16 GiB
BAR, and does not run the card's option ROM, so the firmware's screen
stays QEMU's own. Ctrl+C at its terminal goes to MyOS, where it ends
the program that runs (the driver, in order), and not to QEMU, which
would end with the card's firmware still running; Ctrl+A, then X, ends
QEMU, after `poweroff` in MyOS. QEMU's own window is not needed: the
login is on the terminal too (`-- -display none` at the end runs
without the window).

**If the card does not come back, the host is started again.** A run
that left the firmware running (above) needs the card reset. QEMU
asks the host for a reset of the card each time the machine starts,
and whether that reset clears a GB203 whose firmware runs is not
known: it has not been tried. If the next run in a QEMU started again
still says `GSP-RM runs already`, or `--check` no longer reads the
chip (`FAIL check: UnknownChip`), the card is in a state only a
restart of the host clears. The card is the one the host starts its
own screen on, so nothing else of the host is lost by that, but the
host is restarted before the card is given back to the host's own
driver or to another run.

At the login, `root` (the first login on a `disk.img` has root's
password chosen), then:

```
$ firmware list
$ /usr/lib/myos/drivers/nvidia --check /dev/bus/pci/<address>
$ /usr/lib/myos/drivers/nvidia --pattern /dev/bus/pci/<address>
$ /usr/lib/myos/drivers/nvidia /dev/bus/pci/<address>
```

`<address>` is the card's in the machine, which `firmware list` says
in its first line, `nvidia-gb20x-gsp: for <address> (10de:2c05)`; it
is not the host's. (`firmware list` says the files are not in place:
it looks in `/usr/lib/firmware/updates`, and this build put them in
`/usr/lib/firmware`, where the driver looks too.) In a machine without
the card, which is as far as these commands have been run, the driver
on another display device's node ends with

```
$ /usr/lib/myos/drivers/nvidia --check /dev/bus/pci/0000:00:04.0
nvidia: error: FAIL check: UnknownChip after STAGE none
nvidia: error: FAIL last register: read 0x000000 = 0x00000000
```

The serial console is the terminal QEMU was started in,
so the log can be kept with `… 2>&1 | tee nvidia.log`. A step that
fails is run again with `--trace` after QEMU is started again, and
with `--trace-regs` where the last `STAGE` is before `running`.

## What is not there

- No driver that draws on a real GPU yet (NVIDIA's is written, not yet
  run on a card): on a real machine the firmware's framebuffer, drawn
  with the CPU.
- Disks: NVMe only, and a kept install needs a whole disk.
- Network: no Realtek cards, and no Wi-Fi network: the RTL8922AE's
  driver waits for its first run on the card, and is started by hand.
- At most 1024 open files per process.
- No `passwd` of MyOS's own: root's password is set at the install or
  at the first login, and changed under Debian with Debian's `passwd`.

What is planned is in the [roadmap](todo.md). The full list of what
runs is in
[what Linux programs ask of the kernel](linux-programs.md); building
MyOS yourself is in [development](development.md).
