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
  of the card in the host tests. It is run by hand, as root, with the
  card's node as its argument (the card's address is among
  `ls /dev/bus/pci`):

  ```
  /usr/lib/myos/drivers/rtw89 /dev/bus/pci/<address> &
  ```

  It brings the card up to its firmware, tunes and calibrates it,
  attaches it to the kernel's station layer as `wlan0`, and then scans
  by the firmware, sends and receives frames, and follows the join the
  station layer makes (WPA2 and WPA3 are the kernel's, in software; the
  card holds no keys). It logs to the kernel's log what it found. A
  firmware that halts with an error it cannot recover from alone ends
  the driver with the card powered off, and `wlan0` goes with it; start
  it again to start over.
- **Keyboards and mice**: USB (through an xHCI controller) and PS/2.
- **Display**: the firmware's framebuffer only; there is no driver for
  a real GPU yet. sway should run on it, drawing with the CPU, as it
  does on QEMU's plain VGA; it has been tried only in QEMU. niri needs
  a GPU and does not run there.
- **NVIDIA's RTX 50 cards (GB20x)**: not yet. Their driver is in the
  image (`/usr/lib/myos/drivers/nvidia`) but has not yet run on a card.
  It brings the card up to NVIDIA's GSP firmware running and no
  further, logs what the firmware says the card is, and stops it again.
  It is run by hand, as root ([below](#an-nvidia-card)), on a card that
  does not hold the screen: another GPU holds it, or the card is given
  to MyOS in QEMU by VFIO.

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

**niri** runs on the same machine: [niri, step by step](#niri-step-by-step)
goes from a checkout to its desktop.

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

### niri, step by step

From a checkout of MyOS to niri's desktop with its bar (waybar), its
launcher (fuzzel) and a terminal (foot), in QEMU. Every command here is
one I ran, in this order. Lines starting with `$` on the host are typed
in a terminal on the host, in the checkout; lines starting with `#` or
`$` in the guest are typed at MyOS's console, which is the terminal
QEMU was started in (`-serial stdio`). Type or paste one command at a
time and wait for the prompt before the next.

**1. On the host: niri, and a web server for it.** niri is in no
Debian release; it is built from its pinned source in a container
(podman):

```bash
tools/niri/build.sh niri-build
```

It writes `niri-build/niri`. Serve that directory to the guest, which
reaches the host at `10.0.2.2` through QEMU's user network; leave this
running in a second terminal:

```bash
busybox httpd -f -p 8000 -h niri-build
```

**2. On the host: the ISO, and MyOS installed on a disk image.**

```bash
scripts/build.sh
truncate -s 8G disk.img
qemu-system-x86_64 -machine q35 -enable-kvm -cpu host -m 1G -serial stdio \
  -cdrom os-install.iso -boot d \
  -drive file=disk.img,if=none,id=d,format=raw -device nvme,serial=d1,drive=d \
  -device intel-iommu -netdev user,id=n \
  -device virtio-net-pci,netdev=n,disable-legacy=on,iommu_platform=on
```

(A release's `myos-<version>.iso` in place of `os-install.iso` is the
same.) At the prompt:

```
$ myos-install
```

Type the disk's name (`nvme0n1`) twice, then root's password twice.
When it is done, close QEMU.

**3. On the host: start the machine from the disk, with the display.**
This is the command for every start from here on:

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

The window shows the console (the VGA card's) at first. The desktop is
on the virtio-gpu: QEMU's **View** menu, `virtio-gpu-gl-pci`, shows it
once niri runs (until then that view says "Display output is not
active").

**4. In the guest: Debian.** Log in as root, then:

```
$ userland install debian
$ reboot
```

**5. In the guest: the packages.** Log in as root again; the prompt is
Debian's now. apt knows no package until `apt update` has run, and
Mesa comes from trixie-backports (as for sway, above):

```
# echo 'deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/20261217T000000Z trixie-backports main' >/etc/apt/sources.list.d/backports.list
# apt update
# B=/trixie-backports
# apt install --no-install-recommends passwd udev seatd foot mesa-libgallium$B libgbm1$B libgl1-mesa-dri$B libegl-mesa0$B libegl1 libgles2 libpangocairo-1.0-0 libcairo2 libdisplay-info2 libseat1 libinput10 libpixman-1-0 libxkbcommon0 libwayland-server0
# apt install --no-install-recommends waybar fuzzel dbus-daemon dbus-bin adwaita-icon-theme fonts-dejavu-core fonts-font-awesome
```

- `waybar` and `fuzzel`: the bar and the launcher niri's default
  configuration starts. waybar needs a session bus, hence `dbus-daemon`
  and `dbus-bin` (`dbus-run-session`, step 9).
- `adwaita-icon-theme`: the mouse cursor; `fonts-dejavu-core` and
  `fonts-font-awesome`: the text and the bar's icons.

**6. In the guest: niri itself**, from the host's web server, with
apt's own helper:

```
# /usr/lib/apt/apt-helper download-file http://10.0.2.2:8000/niri /usr/local/bin/niri
# chmod 755 /usr/local/bin/niri
```

**7. In the guest: a script that starts the devices and the seat.**
Nothing starts udev and seatd at boot, so root runs this once after
every boot. Made once:

```
# cat >/usr/local/sbin/start-desktop <<'EOF'
#!/bin/sh
/usr/lib/systemd/systemd-udevd --daemon
udevadm trigger --type=subsystems --action=add
udevadm trigger --type=devices --action=add
udevadm settle
SEATD_VTBOUND=0 seatd -g video >/var/log/seatd.log 2>&1 &
EOF
# chmod 755 /usr/local/sbin/start-desktop
```

`SEATD_VTBOUND=0`: MyOS has no virtual terminals. seatd runs in the
background, so the prompt comes back.

**8. In the guest: a person**, in groups `video` (the seat's) and
`render` (the GPU's render node):

```
# useradd -m -s /bin/bash -G video,render ana
# echo 'ana:a password' | chpasswd
# profiles load
```

**9. In the guest: start niri.** After this and every later boot, as
root:

```
# start-desktop
# login
myos login: ana
Password:
```

Then, as the person:

```
$ export LIBSEAT_BACKEND=seatd LANG=C.UTF-8
$ dbus-run-session niri >/tmp/niri.log 2>&1 &
```

Switch QEMU's view to `virtio-gpu-gl-pci` (View menu): niri shows its
list of important keys, and waybar runs along the top.

**10. The terminal key, once.** At its first start niri writes its
default configuration to `~/.config/niri/config.kdl`, where the
terminal (`Super+T`) is `alacritty`, which is not installed here. Make
it foot (niri reads the file again when it
changes):

```
$ sed -i 's/alacritty/foot/g' ~/.config/niri/config.kdl
```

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

The mouse moves, focuses and clicks as on any desktop. niri's log is
`/tmp/niri.log`.

**Stopping.** `exit` at the person's prompt ends their session, niri
and every program in it with it; then, as root, `poweroff -f`. Under
Debian, `poweroff` and `reboot` without `-f` ask systemd, which does
not run, and fail; `poweroff -f` and `reboot -f` stop the machine at
once.

**Pasting into the console.** The console does not know the terminal's
size, so a pasted line longer than a row is drawn over itself (what is
run is what was pasted). `stty cols 200 rows 50`, with the numbers of
the host terminal's own size (`stty size` on the host), fixes the
drawing.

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

The driver then runs on the card's node. The memory the card reads
(62 MiB, nearly all the firmware) is counted against the process's
locked-memory limit, as Linux counts it for VFIO, so the limit is
raised first:

```
# ulimit -l 63488
# /usr/lib/myos/drivers/nvidia /dev/bus/pci/0000:01:00.0
```

(`ls /dev/bus/pci` lists the cards' nodes.) It logs the chip, the
framebuffer's size and, once the firmware runs, the card's name, then
stops the firmware and ends. A card whose firmware runs already (a
driver ran before, and no reset since) is refused until the machine is
restarted. So far it has run only against a model of the card.

## What is not there

- No driver that draws on a real GPU (NVIDIA's reaches the card's
  firmware only): on a real machine the firmware's framebuffer, drawn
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
