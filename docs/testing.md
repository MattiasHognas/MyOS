# Testing MyOS

There are four layers of tests: the three in the table, and model checks of
the kernel's blocking protocols ([below](#model-checks)). Add tests to the
layer that fits whenever you change or add a subsystem.

| Layer | Command | Where | What it is for |
| --- | --- | --- | --- |
| Host unit tests | `zig build test-host` | `tests/host/` | Hardware-independent kernel code (VFS, ELF image validation with a fixed-seed mutation fuzzer, ELF symbol lookup, log formatting, user address-range checks, the ABI's numbers and struct layouts against Linux's, the `sysretq`/`iretq` decision, extended-state feature selection, the physical allocator's page bookkeeping against a model and at every position in a 64-bit word, the timer queue against a model, the regions of an address space against a page-by-page model, the initial stack of a program read back as a C library reads it, how the shell splits a line and how `init` reads `/etc/environment`, the console's escape sequences, the spinlock under real multi-threaded contention, the lock order and the record of locks held, the random generator's core, the Meltdown rule, the PAT and what the MTRRs make of a memory type, DRM's ioctl numbers and structures against Linux's headers and the rules of its mode-setting core (modes, framebuffers, dumb buffers, DRM master, events, every property, and an atomic commit's checks in Linux's order, over every way of having the plane, the CRTC and the connector on or off; the card's paths in `/sys` as Linux lays out simpledrm's, and the name `GET_UNIQUE` gives by the master's `SET_VERSION`), `tools/screen-check` (a PPM read, libdrm's SMPTE pattern at its edges for a size, a pixel off found, the console's text read off a pattern it was drawn over), the network's packets and TCP (exchanges step by step, a lossy wire, damaged and recorded segments, and [scripts in packetdrill's language](#tcp-scripts)), the myfs filesystem against a model and in every crash state of its commits ([how](filesystem.md#how-it-is-tested)), the EROFS reader and `tools/mkerofs` (files compressed with LZ4 in every layout, the LZ4 decoder against the `lz4` tool's blocks and fuzzed with a fixed seed, damaged images, and Linux's `mkfs.erofs` and `fsck.erofs` where the host has them); two coverage-guided fuzz tests, see [fuzzing](#fuzzing)), compiled natively with fakes. Fast; covered by `zig build coverage`. |
| In-kernel tests | `zig build test-qemu` (scenarios `tests`, `tests_fxsave`, `tests_smp`, `tests_kvm`, `hpet_off`) | `tests/kernel/` (the cases, `helpers.zig`, and a file each for the filesystems, the system image and the crash record), `tests/user/` | Code that needs the real kernel, each case on one and on four CPUs: memory (physical, virtual, the heap, kernel stacks, running out, address randomization, poisoning), threads, scheduling, locks, timers and the clocks, the lock order and the locking model; every system call from ring 3 through the programs of `tests/user/` (errors, bad pointers, register preservation, a fuzzer); signals, threads and futexes, processes and the terminal; the programs built for Linux in `tests/fixtures/` (C, Rust, Go and .NET, static and dynamic); the NVMe driver with injected faults; the page cache and the filesystems (tarfs, `/tmp`, FAT32, EROFS, myfs) on the test disk; the network, with a peer on the host; the framebuffer write-combining on every CPU, and the console's scroll checked pixel for pixel; the display through DRM (`/test/drm`: `modetest`'s sequence with the pixels checked on the screen, DRM master, a panic drawn over the picture, nothing left after a kill; `/test/drm_atomic`: a compositor's and `modetest -a`'s atomic commits with the pixels checked after each, every property and error, refused and only tested commits changing nothing, the legacy calls on the same state); descriptors of a name only (`/test/opath`: `O_PATH` of a file one may not read, a link, a FIFO, a directory and devices, nothing opened by it, what works on one and what is `EBADF`, and no way around a permission, a right or a view). The case list in `tests/kernel/main.zig` names each case. |
| QEMU scenarios | `zig build test-qemu` | `scripts/test-qemu.sh` | Whole-system behaviour checked from the serial log, including runs that are meant to crash. |

`zig build test` runs the host tests, the model checks, the [stack frame check](#stack-frame-check), the [syscall dispatch check](#syscall-dispatch-check) and all QEMU scenarios. Add
`-Doptimize=ReleaseSafe` or `-Doptimize=ReleaseFast` to run the QEMU tests
against an optimized kernel. CI runs all three build modes.

## QEMU integration-test scenarios

`scripts/test-qemu.sh` boots the test kernel (`zig-out/bin/kernel-test.elf`) once per
scenario. The scenario name reaches the kernel through QEMU's fw_cfg device
(`-fw_cfg name=opt/myos/scenario,string=<name>`); `run` in
`tests/kernel/main.zig` reads it with `tests/kernel/fw_cfg.zig`.

| Scenario | What the kernel does | What the script checks (kernel exit code; QEMU reports `code*2+1`) |
| --- | --- | --- |
| `tests` | Runs the in-kernel test suite | Exit code 0, `MYOS_TEST_PASS`, `failed=0`, no `[FAIL]` lines, the peak kernel stack usage (`MYOS_STACK_PEAK`), what it would have been had the deepest allocation grown the heap (`MYOS_STACK_PEAK_GROWING`) and the peak use of an emergency stack (`MYOS_IST_PEAK`) under their warning levels, the diagnostics of the user faults the suite provokes (program name, vector, error code, RIP/RSP, CR2), the reports of syscall returns to invalid states, and the fuzzer finishing |
| `tests_fxsave` | Runs a part of the suite on a CPU without XSAVE and AVX, and without TSC-deadline mode (`-cpu max,xsave=off,-tsc-deadline`), so extended state is saved with FXSAVE: the cases marked `.fxsave = true` in `tests/kernel/main.zig`, where it matters how a thread's x87 and SSE registers are saved (switches, fork, clone, execve, signal frames, threads), one program of each runtime (they choose other code without AVX), and the clocks and timers in the APIC timer's count mode. The rest would repeat `tests` | Exit code 0, every case run passed, and the boot log names FXSAVE (`tests` requires XSAVE with AVX); the lines single cases print are not checked here |
| `tests_smp` | Runs the same suite on a machine with four CPUs (`-smp 4`), all taking threads, except during the tests that must be alone (see [below](#tests-and-several-cpus)) | As `tests`, and the boot log says `4 of 4 CPUs online` (`tests` and `tests_fxsave` require `1 of 1`) |
| `tests_kvm` | The same as `tests_smp`, on the host's own CPU with KVM (`-enable-kvm -cpu host`): real hardware and real parallelism instead of the emulator | As `tests_smp`, with whatever extended state the host has. Skipped, with a notice, if `/dev/kvm` cannot be used or the kernel refuses the host's CPU (Meltdown) |
| `hpet_off` | The whole suite on a machine without an HPET (`-machine q35,hpet=off`): the clocks go without it -- the TSC's rate from the CPUID's leaves or measured against the ACPI PM timer, and the TSC as the monotonic clock where it is not invariant | As `tests`, and the boot log says `no HPET; the clocks go without it` |
| `e1000e` | The network cases through the e1000e card (`-device e1000e`, QEMU's 82574L) instead of virtio-net: the ARP request and its reply by interrupt, the gateway answering a ping, and 300 KiB of TCP with the host -- the driver of a real machine's card, loaded as a binary of its own from the initrd and under the same interface as virtio-net | Exit code 0, `MYOS_TEST_PASS`, the summary with nothing failing, no `[FAIL]` lines, and the boot log naming the driver it loaded (`info(driver_load): loaded drivers/e1000e.elf`) and the card and its link (`info(driver): <mac>, link up`, the log through the driver interface) |
| `usb` | The usb case alone, on a machine with an xHCI controller and the boot-protocol devices on it (`-device qemu-xhci -device usb-kbd -device usb-mouse -device usb-tablet`): the controller is reset, its ports and slots enumerated and the three devices bound, the keyboard's keys reach the terminal as the PS/2 keyboard's do, the keyboard's and the mouse's events reach their event devices, and the mouse's and the tablet's reports arrive; the host injects keys and pointer events through QMP once it sees the `MYOS_USB_KEYS` marker the kernel prints | Exit code 0, `info(xhci): N ports, N slots`, `info(hid): 3 device(s) bound`, `MYOS_USB_KEYS`, `MYOS_TEST_PASS`, `MYOS_TEST_SUMMARY passed=1 failed=0`, no `[FAIL]` lines, and the peak kernel stack usage (`MYOS_STACK_PEAK`) under its warning level |
| `input` | The input cases, on a machine with a virtio keyboard and tablet bound to the display (`-vga none -device VGA,id=video0 -device virtio-keyboard-pci,display=video0 -device virtio-tablet-pci,display=video0`) beside the PS/2 keyboard and mouse: `/test/evdev` on the PS/2 devices, then `/test/evdev injected`, which opens the four event devices and prints `MYOS_INPUT_INJECT`; the host then injects through QMP a key, a click and a move unaddressed (to the PS/2 devices, the only ones not bound to a display) and a key, a move and a click addressed to `video0` (to the virtio devices), and the program reads each from its device | Exit code 0, the four devices registered (`info(input): eventN: <name>`), `MYOS_INPUT_INJECT`, the tablet's move read (`evdev: QEMU Virtio Tablet: type 3 code 0 value 100`), `MYOS_INPUT_SEEN`, `MYOS_TEST_PASS`, `MYOS_TEST_SUMMARY passed=2 failed=0`, no `[FAIL]` lines |
| `panic_smp` | Panics on a machine with four CPUs while a thread on each prints without end | Exit code 1, the panic message and a backtrace through `scenarioPanicSmp`, and no other output after the panic began (the panicking CPU halts the others first) |
| `panic` | Fails a subsystem assertion two calls deep | Exit code 1, the panic message, a symbolized backtrace through `scenarioPanicInner` and `scenarioPanic` |
| `fault` | Writes to an unmapped kernel address | Exit code 1, `Page fault`, the right CR2, backtrace frame `#0` in `scenarioFault` |
| `smap` | Reads a mapped user page from kernel code outside a user copy | Exit code 1, `Page fault` with error 0x1 and CR2 = the user page, frame `#0` in `scenarioSmap` (SMAP is enforced) |
| `smep` | Calls code in a mapped user page from ring 0 | Exit code 1, `Page fault` with error 0x11, RIP and CR2 = the user page (SMEP is enforced) |
| `double_fault` | A kernel thread points RSP at unmapped memory and pushes | Exit code 1, `Double fault` with the bad RSP, CR2, the thread's stack bounds and frame `#0` in `doubleFaultThread` (a triple fault would end QEMU with status 0 and no report) |
| `stack_overflow` | A kernel thread recurses until its stack is used up | Exit code 1, `Double fault` with CR2 in a kernel stack guard page, `kernel stack overflow`, RSP below the thread's stack, backtrace frames in `recurseForever` |
| `use_after_free` | Writes to a heap block after freeing it, then allocates again | Exit code 1, a panic naming the address, the byte written and its offset, a backtrace through `writeAfterFree` |
| `relro` | Writes to the heap's table of function pointers, which the bootloader relocated | Exit code 1, `Page fault` with error 0x3 and CR2 in the kernel image, frame `#0` in `writeRelocatedTable` (relocated tables are read-only once the kernel runs) |
| `lock_order` | Takes two spinlocks against the lock order | Exit code 1, a panic naming both locks' ranks, a backtrace through `takeLocksOutOfOrder` (the order is enforced on one CPU too, see [locking](locking.md#checks-in-the-code)) |
| `sleep_with_lock` | Sleeps while holding a spinlock | Exit code 1, a panic saying a spinlock was held when the thread blocked, a backtrace through `sleepHoldingSpinlock` |
| `persist` | Two boots on one copy of the disk. The first writes blocks made from a random token and flushes, writes through the page cache (synced and not), and runs a ring-3 program and a .NET program that save on the myfs volume, with every block write and flush recorded (`tests/kernel/myfs_persist.zig`); then the boot ends without an unmount, as a power cut would | The second boot reads the token and the synced data back and the programs find what they were promised; `fsck-myfs` is clean after each boot; and `tools/crash-replay` replays the first boot's writes at every point a crash could cut them, each state checked whole and for the programs' promises ([persistence](persistence.md)) |
| `image` | Two boots on one copy of the disk, with its myfs partition as the system's state laid over its EROFS partition at `/` (`fs/overlay.zig`), named as a command line names them (`LABEL=three`, `LABEL=four`; `tests/kernel/image_cases.zig`): the image's files are there and none of the initrd's; files of the image are copied up: one of 300 KiB written in its middle (a node open on it from before reads what was written, a mapping's node the image's, and the rest of the copy is the image's), one emptied as `O_TRUNC` empties it, one linked to and truncated by its new name, one given a mode and an owner (its data and times the image's), one given times and renamed into a directory only the image has, and times set on a directory and a link of the image; `/home`, `/root` and `/var` are made on the state, and in `/etc` a file is made, one of the image's replaced by a rename and one removed and made again; a link of the image is given an owner (copied up); a file is made in a directory only the image has (`/usr/lib/myos`), which is copied up with the image's mode, owner and times; a directory of the image is emptied, removed and made again empty, a directory of it refused a rename (`EXDEV`) and one given a mode; another program is put at `/usr/sbin/init`; the image's program runs and reads a file the state holds; the second boot finds all of it as the first left it (the copies whole), still runs the program at `/usr/lib/myos/init` (what the kernel starts, which the other one does not hide), and a digest of the image's partition read raw is the same in both boots | Exit code 1 from both boots, `MYOS_IMAGE_FIRST 0` and `MYOS_IMAGE_SECOND 0`, and `fsck-myfs` clean on the disk they leave |
| `shell` | The system as a user boots it, with two CPUs: the test disk's myfs partition laid over the whole tree as its state, `init` starts the shell, and the script types `tests/shell/session.txt` over the serial line, each line when the shell's prompt is there (it reads the serial log; a `#wait N` line in the session pauses, for a program to be running before it is sent a key): commands, pipelines mixing the Zig and C programs, redirection, `;`, `&&`, `||`, quotes and variables, errors, backspace, Ctrl+U, Ctrl+C on a running program, a shell that ends and is started again with the variables the first put in `/etc/environment` and `/root/.profile` (a wrong line in each said and passed over), Ctrl+D; then the machine booted again with the disk the first boot left, and a second session (`tests/shell/session-reboot.txt`) that finds the variables there | Exit code 1 in both boots (`init --restarts 1` ends after the second shell, with its status 0), and the output of every command in the logs |
| `seed` | The first boot of a machine with Debian's first tree beside the image and an empty state volume ([development](development.md#the-seed-debians-first-tree)), with two CPUs and 1 GiB of memory (the seed is in it until it is unpacked): the image with the seed (`zig-out/test/os-seed.iso`, whose command line has `userland=debian -- seed`, which the test kernel uses as the kernel does) and a disk of its own of 1 GiB with one empty myfs partition `state`; the userland tree `/var/lib/myos/userlands/debian` is made on it and laid over the whole tree, with the volume's `/root` and `/home` mounted over the tree's; `init` is given `seed` and runs it, which unpacks the archive into the tree before the shell and gives its memory back, and the script types `tests/shell/session-seed.txt` in Debian's shell (`dash`, a login shell, prompt `# `; the prompt is waited for up to 300 s here, `MYOS_PROMPT_TIMEOUT`, as the first one comes when the seed is unpacked): `readlink /bin/sh`, `dpkg --version`, `dash -c`, bash's `cat <(echo ...)` (a pipe opened through `/dev/fd/<n>`) and a bash whose working directory's parent is renamed under it (`pwd -P`, a listing of `/proc/self/cwd/`), `stat` of a setuid program, the marker, `/proc/mounts`, a file put in `/root`. Then the machine booted again with that disk and without the command line's words (`seed_plain`, `tests/shell/session-seed-plain.txt`): MyOS's own prompt over the image, the tree seen at its place on the volume, the file in `/root` there too; at its end the kernel makes the volume's link `/var/lib/myos/userland` -> `userlands/debian`. Then a third time with `-- seed` alone (`seed_linked`, `tests/shell/session-seed-reboot.txt`): the linked tree laid over the root. Skipped, saying so, where there is no seed (`MYOS_SEED_REQUIRED=1` makes that a failure) | Exit code 1 in all three boots; the userland laid over the root said by the kernel in the first and third, the volume's root in the second; the unpacking said and summed up in the first, no `seed` at all in the second (the seed's memory still held, `held=1`), `nothing to do` in the third, the seed's memory given back in the first and third (`held=0`); the commands' output (`dash`, dpkg's version line, `dash-runs 42`, the line `<(...)` gave and the directory's new path, `-rwsr-xr-x root root`, the two mounts; in the second no `dpkg` at the root, `debian` in the userlands, dpkg and the marker in the tree; the file of `/root` in the second and third); the deepest kernel stack under the suites' warning level in each boot, and `fsck-myfs` clean on the disk they leave |
| `userland` | `userland install debian` at MyOS's own prompt, and `userland remove debian` there and under Debian ([development](development.md#debian-from-the-prompt), [the removal](development.md#debian-taken-away-again)), against a copy of an archive the host serves (`net-peer --serve` answers `/pool/<name>` with a 302 to `/file/<name>`, as Debian's snapshot archive does), in six boots with two CPUs (seven with KVM; with the archive one more). The first two as `shell` boots (the test disk's state partition over the root, 512 MiB) with an address from QEMU's DHCP server first: the script makes three tiny packages with the host's `ar`, `tar`, `xz`, `zstd` and `gzip` (one for each compression, each with a file below `/usr` and one below `/bin`) and two lists for them; the session (`tests/shell/session-userland.txt`, the server's port put in) has `userland` fetch each list itself (`--list` with an address, and `--sha256` with the SHA-256 the host computes of it): first one without its SHA-256 (refused before it is fetched, exit 2), the right one with another's SHA-256 (refused with both said, exit 1, no tree begun), one the host does not have, then the list whose last checksum is wrong, then the right one, twice; then, with a file put in `/root`, `userland remove debian` three times (the question answered with `n`, then with `y`, the keys typed one at a time as the question is no prompt of the shell's; then `--yes`), and the install once more; a second boot (the test kernel's `userland_cut`, `tests/shell/session-userland-reboot.txt`) on the disk it left, where the test kernel renames the tree to `debian.removing` before `init` starts, as a removal leaves it that the power cut off before it deleted anything. The others with the seed's packages, which hold Debian's own `dpkg`: the seed has no `.deb` (it is an installed tree), so `tools/seed-debs` makes each of its 69 packages into one again from the tree and `dpkg`'s database in it (the package's files as the seed has them, its control fields, Debian's own maintainer scripts; 27.7 MiB), and nothing of it leaves the machine. On an empty state volume of 1 GiB, as `seed`'s, with 1 GiB of memory and the image without a seed (the test kernel's `userland_install`), on the host's CPU with KVM where `/dev/kvm` can be used (`MYOS_USERLAND_CPU=max` asks for the emulator; `MYOS_USERLAND_TIMEOUT` is a boot's limit in seconds, 600; each boot's lines of the server's log are kept beside its serial log, `zig-out/test/<boot>/served.log`, with a line too for a connection that brought no request or whose answer could not be sent): the third session (`tests/shell/session-userland-dpkg.txt`) starts the install and cuts it off with Ctrl+C a second into the run of `dpkg` that unpacks every package (waited for by what the command says: `#until` in a session), starts it again and cuts that off a second into the run that configures them (a hook of dpkg's holding each run starts a process in a session of its own first, `setsid sleep 601`), with `ps` and `/proc/mounts` at the prompt after each; then starts it once with a hook of dpkg's that fails (a word said, status 1); then starts it in the background with what it says in a file, a second one and a removal beside it, brings the first to the foreground (`fg`), stops it with Ctrl+Z while dpkg is held, with `ps` while it is stopped, and brings it to the foreground again until it is done, and runs it once more (it also puts a file in `/root` and one in MyOS's own `/etc` first); a boot between it and the fourth (`userland_alone`, `tests/shell/session-userland-alone.txt`) has `userland=none` on its command line, as the installed disk's "MyOS alone" entry has it, lists the link and the tree and asks for the removal, answered with `n`; the fourth boot (`userland_installed`, `tests/shell/session-userland-debian.txt`) has nothing on its command line but the volume; where there is an archive of Debian's own packages ([development](development.md#the-archive-debians-own-packages-for-cis-apt): `zig-out/archive/archive.tar`, unpacked beside the others and served below `/file/debian`, its later snapshot below `/file/debian-later`, with a second copy of its `InRelease` in which one letter is another, below `/file/debian-changed`), the session has the lines of `tests/shell/session-userland-apt.txt` in it, with `apt` against that archive and no word that it is to be trusted, then Debian's `su` and `sudo` (alice let by a line in `/etc/sudoers.d`, bob by none; alice's password typed a key at a time on a pseudo-terminal `script` makes, and given on `sudo -S`'s input) and D-Bus's own `test-dbus-daemon` and `test-uid-permissions` from `dbus-tests`, then `sshd` from `openssh-server` started on a port of its own and asked for its key by `ssh-keyscan`, a `git` repository made, committed to, cloned and pulled back, and `libc6` and `libc-bin` upgraded from trixie at the archive's later snapshot under a `sleep` that runs and installed again, and GLib's watch of a child (`tests/fixtures/src/glib-child-watch.c`), and Debian's own `dpkg --root` from outside a tree ([development](development.md#dpkg---root-into-a-tree-of-its-own)): the seed's 69 packages and `vim-common` with `vim-tiny` from the archive, as `debootstrap` installs them, into an empty tree on the volume, removed and purged (with `MYOS_USERLAND_ROOT=all`, `tests/shell/session-userland-root-more.txt`, also into one on a `tmpfs` mounted for it, then `vim-tiny` again into the first through a bind of it, each removed and purged: the two took a minute and a half of CI's ReleaseSafe "others" under the emulator, so CI has the volume's alone), and where the host has `openssl` (an `openssl s_server` beside `net-peer`, on a port of its choosing, with a certificate made for the run) those of `session-userland-tls.txt`; and it ends (with the archive, the boot after it does: `tests/shell/session-userland-restart.txt`, which first finds all of that there after the restart and removes `git` with `apt`) with a file written to `/root` and one to Debian's `/etc`, and `userland remove debian` answered with `n`, then with `--yes` twice; the fifth (`userland_install` again, `tests/shell/session-userland-removed.txt`) is the boot that removal is done in, and installs anew: with KVM all of Debian again from the seed's packages, followed by a sixth boot into it (`tests/shell/session-userland-again.txt`), under the emulator the three tiny packages (`MYOS_USERLAND_AGAIN=full` or `=tiny` asks for either). Skipped, saying so, where the host lacks one of those tools; without an archive what `apt` does with Debian's own packages is left out, saying so (a failure with `MYOS_SEED_REQUIRED=1` once one is pinned in `tools/archive/archive.sha256`; none is while that says `none`; `MYOS_USERLAND_APT=0` leaves it out on purpose, saying so, and is no failure: CI runs it in one job), and without `openssl` the fetch over TLS; without a seed the boots after the second are left out, saying so (a failure with `MYOS_SEED_REQUIRED=1`), under UEFI they are left out too, and so in a Debug build without KVM, where CI's job took 25 minutes over them (CI's Debug run has them with KVM, and its release runs under the emulator; the firmware has no part in them; the six boots take 1 min 30 s here with KVM in Debug, and the five just under 2 min under the emulator in a release build, 5 s of it the fifth; with the archive the fourth boot is 38 s with KVM and 2 min 35 s under the emulator in ReleaseSafe where it was 20 s, and the scenario 4 min 34 s there, 2 min 17 s more, 2026-12-09; with the 91 packages of 2026-12-13 the fourth boot is 50 s with KVM in Debug and the boot after it 4 s) | Exit code 1 in every boot; the list the host does not have: its 404 said, exit 1; the wrong list: two packages fetched, the third refused with both checksums said, exit 1, nothing unpacked (no `usr` in the tree), the two kept in the cache; the right one: only the third fetched, two from the cache, three unpacked, each package's file there and the one below `/bin` through the merged-`/usr` link, `dpkg`'s files and `etc/fstab` (`debootstrap`'s line, by its counts), then the step that needs `dpkg` failing as it must (the tree has none): exit 1, what was done kept, no link; the third run: nothing fetched, the tree not unpacked again, exit 1; the removal saying what it deletes and what stays, and asking: with `n` nothing done, exit 1, the tree whole; with `y` the tree deleted (its files and directories counted), more room free on the volume than before, exit 0, neither `debian` nor `debian.removing` there, the file in `/root` as it was; with `--yes` after that nothing to remove, exit 0; the install after it a new tree (all three fetched, none from a cache, unpacked a second time); the packages' redirects and files in the server's log, once for each fetch; in the second boot the removal finished by `init` before the shell (said as one begun before, the same counts deleted as in the first boot, so the tree was whole after the restart), neither name there, the file in `/root` there, and `fsck-myfs` clean on the disk. The third boot: both cut runs ended with status 130, each saying it was cut off and had ended what it started; the run whose hook fails: `dpkg`'s status said, the log `/var/lib/myos/userlands/debian/var/log/bootstrap.log` named with its last lines, the hook's word among them, exit 1; in every `ps` (after each cut and at the end) no `dpkg`, nothing `dpkg` started (the process in a session of its own neither) and no `userland`; after Ctrl+Z the shell says the job stopped, and `ps` has `userland` and `dpkg` stopped (`T`) and nothing of the install running, though the file the hook waits for was made; and `dpkg` never told of a script that was interrupted (the Ctrl+C did not reach it); nothing mounted in the tree, no `policy-rc.d` and no `start-stop-daemon.REAL` after the cut in the configure run, no link; the install and the removal beside the one in the background both refused with status 1 (another works in the tree), nothing deleted; that one with all 69 from the cache, nothing unpacked again, `dpkg`'s runs in `debootstrap`'s order, every package set up (a line of `userland`'s for each, none of `dpkg`'s own lines on the terminal, and where they are), the sources written, the link made, the packages taken out of the cache by `apt-get clean`, exit 0, MyOS's root still (no `dpkg` at `/usr/bin`), no `policy-rc.d` and nothing mounted left in the tree; the run after it with nothing to do. The boot with `userland=none`: the kernel says no userland is laid and the volume's root is over the tree, though the link names the tree and it is not marked; the link and the tree's `dpkg` there, none at `/usr/bin`; the removal says it deletes the tree and the link and asks, `n`, exit 1. The fourth: the kernel says the userland is laid over the whole tree, the shell is `dash`, `dpkg --audit` clean, apt's cache empty but for its lock and an empty `partial/`, the tree's `/var/log/bootstrap.log` with every package set up, the failing hook's word once and no script interrupted, 69 of 69 packages `ii`, the sources' line, the real `start-stop-daemon` back, the tiny `alpha` fetched with apt's `apt-helper download-file` and installed by `apt-get install` from the file, its program run, the machine's name found in `/etc/hosts`, the tests' self-contained .NET program (`/fixtures/dotnet-hello-app/hello`, as `dotnet publish -r linux-x64 --self-contained` leaves it, in the image, which Debian's tree does not hide) run under Debian's own C library: it says its two arguments and the variable it was given and ends with status 2, and `dpkg -S` says the dynamic loader it starts with is `libc6`'s (where the fixture was built), and `apt` fetching from the host through its own http method (an archive of two tiny packages the script makes, with its `Packages` and a `Release` that has its checksum: `apt-get update`, `delta` 1.0 installed by name with `epsilon` it depends on, whose script makes an alternative, the upgrade to 2.0, the removal, `autoremove --purge` taking `epsilon` and its configuration file, and the host having served each file); with the archive: `apt-get update` from the one whose `InRelease` was changed fails with status 100 saying it is not signed (the signature does not fit), and its index is never asked for; from Debian's own it ends well, the index fetched by its checksum, `curl`'s candidate the archive's; `apt-get install --no-install-recommends curl ca-certificates man-db python3-minimal openssh-client vim-tiny sudo dbus-daemon dbus-tests libglib2.0-0t64 openssh-server git libdrm-tests` (the names of `tools/archive/names.txt`) ends well (where it does not, what apt's http method said of the first fetches that failed is printed, `Debug::pkgAcquire::Worker`: apt never tries again an address whose connection failed once in a run, so its errors after the first say only "Unable to connect"; and the boot's network as QEMU's card saw it is kept, `zig-out/test/userland_debian/net.pcap`, thrown away when the boot's checks pass; `MYOS_USERLAND_PCAP_MAXLEN=<bytes>` keeps only the first bytes of each frame, QEMU's `maxlen`, and CI keeps 54, the headers without the payload), and the host served each of the 93 packages once and was asked for no other, so `tools/archive/packages.list` is what `apt` itself chose; 163 packages `ii` (the 69, `alpha` and the 93); Debian's `curl` (8.14.1) fetches from the host over HTTP, `python3` computes, `ssh -V` answers, `vi` changes a file, `man --version` answers, the certificate bundle has more than ten certificates, `dpkg --audit` clean; `sudo` set-user-ID root, `visudo -c` clean, alice user 0 (effective, real, group) through `sudo` on the pseudo-terminal after its prompt and with `-S`, refused with a wrong password, bob refused as not in the sudoers file; every case of `test-dbus-daemon` (`/creds` and `/processid` among them) and of `test-uid-permissions` passing or skipped by the test, none failing; GLib's watch of a child (`/fixtures/glib-child-watch`, GLib loaded from the install) through a pidfd, with no `SIGCHLD` handler, reporting the child's status 7; `openssh-server`, `systemd` and `dbus` installed, the user `sshd` there and `sshd -G` naming three host keys, which `ssh-keygen -A` makes (the package's own script makes none under MyOS yet, PROG-45), `sshd -t` clean, `sshd` started and `ssh-keyscan` given the host's own key, then ended; `git`'s package with at least 500 files, the commits, the clone and the pull, the log `second first`, `git fsck` clean; the later snapshot's `InRelease` checked as the first's and its index fetched by its checksum, its two packages each fetched once, `libc6` from the seed's version to the newer one and `libc-bin` with it, the `sleep` alive after the upgrade and after the reinstall, `python3` running on it, `dpkg --audit` clean; `dpkg --root`: the 71 packages fetched, in each tree `dpkg --audit` clean with 71 `ii`, the tree's own `vi` alternative, `ld.so.cache` and `passwd` made there by the scripts, `/dev/null` a device node, `vi --version` run in it by `chroot` and a shell there seeing nothing of outside, `vim-tiny` removed (its configuration kept, the alternative gone) and both purged, and with `MYOS_USERLAND_ROOT=all` Debian's own `vi` as it was, `tar` writing an archive of what the bind shows, both unmounted; over TLS: `curl` refuses the host while nothing vouches for its certificate (status 60), the certificate is fetched and added by `update-ca-certificates` (`1 added`), and the same fetch then ends with 200, verified; `userland` refusing with exit 1 (Debian is the userland already); the removal asked for under Debian: with `n` exit 1 and no mark, with `--yes` the mark `/var/lib/myos/userland.remove` written and exit 0, once more marked already, `dpkg --audit` clean after it (with the archive in the boot after it, which also has: the userland laid over the tree, `dpkg --audit` clean, 163 packages `ii`, `libc6` at the newer version, `curl`, `python3`, `sshd -t` and the repository's log as before the restart; `git` removed, `/usr/bin/git` gone and its configuration files kept, 162 `ii`, `dpkg --audit` clean). The fifth: the kernel says the userland is marked to be removed and lays the volume's root over the image, `userland` says it removes the marked tree and how much it deleted, before the first prompt; no link, neither `debian` nor `debian.removing`, no `dpkg`, no `/etc/apt` and not the file written to Debian's `/etc`; the two files in `/root` and the one in MyOS's `/etc` there; the room: at least 64 MiB came back, and the volume has no more than 1 MiB less free than it had empty, before the first install (1,046,440 KiB then, 1,046,432 after the removal, 2026-12-09); a removal then with nothing to remove; the install anew: the three tiny packages fetched with none in a cache, unpacked, no `dpkg` to install them, exit 1, no link, or with KVM all 69 fetched, unpacked, installed by `dpkg` with each set up once, the link, exit 0, and in the sixth boot the userland laid over the tree, `dash`, `dpkg --audit` clean, apt's cache empty, 69 of 69 `ii`, no mark, the file in `/root`; the deepest kernel stack under the suites' warning level in each of those boots (10.3 and 11.2 KiB of the 12 in Debug in the third and fourth, 2026-12-09), and `fsck-myfs` clean on the volume |
| `modetest` | libdrm's own programs, unmodified, on the display: one boot of the image with the seed (`zig-out/test/os-seed.iso`, the test kernel's `modetest`, which is `seed`'s with the network and the test kernel's call about the screen) on an empty state volume of its own of 1 GiB, with two CPUs and 1 GiB of memory, on the host's CPU with KVM where `/dev/kvm` can be used (`MYOS_USERLAND_CPU=max` asks for the emulator; the boot is some 10 s here with KVM in Debug and 28 s under the emulator, 2026-12-14), and QMP's socket. The seed is unpacked, then `tests/shell/session-modetest.txt` (the server's port put in) has Debian's `apt` install `libdrm-tests` and `udev` from the archive the host serves as `userland`'s (`net-peer --serve`, checked by Debian's own signed index), and runs `drmdevice`; `udevadm info --no-pager /dev/dri/card0` (udev's own look at the card: systemd walks its path in `/sys` with each part opened by `O_PATH` and no link followed; without `--no-pager` it starts a pager with `PR_SET_PDEATHSIG`, PROG-38); `modetest -M simpledrm` (the device's objects and properties); `modetest -M simpledrm -s 35@33:<mode>` (the mode by the name the connector's `modes` in `/sys` gives), held until Enter while the host takes QEMU's picture of the screen (`#screendump smpte` in the session: QMP's `screendump`, a PPM); the same with `-v` (page flips) and a picture while it flips; then the same again in the background, a picture of it, and a panic forced through the test kernel's call about the screen (`perl -e 'syscall(0x4D5A20, 7, 0, 0)'`), which holds QEMU after the report (`MYOS_HALT_HELD`) until the host has its last picture and sends a key. The pictures are held to libdrm's own patterns by `tools/screen-check`, which makes them for the picture's size from libdrm's rules (`fill_smpte_rgb32` and the plain one `-v` flips to, `util/pattern.c`; nothing in them depends on a time or a seed): no image is kept as a reference. Skipped, saying so, without a seed or an archive (`MYOS_SEED_REQUIRED=1`: a failure, as `userland`'s), under UEFI, or with `MYOS_USERLAND_APT=0` (CI runs it in the ReleaseSafe build's `others`, as `userland`'s `apt`) | Exit code 3 (the panic); the seed unpacked; `apt-get update` and the install ending well; `drmdevice` listing one device with `/dev/dri/card0`, bus type 2 (platform) and the name `simple-framebuffer`, and getting it again by its node; `udevadm` showing the card at `/devices/platform/simple-framebuffer.0/drm/card0` with `DEVNAME=/dev/dri/card0` and `SUBSYSTEM=drm`, and status 0; `modetest` naming the driver, the encoder 34, the connector 35 `Unknown-1` connected with 338x211 mm and its one mode (1280x800, 60 Hz, as simpledrm makes it from the screen), the CRTC and the plane listed; "setting mode ... on connectors 35, crtc 33" and status 0, page flips (`freq:`) and status 0; the panic's line; every pixel of the first and the third picture the SMPTE pattern's, every pixel of the second the SMPTE pattern's or the plain one's; in the last every 8x16 cell of the console either the SMPTE pattern's untouched or the console's two colours (none other), at least ten rows of text read off it with the console's font (`src/assets/font.psf`), each a line of the serial log after the panic began (the report scrolls: its last lines are what stays) |
| `apt` | Debian's own `dpkg` and `apt` at work on the seed's tree, with the network outside. Run only when named (`scripts/test-qemu.sh apt`, with a seed as for `seed`): it fetches from `snapshot.debian.org` and `deb.debian.org`, so it is not among the scenarios a run without arguments boots, and CI does not run it. Three boots on one state volume of 1 GiB, with two CPUs and 1 GiB of memory, on the host's CPU with KVM where `/dev/kvm` can be used (without it the work takes many times longer; `MYOS_APT_TIMEOUT` is a boot's limit in seconds, 1800, and `MYOS_PROMPT_TIMEOUT` how long a command may take, 900 here). The first unpacks the seed (`seed`, `tests/shell/session-apt-seed.txt`). The second is the test kernel's `apt`: as `seed`, with the network configured by DHCP before `init` (`MYOS_APT_NET`), and with what programs asked for and did not get said on the serial line when the host asks (`-fw_cfg name=opt/myos/trace,string=unknown`, `errors` or `unknown+errors` through `MYOS_QEMU_EXTRA`: how to find what a new program still needs). Its session (`tests/shell/session-apt.txt`): `dpkg --configure -a`, `dpkg --audit`, `apt-get update`, `apt-cache policy`, `apt-get install` of `less`, `tree`, `curl` and `adduser` (with what they need, some thirty packages, `ca-certificates`' scripts among them), each run (a pipeline into `less`, `tree`, `curl` over HTTP and over TLS, `addgroup`), `apt-get install` of `openssh-server` and `git` (a package with a service, which brings `systemd` and `dbus`, and one with many files), `apt-get install --reinstall libc6`, `dpkg -r tree`, `dpkg --audit`. The third (`tests/shell/session-apt-reboot.txt`) finds it all after a restart | Exit code 1 in all three boots; an address from DHCP; every step's exit status 0 as the shell printed it (`configure=0`, `update=0`, `install=0`, ...), the programs' output, HTTP status 200 twice, the group made, `tree` gone after its removal; in the third boot `less` installed and running, the group there, `dpkg --audit` clean; the deepest kernel stack under the suites' warning level in each boot (11.1 KiB of the 12 in Debug, 2026-12-09), and `fsck-myfs` clean on the disk they leave |
| `debian` | Debian installed from MyOS's prompt as a person does it, from Debian's own archive. Run only when named (`scripts/test-qemu.sh debian`): it fetches from `snapshot.debian.org`, so it is not among the scenarios a run without arguments boots, and CI does not run it. Two boots of the image without a seed on one empty state volume of 1 GiB, with two CPUs and 1 GiB of memory, the network configured by DHCP before `init`, on the host's CPU with KVM where `/dev/kvm` can be used (`MYOS_DEBIAN_TIMEOUT` is a boot's limit in seconds, 3600, and a command may take `MYOS_PROMPT_TIMEOUT`, 1800 here). The first (the test kernel's `userland_install`, `tests/shell/session-debian-install.txt`) types `userland install debian` with nothing else: the image's list, the archive found by DNS; then the same again. The second (`userland_installed`, `tests/shell/session-debian.txt`) has nothing on its command line but the volume: `dpkg --audit`, the packages counted, a name looked up (`getent hosts`), `apt-get update`, `apt-get install less`, a pipeline into it, `userland install debian` once more | Exit code 1 in both boots; an address from DHCP; the first: 69 packages fetched from the snapshot, unpacked, `dpkg`'s runs in `debootstrap`'s order with each package set up once and no program in the tree failing, the sources naming the snapshot with Debian's current archive as a comment, the link made, exit 0, no `dpkg` at MyOS's `/usr/bin`, nothing mounted left in the tree, and the second run with nothing to do; the second: the userland laid over the whole tree said by the kernel, `dash`, `audit=0`, 69 of 69 `ii`, `dns=0`, `update=0`, `install=0`, the line through the pager, `userland` refusing with exit 1, no `policy-rc.d`; the deepest kernel stack under the suites' warning level in both (10.2 and 10.7 KiB of the 12 in Debug, 2026-12-09), and `fsck-myfs` clean on the volume |
| `install` | MyOS installed onto a disk, in three boots of 1 GiB and two CPUs, each with the test kernel's `system` scenario (the command line applied as the normal kernel does, then `init` and the typed session). First the ISO in the form a release has (`zig-out/test/os-install.iso`, made as the release's one ISO is: its root the image in memory, `root=boot-image`, and nothing else on its command line), with an empty 4 GiB disk and a second NVMe controller with a 64 MiB disk of marked bytes. `tests/shell/session-install.txt` asks for Debian (`userland install debian`, refused: nothing would be kept), lists the disks, gives a disk that is not there and a confirmation not typed (nothing written), then runs `myos-install --disk nvme0n1 --yes-erase`. Then that disk alone, without the ISO, under SeaBIOS: `session-installed.txt` writes `/root/mark` and runs the installer again, which must refuse the disk it runs from. Then the same disk under UEFI where OVMF's firmware is found: `session-installed-uefi.txt` reads the mark back | Exit code 1 in every boot; in the first the command line whole, the image in memory as root, `init` saying that MyOS runs from memory, `userland` refusing with status 1, the second controller left unused with a warning, the disk listed with its size and model, the refusals, the layout with the partitions' names, the read-back said and status 0, and after it the EFI system partition and then Limine for the BIOS written (what makes the disk start comes last). In the second and third `root=PARTUUID=<guid> state=PARTUUID=<guid>` used (`root=1 state=1`), the state laid over the tree, no word of running from memory, the motd, the mark (in the third, the one the second wrote) and in the second the installer's refusal (`in use by the running system`, status 3). On the host: `sfdisk --verify` on the disk, `fsck.fat` on the EFI system partition and `fsck-myfs` on the state where the host has them, and the second disk's SHA-256 as before. Without OVMF the UEFI boot is left out, saying so; with `MYOS_UEFI=1` the first boot is under UEFI too |
| `reboot` | The reboot command asks the kernel to restart, after every filesystem is synced and unmounted and the network's lease given back | QEMU ends itself on the reset request (it runs with `-no-reboot`, so a reset becomes a shutdown): status 0, after the kernel's `ending the machine` line |
| `poweroff` | The poweroff command ends the machine through ACPI's S5, after the same sequence | QEMU ends itself on the power-off: status 0, after the kernel's `ending the machine` line |
| `halt` | The HALT command stops the CPU after the same sequence (the scenario reaches it as the reboot command's syscall does; HALT has no command of its own) | Exit code 1 (`MYOS_HALT`, as the panic scenarios end), after the kernel's `ending the machine` line |
| `text_alias` | Writes to kernel code through the direct map of physical memory | Exit code 1, `Page fault` with error 0x3 and CR2 in the direct map, frame `#0` in `writeTextThroughDirectMap` (kernel code is read-only under every address) |

The suites have a network card on QEMU's user networking, and a peer on
the host (`tools/net-peer`, started by the script for each suite boot;
built by `zig build`): an echo server the kernel connects to, whose port it is
told through fw_cfg, and a caller that connects to a host port QEMU
forwards to the guest's port 8080. On the kernel's word it also floods
the guest with datagrams ("flood N SIZE" to its UDP echo port), sends a
stream ("source"), and takes the card's link down and up again
("link-cycle MS") through QEMU's monitor, which listens for it (QMP) on
a port the peer chose. The script checks what the peer saw
(`zig-out/test/<scenario>/peer.log`) as well as what the kernel reports.

Every boot has an NVMe disk: a copy of `zig-out/disk/nvme-test.img`
(96 MiB, sparse), which `zig build` makes with the tools: a GPT of four
partitions whose first and last blocks are marked (`tools/mkgpt`), the
second made a FAT32 volume (`tools/mkfat`, from `tests/fixtures/fat`),
the third an EROFS volume (`tools/mkerofs`, from `tests/fixtures/erofs`,
a program and generated files, some compressed with LZ4 under
`data/z`) and the fourth a myfs volume (`tools/mkfs-myfs`, from
`tests/fixtures/myfs`). The suites use it as the block device `nvme0n1`,
as its partitions `nvme0n1p1` to `nvme0n1p4`, which the kernel found at
boot, and through the filesystems on them; the comment above `make_gpt`
in `build.zig` says which blocks are where.

QEMU's controller does not fail commands or lose completions when asked,
so the test kernel's NVMe driver can be told to (`nvme.injectFault`): to
change the status of the next completions of reads and writes at a given
block, or to take them off the queue and forget them; to hold back the
doorbell of I/O commands (`hold_doorbell`), so they never start; to reset
the controller now (`resetNow`); and to fail the reset after the
controller has stopped (`fail_reinit`). The cases that use them lower the
timeouts to 50 to 150 ms and check the driver's counters (`retries`,
`aborts`, `resets`, `failures`) besides the data.

The scenarios boot through QEMU's BIOS by default. `MYOS_UEFI=1` boots
them under UEFI instead: QEMU is given OVMF's firmware as two pflash
drives -- the code read-only, the VARS a fresh copy for every boot, as a
machine that never booted before -- and OVMF boots the ISO's El Torito
UEFI image (`boot/limine/limine-uefi-cd.bin`, which `scripts/build.sh`
puts there). The firmware images are found in the common places of them
(`/usr/share/OVMF` and the like) or named by `MYOS_OVMF_CODE` and
`MYOS_OVMF_VARS`. The serial log then holds the firmware's own lines and
the escape sequences it leaves on them, which the clean log's
normalization strips (the raw log keeps everything).

The scenarios that boot, do one thing and end (the panics and faults) are
booted at once, as many at a time as the host has CPUs: they measure no
time. The suites and the shell session are booted one at a time: their
cases time things, and a busy host would show in them.

After the scenarios the script compares where the kernel was loaded in each
boot (the test kernel prints `MYOS_KERNEL_SLIDE`): with KASLR the addresses
must not all be the same.

Run a subset with `scripts/test-qemu.sh tests panic` (after `zig build test-kernel`
and `zig build`), or all but some with `scripts/test-qemu.sh --except tests
tests_smp`. The script packages the test image first
(`scripts/build.sh --package-test`); `MYOS_TEST_PREBUILT=1` boots the one
packaged last instead, which is how CI boots one image in several jobs. A boot that takes longer than 300 s (or `MYOS_QEMU_TIMEOUT` seconds) is
ended as hung. A suite takes a few minutes under emulation (in CI's
ReleaseFast job, 2026-12-01: `tests` about 2½, `tests_smp` 2⅓) and about
a minute with KVM.

Run one case, or one many times in a boot, to chase a failure that comes
now and then: `MYOS_TEST_CASES="sockets: listen*40" scripts/test-qemu.sh
tests_kvm` runs only the cases whose name has `sockets: listen` in it, 40
times each (`PART` alone: once). The checks of a whole run's output are
left out then; a failing case still fails the scenario.

What has worked for failures seen once in CI and never on the development
machine (four emulated CPUs, a loaded runner):

- Run the case alone many times, and also with its neighbours in the
  suite (`MYOS_TEST_CASES="thread"`): some failures need what the case
  before left behind.
- Hold QEMU to one host CPU (`taskset -c 0`), with busy loops on that CPU
  beside it, to stop virtual CPUs the way a loaded runner does.
- Make the check print what it measured before guessing: most of these
  failures turned out to be a check that took two readings for one moment,
  or a race of a few microseconds that a stopped virtual CPU widens.
- Run the case in the first of its two runs too: a case that runs a
  program twice to compare memory often looks only at the second exit
  status, and the first one's failures go unseen.
- A failure that is explained but not reproduced says so in the commit,
  and the check stays loud enough to say more the next time.
- A case that takes more than 90 s is stopped by the test watchdog, and
  its report says where every CPU was, where every kernel thread and
  every sleeping thread of a program waits in the kernel, what each NVMe
  queue has in flight and who took its completions (its interrupt, or a
  waiter that looked after a second: many of the second kind mean
  interrupts or wake-ups came late), and TCP's table.

Seen once and not explained (2026-12-13, the four-CPU suite under UEFI
in CI): "I/O stress" stopped by the watchdog in its second run on the
FAT32 volume, a run that takes under a second. Nothing was deadlocked:
three CPUs ran ordinary code in `unlink` and `stat`, the eight workers
had made 170 to 205 calls each. More than 300 runs of the case, with
QEMU held to two loaded host CPUs, did not show it (TEST-17).
The report had no word on the disk's queues or the sleeping threads
then; it has now.

Found so (2026-12-01): the case "a thread woken after a third took the
CPU for a moment does not wait a slice", which failed its check 7 in
about half of CI's four-CPU suites, had two faults of its own and found
one of the scheduler's.

- The case's: it read CPU 1's thread and its slice apart, and a switch
  sets them one after the other, so it saw the spinner back with the
  slice of the thread that had just ended (check 5, 5 of 150 with QEMU
  held to two host CPUs, `taskset -c 0,1`); they are read together
  under the scheduler lock now (`thread.runningOn`). And it started only
  on catching the spinner with exactly one tick of its slice gone, which
  a seldom-run CPU 0 missed for seconds (check 3). A try in which CPU 1
  ticked while CPU 0 was to act is made again and counted in the log.
- The scheduler's, which made check 7 (a print of CPU 1's state just
  after the wake, from CI, gave it away: the spinner, no tick yet, no
  switch asked, one thread queued): the wake of the third woke the other
  sleeper too (`wakeAll`); it was queued behind the spinner the third had
  taken the CPU from, the switch that ended the third gave the CPU back
  to the spinner and cleared the request, and the real wake later found
  the sleeper ready already and asked nothing. It waited out the
  spinner's slice. A switch back to a thread that was only taken off the
  CPU for a moment, with others waiting, now keeps the request
  (`thread.switchToNext`).

Each scenario keeps its logs in `zig-out/test/<scenario>/serial.log` (raw) and
`serial-clean.log` (CR removed). When a check fails, the script prints the
serial log; CI uploads the logs of a failed job as the
`serial-logs-<mode>-<part>` artifact ([CI](#ci)).

In the test kernel, `root.halt()` and the panic handler exit QEMU with status
1 (host status 3) instead of hanging, so crashes end the run immediately.

### Tests and several CPUs

An in-kernel test runs with every CPU taking threads: the threads it
starts, and the programs, are spread over the machine, and the test itself
may be on a different CPU after every switch. So:

- What a test's threads share is atomic or under a lock; turning
  interrupts off protects nothing from another CPU.
- A thread that has finished its work is not gone yet. It still has to
  exit, its CPU has to leave its stack, and some CPU has to free it at its
  next switch. A test that compares memory before and after waits for that
  first: `helpers.quiesce()` (which `waitForDone` and `runProgram` include)
  returns when every thread the test case started has been freed.
- A thread or program that was just started may already be running, or
  finished, on another CPU. A test that needs an order of events arranges
  it (a program that waits for a key, a flag the threads wait for).

A few tests cannot work that way, and say so with `.alone = true` and the
reason in the case list of `tests/kernel/main.zig` (nine today): the runner
parks the other CPUs while they run (`thread.setParked`). Among what they
check: the exact interleaving of two threads, the order woken threads run in, one CPU's CR3
loads, switches and halts, the state of the other CPUs while parked, and
what happens when every page allocation in the machine fails.

Some tests exist for several CPUs in particular:

- programs on every CPU at once (extended state, long syscalls, a crash,
  fresh memory), ending with memory as it was;
- the kernel's shared parts from every CPU at once: page allocator, heap,
  kernel stacks, a spinlock, a mutex, a wait queue with timeouts;
- a kernel page read on every CPU, then unmapped and replaced: no CPU may
  see the old page;
- one address space changed by four threads at once (`/test/vmrace`);
- eight processes doing file I/O on `/tmp`, myfs and FAT32 at once, and
  over TCP (`/test/iostress`);
- the scheduler's rules between CPUs (a woken thread preempting a busy
  CPU, CPU 0 told of a new first timer).

With one CPU everything runs the same way, without the parallelism.

Tests that pass under the emulator can fail on a real CPU, and the other
way round: the emulator runs one instruction at a time per CPU and lets
some things stand that hardware does not (a reserved bit written as 0
reads back as 0). Run `scripts/test-qemu.sh tests_kvm` when you change
anything that several CPUs share.

Under KVM the clock is the TSC where KVM says it keeps the virtual CPUs'
TSCs in step, which a host with a TSC it trusts does, and kvmclock where
it does not (`src/kernel/clock.zig`). `tests_kvm` checks kvmclock either
way (the case "clocks: kvmclock under KVM ..."); to run everything with
kvmclock as the clock, as on a host without that word (CI's nested
runners may be one), hide it:
`MYOS_QEMU_EXTRA="-cpu host,+invtsc,kvmclock-stable-bit=off" scripts/test-qemu.sh tests_kvm`
(the later `-cpu` wins). The boot log says which clock it is.

### Poisoned memory, and what it costs under the emulator

The test kernel (and every Debug build, `-Dpoison`) fills freed heap
memory with `0xDD` and checks it when it is handed out again, so a
write after a free panics and names the byte. A block up to two pages
(`heap.POISON_ALL_MAX`, 8 KiB, the largest Linux's slab caches serve)
is filled and checked all through. A larger one is filled for 256 bytes
at each end (`POISON_EDGE`), and its interior is raw: not checked when
it is handed out again, as Linux does not poison its large blocks
either. A free chunk keeps where its raw bytes are, as one range
(`src/kernel/heap_free.zig`), and what is cut from it is checked
everywhere outside that range: a small block freed beside a large one
and merged into its chunk is still checked all through. Two raw ranges
go into one chunk only where nothing but the poisoned ends of two large
blocks lies between them; with more between, the two chunks stay side
by side, unmerged, until one of them is cut. What is left of a chunk a
block was cut from is not filled again: it is poison already, or raw. A
free and an allocation therefore cost at most a fixed amount whatever
the size ("poisoning a large heap block costs a bounded amount" counts
the bytes on its own CPU, `heap.poisonBytesHere`, and has the checks
find a byte written after a free, `heap.writeAfterFreeFound`). Small
blocks lose nothing (`tests/host/heap_free_test.zig`).

Before, freed 64 KiB blocks were filled whole, and the rest of every
split chunk was filled again, up to most of the heap. That made
"TCP TIME-WAIT ..." (1100 connections, 4 buffers of 64 KiB each)
fill 723 MiB and read 275 MiB a round. Under TCG that ran at the
speed of one loop: `memset`'s. QEMU does not chain a translation block
that crosses a page, so a build where `memset`'s inner loop straddled a
4 KiB boundary ran it through QEMU's dispatcher on every 32 bytes.
That was 4 times slower alone, and on a shared CPU in CI more than 90 s,
which the watchdog took for a hang (2026-12-09, a4436f9). Which build
straddles is chance: where the linker puts the loop. A case should not
spend its time in one loop the emulator may run slowly. Times of that
case, ReleaseSafe under TCG with QEMU 11.1.3, the loop placed both ways
(a padding function before it):

| | loop not straddling | loop straddling | straddling, 6 QEMUs on 2 cores |
|---|---|---|---|
| before | 560 ms | 2 090 ms | 23 100–24 100 ms |
| after | 50 ms | 58 ms | 74–247 ms |

Part of the change is in TCP, not the heap: a connection's buffers are
taken with `rawAlloc`/`rawFree`. `Allocator.alloc` and `free` fill a
block with `undefined`'s `0xAA` in a safe build, which was 256 KiB
more per connection. The release kernel does not poison, so its speed
is not changed by the heap part.

### Adding a scenario

1. Add a `noinline fn scenarioX() void` to `tests/kernel/main.zig` and dispatch
   to it in `run`.
2. Add a `X)` case to `run_scenario` in `scripts/test-qemu.sh` with its expected exit
   status (`expect_status`) and output (`expect_line`), and add it to the
   default list (`all_scenarios`). CI boots it in each mode's `others` job,
   which runs all but the long suites. A long suite that is to have a job
   of its own goes into the `qemu` job's matrix in
   `.github/workflows/ci.yml` and into that job's `--except` list.
3. Document it in the table above.

## Stack frame check

A kernel stack is 16 KiB with one unmapped guard page below it. A function
whose stack frame is smaller than a page cannot move the stack pointer past
the guard without touching it, so `zig build check-frames` (run by
`zig build test` and by CI in every build mode) makes sure all of them are:

- `scripts/check-frames.sh` disassembles `kernel.elf` and `kernel-test.elf`
  as built (not the installed copies) with `objdump` and reads each
  function's frame size from its prologue.
- The kernels `tools/bench` measures are other builds (`-Dbench`: the
  profiler of `src/kernel/profile.zig` in them, the test kernel without its
  poisoning and stack measuring), and LLVM inlines differently in them: once
  `std.mem.sort`'s block sort, with buffers of up to 12 KiB on the stack,
  was inlined into the reader of `/proc/profile` there, and a bench run
  overflowed a kernel stack. So CI's ReleaseSafe build checks them too,
  `zig build check-frames -Doptimize=ReleaseSafe -Dbench=true`, which builds
  them without installing them in place of the others (32 s more here after
  the normal build, 2026-12-14); the profiler sorts with a heap sort of its
  own (`src/kernel/profile_sort.zig`) that keeps nothing on the stack.
- A frame over 4088 bytes fails the build. A frame over 2048 bytes prints a
  warning: fix it before it grows.
- A frame over 2048 bytes in the kernel's own code (functions named
  `kernel.*`, `arch.*`, `drivers.*`, `firmware.*`, `boot.*`, and myfs's
  `volume.*`, `tree.*`, `space.*`, `format.*`, `check.*`) fails too: frames
  add up along a call chain, and the deepest paths are a dozen frames of the
  kernel's own (below). The standard library's (`hash.wyhash`, `mem.findPos`
  for `indexOf`) and the tests' own only warn.
- A function over the limit that nothing in the disassembly refers to is
  only noted. These are library routines the linker kept in Debug builds
  (compiler-rt's big-integer division); calling one makes the check fail.
- The functions on the deepest paths (`openNamed`, `Walker.next`,
  `vfs.walk`, `Path.fromWalkInto`, `createOnce`, `objectRead`,
  `sysGetdents64`, `sysMount`, `heap_free.insertRaw`, ... thirty of them,
  `scripts/frame-ceilings.txt`) each have a ceiling of their own: a frame
  over it fails, naming the function, its frame and its ceiling, and so
  does a listed function that is no longer in the kernel (renamed or
  inlined), so the list cannot rot. The ceilings were measured in a plain
  Debug build, where the cuts of 2026-12-14 were made, at about 10% over
  the frame then (at least 32 bytes, a multiple of 16), and apply to it
  alone: each line names its build, Zig's optimize mode with a mark for
  each kernel option off its default (`Debug`, `Debug+bench`,
  `ReleaseSafe+bench`, `Debug+stack-probe`: `framesMode` in `build.zig`),
  so ReleaseSafe, ReleaseFast and the `-Dbench` and `-Dstack-probe`
  builds read none of them. The kernel and the test kernel are both held
  to them (their frames are the same). To change a ceiling on purpose:
  measure the function's frame (`objdump -d` of `zig-out/bin/kernel.elf`,
  its largest `sub $N,%rsp`), set the ceiling the same way, and say why
  in the commit; a frame that grew for no good reason is split instead,
  as below. A function newly on a deepest path gets a line the same way.

If it fails, move the large local to the heap or to static storage, or pass
large structs by pointer. Typical causes: a buffer declared as a local (the
tests share `page_buf` in `tests/kernel/main.zig` for this), an `inline for`
with many iterations in a Debug build, and standard-library helpers with big
internal buffers (`std.debug.panic`; use `kernel.debug.panic.panicFmt`).

The frame check bounds one function; total stack depth is measured at run
time. The test kernel records the high-water mark of every kernel stack
(`-Dstack-usage`, see [debugging](debugging.md)) and the test scenarios
fail if any thread used more than 12 of its 16 KiB (`MYOS_STACK_PEAK ...
limit=12288`; the interrupt stacks the same).

Before the limit, `tests_kvm` prints a note, and does not fail, when its
`MYOS_STACK_PEAK` is over 11300 bytes (`MYOS_STACK_NOTE_AT` changes
that): the peak, the threshold, and where the deepest chains are written
down ([development](development.md), "Room on the kernel stack"). The
KVM run only, as it is the run made before each pull request and in CI's
`tests_kvm` jobs alike, and measures the same in both (10384 bytes on
2026-12-14, 10960 had the deepest allocation grown the heap); the
emulator's runs (`tests`, `tests_smp`) measure some 500 bytes more and
vary with the host's CPU, and the boots of the `userland` scenario go
down other paths (10872 for the boot into Debian), so a threshold there
would either print on every run or say nothing the KVM run does not.

The peak covers every kernel stack, not only those of threads that
exited: before it is printed, `kstack.recordAll` looks at each stack in
use (the page cache's syncer, myfs's committer, the boot thread and the
others that never exit were not measured before 2026-12-09). The deepest
paths are calls into a filesystem on a disk through the overlay, read
cold. Two cases make them (a myfs volume whose tree has two levels,
mounted again with the page cache emptied before each call):

- "system image: execve of a program with an interpreter and of a
  script, statx, statfs, openat, an openat that makes a file and a
  faccessat of a path in a page of a file mapped private, faulted in,
  through the overlay into a myfs volume and into a directory of one,
  read cold" (`image_cases.coldCase` with the volume as the overlay's
  top, and `coldTreeCase` with a directory of it as the top, as a Debian
  tree on the state has it). It also unlinks a file of 250 extents and
  renames a file over another such: freeing their blocks empties leaves
  of the tree and merges what is left with a neighbour, read for it.
  The `faccessat` (`/test/exec mapped`) takes its path from the last
  page of another file of 250 extents, mapped private: the page faults
  in while the path is copied, and is read into the page cache through
  myfs, whose extent for it is in a leaf of the tree no lookup read, so
  the leaf is read through the device's pages in the cache below the
  file's: the path a library's page took under Debian's `apt-get`,
  12312 bytes in CI's Debug run (2026-12-10), before the frames on it
  were made smaller (below).
- "myfs: files left open and nameless by a crash are freed by the next
  mount, read cold, on the committer's stack" (`myfs_cases.crashOrphans`:
  240 files opened and unlinked, the power cut, the mount; freeing them
  merges nodes of the tree, which reads their neighbours).

In a Debug build the two reach 9960 bytes (2026-12-09; 11824 before, and
on a Debian tree 11872 for the `openat` that makes a file, 11552 for the
script, 12640 for a rename over a file whose blocks are freed and 13.0
to 13.3 KiB for the orphans freed under `mount`), and the whole suite
10344 (a lookup in EROFS read cold on the test's own thread); in
ReleaseFast 5656 both. With `-Dstack-probe` (frames a little larger)
`execve` 10248 to 10648 (by which way the read under it ends), `openat`
10296, `rename` 10232, `statx` 10184, `unlinkat` 10072, `statfs` 9672
(`execve` 12488, `openat` 12280, `rename` 12216, `statx` 11432, `statfs`
10920 before), and the deepest kernel thread, the page cache's syncer
writing a file's pages into myfs, 9656 (10168).
What was done (2026-12-09), none of it a function taken out of line in a
release build: results through out-pointers down myfs's tree, the volume
and EROFS's map of a compressed file (`findInto`, `findEntryInto`,
`newInodeInto`, `zHead`, `lcluster`, `mapAt`); keys by pointer
(`walkDirty`, `load`'s bounds); what is done before or after the deep
call in a function that has returned by then or starts after it
(`Tree.put` and `putIn`, the page cache's `pinFound`, `makePage`,
`copyOut` and `aheadWindow`, `process.readScript` and `parseScript`,
`vfs.foundBy`, EROFS's `readStored`, `mergeWhich` and `mergeTwo` around
the read of a neighbour in `Tree.mergeUp`, `cutExtent` in
`dropBlocksFrom`, `renameTry`'s `pathInto`); a file that a rename
replaces or an unlink takes the last name of is removed from the top of
the volume's call, after the names changed, not from under them
(`dropLink` says so, `renameFlags` and `unlinkInner` do it); the tree's path of steps and
`lookupFollowing`'s names on the heap; one read of the page cache per
block read (`blockfs.Cached.devRead`); and the orphans freed by the
committer on its own stack while the mount waits
([filesystem](filesystem.md#the-orphan-list)).

The page fault in a mapping of a file's object (2026-12-10: since
private mappings and `execve` map the cache's pages, every library's
page takes it) reached 12280 bytes in the `faccessat` above, 11616 at
its deepest allocation (Debug, the case alone): the page fault on top of
a path's copy from user memory, the file's page read through the page
cache into myfs, and the extent tree's leaf read through the cache
again. Now 10728 and 10064, the deepest path of the whole suite (10712
in a whole run under KVM). What was done: the object's fill in a frame
of its own (`user_memory.fillObject`, 64 bytes, not under
`fillFromDisk`'s 752); the page cache's `fill` has the page made by
`getPage` as a page to be filled whole and reads it itself
(`readMade`), so `getPage` and `makePage` (656 bytes) are not under the
filesystem's read; `findExtent` by `findInto`; myfs's `objectRead` and
`blockOfFile` one frame (`objectReadPart` the rest).

When FAT32 came to be asked by a directory's number (2026-12-14), an
`open` with `O_CREAT` on it took the deepest path of the suite: a change
whose walk was no longer current removed the name's entry by its path,
asking FAT32 for each directory on the way the cache did not keep
(12104 bytes with `-Dstack-probe`). The entry now goes by the handle of
the directory the change was made in (`vfs.forgetIn`), with nothing
asked. And the frames under a path's copy from user memory, a walk and
a make were made smaller (Debug, bytes before → after): the copy in a
frame of its own, called by `Walking.prepare` itself (`rawFromUser`
256, not under `plainFromUser`'s 752; `prepare` 368 → 416); a path
not followed at its end made in place (`fromWalkInto`, the frames of
`pathInto` 512 and `fromWalk` 784 → 736), and `access`'s and
`execve`'s too (`accessChecked` 800 → 416; `sysExecve` 720 → 304, under
the lookup of a script's interpreter with each link on its way checked,
the deepest path of a boot into Debian: 11104 bytes at its deepest
allocation); `readlink`'s target buffer and the rest
after the walk (`sysReadlink` 2032 → 320, `readlinkGiven`); `open`'s
file made on the heap before what it opens, as Linux's
`alloc_empty_file` (`openNamed` 1216 → 992), a file not made handled
apart (`openCreated` 576 → 400), the mode and owner given after it in a
frame of their own (`createAs` 720 → 592), and the overlay's spot
(`overlay.create` 400 → 240). Along the paths: `faccessat` with its
path's page read from myfs −880, `rename` −496, `readlink` −1760, an
`open` that makes a file in the overlay −688, `execve` −416. A whole
run under KVM: `MYOS_STACK_PEAK` 11336 → 11072,
`MYOS_STACK_PEAK_GROWING` 11912 → 11648; the boot into Debian
(`userland`) 11848 → 11712. Which path is deepest changes from run to
run, by what is cached: the same Debian boot without the change to
`execve` peaked at 12192 once, its deepest allocation the
interpreter's lookup at 11104 bytes (10624 with it).

Room was made again on 2026-12-14: the suite's peak had come to 11304
bytes (11880 had its deepest allocation grown the heap), CI's emulator
measures some 500 more, and three changes of that day had to cut frames
of their own before they passed. The deepest chains were taken from the
probe, in the suite and in the boots into Debian, and cut where bytes
were cheapest; the chains before and after with every frame, each
function changed with its frame and the names' benchmarks are in
[development](development.md) ("Room on the kernel stack"). A whole run
under KVM: `MYOS_STACK_PEAK` 11304 → 10352, `MYOS_STACK_PEAK_GROWING`
11880 → 10928; the boot into Debian 11536 → 10840 (with `pivot_root` for every process of the table under it: 10384, 10960 and 10872). The deepest path of
the suite is the `faccessat` above again (10744 bytes with
`-Dstack-probe`, 10872 before); the next is an `open` of
`/proc/<pid>/status`, 10568.

What a Debug build makes large, from that work: a function's frame
holds every value it works out, each call's result, each
optional and each error union in a place of its own, so a function
that does three things one after another has the frames of all three
under whichever calls deepest, and what is done before or after the
deep call belongs in a function that has returned by then; a structure
returned by value, or a union of one taken apart with `switch`, is in
the frame two or three times (an out-pointer has it once); a
filesystem's table (`vfs.Fs`, 384 bytes) passed by value likewise; and
some leaves of the standard library are large only there:
`std.mem.eql` and `startsWith` 1040 bytes, Wyhash (any
`std.AutoHashMap`) 3600, `std.fmt.parseInt` 740, `std.fmt.bufPrint` of
a number 1860 to the last write. Where one of those is at the bottom
of a deep path a loop stands in its place: in a Debug build alone for
`names_core.sameBytes`, `tar.same` and `fatfs.NumberMap`, which a
release build compiles as it did before, and in every build for
`sysfs.same`.

How deep an allocation goes depends on the heap's state, which depends
on what ran before: the case "how deep an allocation that grows the heap
goes" measures a small block served by the CPU's magazine and one that
needs a new slab and grows the heap, and a large block that fits what is
free and one the heap grows for (`MYOS_ALLOC_DEPTH ordinary=1552
growing=2032 large=1848 large_growing=1848` in Debug, 232, 416, 320 and
384 in ReleaseFast, counted from the test's frame).
`MYOS_STACK_PEAK_GROWING` is the peak with the larger difference added:
what it would have been had the allocation at the deepest point been the
other kind (10824 in Debug, 6176 in ReleaseFast). It is held against the
same 12 KiB as the peak, in the suite and in `scripts/test-qemu.sh`.
Before 2026-12-09 the one that grows went 3616 deep in Debug (840 in
ReleaseFast) and the number was 12408 (6600), over the limit and only
printed. Two things changed ([architecture](architecture.md), the kernel
heap): the heap is kept ahead of need, so that a new slab is taken
ready, and what is left when it is not (the search of the free list, the
pages mapped) runs on the CPU's interrupt stack. The case "the heap is
kept ahead of need" drives the stock of slabs under its low mark and
sees it filled again by the heap's thread and by the call the way back
to user mode makes, with nothing grown under an allocation. A free is
not measured so ([todo](todo.md), FS-99).

An interrupt that preempts a thread at its deepest adds
about a kilobyte on the thread's stack. Where the depth of a path comes
from: build the test kernel with `-Dstack-probe`
([debugging](debugging.md)), which lists the deepest path of each system
call with every frame's size.

What makes a Debug frame large, and what was done about it (2026-11-30):
every value of every statement gets a slot of its own, and every arm of a
`switch` and every place a function returns (with a copy of each `defer` and
`errdefer`) keeps its temporaries in the one frame; a struct returned or
passed by value is a copy in each frame it passes through. So: results go
through out-pointers (`statAt`, `faultLocked`, `buildImage`); large structs
are passed by pointer (`tcp.write`'s `Segment`, signal frames built in
place); a function whose arms each need their own temporaries hands each arm
to a function of its own (`dispatchCall`, `openNamed`, `interruptHandler`,
`mmap`); a function with many returns and a `defer` has its body in a callee
(`faultLocked`); what is done before or after a deep call, and is not needed
during it, goes into a callee that has returned by then (`Head.fill` in
`cpuinfo.format`, `tcp.writeHeader`). Error return traces are off in the
kernel (`error_tracing = false`): nothing prints them, and every entry point
kept a buffer of 32 addresses for one.

The same for the path walk and `execve` (2026-12-08): a function whose
frame is on the stack under a walk calls the walk from a frame that holds
nothing else, its preparation and what it does with the answer in
functions of their own (`vfs.walk` and `Walker.next`, `Walk.stepIn`,
`Path.fromFollowing` and `Path.Walking`, `process.lookupFollowing` and
`Following`). The steps of a walk taken per name or per call (`Walker`,
`Walk.beforeAsking` and `afterAsking`, `Path.Walking`) are not
`noinline`: a Debug build inlines nothing, so they are frames of their
own there, and a release build, whose frames are small, inlines them (as
`noinline` they made a tree walk 14% slower; `@call(.never_inline, ...)`
is no way to say "only in Debug": a Debug build keeps the arguments'
tuple as one more copy in the caller's frame). `execve` reads the program and its interpreter from frames
near the top of the system call, and builds the image after, in frames
that are not on the stack while a file is looked up or read
(`ExecFiles`); what it is asked comes by pointer (`process.Exec`), not as
six slices; a system call that may or may not follow a link calls
`Path.fromFollowing` once, not one of two inlined calls (each kept its own
result in the frame); myfs's `Tree.load` makes and hangs the node it read
in functions of their own, and `Volume.findEntry` looks at what it found
in one.

`scripts/test-check-frames.sh` tests the script itself against hand-written
disassembly, the ceilings too (at, over and under one, a generic instance,
a listed function that is missing, a list for another build). The
limits can be changed with `MYOS_FRAME_HARD_LIMIT`,
`MYOS_FRAME_KERNEL_LIMIT` and `MYOS_FRAME_SOFT_LIMIT`.

## Model checks

The kernel's blocking protocols (sleeping and waking, the context switch
and idling, timeouts, the mutex, a request ended while its submitter
cancels it), the cache of names' grace period and the hold a path walk
takes of a mount against its unmount, and `pivot_root` beside a walk,
a fork and a narrowing in another process of its table, are checked as
models
before they are relied on with several CPUs. A model
describes a protocol as a handful of variables and steps;
`tools/modelcheck/modelcheck.zig` tries the steps in every order they can
happen and reports an invariant that breaks, a state where nothing can move
although the model is not finished (a deadlock or a lost wake-up), or a
state from which it can never finish, with the shortest sequence of steps
that leads there.

- The models are in `tests/models/`; `docs/locking.md` says what they show.
- `zig build check-models` runs them and the checker's own tests. It is part
  of `zig build test` and CI, and takes a second or two.
- Every rule a protocol depends on can be switched off in its model
  (`Config`), and `tests/models/main.zig` has a test that expects the
  failure that follows. Add such a test with every rule: a model that
  cannot fail proves nothing.
- A model is not the code. When the code it names changes, change the model.
- The models take one step at a time in one order of all of them, as if
  every store were seen at once (`attrs_kept.zig` too: all it models
  is written with locked instructions), except `names_grace.zig` and
  `mount_pin.zig`, which model
  x86's store buffers: a plain store waits in its CPU's buffer while the
  CPU's later loads go first, until the buffer empties (a step of its
  own) or a locked instruction empties it. A protocol whose safety rests
  on the order of a store and a later load of another address needs that;
  the threaded host tests hit such a bug only now and then (the cache of
  names' was about one run in 40).

## Syscall dispatch check

The normal kernel calls its syscall dispatcher directly. Only the test
kernel reaches it through a pointer (`arch.syscall.setHandler`), so that
tests can watch and alter syscalls; in the normal kernel such a pointer
would be one more thing a stray write could redirect, and an indirect branch
on every syscall. `zig build check-dispatch` (run by `zig build test` and by
CI in every build mode) looks in the symbol tables: `scripts/check-dispatch.sh`
fails if `kernel.elf` has the pointer, and also if `kernel-test.elf` does
not, since then the check is looking for the wrong name.

## Adding in-kernel tests

All test code lives in `tests/kernel/`; the only hooks in `src/main.zig` are
the call to `run` after boot and the QEMU exit in `halt` and the panic handler.
The tests reach the kernel through `@import("root")` (for example
`root.kernel.pmm`), never by importing a kernel file by path: that would
create a second copy of the module and its global state. To add a test:

1. If it needs to poke at kernel internals, add a helper to
   `tests/kernel/helpers.zig`. A kernel declaration it needs may have to
   become `pub`.
2. Write `fn myTest() TestError!void` in `tests/kernel/main.zig` using
   `check(...)`.
3. Add it to the `cases` list in `runCases`.

The thread that runs the tests has interrupts off unless a test turns them
on (`helpers.enableInterrupts`), which tests of preemption, sleeping and
interrupt state do. A helper that starts a process and wants its result
calls `process.wait`; one that does not calls `process.release`.

A TCP case over loopback that gives its client a local port of its own
takes one below `tcp.PORT_FIRST` (32768): listeners get their ports
from 32768-60999 (`tcpFreePort`), and a client whose local port is the
listener's own takes its own SYN and opens onto itself, as on Linux,
with nothing for the listener to accept. The TIME-WAIT case gave its
client 40123 and failed so in CI (2026-12-10) when that came up as its
listener's port, about once in 14 000 runs.

## User-mode test programs

Programs in `tests/user/` run in ring 3 and test the kernel from the outside
(syscall validation, bad user pointers, user/kernel isolation, and each
area's calls: files, sockets, signals, memory, the filesystems on the test
disk). The table below is the first of them; each program says at its top
what it checks. The build installs each as
`zig-out/bin/test-<name>.elf`, and `scripts/build.sh --package-test` puts them
in the test initrd as `/test/<name>`. In-kernel tests run them with
`helpers.runProgram("/test/<name>")`, which returns the exit status (255 if the
kernel killed the process for a fault), or two copies at once with
`helpers.runPair`, for tests that need processes to interleave.

| Program | What it checks |
| --- | --- |
| `syscalls` | Every failure of every syscall returns its Linux error number; descriptors and paths at their limits |
| `user_pointers` | Unmapped, partly mapped and read-only buffers and paths: `EFAULT` or a short count, never a crash |
| `syscall_abi` | A syscall preserves every register but `rax`, `rcx` and `r11`, the flags and the stack pointer (through `checked.zig`, which other programs use for their syscalls too) |
| `preempt` | Long syscalls that the timer preempts halfway, run as a pair |
| `bad_return` | Syscall returns through `iretq`, with privileged flags, and to states the CPU cannot return to (with the kernel test altering the saved state) |
| `single_step` | Single-stepping into a syscall: the debug trap is delivered in ring 3 after the return, never in the kernel |
| `gs_base` | The kernel's GS base is not visible in ring 3 |
| `fpu`, `fpu_clean` | x87, SSE and AVX registers survive switches between two processes; a new process starts clean (`fpu_regs.zig` holds the shared assembly) |
| `fuzz` | 20 000 random syscalls from a fixed seed: the kernel survives and leaks nothing |
| `select` | `select`, `pselect6` and `ppoll`: the three sets and what is written back, descriptors past the first word, counts, refusals, timeouts and the time left, the signal mask for the wait, a hang-up |
| `dirobj` | A directory is an object: a descriptor of one, a working directory and a child's follow a `rename` of it and of the directory above it (`openat`, `fstatat`, `getdents64`, `fchdir`, `getcwd`, `..`), `..` from a removed directory whose removed parent was made again is the removed parent (nothing found in it, as Linux's `d_parent`), processes that look names up from them and open them during 200 renames of the directory above miss nothing and hold the directory where it is after; a removed one is `ENOENT` for names in it and for `getdents64` (as Linux's), and says ` (deleted)`, and `stat(".")`, `fstat` and `openat(fd, ".")` are the directory with no link left, and `fchmod`, `fchown`, `fsync` and `futimens` of it change it as Linux's (`fstat` and `stat(".")` then say so); `umount2` of a filesystem with a directory of it open or worked in is `EBUSY`; `/proc/self/fd/<n>` of a pipe, a file removed since, a file renamed and a directory opens the object, with no more than the descriptor's rights; `/proc/self/cwd`, `/proc/self/root`, `/dev/stdout`; given a directory only a read-only layer of an overlay has and a file in it (the suite gives it one of the test disk's EROFS volume under a myfs volume), that directory held by a descriptor and worked in while a file made through the descriptor copies it up: the names in it, the new one and the layer's, are found from both before and after, its inode number is what it was, and a directory made in it and renamed there is followed; in its run on `/tmp`, `/proc/<pid>` of a child and its thread's directory held and worked in (names and `..` found from them, `getcwd`), and once the child has ended and been waited for, `ENOENT` for names in them and for their listings, as Linux's, with a process made after it another; `/sys/devices/system/cpu` and a disk's directory in `/sys/block` held (names, `..`, `getcwd`), and `/dev/pts` and a directory made in `/dev` held while the one above it is renamed; in its run on FAT32 (the memory disk at `/mnt`, `fat`), a descriptor and a working directory follow a `rename` of the directory and of the one above it, what is made through them is made where it is, one removed finds nothing though another is made at its path or takes its clusters, and one renamed onto is no more; with `locked <dir>`, a file opened and one made from the working directory by `openat`, whose tries the kernel case turns back but the last, made with no move of a directory beside it (`syscall.force_locked_opens`); with `held <dir>`, names given from a descriptor and from the working directory one, four and eight directories deep say what their whole paths say each time they are asked (a file, a directory opened and listed, a name that is nothing's, a link, two names, `.` and `..`, through a file), a file removed and made again and a directory renamed are seen by the next call, and so is a filesystem mounted on a directory below and taken away; the kernel case counts the walks made by the directory's object with no path (`vfs.held_walks`): on myfs and on an overlay at each depth, none on a filesystem in memory |
| `paths` | A path as a program gives it, at `/tmp` and on myfs: `.`, `..` and doubled slashes anywhere in it, `..` after a link (up from where the link led) and across a mount point, a link followed before `/.`, the errors of `path_resolution(7)` (`ENOENT`, `ENOTDIR`, `ELOOP` after 40 links, `ENAMETOOLONG` at 256 and 4096 bytes), nothing made through a missing name, a view not left by `..`, and `getcwd`, `/proc/self/cwd` and `/proc/self/fd/<n>` told plain |
| `threadfs` | A mount table, a root, a working directory and a creation mask of one thread's own: `unshare(CLONE_NEWNS)` on one thread of several as a Go program does it on a thread it keeps, each side's mounts, directory and mask unseen by the other, both ways; `/proc/self` saying the main thread's from either; a thread made by it with `CLONE_FS` (shares), without (copies, in the same table) and with `CLONE_NEWNS` (a table of its own); `fork` and `execve` from it (the new program has its table, directory and mask); `unshare(CLONE_FS)` alone with a `chroot` by one thread; a view narrowed by one thread narrowing a thread's own; `EPERM` without `CAP_SYS_ADMIN`, `EINVAL` for `CLONE_NEWNS` with `CLONE_FS` and for `CLONE_FILES` beside other threads. The kernel's case counts no mount, no held directory and no memory left |
| `pivots` | `pivot_root` is the mount table's, as Linux's: beside the caller, in a table of its own, a process made in it, one that then narrowed itself (a view of its own made from the table's: there is no `setns`, and this is the other way to be in a table), one with a root of its own (`chroot`), one with a thread that took a table of its own and a thread with a root and directory of its own (`CLONE_FS`), and a process in a table of its own. After the pivot the ones that had the old root have the new one by `getcwd`, relative paths, `..` at the root, `/proc/self/mountinfo` and `/proc/self/cwd`, with the old root at `put_old`; the root of its own is kept; the tables of their own are as they were; a mount made after is seen by all, and one of the others takes the old root away for all. `pivot_root(".", ".")` beside a second process, which takes the old root off with `umount2(".", MNT_DETACH)` once (`EBUSY` for whoever asks again). From the machine's table: a copy, the others untouched. A race, twelve rounds: a pivot beside two processes that walk paths (each walk in the old root or the new, never in neither, none back in the old), and one that forks and narrows. A process that ended in a table of its own, told of by `waitid` with `WNOWAIT` and not yet collected: its mount point is removed by `rmdir` and `/proc/<pid>/mountinfo` has nothing. The kernel's case runs it twice, then two at once, and counts no mount, no held directory and no memory left |
| `perms`, `protect` | Permissions as Linux's, at `/tmp` and on myfs, the files made by user 0 and each part in a child that became another user or dropped capabilities. `perms`: the bits by class and group, the walk's search, making and removing, the sticky bit, `execve`, `access` by the real IDs, the filesystem user, capabilities, `fchdir`, the directory a `..` from the working directory or a descriptor leads to searched by the bits it has now, walks as user 1000 from a working directory and a descriptor that another thread changes and closes beside them (each decided by the bits of the directory it began at), a descriptor opened again by `/proc/self/fd/<n>` and `/dev/fd/<n>`, a Unix-domain socket's path at `bind` and `connect`. `protect` (with `perms`'s helpers): `O_NOATIME` and `F_SETFL`, protected hard links and links in sticky directories (user 0 refused too), `/proc/<pid>`'s owners and bits as dumpable changes and another's `maps` by ptrace(2)'s rule, a script's and an ELF file's interpreter refused as `EACCES` (not there: `ENOENT`); with `race <dir>`, an `O_CREAT` that loses its race (`syscall.force_lost_creates`) checked as any open. The rules themselves are tested exhaustively on the host against models written from the man pages (`tests/host/cred_test.zig`) |
| `recurse` | A program that starts itself until the kernel refuses: `ENOMEM` when memory runs out, `EAGAIN` at the descendant limit |
| `open_count`, `run_many` | The descriptor limit; children that have exited no longer count against the descendant limit |
| `getchar` | Waits for one key; the kernel test starts several and feeds them keys with `keyboard.inject` |
| `zero_pages` | Memory the program has not written (`.bss`, the unused stack) is zero, after the kernel test has filled all free memory with a pattern |
| `entry_regs` | General-purpose registers are zero at program start |
| `kernel_read`, `privileged`, `write_text`, `umip`, `div_zero`, `invalid_opcode` | Each fault kills only the process |

The in-kernel side of the entry tests is a pair of probes in
`tests/kernel/helpers.zig` (`installProbes`): they wrap the syscall handler
and the timer handler and check, at every syscall and every timer
interrupt, that interrupts are masked or enabled as they should be, that
the frame sits where it should on the thread's kernel stack, and that the GS
base and address space belong to the running process. Tests that depend on
the timer hitting a particular place (inside a syscall, say) run until the
probes have seen it, counted in ticks, not in time: `/test/preempt` asks
the probes how many ticks they saw where (a test-only call) and reads
until three came inside a syscall, then computes until three came in
ring 3. A run of a fixed length is no good under KVM: it is over in a
millisecond, and a CPU's timer is one-shot, set a tick ahead when the CPU
leaves idle to run it, so most runs take no tick at all (2026-12-09: 894
runs, 23 ticks, 4.7 s; on a busy host fewer than the 3 wanted in 10 s).

To add one: create `tests/user/<name>.zig` (import the runtime with
`@import("lib")`, export `_start`), add `<name>` to the list in `build.zig`,
and call it from a test in `tests/kernel/main.zig`. Report failures through
the exit code, e.g. the number of the first failing check. For a program that is
meant to be killed, the fault report it produces can be checked from the
serial log in the `tests` case of `scripts/test-qemu.sh`.

### Tests of running out of memory

Two things make memory run out on purpose:

- `drainMemory(leave)` allocates physical pages until only `leave` are
  free, and `releaseDrained` gives them back. Use it to test what happens
  with no memory, or with a known small amount.
- `pmm.fail_after = n` (test kernel only) lets `n` more page allocations
  succeed and then fails every one, until it is set to null. Running an
  operation with `n` = 0, 1, 2, ... until it succeeds makes each of its
  allocations fail once; `spawnAllocationFailures` does this for starting
  a process.

A third hook, `pmm.critical_hook`, runs inside the allocator's critical
section; `pmmLockHolds` uses it to stay in there longer than a time slice
and show that no other thread gets in.

Compare `helpers.footprint()` before and after to check that nothing was
lost. It counts free pages together with the pages the heap holds, because
the heap keeps memory it has grown by; free pages alone go down the first
time something large is allocated, and whenever the heap's keeper thread
grows it on another CPU, which it may do inside any case. A case that
counts pages itself (with interrupts off, say) counts
`heap.freeWithHeapPages()`: the free pages, the heap's and the kernel's
page tables, read together under the heap's lock, so a growth is in all
of them or in none.

A case counts what it owns, not what every CPU does: `pmm.free_pages`
and `heap.stats()` are the whole machine's, and the heap's keeper, a
thread being freed, TCP's thread or the page cache's move them on
another CPU between two readings (beside two threads allocating and
freeing on other CPUs, `pmm.free_pages` around one page allocated was
off 872 times in 2000, and `heap.stats().bytes_in_use` around one block
1175 times; `pmm.takenHere` and `heap.statsHere` never, 2026-12-10). So:

- A case that allocates and frees itself, with interrupts off and
  without blocking, counts on its own CPU, where nothing else runs then:
  `pmm.takenHere()` (pages this CPU took less those it freed),
  `helpers.pagesTakenHere()` (the same less what the heap grew by here,
  which is its pool), `helpers.freeHere()` inside helpers.zig (free pages
  as this CPU moves them), and `heap.statsHere()` (this CPU's
  allocations, frees and bytes; test kernel only).
- A case about one object counts that object's: a page-cache object's
  pages and pages asked (`pagecache.pagesOf`, `pagecache.askedOf`,
  `erofsfs.pagesAsked`, `myfsfs.objectPagesOf`), the pages one volume's
  objects had evicted (`erofsfs.pagesEvicted`) or hold, including those
  an object that has gone left behind (`myfsfs.filePagesOf`), a TCP connection's ARP
  requests (`arp_asks`), a process's returns through `iretq`
  (`helpers.runProgramIrets`), the network stack's heap bytes
  (`stack.heldBytes()`).
- A case that checks what a shared allocator hands out next (which
  kernel stack slot), takes all of memory, or counts pages a new process
  takes before it runs, is `.alone`: the other CPUs run no thread then.

`pmm.consistent()` reads the caches and the bitmap one after the other;
in the test kernel it holds every other CPU's allocations and frees back
while it reads, so it is exact whatever they do. (A reading beside two
threads allocating and freeing on other CPUs found them apart 20 times
in 20 before, 2026-12-10.)

A case and time: a virtual CPU the host holds up (TCG, a loaded runner,
four CPUs on a shared host) makes anything longer by any amount, and a
case cannot tell that from the kernel being slow. So a case waits for a
condition, not a time, and where the time is what it checks it checks
what the kernel did, not how long it took:

- A sleep or timeout is never shorter than asked, by the clock; that it
  is not longer is that the timer interrupt that ended it was set for
  its deadline: `helpers.sleepSeen` sleeps on a timer of the case's own,
  whose callback reads what that interrupt was set for
  (`PerCpu.timer_came_for`; `timer.arm` says a deadline that has passed
  is what it is set for, not "now"). A wait with a timeout that a wake-up
  ends returns before its own timeout, not "within so many ticks".
- What the kernel says it set its timer for is not the timer: a rate
  measured wrong at boot, or a timer set in the wrong unit, makes every
  interrupt early or late by as much, and `timer_came_for` says nothing
  of it. `helpers.timerAgainstClock` sets the CPU's timer as the kernel
  does, with interrupts off, and watches its interrupt in the APIC's
  request register while it reads the clock: no sample may come early by
  more than a tenth, and the best (of three to ten) not late by more
  than a tenth and a millisecond, where the last time it was seen not pending is the
  measure (a host holding the CPU up after the interrupt came does not
  make that later). A rate a fifth off fails; a slow host does not.
- A bound on how long a thing takes that a slow host can pass now and
  then is checked on the best of several tries (a wait that times out at
  most three ticks late, one a wake-up ends within ten ticks), not on
  each: a kernel that is late every time still fails it.
- A latency is counted where the mechanism counts: a woken thread's in
  the timer interrupts of its CPU (a slice is five of them), not in
  ticks of the clock.
- "Another thread has got there" is waited for (`untilBlocked`, a
  counter it moves), not taken to be true after a few ticks; "it was not
  woken" is read at once from the thread itself (still blocked, its
  slices unchanged), and again after a few ticks: a thread nobody woke
  stays so however long the host holds a CPU up.
- A count the host's timing moves is counted apart: the NVMe driver
  counts the aborts and resets of the command a case lost
  (`nvme.lost_aborts`, `lost_resets`) beside its totals, which a command
  sent again and slow on a loaded host may raise; a polling CPU counts
  the work it found only in its last look (`PerCpu.late_finds`), for
  which a waker may rightly have sent it an interrupt.
- A committer's time is from the case's own change: the committer is
  run once and waited for first (`myfsfs.quietCommitter`,
  `fatfs.quietCommitter`), and "not before its time" is by the clock
  from before the case's write.
- A bound that stays is one the mechanism gives: a mutex's hand-over at
  most a quarter of a tick (waiting for the tick makes it half a tick),
  not ten times what a quiet host measures.

None of this hides a lost wake-up: a wait that never ends runs into the
case's watchdog, and one that ends by the wrong timer is a failed check.

## Adding host tests

1. Keep the code under test free of kernel imports (only `std`).
2. Register it as a module for the host tests in `build.zig` (the list next to
   `vfs`, `symbols` and `log_format`).
3. Add `tests/host/<name>_test.zig` and reference it from `tests/host/main.zig`.

## Reading a host test run

- **A passing run is quiet.** The host tests write nothing to stderr
  when they pass -- the FAT32 crash states tried and the "skipped: ... is not
  installed" notes are gone, and a missing tool skips through
  `error.SkipZigTest`, so it is only counted in the summary. The build
  runner prints any stderr under a yellow `run test stderr` heading that
  ends in `failed command: ...test --listen=-`, so stderr now means a test
  failed and printed its diagnostics. Only the summary and the exit
  status say whether it failed: `Build Summary: 3/3 steps succeeded`,
  `test-host success`, status 0. So a test must say nothing when it
  passes or skips: one that did (`erofs_z_test.zig` on a host without
  erofs-utils, until 2026-12-09) made every first run after a change look
  failed, with no test named, and every rerun pass, being cached. In CI,
  which installs erofs-utils (`scripts/ci-debs.sh`), a missing
  `mkfs.erofs` or `fsck.erofs` is a failure instead (`CI` set). An
  image of Linux's `mkfs.erofs` that the host's own `fsck.erofs` does
  not take is left unread (erofs-utils 1.7.1, Ubuntu 24.04's, refuses
  or crashes on some of what its `mkfs.erofs` writes); `fsck.erofs`
  refusing an image `mkerofs` made is a failure everywhere, but for its
  crash on blocks smaller than a page.
- **A passing run is cached.** If nothing changed, `zig build test-host`
  does not run the tests again and prints no stderr. A rerun after a
  real failure does run them again. A rerun after a pass does not, so it
  shows nothing about a failure that comes and goes. To run the same
  binary many times, run it directly: the path is in the `failed
  command:` line, or under `.zig-cache/o/`. Run it from the checkout's
  root, without `--listen=-`. `-Dtest-filter=...` builds a binary with
  only the matching tests. A fresh `--cache-dir` makes `zig build` run
  them again too.
- **A crash shows where it happened.** A test that dies of a signal is
  reported as `terminated with signal ABRT with stderr:`, followed by the
  stack of the thread that crashed, even when that is a thread the test
  started.

## TCP scripts

`tests/tcp-scripts/*.pkt` are exchanges written in
[packetdrill](https://github.com/google/packetdrill)'s language, played
against the TCP core (`src/kernel/net/tcp.zig`) by
`tests/host/tcp_script.zig` in `zig build test-host`: segments that come
(`<`), segments the core must send (`>`, on time within
`--tolerance_usecs`, 4 ms by default), the socket calls of a program,
and assertions on the connection's state. A script fails at the first
line the core does not do as written, and says which line, what was
sent instead, and when:

```
sack-recovery.pkt:29: the sequence number differs:
  sent:   > . 1:1001(1000) ack 1 win 32767
  line:   +0    > . 10001:11001(1000) ack 1
  time:   0.200000 s
```

The runner is the stack around the core, as small as it can be: one
peer (192.0.2.1) and one machine (192.168.0.1), descriptors for sockets,
a listener's queue, a reset for a segment nobody takes, the connections'
timers run on a simulated clock (so a script of minutes takes
milliseconds). Each script says at its top what it shows; they are
MyOS's own (packetdrill's and Linux's are GPLv2 and not copied here),
covering what Linux's corpus covers for what the core has: the
handshake from either side and at once from both, a refused connection,
the SYN and data timers and their backoff, a closed window probed,
keepalive, TIME-WAIT, resets and SYNs as RFC 5961 says, delayed
acknowledgments and Nagle, SACK and D-SACK as a receiver tells them,
SACK's recovery, RACK's reordering window, tail loss probes and
Proportional Rate Reduction.

What the runner takes of packetdrill's language:

- Times: `0.1` (from the start), `+0.1` (after the line before), `*`
  (any time, for a segment sent), `0.1~0.3` (a segment sent in that
  span), `0.1...0.3` (a call that returns at the second time).
- Segments: flags (`S F R P . U E W`), `start:end(length)`, `ack`, `win`,
  and the options `mss`, `wscale`, `sackOK`, `TS val ecr`, `sack l:r`,
  `nop`, `eol`, `...`. Numbers are relative to each side's first; a
  timestamp echoed in what comes is mapped to the core's clock by the
  first timestamp it sent.
- Calls: `socket`, `setsockopt` and `getsockopt` (`SO_REUSEADDR`,
  `SO_REUSEPORT`, `SO_KEEPALIVE`, `SO_LINGER`, `SO_RCVBUF`, `SO_SNDBUF`,
  `SO_ERROR`, `TCP_NODELAY`, `TCP_QUICKACK`, `TCP_KEEPIDLE`,
  `TCP_KEEPINTVL`, `TCP_KEEPCNT`), `fcntl` (`O_NONBLOCK`), `bind`,
  `listen`, `accept`, `connect`, `write`, `send`, `read`, `recv`,
  `shutdown` (`SHUT_WR`), `close`, with results such as `= -1 EAGAIN
  (...)`.
- `%{ assert tcpi_snd_cwnd == 10 }%`: assertions only, `name op number`,
  of Linux's `tcp_info` names where the core has the same (in their
  units: `tcpi_snd_cwnd`, `tcpi_snd_ssthresh`, `tcpi_snd_mss`,
  `tcpi_rto`, `tcpi_retransmits`, `tcpi_state`, `tcpi_ca_state`) and the
  core's own (`myos_pipe`, `myos_cwnd`, `myos_reo_wnd`,
  `myos_reordering_seen`, `myos_tlp_out` and others: `fieldValue`).
- Options: `--tolerance_usecs`, and MyOS's `--myos_local_isn`,
  `--myos_remote_isn` (to make the numbers wrap), `--myos_rcvbuf`,
  `--myos_sndbuf`.

What differs from packetdrill, and why:

- There is no kernel, tun device, Python or shell. A line in backquotes
  is refused (one that runs `defaults.sh` is passed over: Linux's
  defaults are taken to be MyOS's), and so is Python other than an
  assertion.
- A blocking call does not block. One that would must say when it
  returns (`start...end`) and is made then; a blocking `connect` that
  returns 0 is checked when the connection opens or fails.
- Options are compared by what they say, not their bytes (MyOS writes
  them in its own order and padding), and what comes is written by the
  core's own writer, so a script cannot send malformed options
  (`tests/host/tcp_wire_test.zig` does that). A segment sent with no
  option list in the script is not checked for options (packetdrill
  checks that it has none).
- Linux's numbers are not MyOS's: windows (a 64 KiB buffer told in
  whole segments), the window scale (the buffer's), the timestamps'
  clock (milliseconds from 0). Timers are the RFCs' as MyOS has them,
  mostly Linux's defaults, so Linux's scripts mostly keep their times.
  Where the core does otherwise the scripts say so: a closed window is
  probed with a byte of data (Linux sends an empty segment one number
  back), keepalive gives up without a reset, a segment sent again does
  not keep the PSH of the first copy.

To add a script, write `tests/tcp-scripts/<name>.pkt` with a comment at
its top saying what it shows, and add it to `tests/tcp-scripts/
scripts.zig`. To see one alone: `zig build test-host -Dtest-filter="every
TCP script"` runs them all and prints each that fails. When the core is
changed on purpose a script shows what changed; check the new segments
against the RFC before taking them into the script.

## Fuzzing

Two kinds of fuzz tests run on the host:

- **Fixed-seed** tests are ordinary tests that feed thousands of generated
  inputs to the code (the ELF validator, the page bitmap and the timer
  queue against models; random segments at an open TCP connection, and
  recorded segments damaged at random at connections in every state and
  through the frame parsers; DHCP and IP fragments mutated). The same
  inputs every run, so they run in `zig build test-host` and CI.
- **Coverage-guided** tests call `std.testing.fuzz`. In an ordinary run
  each executes once. Under the fuzzer they run for as long as they are
  left to, and the fuzzer keeps the inputs that reach new code:

  ```bash
  zig build fuzz-host --fuzz=5M                           # five million cases, then a report
  zig build fuzz-host --fuzz=5M -Dtest-filter="elf image"   # one test
  zig build fuzz-host --fuzz                              # until stopped, with a web page showing coverage
  ```

  Today: the ELF validator and the ELF symbol table. `fuzz-host` is the
  host tests built with LLVM, which the instrumentation needs
  (`zig build test-host --fuzz` finds nothing to instrument). What the
  fuzzer has learned is kept in `.zig-cache`. A failure is reported like
  a failing test.

To add one, write `fn fuzzOne(_: void, smith: *std.testing.Smith) !void`,
which builds an input from the choices `smith` hands out and checks the
result, and a test that calls `std.testing.fuzz({}, fuzzOne, .{})`. Start
from a valid input and let the fuzzer overwrite parts of it: from pure
noise it rarely gets past the first check.

## Coverage

`zig build coverage` runs the host tests under [kcov](https://github.com/SimonKagstrom/kcov)
and writes an HTML report to `zig-out/coverage/index.html`. It needs `kcov`
installed (most distributions package it; on Ubuntu 24.04, build it with
`scripts/install-kcov.sh`). Coverage covers host-tested code only; kernel code that runs only in
QEMU is checked by the scenarios above instead.

Coverage uses its own build of the host tests with the LLVM backend: kcov
cannot read the debug info of Zig's self-hosted x86 backend (used by
`zig build test-host`) and would report 0 lines.

That build is slower at some things than the other one, and it runs on
whatever machine CI gives the job. A test that compares many bytes many
times compares them by `memcmp` (compiler-rt's, built optimized), not by
`std.mem.eql`, which a Debug build by LLVM runs a byte at a time: the page
cache's three random tests (`pagecache_test.zig`, every page of every
object against the model after each of 120 000 steps) took 3 minutes 22
seconds of this build's 4 minutes 12 that way, 13 seconds by `memcmp`;
all the host tests in this build, 252 seconds before and 62 after (4
CPUs, 2026-12-07; kcov itself adds a few seconds). To see where such time
goes: `zig build debug-test-host -Dtest-filter=...`, then `perf record
zig-out/bin/debug-unit-tests`. (The runner's progress lines reach a pipe
in blocks, so the time between two lines is not the time of a test.)

## CI

Changes to code reach `main` through pull requests; a change of
documentation alone may be pushed to `main` directly. `.github/workflows/ci.yml`
runs the tests on a pull request, and only the release on a push to `main`:
what was tested is not built and tested again.

```
Tools ──┬── Host tests
        ├── Host test coverage
        ├── Release ISO
        └── Build (Debug | ReleaseSafe | ReleaseFast)
              ├── QEMU tests | tests_smp | tests_kvm | others   (per mode)
              └── QEMU uefi tests | tests_smp | hpet_off | others
                                  (Debug only: every scenario under OVMF)
```

- **Tools** (every event): looks up the cache of every tool (Zig, Limine,
  QEMU, xorriso, kcov), of the C library for test images (`sysroot/`), of
  the test fixtures (`tests/fixtures/bin`, the one job with Go, .NET and
  Rust) and of the Ubuntu packages the jobs run with
  (`scripts/ci-debs.sh`), and of the seed (fetched by
  `scripts/fetch-seed.sh` from the newest artifact of the "Seed"
  workflow made on `main`, never made here: the one job with
  `actions: read`), and of the archive CI's `apt` installs from (the
  same workflow's other artifact, `scripts/fetch-seed.sh archive`, once
  one is pinned), and builds and saves what is missing. The other
  jobs only restore (`.github/actions/tools`, where the keys are); a
  cache missing there fails the job, saying which, instead of building
  the tool again in every job at once (run the failed jobs again). It
  also runs on a push to `main`, because what is cached there is what
  every pull request can restore; a pull request's own caches are its
  alone.
- **Host tests** (pull requests): `zig build test-host`, the model checks
  (`check-models`) and the tests of the scripts (`test-next-version.sh`,
  `test-check-frames.sh`, `test-check-tools.sh`): what does not depend on
  the kernel's build mode, once.
- **Host test coverage** (pull requests): runs `zig build coverage` and
  uploads the report. Informational; it does not fail the workflow. It
  does not stand in for the host tests: it runs an LLVM build of them,
  not the build of Zig's own backend that `zig build test-host` makes.
- **Build** (Debug, ReleaseSafe, ReleaseFast; pull requests): builds the
  kernel, the test kernel and the apps, runs the stack frame and syscall
  dispatch checks (which read that mode's kernels), packages the test
  image (`scripts/build.sh --package-test`, with the fixtures as cached:
  `MYOS_FIXTURES_PREBUILT=1`), builds the docs (Debug only), and uploads
  what the QEMU jobs need as the artifact `build-<mode>` (a tar of the
  test image, its initrd tree, the NVMe test disk, `zig-out/bin` and the
  console font: about 135 MB, kept 7 days; and the image with the
  seed, `os-seed.iso`, where the seed was fetched). The host's programs in it
  (`net-peer`, `fsck-myfs`, `crash-replay`, ...) are built for any x86-64
  CPU, not the build runner's: the QEMU jobs may get another CPU.
- **QEMU** (each mode × `tests`, `tests_smp`, `tests_kvm`, `others`; pull
  requests): unpacks its mode's build and boots scenarios from it without
  building anything (`MYOS_TEST_PREBUILT=1 scripts/test-qemu.sh ...`).
  The three long suites have a job each: they time things, so they are
  never booted next to each other on one runner (four CPUs). `others` is
  `scripts/test-qemu.sh --except tests tests_smp tests_kvm`: `tests_fxsave`,
  `hpet_off` (the suite on a machine without an HPET, its own boot, not
  booted next to the short ones), `e1000e` (the network cases through the
  real card's driver, its own boot), the short scenarios (booted at once,
  as locally), `persist`, `image`,
  `shell`, `seed` (with `MYOS_SEED_REQUIRED=1` in the QEMU jobs, here
  and under UEFI: a build that came without the seed's image fails the
  scenario instead of skipping it) and `userland` (whose boots with
  Debian's `dpkg` and its removal need the seed too; the boot into
  that Debian runs the tests' self-contained .NET program under
  Debian's own C library in each mode; the ReleaseSafe job alone, the
  build a release is made with, restores the archive, from which
  `apt` installs in that boot, and the Debug and ReleaseFast jobs leave
  that part out, saying so, `MYOS_USERLAND_APT=0`), and the KASLR
  check, which compares the boots of the run it is in (24 of them here,
  26 with the seed). In Debug `others` leaves `hpet_off` out: the UEFI
  job runs it on the same kernel and the same machine without an HPET,
  and it was half of the longest job. Two parts enable `/dev/kvm` (a
  udev rule: the hosted runners have KVM, and only the device's
  permissions keep the runner's user from it): `tests_kvm`, and the
  Debug `others`, for `userland`'s boots with `dpkg` alone, which then
  run on the runner's own CPU, four of them: the install after the
  removal is all of Debian again, and a sixth boot goes into it. Under
  the emulator a Debug build took 25 minutes over those boots and left
  them out, as it still does on a machine without KVM, saying so.
  Every other scenario of the Debug `others` runs under the emulator as
  before (each names the emulator's CPU itself), and the release
  `others` do throughout, `userland`'s boots with `dpkg` too
  (`MYOS_USERLAND_CPU=max` in those jobs, three boots): the emulator is
  slow and interleaves differently, and that is where timing bugs have
  shown. The step that enables KVM fails those two jobs where `/dev/kvm`
  cannot be used: they would pass with `tests_kvm` skipped or the `dpkg`
  boots left out, a gate that never ran.
  The Debug `others` took just under 7 minutes without those boots
  (2026-12-09) and is expected to take about 10 with them (to be
  measured on its first run; the scenario takes 1 min 30 s with KVM on a
  development machine, and the runners' KVM is nested); the release
  `others` take 11 to 13 minutes, about 4½ of them `userland`. The
  job's limit is 30. In the `tests` part, after
  the suite, the `/tmp` cases are run once more with the cases before
  them filtered out (`MYOS_TEST_CASES="/tmp"`): a case's memory check has
  to hold when the cases it follows do not run (the /tmp case failed its
  footprint check that way, 2026-12-02). A failed job uploads its
  serial logs as `serial-logs-<mode>-<part>`, and a failed `others` job
  what the host served in each boot of `userland` (`served.log`, and
  the whole server's `serve.log`) with the pcap of the boot into Debian
  where its checks failed, as `userland-net-<mode>`, kept 7 days: logs
  only, and the pcap with each frame cut to its 54 bytes of headers
  (`MYOS_USERLAND_PCAP_MAXLEN=54`), so nothing of Debian's packages is
  in it. Until 2026-12-10 the Debug and ReleaseFast `others` ran `apt`
  against the archive too; their runs of `userland` took 68 s (Debug,
  KVM), 175 s (ReleaseSafe) and 160 s (ReleaseFast) then (PR #135), and
  that part is about 2 min 15 s of a release build's under the emulator
  and less of the Debug one's with KVM (the boot into Debian took
  38 s there with it, 2026-12-09), which those two jobs no longer
  spend (not measured after the change).
- **Release ISO** (pull requests): `scripts/test-release.sh`, a release
  built as the release job builds it (`scripts/build.sh --release`) and
  its ISO booted with the release kernel, where every QEMU scenario
  boots the test kernel. The files are the ISO, the kernel with symbols
  and `SHA256SUMS`, and no other; the ISO holds the kernel, Limine, the
  system's image and an initrd of only the drivers, and its command
  line is `root=boot-image` alone. Booted with an empty disk it comes
  to the prompt and says that it runs from memory; nothing of Debian's
  is there (no `dpkg`, no C library: a dynamically linked program put
  in the image for the test cannot start); `userland install debian`
  refuses; `myos-install` installs onto the disk. Then the disk alone
  is booted: the state is over the image and a file is kept. Then, with
  the seed (restored in this job too, a failure without it:
  `MYOS_SEED_REQUIRED=1`), the same disk twice more, so that one run
  takes the released file from an empty disk to a program `apt`
  installed: `userland install debian` at its prompt, from the seed's
  packages made into `.deb` files again and served by the host as the
  scenario `userland` has them (`scripts/test-archives.sh`,
  `tools/net-peer --serve`), installs all 69 with Debian's `dpkg` and
  makes the link; and the boot into it, where the shell is `dash`,
  `dpkg --audit` is clean, the file from before is there, the
  dynamically linked program the ISO could not start runs, and `apt-get`
  updates from the host and installs a small package by name with the
  one it depends on, which runs. It builds
  its own image and takes nothing from the build jobs, so it runs
  beside them. The first two boots take about 3 seconds under the emulator on
  a development machine and the two with Debian 1 min 43 s (94 s the
  install, 8 s the boot into it with `apt`; 105, 106 and 108 s for the
  whole test where it was 3 s, 2026-12-09); the rest of the job's time is its release
  build. Its logs are uploaded as `serial-logs-release-iso` on failure.
  (Until 2026-12-09 this job was `add-glibc`, the test of the tool that
  added a C library to a release image.)
- **Seed** (`.github/workflows/seed.yml`, a workflow of its own): makes
  the seed with `mmdebstrap` (`tools/seed/make.sh`) when that script
  changes in a pull request, and when started by hand, and keeps it as
  its run's artifact `seed-<12 digits of its checksum>` for 90 days; it
  publishes nothing and only reads the repository
  ([development](development.md#the-seed-debians-first-tree), also for
  what to do when the artifact and the cache are both gone). CI's jobs
  only fetch what a run on `main` kept, by the checksum the repository
  pins.
- **QEMU uefi** (Debug only, pull requests): a job of its own -- a job's
  conditions cannot read the matrix -- and split into parts that run at
  the same time, as the BIOS job's are: `tests`, `tests_smp`, `hpet_off`
  and `others`. Every scenario but the KVM one, booted through OVMF's
  UEFI firmware as a machine that never booted before (a fresh VARS
  image every boot; see [above](#qemu-integration-test-scenarios)). The
  parts are split because the long suites chained in one job took about
  19 minutes on one runner, and each part is about as long as a BIOS
  job's. `others` is
  `scripts/test-qemu.sh --except tests tests_smp tests_kvm hpet_off`:
  `tests_fxsave`, `e1000e` (the network cases through the real card's
  driver), the short scenarios (booted at once, as locally), `persist`,
  `image`, `shell`, `seed` and `userland`, and the KASLR check, which compares the boots of
  the run it is in (23 of them here). Debug only: the firmware's boot
  path is one whatever the optimize mode is, and Debug is where the
  kernel's own checks are strongest. The job installs OVMF if the
  runner's image lacks it, and uploads its serial logs as
  `serial-logs-Debug-uefi-<part>` on failure (and `others` what the
  host served to `userland`, `userland-net-Debug-uefi`, as the BIOS
  jobs do; under UEFI that scenario has no boot into Debian, so no pcap).
- **Release** (pushes to `main` only): tags the commit and publishes a
  GitHub release. See [releases](development.md#releases).

Why this shape (measured on PR #60, 2026-12-01, when each mode was one
job): the Debug job took 22 minutes, of which building 3.2, the host
tests 3.3, the QEMU scenarios 14 (one after another: `tests` 5.1,
`tests_smp` 4.8, `tests_kvm` 1.6, `tests_fxsave` 1, `shell` 0.5) and
add-glibc 0.6; ReleaseSafe and ReleaseFast 14 each (QEMU 7.5); coverage 7
(installing kcov 3 of them). The host tests ran four times, in every job,
and every job installed its tools itself. Now the longest path is the
tools lookup, the Debug build (about 4 minutes with packing and upload)
and the Debug `tests` job (about 6 with the download): about 11 minutes,
if runners are free (a pull request takes 23 jobs, the 16 QEMU jobs at
once).

To run one part again, open the run on GitHub and use **Re-run failed
jobs** (or a single job's re-run button): a QEMU job downloads its
mode's build again (the artifact is kept 7 days) and does not rebuild.
`gh run rerun <run-id> --failed` does the same from the command line.
Locally the same parts are `scripts/test-qemu.sh tests_smp`,
`scripts/test-qemu.sh --except tests tests_smp tests_kvm` and so on.

A pull request's checks test its merge with `main` as `main` was when they
ran. If `main` has moved since, bring the branch up to date (which runs
the checks again) before merging: two changes that each pass can still
break each other.

To check that a failing run publishes its serial logs, start the workflow by
hand with **simulate failure** enabled (Actions → CI → Run workflow, or
`gh workflow run ci.yml -f simulate_failure=true`). The QEMU tests then fail
on purpose after running, and each QEMU job uploads
`serial-logs-<mode>-<part>`.

CI uses the same tool versions as development. They are written down in
one file, `tools.versions`, with the checksum of each release archive:

| Tool | Installed in CI by |
| --- | --- |
| Zig | `scripts/install-zig.sh` (binary from ziglang.org) |
| Limine | `scripts/install-limine.sh` (release tarball) |
| QEMU | `scripts/install-qemu.sh` (built from source: the x86-64 system emulator only) |
| xorriso | `scripts/install-xorriso.sh` (built from source) |
| kcov | `scripts/install-kcov.sh` (built from source) |

`scripts/check-tools.sh` compares the tools on `PATH` with that file. Every
`zig build` checks Zig, `zig build test-qemu` checks Limine, QEMU and
xorriso too, `zig build coverage` checks kcov, and `scripts/build.sh`
checks what makes the ISO. Each CI job also checks the tools it restored,
as a step of its own.

- **In CI** (the `CI` variable is set) a missing tool or another version
  fails the job.
- **On a development machine** it prints a warning and carries on, because a
  distribution's packages move on by themselves:

  ```
  warning: tool versions differ from tools.versions (CI uses exactly those):
    qemu: found 11.2.0, want 11.1.3
  ```

  Either install the pinned version (`scripts/install-qemu.sh ~/tools/qemu`,
  then put `~/tools/qemu/bin` first in `PATH`), or move the project to the
  new version. `MYOS_STRICT_TOOLS=1` makes the check fail locally as it
  does in CI.

To move to a new version of a tool, change its version and checksum in
`tools.versions`: the install scripts, the check and the CI caches all
follow from that file. `scripts/test-check-tools.sh` tests the check with
fake tools.

The console font comes from `scripts/fetch-font.sh`. `objdump`, for the
stack frame check, is the one tool taken from the runner's distribution as
the runner has it. The packages from Ubuntu the jobs run with (`fsck.fat`,
`mdir` and `mtype`, `mkfs.erofs` and `fsck.erofs`, and the shared
libraries of the cached QEMU and kcov)
are fetched by the tools job and installed from its cache
(`scripts/ci-debs.sh`), so a run whose caches are there fetches nothing
from Ubuntu's mirror; if they do not install, the script takes them from
the mirror. What building QEMU and kcov needs comes from the mirror, only
when the tools job builds them.

The tools job caches the Zig toolchain, Limine, and the QEMU, xorriso and
kcov builds (keyed on `tools.versions` and the install script, so a version
change rebuilds each once; QEMU takes several minutes to build when its
cache is empty), the C library, the fixtures (keyed on their sources, their
script and `tools.versions`) and the Ubuntu packages. The jobs that
compile (host tests, coverage, the builds and the release test)
each cache the Zig build cache `.zig-cache`. The build cache is keyed on job, build mode,
`tools.versions` and `build.zig` only, not on the sources: what it saves is compiler-rt,
the build runner and unchanged programs (about 80 s from nothing), while the
kernel is recompiled on every change anyway. A commit that changes `build.zig`
therefore builds from an empty cache once per job. Zig's cache is
content-addressed, so a restored cache never gives stale results. The release
job builds from an empty cache on purpose. To change the Zig
version, update its version and checksum in `tools.versions`.
