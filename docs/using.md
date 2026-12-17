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
written is kept until it is installed. The prompt is MyOS's own shell,
with `ls`, `cat`, `ps`, `nc`, `ping` and the rest.

### 2. Install onto the virtual disk

```
$ myos-install
```

It lists the disks with their size and model, asks which one, shows
what is on it, and installs only when the disk's name is typed again.
The whole disk is erased; it needs 3.3 GiB at the least.
`myos-install --list` only lists the disks.

### 3. Boot from the disk

```bash
qemu-system-x86_64 -machine q35 -enable-kvm -cpu host -m 1G -serial stdio \
  -drive file=disk.img,if=none,id=d,format=raw -device nvme,serial=d1,drive=d,bootindex=1 \
  -device intel-iommu -netdev user,id=n \
  -device virtio-net-pci,netdev=n,disable-legacy=on,iommu_platform=on
```

MyOS runs from the disk now and keeps what is written. Go on with
[Debian](#debian).

## On a real machine

MyOS starts through [Limine](https://limine-bootloader.org): from the
ISO, or from an entry in a boot loader that is already there. Secure
Boot must be off; Limine is not signed.

What it drives:

- **Disks**: NVMe only, and only the first controller.
- **Network**: Intel e1000e and virtio-net cards, by cable, with an
  address from DHCP.
- **Keyboards and mice**: USB (through an xHCI controller) and PS/2.

**Turn the IOMMU on in the firmware first.** Every driver but the
display's and the PS/2 keyboard's is a process, and a device is handed to
one only where an IOMMU holds its DMA. The firmware's settings call it
"IOMMU", "AMD-Vi", "VT-d", "Intel Virtualization Technology for
Directed I/O" or "SVM/VT-d"; it is often off by default. With it off,
the NVMe disk, the network card and the USB controller are left without
drivers, so the machine has no disk (MyOS runs from the ISO's memory
alone), no network and no USB keyboard or mouse, and the boot
log says so for each such device: `... is left without a driver: no
IOMMU is on. Enable the IOMMU in the firmware settings ...`. A virtual
machine needs one too (QEMU: `-device intel-iommu`), and virtio-net's
DMA must go through it (`disable-legacy=on,iommu_platform=on`).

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

After `reboot` the prompt is Debian's, and it is ordinary Debian:

```
# apt update
# apt install curl ca-certificates sudo
```

`/root` and `/home` belong to the disk itself, not to Debian's tree;
everything else (`/etc`, `/var`, `/usr`) is the tree's. Users and
privileges work as on Linux: `useradd` and `chpasswd` make users and
set passwords, `su` changes user with a password, and `sudo` works for
users with a line in `/etc/sudoers.d`. Programs built for Linux x86-64
run unchanged: .NET, Go, Rust and C.

### Logging in as a person

The console's prompt is user 0's. A person logs in on it with MyOS's
own `login` (Debian's `login`, PAM and `elogind` are not used):

```
# apt install passwd
# useradd -m -s /bin/bash -G video ana
# chpasswd <<<'ana:a password'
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
  the person's last session. The prompt is user 0's again.
- A compositor runs as the person: `seatd -g video` started by user 0
  gives it the display and the input devices, and the person starts
  `sway` from their shell (with `LIBSEAT_BACKEND=seatd`).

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

## What is not there

- No desktop: the console and the serial line only.
- Disks: NVMe only, and a kept install needs a whole disk.
- Network: no Realtek or Wi-Fi cards.
- At most 1024 open files per process.

What is planned is in the [roadmap](todo.md). The full list of what
runs is in
[what Linux programs ask of the kernel](linux-programs.md); building
MyOS yourself is in [development](development.md).
