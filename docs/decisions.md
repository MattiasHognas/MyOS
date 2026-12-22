# Decisions

What MyOS stands on, and why: each decision as it stands today, what was
considered instead, what it costs or leaves open, and where it shows in
the code. It is ordered by subject. A decision that is changed is
rewritten here, with the date and a clause about what it replaced. How
a task went, with its measurements before and after, is in git and the
pull requests; what things cost today is in
[development](development.md#measured-against-linux), and how they are
tested in [testing](testing.md).

The research behind the larger decisions (what Linux and others do, with
sources) is in [research](research.md). A decision about something not
built yet says so. Where a decision leaves a limit, the limit is stated
here as it is; what is to be done about it is in the
[roadmap](todo.md) and nowhere else.

Contents:

- [Principles](#principles)
- [Security](#security)
- [Mount tables and roots](#mount-tables-and-roots)
- [Processes, threads and scheduling](#processes-threads-and-scheduling)
- [CPUs and time](#cpus-and-time)
- [Memory and the kernel stack](#memory-and-the-kernel-stack)
- [I/O as completions](#io-as-completions)
- [The network](#the-network)
- [Names and the VFS](#names-and-the-vfs)
- [The system on a disk and the overlay](#the-system-on-a-disk-and-the-overlay)
- [Storage: myfs, the page cache and what is promised](#storage-myfs-the-page-cache-and-what-is-promised)
- [Devices and drivers](#devices-and-drivers)
- [The display and the desktop](#the-display-and-the-desktop)
- [Debian as a temporary userland](#debian-as-a-temporary-userland)
- [Versions](#versions)
- [Testing and CI](#testing-and-ci)

## Principles

### The ABI is Linux's; what is behind it is my own

What a program can see (system calls, `/proc`, error values, file
formats) follows Linux, so unmodified programs run (2026-11-28). What is
behind it follows the [research](research.md) where it has something
better.

- The native system-call ABI is Linux's x86-64 one, for MyOS's own
  programs too (2026-11-23): no translation layer, only the 64-bit
  `syscall` instruction (no `int 0x80`, no x32). Calls of MyOS's own
  have numbers above Linux's range ([syscalls](syscalls.md)).
- MyOS says it is Linux 6.1. A program is offered what that version has
  and gets a clean `ENOSYS` for what is missing; runtimes choose their
  fallbacks by the exact error.
- Where Linux's behaviour is a matter of choice, Linux's is taken.
  Where Linux's manual pages and its code part, the code is followed,
  and the test's model says so.
- A kernel interface is made for the program that asks for it, as Linux
  has it, never for one distribution's copy of that program.

### No kernel resource is sized above Linux's

A cache, a table or a limit of the kernel's takes no more memory than
Linux's takes for the same job on the same machine, and a default limit
is never more generous than Linux's. Where I chose a smaller size, the
decision says what that costs (the local ports' counters, the page
cache's dirty thresholds, tmpfs's limits, myfs's cache of inodes). The
kernel stack is the first case: 16 KiB, as Linux's
([below](#the-kernel-stack-is-16-kib)).

### Linux's filesystem layout

The Filesystem Hierarchy Standard with a merged `/usr` (2026-11-26),
because programs have those paths written into them
([architecture](architecture.md#the-filesystem-layout)). No top-level
directory of MyOS's own is seen at `/`.

### A program a distribution has is taken from the distribution

It is not written again (2026-11-30). The real `curl` with its
libraries, installed by `apt`, took the place of MyOS's own (removed
2026-12-10). `ping` and `nc` stay MyOS's own (`app/bin/`): they are
asked for in the base image, before any userland is installed, and they
are small where `curl` was not.

### Performance is measured against Linux on the same machine

Benchmarks run under KVM against Linux on the same machine, not on real
hardware (2026-11-28; `tools/bench`). No performance claim without
numbers, which are kept in [development](development.md#measured-against-linux);
the rules for a fair comparison are in
[research](research.md#measuring-fairly). Speed is never bought with
correctness or durability.

The benchmark's disk is `cache=none,aio=native` with a volatile write
cache, so neither guest has the host's page cache under it and `fsync`
means the host's disk for both; each virtual CPU has a physical core of
its own ([development](development.md#measured-against-linux) has the
procedure).

## Security

### Security by design: views, rights and the network grant

Decided 2026-11-27. A process gets what its launcher gave it and nothing
else, from the start. Linux has ambient authority (anything can name
anything, and a check decides) and got its confinement one layer at a
time, each working around the one before; MyOS has these three from the
beginning:

- **Views**: what a process can name. A view lists the paths a process
  sees, its root, its mount table, the users and groups it may take and
  the abstract socket names it may bind. A child inherits its parent's
  view, and a view can only be narrowed (`src/kernel/view.zig`; Plan 9's
  namespaces are the model).
- **Rights on descriptors**: each entry of the descriptor table carries
  what may be done through it; `dup` and passing it to another process
  can only narrow it (`process.zig`; Capsicum, Zircon's handles), and
  the giver can take the open file back from every copy (`revoke.zig`).
- **The network as a grant**: binding, connecting and listening only as
  the grant allows, by port and address, from the first socket
  (`netgrant.zig`). It was cheap to build with the first socket and
  would have been costly to retrofit.

A denial is a clean error, never a signal: `ENOENT` for what a view
does not show, `EACCES` for what the grant refuses. A view that denies
by default must still hold what every program opens at startup.

Profiles (a short declaration of a view, limits and the grant, applied
to a program at `execve` from outside it) are built
([below](#profiles-come-before-the-first-desktop)), and so are rights taken
back from a running process
([below](#rights-are-taken-back-through-the-open-file)). Besides profiles, a process narrows itself, or
its launcher narrows itself before `execve`, with the calls of MyOS's
own ([syscalls](syscalls.md)).

### Two layers: Linux's access control as ABI, views around it

Decided 2026-12-08; it replaced "no users in the kernel: the identity
is the profile" of 2026-11-27, under which identities were a picture
programs could believe and permissions were not enforced. With Debian
as the userland that no longer held: who may do what is something its
programs see and act on (`apt` gives up user 0 for `_apt`; `sudo`,
`su` and `unix_chkpwd` are set-ID programs; D-Bus and polkit decide by
a socket's peer; `bwrap` and browsers make sandboxes of namespaces and
seccomp). By the first principle it is ABI.

- Linux's model is built whole, as Linux has it, and enforced: a file's
  owner, group and mode, set-user-ID programs, capabilities, peer
  credentials, a mount table a process can make its own, and, when a
  package needs them, seccomp filters, Landlock and user and process-ID
  namespaces. A refusal a program meets is one it would meet on Linux.
- Views, rights and the network grant stay MyOS's own, as an outer
  layer that can only refuse more, as a security module is to Linux's
  own checks. The view is asked first.
- Nothing of Linux's is built by means of them: not a bind mount as a
  move of a view, not seccomp as rights, not Landlock as a view. Each
  did not fit (a filter looks at arguments; a Landlock rule is of a
  directory, not a name, and refuses with `EACCES` where a view says
  `ENOENT`), and a model of my own for them has nothing to be tested
  against.
- User 0 inside a view is user 0 of that view: a view is not widened
  by an identity. `sudo` as Debian ships it is the way to install.

Chosen over permissions enforced without set-user-ID programs (a way of
MyOS's own to gain rights, which Debian's `sudo`, `su` and `pkexec`
would not use) and over views as the only boundary, which Debian's
desktop packages were expected to break on. Others met the same:
Fuchsia's Starnix keeps Linux's credentials as Linux does, with
Fuchsia's capabilities around the whole; Microsoft left WSL 1's
translation onto NT's model for a real kernel.

The code: `cred.zig` and `permission.zig` for Linux's layer,
`view.zig`, `viewids.zig` and `netgrant.zig` for the outer one.

### A view never grants what Linux denies

Decided 2026-12-13. A user who could move `/etc` (or the loader's
directory, or `pam.d`) and then run `su` would be user 0, as a `chroot`
by anyone was on old Unix. On Linux an unprivileged caller changes what
it sees only in a user namespace of its own, where a set-user-ID
program of another user gives nothing.

So a view narrowed or moved by a caller without `CAP_SYS_ADMIN`
(`myos_view`, `myos_view_move`, `myos_names`, `myos_ids`) is marked
(`view.markNosuid`), every view made from it inherits the mark, and in a
process with it the set-ID bits count for nothing, as under a `nosuid`
mount (`process.execCred`). A `chroot` or `pivot_root` by a caller with
the capability keeps them, as on Linux.

Chosen over refusing the calls to users (a launcher of a user's own
needs them) and over a check of what was moved (`/etc` is not the only
place a set-user-ID program trusts).

### A view is the process's, and narrowing covers every thread

A view is what confines a process, and its threads share one memory.
So a narrowing by one thread narrows the view of every thread of the
process, all or none (`process.narrowAll`), also of a thread that has a
view of its own for its mounts
([below](#a-thread-can-have-its-own-mounts-root-working-directory-and-umask)):
a thread cannot keep a wider view by having unshared first
(2026-12-14). Linux's own confinements (Landlock, seccomp) are a
thread's alone unless asked for all of them.

### Views go by names; a file is an object

Decided 2026-12-08. Linux's model is of objects: a descriptor follows a
`rename`, a permission is of the directory and file reached. A check on
one walk with the change on another is the race Janus met (Garfinkel,
"Traps and Pitfalls", 2003). So the walk hands out objects and every
call acts on them ([Names and the VFS](#names-and-the-vfs)).

Views stay on names. A name is how a program finds a file and a fair
thing to confine by, but not what a file is; such a layer holds only
while the confined cannot rearrange the names, which is why a view's
paths are the outer limit of every mount table.

### Credentials are each thread's

As Linux's (2026-12-09). A thread has its own real, effective, saved
and filesystem user and group, and its own reference to a list of
supplementary groups (`cred.zig`, `Thread.cred`). The `set*id` calls
change the caller's alone; what others see of a process is its main
thread's.

glibc and musl make each `set*id` call on every thread in turn, and
that is safe only with each thread's own set: on a shared set, the
threads after the first would make the call under the privilege the
first one's gave, with another result. Chosen over one set for the
process, which was simpler and is what MyOS had.

- The rules are Linux's, from `kernel/sys.c` and
  `security/commoncap.c`.
- Supplementary groups are kept sorted, up to Linux's 65536, in a list
  shared by a count of references, so a process costs no more than on
  Linux.
- `execve` says `AT_SECURE` when the effective user or group is not
  the real one. A process is not dumpable from a change of an effective
  or filesystem ID until the next `execve`, and its `/proc/<pid>` is
  user 0's meanwhile.
- Who may signal whom is Linux's `kill_ok_by_cred`, and `SIGCONT`
  within the session.

### Capabilities: every privilege is asked by its capability

As Linux (2026-12-10). A thread has a permitted, effective,
inheritable, bounding and ambient set, the secure bits and
`no_new_privs` in its credentials (`cred.Cred`, copied into each thread
where Linux shares a larger `struct cred` by reference). A privilege is
asked by its capability (`cred.capable`), never by "effective user 0".
User 0 has every capability unless it gives some up.

- The rules are Linux's (`security/commoncap.c`,
  `kernel/capability.c`): what the `set*id` calls, `execve`, `capset`
  and `prctl` do to the sets. A permitted set that grows at `execve`
  makes the process not dumpable.
- Every place where MyOS decided by its own rule what Linux decides by
  a capability was gone through against capabilities(7) and is asked as
  Linux asks it: hard limits (`CAP_SYS_RESOURCE`), `setpriority` and
  real-time scheduling (`CAP_SYS_NICE`), locked memory
  (`CAP_IPC_LOCK`), raw sockets (`CAP_NET_RAW`), ports below 1024
  (`CAP_NET_BIND_SERVICE`), `mount` and its kin (`CAP_SYS_ADMIN`),
  `chroot`, `reboot`, device nodes, route netlink. The per-call rules
  are in [syscalls](syscalls.md).
- Locked memory is counted by region, not by process: a region knows
  whether it is locked (`vm_regions.Region.locked`), so `munmap`,
  `mremap` and `fork` keep the count right with what the list already
  does.
- `sethostname` and `setdomainname` need `CAP_SYS_ADMIN` and no view:
  the names are the machine's (`uts.zig`).

A file keeps no capabilities: there are no extended attributes, so
`execve` takes a file's sets as empty.

### Permissions are checked in one place for each kind of call

As Linux's (2026-12-13). A file's owner, group and bits decide who
reads, writes, runs and searches it, by the filesystem user and group
and the supplementary groups, with `CAP_DAC_OVERRIDE` and
`CAP_DAC_READ_SEARCH` as Linux's `generic_permission` has them
(`cred.permission`). The checks are in one file (`permission.zig`): the
walk searches each directory, `open` reads or writes, making and
removing a name writes and searches its directory, and so on, as
[syscalls](syscalls.md) lists them.

- User 0 with its capabilities is asked nothing: the walk looks once
  whether its caller is checked at all, so user 0's calls cost what
  they did.
- The calls that do not walk are checked as the ones that do:
  `fchdir`, a descriptor opened again through `/proc/self/fd/<n>`, a
  Unix-domain socket's `bind`, `connect` and `sendto`.
- A relative path that cannot start at the directory it is relative to
  is walked from the root, and the directories above are searched too:
  stricter than Linux, which never looks at them.
- Debian turns on `fs.protected_hardlinks` and `protected_symlinks`.
  MyOS has them always, with no sysctl to turn them off. As on Linux no
  capability overrides the second: user 0 is refused another's link in
  `/tmp` too.
- `/proc/<pid>` is owned as Linux's: by the process's effective user,
  by user 0 while it is not dumpable. Another process's `maps` is read
  only by who may trace it (`cred.mayTraceRead`).
- A FAT32 volume's owner, group and modes are its mount's options, as
  Linux's `vfat`.

### Set-user-ID and set-group-ID programs run as Linux runs them

Decided 2026-12-10 (`cred.exec`); it took back "MyOS has no setuid
programs". The bits count for nothing with `no_new_privs`, under a
`nosuid` mount (kept with each mount, `vfs.MountFlags`), for a script
(the interpreter's bits are asked), in a view marked as above, and
where the process's view lists its users and leaves out the ID the
bits would give: a process never holds an ID its view leaves out.

- A write, a truncation, `fallocate`, `sendfile` and `copy_file_range`
  into a file clear its set-ID bits unless the thread has `CAP_FSETID`.
- `chown` gives the new owner and clears the bits in one change of the
  filesystem (`vfs.Fs.set_owner` takes `clear_setid`). Owner first and
  bits after would leave a moment in which an `execve` runs as the new
  owner.
- `chmod` and `chown` are decided by the object changed
  (`vfs.setModeChecked`, `vfs.setOwnerChecked`), not by a path read
  before; the filesystem refuses the change if the name names another
  object by then, and the call walks again. The mode and owner are
  read and then set in two steps of the filesystem, so another change
  of the same file between the two is not seen, where Linux decides
  under the inode's lock.
- `execve` asks the view again once it has ended the process's other
  threads (`execCredStands`), so a narrowing by another thread while
  the program was read cannot leave it with an ID or with bits the view
  no longer allows; if the answer changed, the program is built again.
  Chosen over refusing a narrowing while an `execve` is under way.

### A view's list of users and groups stays, and `chown` asks it

Decided 2026-12-10. Linux's rule says who may give a file to whom. The
list a view keeps (`viewids.zig`, `myos_ids`) still refuses what a
profile needs refused: a server that is user 0 inside its view would
take any identity and give files to anyone by Linux's rule alone. So a
user or group the view does not list is `EPERM` for the `set*id`
calls, a set-user-ID program's `execve` and `chown`, `CAP_CHOWN` or
not. Chosen over dropping the list.

### Who is at the other end of a Unix-domain socket

As Linux tells it (2026-12-10). `SO_PEERCRED` and `SO_PEERGROUPS` give
the peer as it was when the connection was made, kept with a reference
to the groups' list (`unix.zig`, `scm_creds.zig`): a client that
changes its IDs afterwards does not change what the server reads,
which is what D-Bus and polkit decide by. `SCM_CREDENTIALS` is Linux's
`scm_check_creds`.

A stream here is bytes in one buffer, not Linux's list of messages.
Where the sender changes, a mark is kept (sixteen unread at most for
an end), and a read with `SO_PASSCRED` ends at it. Chosen over a
message list for streams, which would cost every write a record
whether anyone asks or not.

### Rights are taken back through the open file

Decided 2026-12-15 (`kernel/revoke.zig`). A right handed to a process
is a descriptor, and every copy of it (`dup`, a child after `fork`,
`execve`, one passed over a Unix-domain socket) is a descriptor on the
same open file. So the open file is the handle the giver empties: once
it is revoked, every one of those descriptors loses it at once, in
every process, with nothing to find and nothing to visit.

What others do:

- **Linux's `EVIOCREVOKE`** (`evdev.c`, `evdev_revoke`): of one open
  file of an input device, by any holder of it, for good. Its client
  gets no more events and lets go of a grab; `read`, `write` and
  `ioctl` are `ENODEV` (a reader waiting is woken with it), `poll` says
  `EPOLLHUP | EPOLLERR` (and `EPOLLIN` while events are left). logind
  and seatd revoke a compositor's input devices so at a seat switch.
- **Linux's DRM master** (`drm_auth.c`): a right of one open file of a
  card, not a revoke of it. `DRM_IOCTL_DROP_MASTER` by the master (its
  opener, or a caller with `CAP_SYS_ADMIN`) leaves the file open and
  usable; its mode-setting calls are then `EACCES` (`drm_ioctl_permit`
  for `DRM_MASTER`), the rest go on, and `DRM_IOCTL_SET_MASTER` gives it
  back. The buffers it mapped stay mapped. A seat manager drops master
  on its own descriptor of the compositor's open file.
- **The BSDs' `revoke(2)`**: of a path (a terminal, a character
  device), by its owner or root: every descriptor open on that file, by
  anyone, becomes dead; a read of a character device gives the end of
  file, other calls fail, `close` works.

What MyOS does:

- **`myos_revoke(fd)`**, of any open file, needs the descriptor's
  `revoke` right. Every descriptor starts with it, and as every right
  it is only narrowed; a giver keeps it and hands on a copy without, so
  the receiver cannot take the open file back from the giver. The
  calls that go through a descriptor to its object (`read`, `write`,
  `ioctl`, `mmap`, the socket calls and the rest) are `ENODEV` from then
  on, Linux's answer for a device that went away; those that only
  describe the descriptor (`fstat`, `fcntl`'s flags, `dup`, passing it
  on, `/proc/self/fd`) and `close` still work. `poll` and `select` say
  `POLLHUP | POLLERR`, `epoll` `EPOLLHUP | EPOLLERR` (with an edge for
  edge-triggered watches), and a watch can still be added. A second
  revoke is `ENODEV`. It is never undone.
- **A call under way** ends. Each thread names the open file of the
  call it is in (only compared, never followed); the revoke marks every
  thread that names it and wakes it, its wait ends as for a signal, and
  the call fails with `ENODEV` where it would have said `EINTR`. What it
  had already moved stays moved. `poll`, `select` and `epoll` waiting on
  the object are woken by its readiness source.
- **A mapping already made stays**, and a new one through the
  descriptor is refused (`ENODEV`). What a mapping shows is memory, not
  the right that let it be made, and on Linux neither `EVIOCREVOKE`
  (nothing to map) nor dropping DRM master takes one away. Chosen over
  taking the pages out of every process that mapped through the open
  file, which needs every mapping to know its open file and costs a
  visit of every address space, for nothing the two Linux cases do. The
  exception is a device handed to a process (below): there the
  registers are the right.
- **`EVIOCREVOKE` is this revoke**, as Linux's in every answer: by any
  holder of the descriptor (as on Linux, without the `revoke` right),
  `EINVAL` for an argument that is not 0, `ENODEV` the second time;
  events left in the ring are still told by `poll` and never read.
- **DRM master** is as Linux's, untouched: a right of the open file
  that every copy shares, which `DROP_MASTER` and `SET_MASTER` move. A
  DRM open file revoked outright (by a seat manager, with `myos_revoke`)
  stops being master as at its `close`, and the console has the screen
  again unless another file shows something.
- **A PCI device handed to a process** (`kernel/pcidev.zig`) revoked is
  stopped at once (its messages, DMA and decoding off, its IOMMU domain
  taken down), not at the driver's last `close`. Its mapped registers
  stay mapped but no longer reach the device, and a page of them not yet
  touched faults; the device is given back, and can be claimed by
  another driver, when the last of those mappings is unmapped, closed
  or not. Chosen over taking the mappings out of the driver's address
  space, which the rest of MyOS has no way to do yet.

Compared to Linux: Linux revokes only an input device's open file;
MyOS revokes any, and ends any call waiting on one. Revocation takes
back the open file, not what the process may open by itself: a node it
can open, it can open again, through `/proc/self/fd` too, by the usual
permissions and its view. The BSDs revoke by path, every opener at once;
here it is one grant, whoever holds copies of it.

### What belongs to a view, and what is the machine's

- Abstract Unix-domain names belong to a view (2026-11-30): each view
  has its own list (`myos_names`) and nothing crosses between views. A
  launcher hands its child a connected socket, or uses a path.
- System V shared memory is one table for the machine (decided
  2026-12-13; `shm.zig`): a segment is found by key and by ID from any
  view, with its owner's mode and Linux's capabilities to refuse. The
  target is segments seen only in the view that made them, as abstract
  names are, with the first profile of a program that uses them.
- Who may change the machine's network (2026-11-30; settled 2026-12-20,
  confirmed now the profiles exist): both, as access control is two
  layers. Linux's effective user 0, of the socket's opener and the
  sender, is the ABI base, for programs that check for root; the network
  grant's `CONFIGURE` rule is MyOS's outer layer that only refuses more,
  confining a process with a grant to its rules (`netlink.zig`). The
  grant is by address -- addresses and routes, Wi-Fi being the user 0
  rule's. Reading needs nothing, as on Linux: a confined process sees
  every interface in the dumps, the grant confining its actions, not its
  view.

### Device nodes

Devices are nodes, opened by their number (2026-12-08). `/dev` is a
filesystem in memory as Linux's devtmpfs (`fs/devtmpfs.zig`,
`devices.zig`), a filesystem keeps a node as it keeps a FIFO, and an
`open` goes by the node's type and number: `udev`, `debootstrap` and
`bwrap` make and expect nodes. Chosen over the kernel's names found
under any view's root with no nodes.

- A node opens by its number wherever it is, so one made inside a view
  would reach a device the view hides. Making a character or block
  device's node needs `CAP_MKNOD` and no view. A node made before stays
  a node: a view that shows it shows its device, as a descriptor passed
  in would.
- The input devices' nodes and the display's (`/dev/input/event<n>`,
  `/dev/dri/card0`, `/dev/dri/renderD128`) are root's with mode 0600, as Linux's devtmpfs
  makes them (2026-12-13). The group `input` and 0660 come from udev's
  rules on Linux, and the kernel cannot know that group.

### Profiles come before the first desktop

Decided 2026-12-14; it was "after a first desktop has run"
(2026-12-08), and before that "profiles before graphics" (2026-11-27).
Views, rights and the network grant are why MyOS is not Linux, and
until a program is started with a profile it did not write itself
nothing runs confined. A compositor and its clients are the first
programs worth confining, and a desktop built first would have every
program of it fitted afterwards, which is the retrofit the model was
made to avoid.

What a session needs (what a compositor, its programs, D-Bus and a
portal open and whom they start) cannot all be known ahead of one. So
the mechanism and the profiles for programs that run today come first,
and the "graphical app" and "compositor" profiles are written from
what is known and corrected against the first session that runs.

The mechanism is built (`src/kernel/profiles.zig`,
`src/kernel/profile_apply.zig`, the loader `app/bin/profiles.zig`); how
it works is under "How a profile works" below. What was decided:

- **The kernel applies a profile, by the program's path, at `execve`**
  (2026-12-14): whoever starts the program, and with no way past it.
  The kernel finds the path in a table and narrows the process where
  it handles the set-ID bits, as AppArmor attaches a profile. Chosen
  over a launcher put in front (a program started straight from a
  shell would run with none) and over both.
- **A profile is a short text file for a program, in a directory**
  (2026-12-14): a line for each thing granted, and a line that builds
  on a ready profile; pledge's and unveil's words are the model. The
  machine's own are in `/etc/myos/profiles`, what packages bring in
  `/usr/share/myos/profiles`, and a program in user space reads them
  and loads the kernel's table at boot and when one changes. Chosen
  over a note in the program's file (unmodified programs carry none,
  and a person could not change one) and over one file for all.
- **A program with no profile of its own gets a default by who runs
  it** (2026-12-14): a person's programs their home, the system's tree
  read-only, `/tmp` and the network; user 0's programs are not
  narrowed, so `apt` and `dpkg` work as they do. With a session, the
  default is the session's view (below). Chosen over no confinement
  until a profile is written, and over denying by default, under
  which Debian's programs would not run.
- **What shows it first** (2026-12-14): `curl` and a Go server held to
  their network and files; a person's shell and commands that cannot
  write the system or read another's home where Linux's permissions
  would let them; the tests' .NET program in its ready profile; and a
  program that reads a person's keys and sends them out, which works
  on Linux as that person and is refused twice here.
- **The file is a few plain lines, by purpose** (2026-12-14): files to
  read, files to write, the network, limits; about ten words in all,
  and a word is added when a real program needs it. A profile is to be
  read and reviewed by a person. Chosen over detailed rules with
  patterns for paths and system calls as AppArmor's, which grow long
  and hide mistakes, and over a structured format, which is more to
  read for the same content.
- **A script gets its own profile if it has one, else its
  interpreter's** (2026-12-14): the kernel has the script's path at
  `execve`. Chosen over the interpreter's always (every Python program
  would share one, as wide as the widest) and over refusing a script
  with none.
- **A changed profile is for programs started after it** (2026-12-14):
  a running program keeps what it started with, so nothing changes
  under it in the middle of its work. Rights taken back from a running
  process are their own mechanism
  ([above](#rights-are-taken-back-through-the-open-file)).
- **Only user 0 loads the table**, through one loader, at boot and on
  request (2026-12-14). A person can narrow their own programs when
  starting them and widen nothing.
- A profile is applied from outside the program, at `execve`, and must
  not hang on who starts the program: under an unmodified compositor
  that is the compositor or a shell, not a launcher of MyOS's.
- **A program with no profile of its own runs with its session's
  view** (2026-12-07): the person's home, the system's tree read-only,
  the session's sockets, which everything started in the session
  inherits. So a program installed with `apt` works as on Debian and
  cannot change the system, and a narrower profile is added where one
  is written.
- Beside the ready profiles for a .NET program, a Go server and a
  command there is a "graphical app" profile and a "compositor" profile
  (the display and input devices; no network), decided 2026-12-01
  ([research](research.md#graphics-and-the-desktop)). They are written
  from what is known before a session has run: the "graphical app"
  has the session's directory and no devices. Its target is one
  Wayland connection, made and tagged by the launcher through
  `security-context-v1`, and a render node only if the GPU is granted.
- The system's tree is to be kept from a person's programs twice over
  (2026-12-07): their session's view has it read-only, and permissions
  are enforced, which they are today. A stand-in for `sudo` with a
  right of a profile is not built: the way in is Debian's own `sudo`,
  `su` and `pkexec` (2026-12-08).

### How a profile works

**The file.** A profile is a text file of lines; `#` starts a comment.
The words:

| Line | Meaning |
| --- | --- |
| `use NAME` | everything the ready profile `NAME` gives, and this file's lines with it |
| `read PATH...` | these paths, and what is below them, can be seen, read and run |
| `write PATH...` | these can be changed too (and so seen) |
| `net none` | no network (also what `use` gave) |
| `net connect TARGET...`, `net listen TARGET...` | connect to, or bind and listen at, `any`, `ADDR[/BITS][:PORT[-PORT]]` or `:PORT[-PORT]` |
| `names PREFIX...` | the abstract socket names it may bind and reach |
| `limit files N`, `limit memory N[K\|M\|G]`, `limit processes N`, `limit gpu N[K\|M\|G]` | ceilings on open files, memory, the processes it starts and the GPU's memory its buffers hold |

A path is absolute and plain (no `.`, `..` or `//`), or `~` and one
below it: the home of the user who runs the program, from
`/etc/passwd` when the table was loaded, or `$XDG_RUNTIME_DIR` and one
below it: the runtime directory of that user, `/run/user/<uid>`
([a session at login](#a-session-at-login)). A program of a person's
session may write there and in no other person's. A profile without a `net`
line has no network, without `names` no abstract names. `use` goes
four deep at most; a file's own limits win over those it uses.

**Where the files are.** A program's profile is in
`/etc/myos/profiles` (the machine's) or `/usr/share/myos/profiles`
(what packages bring) at the program's path below the directory:
`/etc/myos/profiles/usr/bin/curl` for `/usr/bin/curl`. Where both
have one, the machine's wins whole. The path is the one the kernel
runs, links followed (`/bin/sh` is `/usr/bin/sh`'s). A file directly
in one of the directories is a ready profile, named by its file name;
the machine's wins there too. The ready ones are `command`,
`dotnet-app`, `go-server`, `graphical-app` and `compositor`
(`app/profiles`).

**The loader and the kernel.** `profiles` (`/usr/lib/myos/profiles`,
linked as `/usr/sbin/profiles`; `init` runs it at boot) reads both
directories and gives the kernel one table with `myos_profiles`
([syscalls](syscalls.md)): every program's profile with its `use`
chain merged in, the homes of `/etc/passwd`'s users, and the entries
of `/` but `/home`, `/root` and `/lost+found` (a person's system
tree). The kernel checks the table all through and swaps it whole for
the one it had; a program started after gets the new table's
profiles, a running one keeps what it started with. Only user 0
(`CAP_MAC_ADMIN`) loads, and not from a process a profile holds.
Profiles are on once a table is loaded; `profiles off` loads an empty
one, under which nothing is applied.

**A wrong file.** The loader reads a file whole: a wrong line, a `use`
of a ready profile there is none of, or a chain too deep leaves out
that file only, said on standard error with its line and what is
wrong (`profiles: /etc/myos/profiles/usr/bin/x: line 3: ...; left
out`); the rest loads and the loader exits with status 2. A program
whose file was left out runs as if it had none. The kernel refuses a
table that is not one whole (`EINVAL`), and the one it had stays.

**What the kernel applies, at `execve`.** After the set-ID bits are
handled, the kernel looks up the program's path in the table; for a
script with no profile of its own it looks up its interpreter's. With
none, a program whose effective user ID is a person's (1000 to 59999)
gets the default: the system tree and its home to see, its home, its
runtime directory, `/tmp`, `/var/tmp`, `/dev` and `/proc` to change, its network as it
was. User 0's programs and the system's users' get no default; a
profile of their own holds them as anyone's. What a profile gives is
made from what the process had and is never wider:

- the paths it may see are the intersection of the profile's `read`
  and `write` paths with the view it had; the paths it may change the
  intersection of its `write` paths with the write limit it had. A
  path outside the write limit behaves as on a read-only mount
  (`EROFS`), for the owner and user 0 too; a path outside the view is
  not there (`ENOENT`).
- its network grant is the intersection of the profile's rules with
  the grant it had (`EACCES` outside it).
- its limits are the smaller of the profile's and what it had.

The same profile applied again (a program that runs itself) changes
nothing. The set-ID bits work as before inside the view: a set-user-ID
program run from a held process is held as much, and a profile cannot
widen anything `no_new_privs` or a view set before. If what the
profile gives cannot be made (no memory), `execve` fails and the
program does not run; it never runs unconfined.

### A session at login

Decided 2026-12-15. A person logs in through MyOS's own `login`
(`app/bin/login.zig`), not Debian's `login`, PAM or `elogind`: what
a session needs is small, MyOS's own desktop will need it too, and
it stays when Debian is taken away.

**The password.** `login` reads `/etc/passwd` and `/etc/shadow` in
Linux's formats and checks two of crypt(5)'s hashes, in Zig
(`app/pwhash.zig`): yescrypt (`$y$`, what Debian 13's `passwd` and
`chpasswd` write) and SHA-512 crypt (`$6$`, the one before it).
yescrypt is taken as its reference code computes it, without a ROM,
up to 256 MiB of memory; others (MD5, bcrypt, DES) are refused, as is
an empty or locked field. The result is compared in constant time. A
wrong password, or a name there is none of (which pays for a hash too),
is answered after three seconds, and after three tries `login` ends,
as Debian's does. Its tests take their hashes from Debian's own
`chpasswd` and `openssl passwd`.

**The session.** As Linux's audit has it: `/proc/<pid>/loginuid` and
`sessionid`, inherited at `fork`. `login` writes the person's user ID
to its own `loginuid` before it starts the shell, and the kernel gives
it a new session ID with it. A person cannot change either: while
`loginuid` is set, writing it needs `CAP_AUDIT_CONTROL`, so a program
of the session cannot leave it by `setsid`, a new process group or a
double fork. That stands in for logind's cgroup, which holds the
session's processes the same way: chosen because the marker is
Linux's own and is all ending a session needs; a cgroup for each
session would bring the hierarchy's controllers, which nothing here
asks for.

**The end.** When the person's shell ends, `login` ends the session
with `myos_end_session` ([syscalls](syscalls.md)): the kernel sends
`SIGKILL` to every process of the session in one step, under the
process tree's lock, and from then a process of it forking makes
nothing, so a fork loop cannot keep it alive (a loop of `kill` over
`/proc` can lose to processes that fork a new ID before the old one
is killed). `login` calls it until no process of the session is left;
it does not give up, and says on standard error every ten seconds that
it is still waiting. Only then is the runtime directory looked at, so
it is never taken from under a program of the person's, and the
person's next login does not share it with one: `login` holds the
terminal until the end is done.

**The runtime directory.** `/run/user/<uid>`, as logind makes it: a
`tmpfs` of its own (in memory, `nosuid`, `nodev`), the person's with
mode 0700, at most a tenth of the memory (logind's
`RuntimeDirectorySize`; past it `ENOSPC`), mounted at the person's
first session and unmounted after the last one ends (no process with
their `loginuid` left). `login` sets `XDG_RUNTIME_DIR`,
`XDG_SESSION_ID`, `XDG_SESSION_TYPE=tty` and `XDG_SESSION_CLASS=user`,
then `HOME`, `SHELL`, `USER`, `LOGNAME`, `PATH` and `TERM` over
`/etc/environment`'s, the groups of `/etc/group`, and starts the
shell as a login shell in the home. The person's programs get the
default profile's view (above): their home and runtime directory to
change, no other person's; a profile can narrow it to the runtime
directory's socket or nothing.

Left out, compared to Linux: logind's D-Bus interface (who is logged
in, `loginctl`), lingering, and a seat of its own (`seatd` holds it).

### A login on the console

Decided 2026-12-16 and 2026-12-20. `init` starts MyOS's `login` on the
console at boot, where a Linux distribution starts a getty, and starts
it again when the session ends; there is no root shell without a
login. Root's password is never one a release ships:

- **The live system** (MyOS started from its ISO, running from memory
  with nothing kept) logs root in on the console without asking
  (`login -f root`), as Arch Linux's ISO does: there is nothing on it
  to protect, and nothing typed there is kept.
- **An installed disk**: `myos-install` asks for root's password,
  typed twice with the echo off, as Debian's installer does, and
  writes its hash (yescrypt, Debian's default) into the new state's
  `/etc/shadow`. `--root-password-file` gives it for tests and
  scripts.
- **A kept system whose root has no password at all** (`x` and no
  `/etc/shadow` line: installed without one, or a developer's disk):
  the console's `login` has one chosen, typed twice, before the
  session. A locked password (`*`, `!`) stays locked. Whoever is at
  the console first chooses it; whoever is at the console can start
  the machine from the ISO anyway.

`/run` is a `tmpfs` that `init` mounts at every boot, as on Linux:
what a running system leaves there (sockets, process IDs, the
runtime directories) is not kept to the next boot, and the live
system's read-only image has a place for a session's runtime
directory.

**Accounts under Debian.** Debian's tree has its own `/etc/passwd`,
with `root:*` (never set) and no `/etc/shadow`, and laid over the root
it hides MyOS's. So when MyOS makes the tree (`userland install
debian`, and `seed` at the first boot), it carries MyOS's accounts
into Debian's files in Debian's formats (`pwhash.carry`): the accounts
and groups Debian lacks, and root's password where Debian's was never
set, so the password that logs in on MyOS logs in on Debian, as
Debian's installer writes the one it was given. Debian's own entries
are kept. MyOS's files are not changed, and are as they were when
Debian is removed. Chosen over sharing one set of files between the
two (as `/root` and `/home` are shared): `shadow-utils` writes
`/etc/passwd` by renaming a new file over it, which a file mounted in
its place does not take.

**Tests.** The test image alone has accounts with known passwords
(`tests/image/`): root, and `test`, a person (user ID 60100, above
Debian's `UID_MAX`, so the first person a scenario makes with
`useradd` is still 1000). Every scenario that types at the console
logs in first (`#login`), as root where it needs root.

Left out, compared to Linux: a `passwd` of MyOS's own to change a
password ([todo](todo.md)); under Debian, Debian's `passwd` does it.

### No kernel page-table isolation

A CPU that Meltdown affects is refused at boot
(`src/arch/x86_64/meltdown.zig`; `-Dallow-meltdown` makes it a
warning). CPUs made since about 2019, and all AMD ones, are not
affected. Without isolation every system call keeps its TLB, which is
also why PCID is not used yet.

## Mount tables and roots

### A view's mount table is a set of the machine's mounts

Decided 2026-12-13; it replaced views that moved by pairs of paths.
Every mount stays a slot of the VFS's one table, which walks read
without a lock; a table is a bit for each slot (`mounttable.zig`). A
view sees the table of the view it was made from (or the machine's)
until a process in it mounts or unmounts, and then a copy of its own
(`view.ownTable`), as an `unshare(CLONE_NEWNS)` made on demand.

So a view no one mounts in costs nothing, a `chroot` sees what the
machine mounts after it (as on Linux, where it shares the namespace),
and what a view mounts is seen there and in views made from it after,
and nowhere else. A walk goes into a mount only if the caller's table
holds it.

Chosen over a table of slots for each view (the lock-free reading and
the holds of mounts made per table, and a copy of the boot's mounts for
every view) and over copying the table into every view when it is
made: a `chroot` would then not see a mount made outside it later.

What it costs: 32 slots for every table together
(`vfs.MAX_MOUNTS`), and `umount2` of a mount two tables hold is
`EBUSY` while a process of either holds it, where Linux goes by the
caller's namespace alone. In a view, `devtmpfs` and `devpts` are
mounted only where the view shows all of `/dev` or `/dev/pts`: each
would show the nodes the view hides at another place. A view may take
the kernel's own mounts (`/proc`, `/sys`, `/dev`, `/tmp`) out of its
table, as a container does on Linux; the machine's table keeps them.

### Mounts are found by reading and held on a count of the CPU's own

Decided 2026-12-07 (`vfs.zig`). A slot keeps its mount's path and id on
a cache line only `mount` and `unmount` write, and a hold is an
increment on the holder's CPU's line. The count goes up before the
state is looked at again, and `unmount` closes the slot before it looks
at the counts (`tests/models/mount_pin.zig`).

Chosen over a grace period as the cache of names has (a call is in a
filesystem across waits for the disk, which a read section cannot be)
and over a count in the slot, which every path walk on every CPU
wrote.

The count of a mount's held directories is an array beside the mounts'
slots (`vfs.held_dirs`), a cache line each, not a field of the slot.
As a field with a line of its own it moved what every walk reads onto
another line, 12 ns a `stat`; without a line of its own it would share
one with what every walk reads.

### A bind is a mount of its own, made of another

Decided 2026-12-14. `mount` with `MS_BIND` fills a slot with the source
mount's filesystem, or with a directory of it (`fs/subtree.zig`), and
puts it in the caller's table (`vfs.bind`). A walk reads a bind as it
reads any mount. A bind of a directory holds the directory as an open
one is held, so it shows it wherever it is renamed to, and nothing once
it is removed, as Linux's does by its dentry.

Chosen over an entry of the table that names a path of another mount,
resolved by the walk: every walk would have looked for one. What it
costs: the mounts of one filesystem tell each other of every changed
name (`vfs.kinBegin`, `kinEnd`), and a slot for each bind. The limits,
compared to Linux:

- Only a directory is bound: a bind of a file, a device's node or a
  socket's name is `EINVAL`.
- A table holds one mount at a path, so a bind or a move onto what is
  a mount point of the caller's table already is `EBUSY`
  (`mount --bind / /` too), where Linux lays the new mount over the
  old.
- A bind is unmounted while a file is open through it (a held
  directory or a working directory does make it `EBUSY`), and `rename`
  and `link` between two mounts of all of one filesystem at paths of
  the same length go through, where Linux says `EXDEV`.
- A bind of a directory asks its filesystem by the path of the
  directory as it is now, so a name looked up through it while the
  directory is renamed elsewhere may be `ENOENT` once, and a
  filesystem whose handles are used again (FAT32) keeps no names in
  the cache while a bind of it is mounted.

The rules:

- **A bind takes the flags of the mount its source is in; the call's
  are not looked at.** That is Linux (`mount --bind -o ro` is two
  calls, the second with `MS_REMOUNT | MS_BIND`). A program that passes
  `MS_RDONLY` with `MS_BIND` alone gets a writable bind on Linux too.
- `MS_REMOUNT | MS_BIND` writes the mount's flags in place where only
  the caller's table holds the mount, and gives the caller's table a
  mount of its own at the same place where another table holds it too.
- `MS_MOVE` is a bind of all of the mount at the new place, the old
  one taken out of the table; directories held through it are moved
  over (`dirs.rehomed`).
- **Every table is private, and `MS_SHARED` succeeds all the same.**
  No mount made in one table shows in another, so `MS_PRIVATE` and
  `MS_SLAVE` ask for what is there. `MS_SHARED` asks for what is not
  (mounts that spread to the tables copied from this one). `systemd`
  asks it of `/` at boot, and a caller that unshares after makes its
  mounts private first, so what each sees is the same; refusing would
  only turn them away.
- **A filesystem is not made read-only by `MS_REMOUNT`**: `EBUSY`.
  Nothing here stops a filesystem's writers and writes out
  what it holds while it stays mounted, and a remount that only said
  yes would let `fsck` run on a volume being written.

### `unshare(CLONE_NEWNS)` makes a view that differs by its mount table alone

Tables belong to views, so a table of one's own is a view of one's own
(`view.unshared`, `View.plain`), with the paths, users, names and root
of the old one. It confines nothing: what asks whether a process is in
a view looks past it (`view.limitOf`). Both `unshare` and `clone` with
`CLONE_NEWNS` want `CAP_SYS_ADMIN`, as Linux. Chosen over making the
caller's view's table its own in place, which every process of that
view would have seen change. There is no `setns`: a process is in a
table by the view it has.

### A thread can have its own mounts, root, working directory and umask

Decided 2026-12-14 (`process.ThreadFs`, `Thread.own_fs`). Linux keeps a
mount namespace and an `fs_struct` with each task, and a Go program
relies on one thread of several getting its own
(`runtime.LockOSThread`, then `unshare`). Here the three stay the
process's, and a thread that asks for its own gets a small object with
a view, a directory and a mask, shared by the threads it makes with
`CLONE_FS`.

Chosen over Linux's shape (an object every thread points at): a path
relative to the working directory would read through one pointer more
on every call, for what one program in many asks for. This way a
thread that has none of its own pays one test of a field. What others
see of a process is its main thread's. The descriptor table is the
process's: one thread of several cannot have a table of its own
(`unshare(CLONE_FILES)` beside other threads is `EINVAL`).

### A root of its own is a directory the view keeps

Decided 2026-12-14 (`view.View.root`). A path a process gives is a path
below its view's root, `..` stays at it, and a path shown back
(`getcwd`, `/proc/self/exe`, `/proc/self/mountinfo`) is the path with
the root taken off. Inside the kernel every path stays the path it is.
What is seen elsewhere than where it is is a mount, and nothing else.

- **`chroot` is the process's root and no mount**, as Linux's: the
  mount table is the one it was (`dpkg` calls it for every script).
- A path outside the root is "(unreachable)" and the path, as Linux
  says it.
- **`myos_view_move` is a root and mounts**: the pair at `/` is the
  view's root (for anyone, only narrowing, marked `nosuid` without
  `CAP_SYS_ADMIN`); every other pair is a bind in a table of the
  caller's own, which needs `CAP_SYS_ADMIN` as `mount` does. A mount by
  a user is what Linux allows in a user namespace only, and there is
  none here yet.

### `pivot_root` acts on the mount table, for every process that sees it

Decided 2026-12-14 (before, the caller alone). Linux's rules and errors
in its order (`vfs.pivotChecked`); then the old root's mounts are
mounted again at `put_old`, every mount no longer reachable leaves the
table, and, as Linux's `chroot_fs_refs`, every process, and every
thread with a view of its own, that sees the caller's table and has
the caller's root gets the new root (`process.pivotBegin`,
`vfs.pivotBind`, `process.pivotEnd`).

A view is never changed, so each gets a view made from its own with
the new root (`view.pivoted`). Chosen over a root kept in the table and
read by the walk: every walk would read it, and the root is used in a
dozen places with no lock. Also chosen over a root that is a slot at
`/` with the old root moved below it: every path the kernel keeps would
have had to change meaning at a pivot.

- It is one at a time with what makes a view (`view.gate`), so no view
  comes between the pivot's look and its change. The protocol is
  modelled (`tests/models/pivot.zig`).
- A walk that began with the old root and found nothing is made again
  if the caller's view is another by then (`syscall.Path`). Whether it
  must be made again is asked only where a walk failed or ended in no
  mount in a view. Asking every walk on its way out, one compare and a
  branch never taken, was measured at 2.7 to 3.6% of a `stat`, so it
  is not done.
- **Only a table that is the view's own is changed where it is.** The
  machine's table is never pivoted, and a view made from the table's by
  a narrowing or a `chroot` changes a copy, as its first mount would:
  the other processes of that table keep the table and their root,
  where Linux changes them all.
- `pivot_root(".", ".")` makes no mount: a table holds one mount at a
  path, so the old root leaves the table at the pivot, and the view
  only keeps that the one `umount2` Linux's callers make after is to
  say yes (`view.View.stacked`). Between the two calls
  `/proc/self/mountinfo` has one line for `/` where Linux has two.
- Not as Linux: a directory of the old root held across the pivot is
  said by the path it had and names nothing in the new table, where
  Linux reaches the old tree through it for as long as it is held; a
  process whose root is above the caller's sees the new root where it
  was mounted, not in the old root's place; and `getcwd` or `execve`
  of another process of the table at the moment of the pivot can say
  "(unreachable)" or `ENOENT` once.

### A process that ends gives up its view before its parent is told

As Linux's `exit_task_namespaces` comes before `exit_notify`
(`process.leaveView`, 2026-12-14). With the last view of a mount table
the table goes, so once `wait` says a child ended, no mount only it saw
is in the way of an `rmdir` or `umount2`. `rmdir` refuses a directory
that is a mount point in any table that lives, also one the caller
does not see, where Linux removes it and detaches the mounts there.

### `mount -t tmpfs` is a filesystem of its own each time

With Linux's limits (2026-12-14; `fs/tmpfs.zig`,
`fs/tmpfs_options.zig`). Without `size=` it may hold half of the
machine's memory, and as many files as half its pages: what Linux gives
and never more. Each mount has that limit for itself, as on Linux, so
several can together ask for more than there is, and a write then
fails with `ENOSPC`. An unknown option is refused. Its pages are
charged to no process.

### Every mount is an anonymous device

Each mount has a device number of its own (0:32 and up, by its slot),
a volume on a disk too, where Linux gives the disk's number: one rule
for every filesystem, and `/proc/mounts` names the disk (2026-12-07).

## Processes, threads and scheduling

### Programs are started as on Linux

`fork` (copy-on-write), `vfork`, `clone` and `execve`; there is no
private spawn call. MyOS's own programs start others with `fork`,
`execve` and `wait4` (`app/bin/init.zig`, `app/bin/sh.zig`). "A fork()
in the road" was weighed ([research](research.md#a-fork-in-the-road-hotos-2019));
the ABI decides.

### A ready queue for each CPU under one scheduler lock

`thread.zig`. Splitting the lock by CPU was measured on 8 CPUs
(2026-11-28: 0.03 % of the CPU time waited) and not done. Under Go's
HTTP server with 4 and 8 copies it is 17 to 21 % (2026-12-14), which
is a task in the [roadmap](todo.md). A woken thread takes a CPU from a busy
thread once that thread has run the preempt window
([below](#a-woken-thread-takes-the-cpu-after-a-short-preempt-window)), so
threads waking each other cannot starve a third.

`sched_yield` is defined: if another thread waits in this CPU's queue,
it runs; otherwise the call returns at once. It never sleeps, never
moves the caller and takes no thread over from another CPU. Runtimes
call it from spinning threads, and Linux leaves what it does to the
scheduler of the day.

### A woken thread takes the CPU after a short preempt window

Decided 2026-12-19. A thread woken on a busy CPU takes that CPU from
the thread running there once it has run the preempt window: Linux's
EEVDF slice minimum (0.75 ms) times 1 + log2 of the CPUs (about
2.25 ms on 4, 3 ms on 8; `thread.preemptWindowNs`). A wake asks for
the switch (`thread.preemptForWoken`): it sets the window's end for
the CPU chosen and arms its timer there -- on this CPU at once, another
by interrupting it to arm it as it takes the interrupt
(`thread.armPreemptWindow`) -- so a thread woken within the window
takes the CPU at the window's end rather than waiting for the tick
(10 ms, `timer.HZ`). Arming only when a wake asks, not at every
context switch, keeps the window from adding a timer interrupt to
every switch. A wake writes the timer only where it is set for
later than the window's end: that sooner interrupt sets it again
(`thread.armWindowTimer`), so threads waking each other on one CPU
cost an interrupt a window, not a write of the timer each. Before the window's end the running thread keeps its
CPU, so threads waking each other cannot starve a third. The guard
used to be "it has had a tick since it got the CPU" (`PerCpu.fresh`),
which made every wake wait a tick; the time on the CPU keeps the
guard's purpose and does not.

### One lock for the process tree

`process.tree_lock` covers parent and child links, counts, exit
statuses and waiters, so `fork`, `execve`, `exit` and `wait4` of
unrelated processes all take it. One lock is enough until `fork` or
`wait4` make the tree hot; finer ones are a task in the
[roadmap](todo.md).

### Timers are one-shot, for each CPU; no tick while a thread runs alone

Decided 2026-11-28; since 2026-12-15 every timer is due at its
nanosecond, as Linux's high-resolution timers are. Each CPU keeps the
timers armed on it, in a queue of its own under a lock of its own, and
its timer interrupt is set for the first of them or for its tick,
whichever comes first: the tick is only one of the deadlines, and a
timer cancelled before its time has its CPU's timer set anew, so it
costs no interrupt. Timers are armed on every CPU (a compositor's frame
timer, audio, an event loop's timeout), and one queue that CPU 0 kept
for all of them cost an interrupt to CPU 0 for every new first timer
and one for every cancelled one; with a queue for each CPU a sleep is
ended by its own CPU's interrupt, with no other CPU told. A callback
runs on the CPU the timer was armed on, and may run while the thread
that armed it runs on another (`timer.WakeTimer`). Where the CPU has
TSC-deadline mode a timer is due at a value of the TSC, as on Linux, so
no rate measured against another clock comes into it; count mode is the
fallback (`timer.zig`, `apic.zig`).

A program's wait ends at its time and the thread's timer slack after it
(50 µs, Linux's default, `PR_SET_TIMERSLACK`), not earlier: waking more
precisely than Linux would only take more interrupts. Timers a program
set (timerfd, `setitimer`, `timer_settime`) have no slack, as on Linux.

A program's thread that runs alone still has its timer every 100 ms,
for its user and system time to be told apart, and one whose process
has CPU-time timers or `RLIMIT_CPU` takes every tick, as Linux's
`nohz_full` keeps the tick for a task with CPU timers.

### CPU time: exact in total, divided by sampling

A thread's run time is counted exactly at each switch; how it divides
into user and system time is sampled by the timer interrupt and the
whole divided in the samples' proportion (Linux's tick-based default,
with its `cputime_adjust`). Counting the division exactly would read
the TSC at every entry to and exit from the kernel, two readings a
system call of some 20 cycles each, against a `getppid` of 32 ns;
not done.

### An idle CPU polls for up to 50 µs before it halts

As Linux's guest halt polling; a waker skips the interrupt to a CPU
that polls. A spare idle CPU is told of a woken thread too (kept
deliberately, 2026-11-30).

### Sleeping locks spin while their holder runs, and are taken, not handed over

Decided 2026-12-10; before, the mutex and the reader-writer lock were
handed to the thread that had waited longest, asleep, which left them
idle until it woke. Now they work as Linux's (`mutex.c`, `rwsem.c`): a
thread that finds the lock held by a thread on a CPU spins for it (one
spinner a lock, about 20 µs at most, never with interrupts off);
`unlock` leaves the mutex free and wakes the longest waiter, and
whoever comes first takes it. A woken waiter that loses it and has
waited about 1 ms asks for it to be handed over, so nobody starves
(`src/kernel/sync/`, [locking](locking.md)).

Chosen over spinning in the callers, which was tried in myfs and was
worse.

### Lock-free readers are sequentially consistent where a grace period depends on it

Decided 2026-12-02. The cache of names took an entry out with a release
store; on x86 that lets `synchronize` read a CPU's count of read
sections before the store is seen, and an entry could be freed under a
lookup. The store is now an `xchg` and a lookup's loads are
sequentially consistent, which costs nothing on x86 (Linux has
`smp_mb()` in its grace-period machinery for the same reason).

Chosen over a fence in each environment's `synchronize`, which would
keep the rule out of the code the host tests run. Such protocols are
modelled with each CPU's store buffer (`tests/models/names_grace.zig`,
`mount_pin.zig`).

### Resource limits as Linux presents them

Memory is `RLIMIT_DATA` (not `RLIMIT_AS`, which runtimes that reserve
much would trip over), descendants are `RLIMIT_NPROC`, descriptors
`RLIMIT_NOFILE`. `RLIMIT_MEMLOCK`, `RLIMIT_NICE` and `RLIMIT_RTPRIO`
start as Linux's and are enforced with their capabilities.
`RLIMIT_FSIZE` holds every write and truncation of a regular file, in
one place for the writes (`sizeLimited`) and one for the truncations
(`growthLimited`), as Linux's `generic_write_check_limits` and
`inode_newsize_ok`. The others are kept and reported, not enforced.

### A pidfd holds a handle of the process, not the process

Decided 2026-12-13 (`pidfd.zig`), with the calls as Linux 6.1 has
them. The descriptor holds a small handle the process points to, so a
descriptor kept open keeps no process structure, and is never the way
to another process: IDs are never given twice here. Chosen over a
reference to the process itself, which would keep a collected process
in the list `kill` and `/proc` look in.

### A reboot or power-off is the kernel's, with the syncing inside it

Decided 2026-12-05. Linux's `reboot` leaves the syncing to the caller.
MyOS syncs and unmounts every filesystem and gives back the network's
lease before the firmware ends the machine (`syscall.zig`,
`firmware/power.zig`), so a reboot cannot lose what a `sync` would have
saved. The surface is Linux's and no larger: the magic numbers and
RESTART, HALT and POWER_OFF; kexec, CAD and suspend are `EINVAL`. It
asks `CAP_SYS_BOOT` and no view. The power-off reads the DSDT's `_S5`
package without an AML interpreter.

## CPUs and time

### Under KVM the TSC is the clock only where KVM keeps the TSCs in step

Decided 2026-12-01 (`clock.zig`, `kvmclock.zig`): only with
`PVCLOCK_TSC_STABLE_BIT`. Without it kvmclock is the clock, kept in
order across CPUs by one latest value, and programs make the system
call instead of using the vDSO, which is Linux's way in that case.

Why not a better check of the TSCs instead: the offsets KVM leaves are
nanoseconds, smaller than how long a reading takes to reach another
CPU, so no check by readings handed between CPUs can rule them out, and
virtual CPUs move between host cores.

### Every CPU's TSC is checked against the boot CPU's as Linux checks it

Decided 2026-12-01 (`clock.syncCpu`, `tsc_sync.zig`): the two read
their TSCs in turn under a lock, and no reading may be earlier than the
other's before it. On a machine of its own a TSC out of step is moved
once with `IA32_TSC_ADJUST`, and any reading out of order after that
makes the HPET the clock. Under a hypervisor it is not moved: kvmclock
(or the HPET) is the clock. A run the host cut short is made again,
and after four the TSC is left for kvmclock. After bring-up the CPUs'
TSCs are not compared with each other again (Linux's watchdog compares
two CPUs at each look); a TSC that is watched is watched against the
HPET only.

### The TSC is the clock where Linux makes it one, and watched where Linux watches it

Decided 2026-12-17 (`clock.zig`, `tsc_trust.zig`), as Linux 7.x
decides it (`unsynchronized_tsc`, `check_system_tsc_reliable`, the
vendors' `constant_tsc`, the clocksource watchdog). A TSC the CPU does
not say is invariant is the clock still, above the HPET, unless it is
not taken to run at a constant rate and is on more than one package of
a vendor other than Intel. QEMU's `-cpu max` without KVM (AuthenticAMD,
family 0, no invariant TSC, every virtual CPU in one socket) is such a
machine: Linux reads the TSC there through its vDSO, and so do
programs here, where before each `clock_gettime` read the emulated
HPET under QEMU's global lock. Every TSC that is the clock is watched
against the HPET every half second, unless the CPU says it is
invariant and has `IA32_TSC_ADJUST`, on at most four packages; a look
in which the two parted by more than 1/256 of the time is the end of
the TSC as the clock, for good, and the time goes on from where its was.

The bound is Linux's for a clock not calibrated as closely as its
own, which refines the rate over a second; this one is measured over
50 ms. Under KVM kvmclock is still preferred to a TSC that is not
invariant, as Linux rates it (400 against 300).

### A CPU gets 10 s to enter the kernel, and is either taken in or halts

Decided 2026-12-10 (`smp.zig`, `ap_start.zig`). 10 s is Linux's wait
for a CPU's first sign of life; 1 s was too short in nested virtual
machines. The CPU's first act is a claim, and the boot CPU's giving up
is the same compare-and-swap on the same word, so one of them wins: a
CPU given up on halts before it touches anything shared, and it can no
longer come up late and be counted as the next one.

### A machine without an HPET boots too

Decided 2026-12-06 (`hpet.zig`, `pm_timer.zig`). Without one the TSC's
rate comes from CPUID's leaves 0x15 and 0x16, and where those say
nothing it is measured against the ACPI PM timer. Where the TSC is not
invariant and there is no HPET, the TSC is the monotonic clock and may
drift: the machine has nothing better, and the boot says so. The kernel
gives up only where there is no HPET, no PM timer and no rate.

### AVX-512 is enabled where the CPU has it

Programs built for x86-64-v4 require it, so the larger save area (2432
bytes on Zen 5) is
the price.

## Memory and the kernel stack

### The kernel stack is 16 KiB

As Linux's: not larger, and smaller is not a goal. A deep path is made
shallower instead. Three guards hold it
([testing](testing.md#stack-frame-check)): a frame of the kernel's own
may not exceed 2048 bytes (`scripts/check-frames.sh`), each function on
the deepest paths has a ceiling of its own
(`scripts/frame-ceilings.txt`), and the test runs fail above 12 288
bytes in use.

Several other decisions follow from it: a system call's write-backs run
on threads of their own, a cached read resolves no fault deep in a
filesystem, a decoder's window is never on the stack.

### Running out of memory during boot is a panic

The direct map, the device window, the NVMe driver's buffer: there is
nothing to fall back to. After boot every allocation failure is an
error to the caller.

### Free pages: caches for each CPU in front of one bitmap

As Linux's per-CPU page lists (`pmm.zig`); a third bitmap keeps double
frees detectable. LLFree is the candidate if 2 MiB frames ever need
more than the bitmap's search
([research](research.md#llfree-usenix-atc-2023)).

### User memory: a list of regions beside the page tables, under one lock

`vm_regions.zig`, `user_memory.zig`. Reserving a gigabyte is one entry,
and a fault knows what it means without reading page tables. The lock
is not held across TLB flushes or freeing. CortenMM and the interval
skiplist are the alternatives read first
([research](research.md#memory-management)).

### A private mapping of a file maps the page cache's pages until it writes one

Decided 2026-12-09; `execve` maps a program and its loader so. Before,
each page a private mapping touched was copied, and every process paid
for every library. Now the cache's page is mapped read-only
(`vmm.FILE_MAP`) and the first write copies it: Linux's copy-on-write
from the page cache. The cache can take such a page back under
pressure.

Chosen over copying at the first touch and over a cache of mapped pages
beside the page cache (a second copy, and a `write` to the file not
seen through the mapping, which Linux shows). Only myfs and the overlay
over it give a mapping their file's object (`vfs.Ops.map_object`);
a private mapping of an EROFS or FAT32 file, or of a file of the image
in memory, copies each page it touches. `execve` reads the whole file
into the kernel's heap to check it, whatever it then maps.

### A cached read is copied straight from the cache's pages into the program's memory

Decided 2026-12-02, as Linux's `filemap_read`, not through a buffer of
the kernel's. The copy is made deep in a filesystem, so it resolves no
fault (the thread's `no_fault`); a page of the program's memory that is
not there yet is moved through a buffer at the system call, where its
fault fits on the stack.

Chosen over faulting the whole buffer in first and over resolving
faults deep (a fault may read a file's page from a disk: two
filesystems' stacks on one kernel stack).

### Freed heap memory is poisoned whole only up to two pages

Decided 2026-12-10 (`heap_free.zig`). A larger block is poisoned at its
two ends and not checked when it is handed out again, as Linux poisons
what its slab caches serve and not its page allocator's blocks. So a
free costs the same whatever the size, and the test kernel's time is
not all spent in `memset` ([testing](testing.md#poisoned-memory-and-what-it-costs-under-the-emulator)).
Small blocks, where most use-after-free bugs are, are still poisoned
and checked all through.

## I/O as completions

### Completion is the kernel's inside; `epoll` and `poll` are on top

Decided 2026-11-27, built whole and in one go 2026-12-01 (`io_core.zig`,
`io.zig`; [locking](locking.md#requests-and-completions)). Every wait
on a socket, pipe, file or disk is a request that ends in a callback,
and a readiness change is such an event. `epoll` and `poll`, which is
what Go, .NET, nginx and libuv call, are thin layers on it, with a wait
list for each object so that an event wakes only those who wait for
it.

Linux did the opposite: a synchronous core with io_uring added, whose
operations often fall back to a worker thread. io_uring is also the
warning: its workers bypass the checks of the ordinary calls, and its
shared memory brought lifetime bugs. So there is **no general
io_uring**. If a ring interface is ever offered: a few operations, no
hidden workers, the same checks.

- **Two kinds of request.** One that moves bytes (a pipe's, an
  eventfd's) is ended by the other side with the bytes moved, so a
  signal that comes at the same moment never loses them. One that
  waits for readiness (a socket, the terminal, `epoll_wait`, `poll`)
  ends with "something changed" and the call looks again. Sockets'
  calls stay of the second kind: their receive paths (`MSG_PEEK`,
  `MSG_WAITALL`, the low-water mark) are the call's, not the
  segment's.
- **`ended` is set after the callback**, so a submitter that lost the
  race to cancel waits out the callback before its frame goes
  (`tests/models/request.zig`).
- **A disk command's callback runs after the queue's lock is let go**
  (the page cache's lock ranks before it). A command nobody waits for
  has its timeout watched by a thread of the driver's, and a command a
  reset ended is sent again by the reset before anything else starts.

## The network

### A TCP stack of MyOS's own, in the kernel

Decided 2026-11-27 (`src/kernel/net/`). smoltcp's state machine was the
reference for its shape; it is tested with scripts in packetdrill's
language and a fuzzer on received packets
([testing](testing.md#tcp-scripts)).

Chosen over reusing a stack: smoltcp has no SACK or timestamps and
assumes one thread; lwIP is built around one lock, with semantics that
are not Linux's. The socket semantics are the hard part, and no reused
stack has Linux's. Dataplanes that bypass the kernel need special
hardware or rewritten programs.

Connections are found by hash, with `SO_REUSEPORT` groups. The model
decided, a connection table and an accept queue for each core, is the
target and not built: there is one table under the stack's lock.

### Where Linux's behaviour is a matter of choice, Linux's is taken

Data for a connection its program has closed is answered with a reset;
a closed connection waits 60 s at most for the peer's FIN
(`tcp_fin_timeout`); a datagram to a neighbour that does not answer ARP
is reported sent and lost; a socket keeps the name a failed `connect`
chose.

### Local ports as Linux chooses them, with a smaller table

Decided 2026-12-09. A port chosen at random for each `connect` came
back to the same peer within a second now and then, while the peer
still held the old connection in TIME-WAIT. Now Linux's way (RFC
6056's fourth algorithm, `__inet_hash_connect`): Linux's range
32768-60999, a keyed hash of the two addresses and the peer's port
picking a start and a counter, even ports for `connect` and odd ones
first for `bind` and `listen`.

Compared to Linux the counters are 16384 of two bytes (32 KiB) instead
of 65536 of four (256 KiB). Two peers that share a counter see each
other's connections move it; a quarter as many counters makes such
pairs four times as likely, for an eighth of the memory. A TIME-WAIT of
our own is never taken over by `connect` (Linux does so on loopback).

### The cards

The first card is modern virtio-net over PCI (2026-11-27;
`drivers/virtio_net.zig`), not an e1000, whose every register access
is a VM exit; it is tested with QEMU's user networking. The second is
the e1000e of real machines (2026-12-06; Intel's 82574L, which QEMU
emulates), under the same interface (`net/netdev.zig`). Both drivers are
processes now
([below](#a-network-cards-driver-is-a-process-the-stack-across-shared-rings)).

### The kernel asks for every interface's address with DHCP

Decided 2026-12-15 (`src/kernel/net/stack.zig`). The kernel's own DHCP
client, which has kept the card's address since the first card (the
lease renewed at T1, from anyone at T2, asked for again while nobody
answers, verified when the link comes back), keeps the address of
every interface that has a link, a Wi-Fi station's `wlan0` too. No
DHCP client of Debian's is needed for it (busybox's `udhcpc` was the
stand-in before: a program of a distribution that is to go).

- **The lease is the interface's**: each interface's slot has its own
  exchange, lease, name server and wait queue (`Dhcp`). A server's
  answer is taken for the interface it came on and the exchange going
  on there (its number); anything else to port 68 is the sockets', so a
  program may still run a client of its own.
- **A thread for each interface**, started when its link first comes up
  (for `wlan0`: when the supplicant's join is done and its port opened)
  and ended when the interface goes, its slot then freed. An exchange
  waits seconds for its server; one thread for all would let a server
  that does not answer on one network hold up a renewal on another. At
  most four such threads (one for each of `links.zig`'s interfaces), and
  only for interfaces that say they want DHCP (`links.Link.dhcp`: a
  station's; not a monitor's or the test kernel's `test0`). The card's
  stays the boot's (`main.zig`).
- **With the link down nothing is asked**: the keeper waits for the
  link and asks as soon as it is up. A link lost keeps the lease, which
  is renewed at once when the link comes back, as on the card; an
  interface a program brings down gives its lease back first
  (DHCPRELEASE, sent before the station leaves), as `dhclient -r`.
- **Routes**: a lease gives the card's default route metric 0 and the
  others' 600 (NetworkManager's for Wi-Fi), so the card wins where both
  have one; route netlink tells such a route as DHCP's
  (`RTPROT_DHCP`) and the address's lifetime as what is left of the
  lease.
- **Name servers**: `/etc/resolv.conf`, where the tree has none of its
  own, names each lease's server, the card's first, at most three.
- **No DHCP on an interface: an address set by hand.** A program that
  sets an address (`RTM_NEWADDR`, as `ip address` does) takes the
  interface from the keeper, which forgets the lease and asks nothing
  while the address is there; when a program takes it away, the keeper
  asks for one again. The card has always worked this way. No other
  switch is made until a program needs one.

The raw IPv4 sockets and packet sockets a client of a distribution
needs stay: they are Linux's ABI, and need `CAP_NET_RAW` as there.

### MyOS's own fetcher speaks https, against Mozilla's roots

Decided 2026-12-21 (`app/http_get.zig`, `scripts/fetch-ca-bundle.sh`).
What MyOS fetches itself (Debian's packages for `userland install
debian`, and firmware that is fetched at install time rather than
shipped) comes through one client of MyOS's own, which speaks
`http://` and `https://`. Some of what is fetched is served over https
only (linux-firmware at git.kernel.org and its GitLab mirror), and
nothing of MyOS may need Debian's curl or OpenSSL to get it.

- **TLS is Zig's own** (`std.crypto.tls.Client`): TLS 1.3, and TLS 1.2
  with ECDHE and RSA certificates. The server's chain must lead to a
  certificate of the CA bundle, every certificate on the way valid at
  the time the machine's clock says, and the first one be for the host
  the address names (its DNS names or IP addresses). A failure is said
  as what it is: not for this host, not vouched for by the bundle, or
  TLS itself.
- **A redirect goes from http to https, never back.** A download that
  began over TLS stays on it.
- **The CA bundle is Mozilla's root set**, as curl publishes it
  (`cacert.pem` of a pinned date, its SHA-256 checked when it is
  fetched), at Linux's path `/etc/ssl/certs/ca-certificates.crt` with
  its licence (MPL-2.0, `LICENSE.ca-certificates.txt`) beside it, in
  every image. `SSL_CERT_FILE` names another, as OpenSSL and curl take
  it. Chosen over Debian's `ca-certificates`, which is the same list but
  Debian's package. When Debian is the userland, its `ca-certificates`
  writes its own bundle at the same path; that file is in Debian's tree,
  which lies over the image, so Debian's own update tools work as on
  Debian, and removing Debian brings the image's bundle back. The image's
  bundle is updated by changing the pinned date and checksum.
- **The request says `User-Agent: MyOS`** and nothing more: no version,
  no program. git.kernel.org refuses a request with none
  (2026-12-21, my decision; before, no `User-Agent` was sent).
- What is fetched is still checked by the caller against a checksum it
  already has (a package's in the list, a firmware file's pinned): TLS
  says who served it, the checksum what it is.
- **Device firmware is fetched for the hardware present, by `firmware`**
  (2026-12-21, my decision): as Debian's installer installs the
  firmware packages of the devices it finds, by their PCI ids. One small
  table (`app/firmware.list`): packages, each with the PCI
  devices it is for (vendor and device ids, or a class) and its files
  (the path in linux-firmware, where it goes, the SHA-256), the
  licence among them, at one pinned commit, from git.kernel.org and
  then GitLab's official mirror. A package manager of MyOS's own later
  takes the table's place. The devices are read from
  `/sys/bus/pci/devices`, where every PCI device is, as on Linux.
  The files go to `/usr/lib/firmware/updates`, Linux's directory read
  first, which is MyOS's own on the state volume and the kernel mounts
  into every userland as it mounts `/root` and `/home`: seen under
  Debian, kept when Debian is removed. A file is written to a temporary
  name and renamed into place only once its SHA-256 is right, so a
  failed or wrong download leaves nothing. Only user 0 fetches.

## Names and the VFS

### The VFS keeps names, not inodes

Decided 2026-12-01 (`names_core.zig`, `names.zig`). The cache of names
says what each name in each directory is, missing names too, and the
filesystem's handle for it. It holds no reference to a file or a
volume, so it never makes a volume busy and never keeps an unlinked
file alive, and an entry that is wrong is only ever removed. Every
change of a name goes through the VFS, which removes what it changed.
Lookups take no lock (read sections and a grace period).

What `stat` says beyond the kind stays the filesystem's: an inode cache
is the filesystems' own business.

Kept after it was measured against Linux (2026-12-14): of the 139 ns
between a `stat` on myfs and on ext4, an object with the file's
attributes held by the cache would take out 35 for certain and 60 at
most, and half of the gap is in the walk of the names, which it does
not shorten ([development](development.md#where-things-stand)). What
the parts showed is done where it is, and a filesystem that answers
slowly keeps its inodes' attributes itself.

- **The hash is keyed with a secret of the boot** (2026-12-10;
  `name_hash.zig`), as Linux salts its dentry hash. Without it a
  program that chose its names could put them all into one chain.
- **A file made is in the cache at once** (2026-12-10), as Linux's
  `d_instantiate`, on a filesystem whose files' handles are their inode
  numbers (`Fs.ino_handles`), and only where nothing else can have
  changed the name since the walk. Other changes still only remove.
- The entry is 64 bytes, a cache line.

### A directory's permission bits and owner are kept with its name

Decided 2026-12-14 (`dirattrs.zig`); the one thing beyond names the
cache keeps. Since the walk searches each directory by permission, a
user who is not user 0 had every directory of every path asked of its
filesystem. Linux reads the bits from the inode its dentry holds; I
keep no inodes, so the entry keeps the two words itself.

- What is kept is not found and corrected by a change. It carries the
  value **one count for the whole machine** had when it was read, and
  every `chmod` and `chown` of what may be a directory puts that count
  up. One count, because a directory is seen through its volume's
  mount, through binds and through an overlay, each with entries of
  its own, and a count reaches them all with nothing to find. The
  price: one such change makes every walk ask each directory once
  again. A count for each filesystem is not done until a measurement
  asks for it.
- It is read without a lock, written so that a reader takes the two
  words as one writer left them and reads the count after
  (`tests/models/attrs_kept.zig`).
- A held directory, which a walk reaches by no name, has a cell in its
  object. **A walk carries the cell's two words as values, not a
  pointer to the object** (`vfs.From.of`, `From.keep`): the object can
  be freed beside the walk. The two other ways were measured and cost
  more: holding the directory for the walk (a shared count written by
  every relative path) and a look in the cache for every relative
  path.
- A call that makes or removes a name is checked by the words the walk
  read a moment before (`vfs.Walked.dir_attrs`, `vfs.parentAttrs`), if
  the count still stands.
- A file's bits are still asked of its filesystem.

### A path is walked once a system call

Decided 2026-12-07. `vfs.walk` goes through a path a name after another
with a `Walk`, as Linux's `nameidata` does, and hands what it came to
to the call (`vfs.Walked`), which asks nothing again. What a walk found
holds nothing: the mount is found again by its id, and a handle is used
only under the rules below. A view's root and its mounts come to the
walk, not to the calls.

The walk's steps are not `noinline`. A Debug build inlines nothing, so
their frames are small there, and a release build inlines them; as
`noinline` they made a tree walk 14% slower. `stat` and `open` take
their path as a result in a release build and through a pointer in a
Debug build (`syscall.small_frames`): a pointer in both cost a `stat`
12 ns, a result in both 176 bytes of stack
([testing](testing.md#what-makes-a-debug-frame-large) has what makes a
Debug frame large).

### A path is walked as the program gave it

Decided 2026-12-14 (`vfs.walkGiven`); before, a path was made absolute
and plain in a second buffer first, and `..` was taken out of the text
before anything was looked up, so `a/link/..` was `a` where Linux says
the directory above what the link points to.

- The text is copied once and walked where it lies. A link is walked on
  from its directory.
- The slash before a name is written only where it is missing: a store
  there held up the hashes that read the same words a moment later.
- `GivenWalker.next` is one function but for what is seldom gone
  through (a link taken, a name too long, the names gone through again
  after `..`). Split in three it was 2% slower in a release build.
- `.` and `..` are of a directory, with `path_resolution(7)`'s errors.
- `..` is taken by cutting the last name off the path walked so far
  and going through the names left again, not by a parent kept with
  the directory. The cache has no parent to ask, a mount point comes
  out right by the text, and a view is asked of the path `..` leads to
  as of any other, so `..` leaves no view. What it costs: a path with
  k `..` after n names looks at some k times n names.
- The path buffers were never on the kernel stack: one block for each
  CPU, kept between calls (Linux's `names_cache`).
- Three kinds of path are not walked so: in a view with a root
  (`chroot`, `pivot_root`, `myos_view_move`), for the interpreter and
  the libraries `execve` loads, and in the kernel's own calls by a
  path. Those are made plain first (`vfs.normalize`) and walked by
  `vfs.walk`, which has `a/link/..` as `a`.

### A change acts in the directory the walk found, by handles that are never used again

Decided 2026-12-08 and finished 2026-12-13; before, paths were what the
kernel knew a file by, and the filesystem was given the path again
after the walk. Now every call that changes a name gives the filesystem
a `vfs.Name`: the handle of the directory, the name in it, and the
handle of what the walk found there. A filesystem promises that a
handle names the same thing for as long as it is mounted, or nothing
(`Fs.root`, `Fs.dirs_last`).

- Whether the name is still what the walk found is looked at by the
  filesystem itself, under what makes its changes take turns. If it
  names something else, the answer is `Stale` and the system call
  walks again, as Linux's `retry_estale`; its last try runs with no
  move of a directory beside it. Chosen over a refusal for any change
  in the mount since the walk, which threads changing their own
  directories would meet nearly every time.
- Chosen over a held object with a count for every change (Linux's
  dentry and inode): a number that cannot be another's is enough, and
  nothing has to be let go of on any path.
- **No filesystem is given a path to change.** What a handle is: on
  myfs the inode's number (never given again); on the filesystems in
  memory the entry's number; on EROFS the directory's place; on FAT32,
  which has no inode numbers, a number the volume gives a directory
  when its handle is first asked for and never again while it is
  mounted (Linux's vfat makes up inode numbers the same way); on the
  overlay, [below](#an-overlays-directory-is-known-by-the-read-only-layers-handle-of-it).
- The calls that only read take the walk's answer too: `stat` of a
  directory, a link or a FIFO, `readlink`, `statfs` and the error of a
  missing path go by the handle the walk found or by where the walk
  stopped (`Fs.meta_at`, `Fs.link_of`, `vfs.spaceWalked`), so a rename
  above cannot make them fail once.
- A file opened or cut is the file the walk found, wherever its name
  has gone since (`vfs.fileWalked`).

### What is made is made with its mode and owner, in the one change

Decided 2026-12-12: a file, a directory, a FIFO, a socket's name, a
device node, and a directory made over a whiteout (`Fs.create_as`,
`Fs.mkdir`, `Fs.mkfifo`, `Fs.mkdir_opaque`), as Linux makes an inode
with them. Giving them after, by the path, was a second walk and a
moment in which the new name had the filesystem's own mode and root as
its owner. Where a filesystem keeps neither (FAT32), its mount's
options apply. A link's owner is its maker's, given as it is made.

### A held directory is an object the VFS tells of renames

Decided 2026-12-09, a tree since 2026-12-13 (`dirs.zig`). An open
directory and a working directory are objects of the VFS's own. A
directory held on a filesystem whose handles last is a node of a tree
of the held directories and those above them (`dirs.Node`: Linux's
dentry tree, kept only as far as something is held), known by the
filesystem's identity and its handle. Every change of a name goes
through the VFS, so a `rename` and an `rmdir` tell the node, and every
object of it and below it, through whichever mount, follows.

- `..` from a held directory starts at the parent's node
  (`vfs.Above`); nothing is found in a parent that was removed.
- Chosen over a pinned entry of the cache of names for each held
  directory (Linux's way: the cache would hold what it may not drop),
  over a table from handles to objects with no parents, and over asking
  the filesystem for the parent at each walk.
- What it costs: a node for each directory held and each one above it,
  and a `rename` of a directory looks its handle up in the table.
- The object keeps a text of its path beside the tree, since the calls
  after a walk, the mount points and the views still go by it. A
  directory held through a mount of a directory and moved out from
  under that directory is `ENOENT` for every name walked from it and
  for `getcwd` (`dirs.isOutside`), where Linux still walks names from
  it.
- **A move of a directory is announced, and readers wait for it**: a
  `rename` of what may be a directory and an `rmdir` set a flag under
  a mutex before the filesystem is asked; a relative path that finds
  it set waits, and a walk that ended with it set is made again.
  Chosen over a reader-writer lock around every walk (a store on every
  lookup, on memory every CPU shares).
- The filesystems the kernel makes up (`/proc`, `/sys`, `/dev/pts`,
  `/dev`) keep their directories as objects too (2026-12-13). A
  process's directory held past the process's end finds nothing, and
  is never another's, as IDs are not given again.

### A walk from a held directory starts at the filesystem's handle

Decided 2026-12-09. The cache of names keeps the names in a directory
under a number made of the mount's id and the directory's handle
(`vfs.dirId`), not under a number of the entry's own. So the names in
a held directory are found with no entry for the directory itself or
anything above it, and they stay found when a directory above is
renamed. A name the cache lacks is asked of the filesystem by the
directory's handle and the name (`Fs.what_in`), as Linux's `->lookup`
is asked of the parent's inode, not by a path from the root.

Where a handle does not last, the path is asked.

### A name from a held directory is found with no path made, where nothing asks for one

Decided 2026-12-14. Taking the path's text away from every call at
once is not a step: a mount point is found by its path, a view is
asked about paths, inotify is told by them. So the walk by the object
is a way of its own beside the walk by the text, for `stat` and `open`
for reading from a directory's descriptor, and it gives up, with
nothing changed, wherever it cannot say all there is to say
(`vfs.statHeld`, `fileHeld`, `holdHeld`).

- It is tried only for a call that names a directory descriptor, so a
  `stat` of a whole path from the root runs what it ran before. A name
  from the working directory is walked by the text.
  Trying the object before every path, with a word for each CPU saying
  whether the last path was from the working directory, cost a `stat`
  from the root 4 to 8% wherever it was asked. So the try sits behind
  the system call's compare of the descriptor argument.
- A read-only layer's file is handed on only on `open`'s path: handed
  on through the chain a `stat` uses it cost 2 to 3%.
- It asks no filesystem: a name the cache has not, a link, `.`, `..`,
  a change under way are the text's.
- Each held directory keeps whether a mount lies below its path
  (`Dir.below`), good for a count of mounts made and of directories'
  moves. A mount point itself is found by its path
  (`mountpoints.zig`), so a directory with a mount below it is walked
  from by the text.
- A process with a view goes by the text. Only myfs and the overlay
  are walked so: the filesystems in memory, FAT32 and an EROFS volume
  mounted by itself cannot say all a walk needs by a handle alone
  (`vfs.saysByHandles`).
- The kernel remembers, for each CPU, which directories not to try
  (`syscall.HeldHints`). They are hints: a wrong one costs 64 calls by
  the text at most.

### A removed directory

A removed directory's listing is `ENOENT`, as Linux's `iterate_dir`
gives it (2026-12-13), and the filesystem is never asked by the path
the directory had, so another directory made at that path is never
listed for it. `fchmod`, `fchown` and `futimens` of one change what is
kept of it (`dirs.changeLast`) and `fsync` of it syncs the filesystem
it was in, as Linux's all return 0 there.

### A listing goes in batches, into a stage, in the CPU's path buffer

Decided 2026-12-09. `getdents64` hands the filesystem a batch to fill
(`vfs.Fs.list`), so a directory is found once a batch, not once an
entry. A filesystem on a disk reads the entries into a stage
(`vfs.Gathered`) under the volume's lock and hands them over once the
lock is let go: a taker may ask a filesystem again (the overlay's
does, and a layer can be the same volume), and nothing is copied to a
program, which can fault, under a filesystem's lock.

The records, the stage and the path come out of the buffer each CPU
keeps for a path, so a call takes nothing from the heap. Chosen over a
buffer kept by each open directory: that is memory for as long as a
directory is open, where Linux's `getdents64` keeps none.

## The system on a disk and the overlay

### The system is a read-only image, and the writable state is its own volume

Decided 2026-11-27, on a disk since 2026-12-01. The system image is
EROFS and the state is myfs, as OSTree, ChromeOS and Silverblue keep a
verified system apart from what is written. The kernel's command line
names both (`root=`, `state=`; `src/kernel/fs/sysdisk.zig`). The
archive in memory stays for a machine without the disk and for the
tests.

- The installed disk names its partitions by their unique GUIDs in the
  table (`root=PARTUUID=`, as Linux; 2026-12-13), not by label: two
  MyOS disks in one machine, with the same labels, cannot have one's
  image booted with the other's state.
- The target for system updates (decided 2026-11-30): a new image
  written to the other of two partitions, A and B, and switched. They
  do not use the state's format, so that format stays replaceable.
  Today the installer makes both partitions and writes the first;
  nothing updates a running system.

### The state lies over the whole tree, as overlayfs lays an upper directory over lower ones

Decided 2026-12-07 (`fs/overlay.zig`); before, the state held `/var`,
`/home`, `/root` and an `/etc` over the image's. One `vfs.Fs` over a
list of layers is mounted at `/`, so that `dpkg` and `apt` write to the
state and the image stays read-only. Chosen over a root on myfs and
over a new image written to the other partition for every install.

- The state's name is seen where both have one.
- A directory the image has, or has a part of, is not renamed
  (`EXDEV`, overlayfs's default), so nothing on the state points into
  the image.
- A file is copied up into a file with no name and named in one
  operation of myfs's, so only a whole copy is ever named. A
  descriptor open on the image's file follows the copy, as on Linux
  since 4.19; a mapping stays on the file it was made on.
- What `stat` says across the layers is as overlayfs's with `xino`: a
  lower layer's inode numbers carry the layer in their top bits; a
  file's number changes when it is copied up, a directory's does not.

How it works is in [persistence](persistence.md#part-three-the-state-volume-over-the-image).

### myfs's whiteouts and opaque directories are its own format

Not overlayfs's (2026-12-07). myfs has no extended attributes, so a
whiteout is a directory entry of the type `DT_WHT` with inode 0 (as
BSD's UFS keeps them), and an opaque directory is a flag in its inode;
both under one incompatible feature, set by the first one written.
Mounted alone, myfs shows a whiteout as a character device 0/0, as
Linux shows overlayfs's.

Each operation a layer needs (a whiteout put, a `rename` leaving one,
a file made with no name and linked into place) is one of myfs's
operations, so whole or not there after a crash: overlayfs needs a
work directory and renames to get there, myfs a transaction.

### An overlay's directory is known by the read-only layer's handle of it

Copied up or not (2026-12-09). A handle that lasts needs no objects of
the overlay's own: a directory a read-only layer has is known by the
topmost such layer's handle of it, before the top has a copy and
after, and only a directory of the top alone by the top's. It lasts
because the read-only layers never change and such a directory is
never renamed, nor one above it.

Chosen over a table of the overlay's merged directories (memory for
every directory looked up) and over a mark on the top's copy naming
the directory it was copied from (a change of myfs's format).

- The overlay keeps each directory a read-only layer has a part of as
  it hands out its handle: its path, which never changes, and the
  handle of its copy on the top (`Kept`). A layer whose directories'
  handles do not last is refused.
- **The overlay answers a walk by the directory, and trusts what it
  keeps** (2026-12-14; `whatAt`): a directory it keeps is never
  renamed and is marked when it is taken away, so nothing is asked
  again under its lock. Only with one lower layer; with more, a middle
  layer could hide the lowest, and the path is walked. A listing, a
  copy-up and an `rmdir` of a directory the image has a part of still
  ask the top by a path. Chosen over a memo of paths in the top, a second cache of
  what the cache of names holds.
- **It keeps which layers apply under a directory across changes of
  files** (2026-12-10; `Memo`): only a step that changes a directory
  on the top moves its count of changes.

### The initrd's archive is indexed once

Decided 2026-12-10 (`tar.Index`). tarfs searched the archive header by
header for every question. Now the root's archive is indexed when it
is mounted: a record of 32 bytes for every name and a hash table keyed
with a secret of the boot, which is less than Linux keeps for every
name of an unpacked initramfs. Indexed, its handles last, so an
overlay can lie over it.

### EROFS: compressed files through the page cache, a decoder of my own

Decided 2026-12-07. The image is untrusted input, so the LZ4 decoder is
MyOS's own Zig, every length and distance checked
(`src/kernel/fs/lz4.zig`), and nothing of Linux's GPL code is taken:
the layouts are from the format's documentation. A page is decoded when
the page cache fills it, into a 64 KiB window each volume has from its
mount, never on the kernel's stack. What is refused with `EIO`
is not read: `tools/mkerofs` makes none of it, and `mkfs.erofs` only
when asked. `tools/mkerofs` makes the images.

## Storage: myfs, the page cache and what is promised

### The disk is a copy-on-write filesystem of MyOS's own, kept replaceable

Decided 2026-11-27: myfs ([persistence](persistence.md#part-two-myfs-the-format-on-the-disk)). Copy-on-write
throughout, B-trees, checksums in parent pointers, two superblocks
taking turns; a commit writes the tree, flushes, and writes the
superblock. littlefs's commit protocol and the ZFS family's "never
overwrite what is live" are the models.

Chosen over ext4 (a journal: overwrites in place are not atomic
without writing data twice, no data checksums, no cheap snapshots) and
over btrfs (copy-on-write and Linux's tools, but the largest to
implement). So that another format can take its place later at the
cost of one module:

- Nothing outside the filesystem module sees inside it
  (`fs/myfsfs.zig`): the VFS, the page cache and the block layer are
  the same for any format.
- The promises below are defined and tested at the VFS, so any format
  is held to them; the crash replay does not know the format.
- System updates use the image's two partitions, not this format's
  snapshots.
- A version and feature flags are on the disk from the first `mkfs`.
- `mkfs` and `fsck` are in `tools/`, and `fsck` is run against every
  image the tests leave behind.

**FAT32 is for exchanging files, not the disk** (`fs/fat32.zig`): it
has no atomic `rename`, no `fsync` with a meaning, no links, no modes,
and programs on it would appear to work and lose data in a crash. It
is mounted as a volume that says what it cannot do.

### What a program is promised

Decided 2026-11-27, and written down on one page
([persistence](persistence.md)), which is the decision: the promises
are stated, and tested by replaying every prefix of the block writes a
run recorded (`tools/crash-replay`).

- **A write-back error sticks to the file.** Failed pages are never
  quietly made clean, which is what "fsyncgate" was on Linux. An error
  found after `write` returned is told once to each open file at
  `close`, and to every `fsync` (Linux's `errseq`).
- **Commits are whole.** A `rename` is ordered after the writes to the
  file renamed, so "write a temporary, rename" is safe even when the
  program forgets `fsync`.
- **`fsync` means on the medium**: a flush or FUA before the commit
  counts.

### The page cache is the only cache

Of block devices and of files alike, so flush ordering has one owner
(`pagecache.zig`, `block/device.zig`); there is no block cache of its
own. Its dirty thresholds are no larger than Linux's.

- **`write` goes into the file's pages only**, and the filesystem is
  told at write-back (delayed allocation; 2026-12-01). The room is
  kept at `write` as a count, not for each page. Every commit writes
  back every file's pages first. A writer above the hard threshold
  waits for the write-back thread, and a system call's write-backs run
  on syncer threads, both for the stack.
- The syncers' queue has a lock of its own and a finished sync wakes
  only its asker; the count of failed write-backs is read without the
  lock, as Linux reads `errseq_t`. Counts and batches for each CPU (as
  Linux's `percpu_counter` and `folio_batch`) were considered and are
  not where the waits were.
- What a commit is promised to have: every change to names and
  metadata before it, every page written before its write-back began.
- **The cache's hash chains have locks of their own**, and a read of
  cached pages takes only its chain's, rather than a lookup with no
  lock, which would need a way to free entries safely that the kernel
  does not have.
- A file's pages are single pages wherever the allocator had them,
  not physically contiguous runs as Linux's large folios.

### A volume's lock: many readers or one writer, never held while the disk is waited for

Decided 2026-11-30. Reads of cached data take no lock of the volume's.
On myfs readers of the tree share a reader-writer lock; a change is
one at a time, since the tree is one copy-on-write B+tree whose every
change dirties its root. A lock for each inode would order changes
that still take turns at the tree, so there is none, and no order of
inode locks for `rename`. A commit lets changes in once it has written
the tree and the map, while it waits for the device
([locking](locking.md#the-locks-of-a-myfs-volume)).

Readers of the tree with no lock were built alone and measured slower
(a change then copies every node it changes), so they wait for the
steps that let changes run in parallel.

### myfs's superblock is written with Force Unit Access, not a log for `fsync`

Decided 2026-12-09. A commit was tree, flush, superblock, flush. Now
the superblock is written with FUA where the device has it, which is
the second flush's whole work; nothing on the disk changed, and a disk
without FUA keeps the flush.

Not done instead: a log of `fsync`s (btrfs's log tree, ZFS's intent
log), which is a second recovery path and would have to keep the order
of a `rename` after the writes before it that whole commits keep for
free; and group commit, since commits taking turns at the volume's
lock already join what came in meanwhile.

### An `fsync` of a file the last commit has as it is commits nothing

Decided 2026-12-10. `dpkg` unpacks a package's files, then `fsync`s
and renames them one by one; on myfs every one of those was a commit,
since the rename before it had changed the volume.

What `fsync` promises is Linux's: the file's data and metadata on the
medium when it returns. myfs keeps which inodes changed since the last
commit as a bit for each at a hash of its number
(`myfs.volume.Touched`, 512 bytes a volume). A bit shared with another
inode is one more commit, never one fewer: the set says "maybe
changed" or "certainly not".

What is no longer promised is the side effect: an `fsync` of an
unchanged file no longer commits other files' changes, as on ext4. A
directory's `fsync`, `syncfs` and `sync` commit always. Chosen over a
set with no collisions, which grows with the changes between two
commits.

### A superblock this code may not open refuses the volume

Decided 2026-12-14. A superblock with a right checksum but an unknown
version, block size or incompatible feature, newer than the one this
code can open, refuses the volume (`error.Unsupported`): the mount
fails with `EINVAL`, as ext4's does, and `fsck-myfs` checks nothing
and never says "clean". Before, such a superblock counted as damaged,
and old code would open the volume at the commit before and write over
blocks the newer one uses.

A refusal over guessing: the commit before is not the volume's state
any more. And the commit that first sets an incompatible feature is
followed at once by a second (`Volume.commit`), so both superblocks
have it. One whose checksum is wrong is damage, and the older
superblock is used.

### A short link's target is kept in myfs's tree

Decided 2026-12-14: a change of the format, under the feature flag
`INCOMPAT_INLINE_LINKS`. A target of up to 255 bytes is an item of the
tree beside the inode, and the link holds no block.

- The version stays 1. The flag is set by the first such link, never
  on a volume made, so code from before refuses only a volume that has
  one.
- A volume from before is read and written as it is; nothing is
  converted. I took that over a mount option to keep a volume in the
  old form.
- An item of its own, not bytes after the inode: every change of an
  inode writes the inode's item again, and the inode cache holds
  inodes of one size.
- 255 bytes, so the item is no larger than the largest directory
  entry. Small files stay out of the tree: a file changes, and its
  pages are the cache's.

### myfs's cache of inodes: one for every volume, a slot for every 16 pages of memory

Decided 2026-12-13; before, each mounted volume had a cache of that
size. The size is below what Linux holds on the same machine with as
many files in use. Held to Linux's bare hash table instead, a
directory of 10 000 files no longer fitted and lookups were a quarter
slower; I chose this size over that. An inode in use is held by its
number, not its slot. The slots are not given back under pressure as
Linux's inodes are.

A slot is found by the inode's number modulo the slots, whose count is
rounded up to a power of two (`icache.zig`). A multiplicative hash was
slower, and two slots for each hash were tried and left out: no
faster, and slower with four copies.

### FAT32: a large directory's names hashed in memory

Decided 2026-12-02. FAT has no index on the disk. MyOS keeps a hash of
each large directory's names, bounded and let go of when memory is
short, and every slot it gives is read and compared on the disk, so it
never answers what a scan would not. A removed file's clusters are
freed after the next flush anything makes, not by a flush of their
own ([persistence](persistence.md#fat32)).

## Devices and drivers

### PCI drivers are bound by a registry

Decided 2026-12-06 (`drivers/pci.zig`). A driver registers what it
matches and a probe function, and the PCI core calls each probe with
every device it matches (`pci.bind`), so the boot code does not know
which drivers the machine has.

### Every driver is to be a process

Decided 2026-12-14; a target. The network cards' drivers, the e1000e's
and virtio-net's, run as processes
([below](#a-network-cards-driver-is-a-process-the-stack-across-shared-rings)),
and the input devices' of virtio and of the xHCI USB controller
([below](#an-input-devices-driver-is-a-process-the-input-layer-across-a-shared-ring)),
on what a driver in a process is given
([below](#a-device-is-handed-to-a-process-through-its-node)); every
other driver of the machine's own devices is still compiled into the
kernel and runs in ring 0. Before, only drivers for real GPUs were to be
processes.

A driver is the code of a kernel most likely to be wrong and the
largest part of Linux, where a fault in any of them is a fault of the
kernel. As a process a driver has the device it was given and nothing
else: its registers, its interrupts as events, and memory for DMA that
the IOMMU holds the device to. A driver that fails is started again.
The versioned interface was made so that system calls could stand
behind it.

What it costs is a switch between the kernel and the driver on a path
that has none today, most of all for the disk. So each driver is moved
alone and measured before it replaces the one in the kernel, and the
cost that is accepted is written down in numbers. What stays in the
kernel (the timers, the interrupt controllers, the bus's enumeration,
the port the kernel's own messages go to, the PS/2 controller:
[below](#the-ps2-keyboard-and-mouse-stay-in-the-kernel)) is named with its
reason.

Chosen over new drivers only as processes with the existing ones left
in the kernel (the smaller change, which keeps today's speed on the
disk and the network), and over deciding driver by driver.

No driver of MyOS writes a device's memory that outlives a reset: its
efuse, its flash, a GPU's VBIOS, an EEPROM or an option ROM. It reads
them only; a device's firmware in flash is updated by its vendor's
tools, outside MyOS. A write there cannot be undone by a reboot, and
can leave a card without its MAC address or its calibration for good.
The IOMMU does not help: it holds the device's DMA, not what the driver
tells the device. So each driver has a host test that shows it has no
path that writes such memory, and where a chip keeps the registers that
write it apart from the others, the kernel does not map them into the
driver's process at all.

### A device is handed to a process through its node

Decided 2026-12-15 (`kernel/pcidev.zig`, `drivers/iommu.zig`, `drivers/vtd.zig`, `drivers/amdvi.zig`,
`drivers/pcidev_uapi.zig`, `drivers/driver_proc.zig`), after reading
what seL4, Fuchsia, MINIX 3, Linux's VFIO and uio, Redox and SUD do
([research](research.md#what-others-do-sel4-fuchsia-minix-3-vfio-and-uio-redox-sud)).

- **A device file, not system calls of its own.** Each device that can
  be handed out has a node, `/dev/bus/pci/<address>`, and opening it
  claims the device for the open file: the descriptor is the right to
  the device. So what every descriptor has comes with it: a profile or a
  view can give a program the node or not, a right can be taken off
  the descriptor, it can be passed to another process, `poll` and
  `epoll` wait on it, and its end (a `close`, the process's end) is
  where the device is taken back. The calls on it are `mmap`, `read` and
  MyOS's own `ioctl` requests, under a type byte no Linux device uses;
  the node's major is one Linux keeps for local use (240). New system
  calls would have needed a handle of their own for all of that, and
  their numbers outside Linux's range besides.
- **Which devices.** Those no driver in the kernel took, that are no
  bridge and no display (the kernel draws on the firmware's framebuffer
  in its BAR), and that an IOMMU covers: a device whose DMA cannot be
  held is never handed out. The node is root's 0600, and opening it
  needs `CAP_SYS_RAWIO` too.
- **Registers, I/O ports.** BARs are mapped by offset, uncached, as a
  region of their own kind that a child of `fork` does not get; the
  pages of the MSI-X table never are. I/O ports are a call each.
  Configuration space is read only: its BARs, MSI and command register
  are the kernel's.
- **Interrupts as events.** MSI, or MSI-X entries 0 and 1, each on a
  vector of the kernel's, whose handler counts the interrupt for the
  claim, ends the requests of the readers waiting on the completion
  core's queue and tells its pollers. `read` gives the count since the
  last, as uio's, or of 16 bytes each entry's apart: a device whose
  queue and own events (virtio's configuration) have an entry each is
  not read for the second on every interrupt of the first.
  The legacy line is not handed out: it is shared and level-triggered.
- **DMA.** Memory for DMA is the kernel's: a memory object whose pages
  are made at once, mapped in the device's IOMMU domain at bus
  addresses the kernel gives out, a page left unmapped after each, and
  mapped by the process by an offset. The process never chooses a bus
  address and never learns a physical one. What a process pins is
  charged to its `RLIMIT_MEMLOCK`, as Linux's VFIO charges it: 8 MiB by
  default, with what it has locked by `mlock` counted, no limit with
  `CAP_IPC_LOCK` (the same check as `mlock`'s). The first 8 MiB of a
  device's are at low bus addresses, below every DRM window; past them,
  from 256 GiB up, for devices that reach that far (a GPU). Today the
  drivers the kernel starts hold `CAP_IPC_LOCK` (they run as user 0 with
  every capability), so the limit binds only drivers run without it
  ([roadmap](todo.md)).
- **The IOMMU.** Intel's VT-d, in its legacy mode, its tables
  invalidated through registers; or AMD's AMD-Vi, its device table and
  v1 page tables invalidated through its command buffer, its faults
  read from its event log; one interface over both, so what hands
  devices out is not told which. A device whose requests reach AMD-Vi
  under another's id (behind a PCIe-to-PCI bridge) is not handed out.
  Translation is turned on the first
  time a device is handed out; until then nothing changes. A device
  handed out is a domain of its own; every other device is passed
  through untranslated (Linux's `iommu=pt`): the drivers in the kernel
  are not confined by it today. Interrupts are not remapped, so a
  handed-out device can still write an interrupt message of its own;
  that is why the node also needs `CAP_SYS_RAWIO`. A fault is logged and
  counted for its device, which the claim can read.
- **When the driver dies.** The claim is held by the open file and by
  each mapping of the registers; when the last goes, a killed process's
  too, the device is stopped (MSI and MSI-X, bus mastering and decoding
  off), its domain taken down, its DMA memory freed, and its
  configuration header written back as before the claim; then another
  process can claim it. A function-level reset of the device is not
  done yet. Starting the driver again is whoever started it: the
  kernel, for the driver programs it starts
  ([below](#the-kernel-starts-the-driver-programs-and-starts-them-again)).
- **Taken from a running driver.** Whoever handed the descriptor on
  revokes it (`myos_revoke`,
  [above](#rights-are-taken-back-through-the-open-file)): the device is
  stopped at once, and given back when the driver's last mapping of its
  registers is gone, whether the driver closes the descriptor or not.
- **The interface.** A driver written against the driver interface
  (`drivers/driver.zig`) runs on these calls unchanged
  (`drivers/driver_proc.zig`): `pci_bar` gives the BAR's offset,
  `alloc_page` the bus address, and `msix_setup`'s handlers are run from
  `wait_while`, the one place such a driver waits. One thread, one
  device; a network card's driver attaches to the kernel's card for
  the device
  ([below](#a-network-cards-driver-is-a-process-the-stack-across-shared-rings)).

Chosen over VFIO's groups and containers (one device is one domain
here) and over letting the driver choose its bus addresses (Fuchsia's
BTIs give them out too). Not done yet: interrupt remapping, PCIe's
access control services against DMA from one device into another's
registers, a reset of the function, and the disk the
system starts from driven by a process.

### A driver process serves a device node, its ioctls forwarded as CUSE's

Decided 2026-12-20 (`kernel/pcnode.zig`, `drivers/pcidev_uapi.zig`).
A real GPU's programs (Mesa's NVK, for one) speak to it through
`ioctl`s of its driver's own, which the kernel does not implement and
should not: that would put the driver's uAPI back in ring 0. So a
driver that is a process can serve a node of its own, and the kernel
forwards what programs ask of it, as Linux's CUSE forwards a character
device's calls to a program.

- **The node is the kernel's.** The driver names it at its attach
  (`NODE_ATTACH`), one name in `/dev`, made then, root's 0600, of a
  major Linux keeps for local use (241). It outlives the driver: the
  next one must attach under the same name. A program opens it by its
  permission bits and needs no right of the device's.
- **`ioctl`s as CUSE has them.** The argument is copied as the `ioctl`
  number says (`_IOC_SIZE`, `_IOC_DIR`). For pointers inside it, the
  driver answers with the ranges of the caller's memory it wants
  (`NODE_RETRY`, CUSE's `FUSE_IOCTL_RETRY`), and is asked again with
  them; its last answer names the ranges to write back. Every copy is
  done by the caller's own thread in its own address space, so the
  driver never reaches the caller's memory, the kernel needs no copy
  into another process's address space, and what the driver wrote is
  read once into the kernel's memory and checked before it is used.
  `open` is asked too (the driver may refuse it), and the last `close`
  is told, never answered.
- **When the driver ends**, its calls end with `ENODEV`, and every
  call of a file opened before it does too, as on a device unplugged
  in Linux: what the driver kept for the file is gone with it. An
  `open` waits up to 5 s for the next. A driver that holds a call more
  than 10 s is killed, and started again by whoever started it.

Chosen over the driver reading and writing the caller's memory with a
call of its own while a request is out (as Linux's `access_process_vm`:
simpler for a driver, but it needs a copy across address spaces in the
kernel, and care with the caller's other threads), and over forwarding
DRM's driver-specific range on a DRM node now (what a real GPU's Mesa
driver wants, with GEM's buffers shared between the kernel and the
driver, which is designed with that driver, not before it). Not done
yet: `mmap` and `poll` of a plain node; a DRM node whose driver's range
is forwarded is
[below](#a-gpus-driver-process-serves-a-drm-render-node-drms-core-stays-the-kernels).

### A GPU's driver process serves a DRM render node, DRM's core stays the kernel's

Decided 2026-12-20 (`kernel/drm/served.zig`, `kernel/pcnode.zig`,
`drivers/pcidev_uapi.zig`). A real GPU's Mesa driver (NVK on a
driver of MyOS's own with nouveau's uAPI) opens a DRM render node,
checks its major (226) as libdrm does, finds its PCI device in `/sys`,
and makes DRM's core requests besides its driver's own. So the driver
asks for a DRM node (`DRM_ATTACH`), not a plain one.

- **The node is a node of `pcnode.zig`**, with its rings, slots,
  copies and end, and a DRM device on it:
  `/dev/dri/renderD<n>`, `n` 129 and the device's number (Linux's
  render minors run from 128; 128 is a virtio-gpu's here), its PCI
  device in `/sys` with the node in its `drm`. A render node alone, no
  primary node: a GPU driven by a process has no display on DRM's side
  yet.
- **DRM's core is the kernel's**: `VERSION` (named as the attach says),
  `GET_CAP`, `GEM_CLOSE` and PRIME work on the kernel's GEM objects,
  the same `drm.Gem` a dumb buffer is, so a buffer maps by its fake
  offset and leaves and comes back as a `dma-buf` as any. Only the
  driver's range (`DRM_COMMAND_BASE` on) is forwarded.
- **Buffers are the kernel's memory.** The driver asks for one
  (`DRM_BUFFER_NEW`): the kernel allocates it whole, maps it in the
  device's IOMMU domain at a bus address of a window of its own, and
  maps it for the driver too. The window is from 16 MiB, as large as
  the device's DMA reach lets it be (the attach says how many bits,
  as Linux's `dma_set_mask`): 16 MiB below 32 bits (QEMU's `edu`
  device reaches 28), else half of the machine's memory, what Linux's
  TTM lets a GPU's buffers take of it, below the 39 bits the IOMMU's
  tables translate. A buffer may be as large as the window, which is
  what all of the driver's buffers hold at once. The driver names it by an id of its own; it never sees a
  caller's handle unnamed nor a caller's memory. An answer gives a
  buffer to the caller: the kernel writes the caller's handle and the
  offset its file maps it at into the argument, where the answer says
  (checked to be inside an argument given back). A request with
  handles in it is answered `NODE_RETRY` naming them, and asked again
  with the driver's ids for them (0 for none of its own). An answer
  one of whose buffers cannot be given (past the caller's limit) gives
  none: the handles its earlier gives made are taken back.
- **Who holds what.** A GEM object holds the memory, not the driver's
  buffer: the last handle gone, the driver is told in the ring of
  releases (`NODE_RELEASE_BUFFER` and the id) and frees it, unmapping
  it from the domain; a driver that ends has its buffers freed. Mappings
  and `dma-buf`s keep the memory either way, so what a program holds
  stays valid after its driver ends, while every request of a file of
  that driver is `ENODEV`, as on a GPU unplugged in Linux. A buffer in
  the device's own memory is held otherwise (below).
- **A buffer is charged to the program it is made for**: the caller
  whose request the driver first answers with it, against its
  profile's `limit gpu` as a buffer of virtio-gpu's is
  ([below](#the-gpus-memory-charged-to-its-maker-and-a-hung-context-reset-alone)).
  Past it the call is `ENOMEM` and the driver is told in the ring of
  releases that the buffer is gone, as at its last handle, so it frees
  it. Given again (named back, or to another file) it is not charged
  again, as a buffer taken in through a `dma-buf` is not.
- **A buffer may be in the device's own memory**, a range of whole
  pages of one of its memory BARs the driver names
  (`DRM_BUFFER_BAR`): a GPU's VRAM, where NVK places most buffers on a
  discrete card. It is given and let go of as the others, and charged
  as they are. A program maps it as a device's memory, write-combining
  as Linux maps VRAM, each page faulted in from the BAR; the mapping is
  never copied by `fork`. A BAR's pages of the MSI-X table stay the
  kernel's.
- **A buffer in a BAR leaves as a `dma-buf`** (`PRIME_HANDLE_TO_FD`),
  a file of its own: it seeks to the buffer's size, and its `mmap`
  (shared and inside it, else `EINVAL`, as Linux's `dma_buf_mmap` and
  TTM check) maps the BAR's pages as the GEM object's mapping does, so
  it is taken back with them. It comes back in
  (`PRIME_FD_TO_HANDLE`) as the same buffer, on its own node alone. On
  Linux a GPU's driver moves such a buffer to system memory to share
  it with another device, or lets the other reach the BAR peer to
  peer; here the BAR's pages are the driver's and cannot move, and no
  other device's DMA window ever maps a BAR, so another device's file
  is refused (`EINVAL`, as `amdgpu` answers an importer that cannot
  reach a buffer held in VRAM). No device but its own reaches the BAR,
  so taking the CPU's mappings back takes back every access to it.
- **A buffer in a BAR is held as Linux holds a GEM object**: by its
  GEM objects (each by its handles), its `dma-buf`s and its mappings.
  The driver is told it is gone when the last of them goes, not at its
  last handle, so a `dma-buf` a program passes on (a client's buffer
  on its way to the compositor) keeps it. Once the driver has freed it
  or ended, nothing tells it again.
- **Its mappings are taken back** when the driver frees the buffer or
  ends, as Linux's `drm_vma_node_unmap`: the buffer is marked at once,
  so no fault maps a page of it and no new mapping is made (`ENODEV`),
  then every page-table entry of it in every process that mapped it,
  through a handle or a `dma-buf`,
  (listed by ID) is taken out and flushed. A touch after is `SIGBUS`.
  A free returns once that is done, so the driver may give the pages
  to another buffer (a move) at once. At the driver's end it is done
  on a thread of the kernel's (the end may come where no lock may be
  taken, under an address-space lock), and the device is not claimed
  again until it is done: the BAR is the next driver's only when no
  program reaches it.
- **Events** the driver sends (`DRM_EVENT`, of its own types, from
  `0x80000000` on, as Linux's driver-private events) go into the open
  file's queue of DRM events, read and polled as any.
- **Sync objects are the kernel's**, as on any DRM device of MyOS's
  ([below](#drms-sync-objects-are-the-kernels-on-every-device-that-has-them)):
  a caller makes, waits for, exports and imports them with DRM's own
  requests, never forwarded. A request of the driver's that names some
  (a submit's waits and signals, in its own layout) is told them as
  handles are. An answer `NODE_RETRY` names points of the caller's
  objects to wait for (`NodeRequest.waits`, 8 at most); the kernel
  waits for them on the caller's thread (a signal ends the call
  `EINTR`) and asks again with a status for each: 0, `ENOENT` for a
  handle the caller has not, `EINVAL` for a point not there, or the
  error its fence was signalled with. The last answer names, for a
  result that is no error, the objects to signal
  (`NodeRequest.signals`, 8 at most), each with a point (0: in place
  of its fence) and a fence id of the driver's own. The kernel makes
  the fence when an answer first names the id and keeps it in the
  driver's table (1024 at most, as a Linux driver's fences in flight
  are bounded by its rings), every handle looked up first: one the
  caller has not ends the call `ENOENT` with none put in. The driver signals
  the fence when its device's work is done (`DRM_FENCE_SIGNAL`, with
  0 or a negative error number for work not done, as Linux's
  `dma_fence_set_error`). A driver that ends has every fence it made
  and has not signalled signalled with `ENODEV`, so no waiter waits for
  a driver that is gone; its files' calls on sync objects are `ENODEV`
  from then on, as every call of theirs.

Chosen over the driver making GEM handles in the caller's file itself
(it would reach the kernel's handle tables) and over translating handles
in a known table of the driver's requests (the kernel would hold the
driver's uAPI). A submit's waits are the caller's, as Linux's virtio-gpu
waits in its `EXECBUFFER`, rather than the driver queuing the submit
behind them as a driver with Linux's scheduler (`drm_sched`) does: a
wait in the kernel needs no new interface. Not done yet
([todo](todo.md)): a submit queued behind its fences, returning at
once; a `dma-buf` of another device's made known to the driver.

### One versioned interface is the only way a driver reaches the kernel

Decided 2026-12-06 (`drivers/driver.zig`, `kernel/driver_impl.zig`):
an `extern struct` of C-ABI functions in a file that imports nothing
of the kernel. A driver written against it refuses an interface it was
not written for. So far it holds what the e1000e, virtio-net,
virtio-input and xHCI use (version 2: a word of the configuration
space, where virtio says where its registers are, and the counters a
card's driver keeps for the kernel to read; 3: input devices; 4: the
monotonic clock, for a driver that waits on its device within a
deadline, as xHCI's commands do); the other drivers keep their
kernel-side probes. For a
driver that is a process, system calls stand behind it
(`drivers/driver_proc.zig`).

### A network card's driver is a process, the stack across shared rings

Decided 2026-12-15 (`kernel/pcinet.zig`, `drivers/pcidev_uapi.zig`,
`drivers/driver_proc.zig`, `drivers/e1000e_main.zig`,
`drivers/virtio_net_main.zig`), after reading how seL4's sDDF and
Fuchsia's network devices put the boundary
([research](research.md#the-boundary-between-a-network-driver-and-its-stack)).
The e1000e was the first driver that runs as a process, the same source
that ran in ring 0; virtio-net, the card of almost every virtual
machine, the second, the same driver with what it took from the kernel
asked of the interface instead (its capabilities in the configuration
space). Nothing of either is in the kernel.

- **The kernel's card stays the kernel's.** The card is a network
  device of the kernel's from boot on, made when a driver program is
  found that matches it; the stack takes it as any card, and its link
  is down while no driver is attached. A driver attaches through its
  claim of the device (`NET_ATTACH`), giving the card's address and
  link, and its end detaches it.
- **Two rings in memory the two share.** The kernel makes the memory
  and the process maps it through the device's descriptor: a header
  page and 128 slots of 2 KiB in each direction, frames to send and
  frames received, each ring of one producer and one consumer with two
  free-running counters, as sDDF's queues. Batches in both directions:
  the kernel tells the driver of frames to send only when it put one
  into a ring the driver had emptied (its `read` ends), and the driver
  tells of what it received once for as many frames as it put in
  (`NET_KICK`), on its way back to waiting.
- **Copies, not shared buffers.** The kernel copies a frame to send
  into a slot, and copies a frame received out of its slot before the
  stack reads it, so a driver that changes the memory under the kernel
  changes nothing the kernel checked; it checks the counters and the
  lengths too. The driver copies between the slots and its device's
  own buffers, as its interface (`send`, `netdev_deliver`) has it. So
  a frame is copied once more each way than in ring 0, at 2 KiB the
  smallest cost of the move ([measured](development.md#a-network-card-whose-driver-is-a-process)).
- **The stack's work on the driver's thread.** The frames a driver
  tells of are given to the stack in that call, on its thread, as a
  card's own thread does in ring 0 (NAPI's way): no thread of the
  kernel's is woken for them.

What it costs, under KVM with four CPUs: 64 KiB from the host in 592 µs
against 637 µs in ring 0, so no throughput is lost; a datagram to the
host and back in 29.5 µs against 25.2 µs. The driver looks at what it
received once after it sends, before it waits, and tells of it at
once: an answer is then not held up by the card's interrupt, which a
device may delay (QEMU's e1000e did, by some 55 µs, and the round trip
took 85.7 µs before) ([numbers](development.md#a-network-card-whose-driver-is-a-process)).

The virtio-net card's driver, the same way: 64 KiB from the host in
184 µs against 197 µs in ring 0; a datagram to the host and back
in 70.8 µs against 58.5 µs. Of that, 1.7 µs is the process's (the
driver's wake, the copies, its system calls); the rest is QEMU's
emulated IOMMU, through which every access of the device's to its
queues goes once translation is on. Its link is read only on its
configuration's own interrupt, as reading it on each would cost a VM
exit a frame
([numbers](development.md#a-network-card-whose-driver-is-a-process)).

Chosen over zero copy (the device writing into slots the kernel reads,
as sDDF and Fuchsia do, which needs buffers handed back and forth by
index and the kernel trusting what it reads in place, or a copy there
anyway), over a thread of the kernel's taking in what the driver put
in (a wake-up more for each batch), and over system calls of its own
for each frame. Not done yet: more than one queue a card, and checksum
and segmentation offloads.

### An input device's driver is a process, the input layer across a shared ring

Decided 2026-12-15 (`kernel/pcinput.zig`, `drivers/pcidev_uapi.zig`,
`drivers/driver_proc.zig`, `drivers/virtio_input_main.zig`). The
virtio keyboard, mouse and tablet are each driven by a process, the
same driver that ran in ring 0 written against the interface, which
has two calls more for it (`input_register`, `input_report`, version
3). The input layer, evdev, stays the kernel's: it is what programs
open, and its rules are Linux's. The xHCI USB controller is driven the
same way (`drivers/xhci_main.zig`), one process for the controller and
the keyboards and mice on it, each its own input device.

- **The event device stays the kernel's.** Only the driver can say what
  the device is (its configuration, a USB device's descriptors), so an
  event device is made at the attach of a description the device that
  was handed out has not had (`INPUT_ATTACH`), up to 8 for one device,
  and kept for as long as the kernel runs. A driver started again
  attaches to the same ones, found by their descriptions; programs that
  had them open read on. A USB device the driver no longer finds keeps
  its event device, with no driver and no keys down. A driver's end
  lets go of every key it had down, as Linux does when a device goes, so
  no key is held down while no driver runs. The boot waits (up to 3 s)
  for each driver to say it has attached all it found (`INPUT_READY`,
  which a driver program says once its probe is done) before it starts
  the first program, so it finds the devices there as before.
- **One ring for each device, a page the two share,** as a network
  card's receive ring: 256 events of 8 bytes, the process the producer,
  the kernel the consumer, with free-running counters. The driver tells
  of what it put in all its devices' rings once on its way back to
  waiting (`INPUT_KICK`), a packet's events together, and the kernel
  gives them to evdev in that call on the driver's thread. The kernel loads each event in one read before it
  looks at it, checks the counters, and evdev drops what the device did
  not say it reports. Nothing goes the other way: the keyboard's lights
  are not set on any device yet.
- **Stamped with the interrupt's time.** The kernel notes when the
  device's interrupt came and stamps the events it takes in with that,
  as a driver in ring 0 stamps them in its interrupt handler: the time
  a program reads in each event is when the key was pressed, not when
  the driver's process came to run, which pointer acceleration and key
  repeat go by.
- **The console's characters from a USB keyboard.** A machine may have
  no other keyboard, and the kernel's terminal is to be typed at: so the
  kernel makes characters of the keys a USB keyboard's driver reports
  (`kernel/input/console_keys.zig`, the US layout with Shift, Ctrl and
  Caps Lock, as the PS/2 keyboard's), as Linux's virtual terminal takes
  them from every keyboard's events. The virtio keyboard gives none, as
  it never did. While no driver runs a USB keyboard types nothing; the
  PS/2 keyboard stays in the kernel for that
  ([below](#the-ps2-keyboard-and-mouse-stay-in-the-kernel)).

What it costs: a key takes some 11 µs more from the interrupt to the
program under KVM (a median of 37 µs against 26 µs in ring 0), the
thread's wake and the device's notify through the emulated IOMMU;
well below a frame's 16,700 µs at 60 Hz. A USB key takes some 28 µs
more (medians of 52 to 86 µs against 42 to 58 µs in ring 0, four runs
of each taken in turn): the thread's wake (15 µs), and the endpoint
armed again and the event ring handed back before the driver waits
(two writes of the controller's registers, 17 to 23 µs and 9 µs: after
the first, QEMU reads the new request through its emulated IOMMU, which
it did not for the controller in ring 0)
([numbers](development.md#an-input-device-whose-driver-is-a-process)).

### The PS/2 keyboard and mouse stay in the kernel

Decided 2026-12-15 (`drivers/ps2_keyboard.zig`, `drivers/ps2_mouse.zig`).
The i8042 controller and the keyboard and mouse behind it are named
among what stays in ring 0, with these reasons:

- **The kernel's console keyboard.** The PS/2 keyboard gives the
  kernel's terminal its characters from the first moment of the boot,
  before any process runs and when none can (no `init`, a driver
  program that cannot start), as the serial port carries the kernel's
  own messages. A machine's last way to be talked to is not to depend
  on a process being scheduled.
- **The controller is also the machine's reset line.** The i8042's
  command port (0x64) takes the command that pulses the CPU's reset
  (0xFE, which MyOS's reboot uses) and, on real machines, writes to its
  output port (the A20 gate and the reset line). The CPU's I/O
  permission bitmap grants a port whole, so a process given the
  controller could reset the machine; only the kernel reading every
  command would hold it to the keyboard's and mouse's, which is most of
  the driver left in the kernel anyway. The data port is shared by the
  keyboard and the mouse, so neither could be a process alone.
- **Nothing to confine with an IOMMU.** The controller does no DMA: a
  fault in its driver is a wrong byte, not a write to any memory. What
  a process would hold is the I/O ports and two ISA interrupts (1 and
  12, edge-triggered through the I/O APIC), for which nothing is handed
  to processes today.

Chosen over a process given ports 0x60 and 0x64 through its TSS's I/O
bitmap (as Linux's `ioperm`, scoped to those two ports) with IRQ 1 and
12 as events, and over a port call each through the kernel that
refuses the reset and output-port commands. The PS/2 keyboard and
mouse are on few real machines today and on QEMU's; the USB ones,
xHCI's, are processes
([above](#an-input-devices-driver-is-a-process-the-input-layer-across-a-shared-ring)).

### A disk's driver is a process, the block layer across shared rings, the page cache's pages mapped per request

Decided 2026-12-15 (`kernel/pcblock.zig`, `kernel/pcblock_core.zig`,
`drivers/pcidev_uapi.zig`, `drivers/driver_proc.zig`; the interface's
version 5: `block_register`, `block_complete`, `block_ready`). The
kernel's side is tested with a driver that serves requests from
memory, and is the disk of the NVMe driver that runs as a process
([below](#the-nvme-driver-as-a-process)).

- **The disk stays the kernel's.** It is a block device of the
  kernel's, made for the device that can be handed out, registered at
  its driver's first attach (`BLOCK_ATTACH`: block size, count, largest
  transfer, model), its partition table read then by a thread of its
  own through the driver. Every later attach must say the same, or it
  is refused: the requests the kernel holds were made for that disk.
- **Two rings in memory the two share,** as a network card's: a
  submission ring of 64-byte entries (op, first block, count, tag, the
  request's bus address and length), the kernel the producer, and a
  completion ring of a tag and a status each, the driver the producer;
  free-running counters; at most 256 requests the driver's at once,
  each with a slot of the kernel's and a tag of its slot and the slot's
  generation, so the submission ring never fills and an end of a
  request that ended already names nothing. The driver is told only
  when a request goes into a ring it had emptied (its `read` ends); it
  tells of its ends once for a batch (`BLOCK_KICK`), and the kernel
  checks them in that call. It ends them there too when the driver has
  no other request; when it has, a thread of the kernel's ends them, so
  that the driver goes on with its device while their pages are
  unmapped, and the ends that come during one invalidation are ended
  under the next together. A request is at most 512 KiB (128 pages),
  the page cache's largest write-back, as the NVMe driver in the
  kernel's ring sends them.
- **Large requests: the page cache's own pages, mapped per request.**
  The pages of a request too large for the pool (below) are mapped in
  the device's IOMMU domain when it is put in the ring, at bus
  addresses of their own (one run, so the driver needs only the
  first), readable to the device for a write and writable too for a
  read; an IOMMU that may hold entries that were not
  present (QEMU's AMD-Vi says so, its VT-d with `caching-mode=on`) is
  told of a whole batch with one invalidation before the driver sees
  the counter. The pages of every request a `BLOCK_KICK` ended are
  unmapped with one waited range invalidation (those of several kicks
  together, above), and only then is any of them ended: a page its
  owner gets back is out of the device's reach. A buffer that shares
  its pages with other data (a filesystem's few bytes of metadata) is
  copied through pages of the disk's own instead, so the device never
  reaches memory that is not the request's. A large request is mapped
  so rather than copied: with a range invalidation costing what a
  page's does, a batch of completions costs one, and a disk moves pages,
  not 2 KiB frames
  ([numbers](development.md#mappings-made-one-request-at-a-time)).
- **Small requests copied through a pool of the disk's own** (decided
  2026-12-15, after both were measured). A request of at most as many
  pages as are copied in the time an IOMMU invalidation takes (timed at
  each attach: up to 32 under QEMU, a few on hardware) has its data
  copied through 2 MiB of the disk's own pages instead (one 2 MiB run
  where there is one), mapped once in each driver's domain at the same
  bus addresses: in as it is queued, out as it ends. Why: no IOMMU
  invalidation is waited for to end a small request, which is most of
  a cold read's extra time; the device reaches only the pool for them,
  never the page cache's pages, so what it can reach is the data of the
  disk's own requests; and a write's data is fixed when it is queued,
  so a page changed meanwhile changes nothing on the disk. Compared to
  Linux: its network drivers' copybreak (a small frame copied, a large
  one mapped) on the way to a disk; Linux maps every block request, and
  its bounce buffers (swiotlb) copy all of them where the device may
  not reach memory. The test kernel can be told to map every request
  (`tools/bench/run.sh`'s `BENCH_BLOCK_ZERO_COPY=1`), to measure the
  one against the other, and its tests of the mapped path force it so
  ([numbers](development.md#a-disk-whose-driver-is-a-process)).
- **Every value read back checked.** A tag of a slot there is not, of
  another generation, of a request not the driver's, or ended once
  already; a status the block layer does not have (an I/O error then);
  a completion counter more than the ring holds ahead: passed over,
  counted, and `BLOCK_KICK` is `EINVAL`. The kernel reads nothing
  else back: the addresses are its own.

**When the driver ends.** Its claim is let go of before the device's
domain is taken down, and the requests it had taken and not ended go
back to the head of the queue, in the order they were first queued,
before any that came after them; the next run gets them again. A read
or a write sent again does what it did, and the page cache never has
two writes of the same blocks in flight, so none is reordered; a
controller's reset does not drop its volatile cache, so a flush sent
again covers what was written before it. Their pages stay held by the
dead driver's domain until it is taken down, and only then may they go
to the next. While no driver is attached a request waits up to 30 s
(Linux's I/O timeout) and then ends with `NoDevice`. A request a live
driver has held more than 30 s gets the driver killed, and so started
again: its own recovery (aborts, a controller reset) is inside it, and
this is what stops one that is stuck. A thread of the kernel's looks
every 100 ms. Chosen over ending the requests a driver had with an
error (a write lost to a driver's crash is a filesystem's damage) and
over a timer per request.

**Requests put in the ring a few at a time.** The slot's lock, with
interrupts off, is held for at most 8 requests' mapping and entries at
once, then let go of and taken again: 256 requests of 64 pages queued
while no driver ran, given to the next as it attached, held the lock
2.6 ms at once under TCG and 0.32 to 0.33 ms under KVM; 8 at a time,
0.10 to 0.12 ms under TCG and 12 µs under KVM. Linux's rule, as
there: no long sections with interrupts off.

### The NVMe driver as a process

Decided 2026-12-15 (`drivers/nvme_driver.zig`, `drivers/nvme_main.zig`;
the interface's version 5 with `block_counters`). The NVMe driver runs
as a process against the disk's rings, and drives every NVMe
controller: there is no NVMe driver in the kernel. A disk is made and
named when its driver program is found at boot (`nvme0n1` for the first
controller found), and the boot waits up to 10 s for every disk's driver
to say it has attached (a controller's CAP.TO can be several seconds),
then goes on without the disks that did not, with a log line. A machine
without an IOMMU has no NVMe disk: the initrd alone ([its
task](todo.md)).

- **One thread, up to four I/O queue pairs of 64 entries,** made at
  start and after a reset; a request goes to the first queue with room,
  so a light load rings one doorbell, and 256 requests at once use them
  all. Completions come on MSI-X entry 0, one vector for every queue;
  the driver looks at all its queues when it wakes. Doorbells are rung
  once for a batch (each is an exit under QEMU). A process has no CPU
  of its own to pin a queue to, so Linux's queue per CPU is not
  copied: a queue is chosen by room.
- **No copy, no list to build where it can be helped.** A request's
  pages are one run of bus addresses (the kernel maps them so): where
  the controller takes SGLs (QEMU's does) the command carries one Data
  Block descriptor for the whole run; where it does not, PRP entries of
  the run's pages, the list in pages allocated and mapped once for the
  driver's life, one 1 KiB list a command. A request is at most
  512 KiB (128 pages), so 2 MiB leaves are never reached.
- **It looks before it waits.** While the disk has requests out, the
  driver looks at its queues again and again for up to 100 µs before it
  waits for its interrupt (`driver_proc`'s `pollBlock`), as Linux's
  polled I/O does for requests that ask for it. It keeps its CPU while
  it looks, as the display's driver does: with a `sched_yield` between
  looks, a program that kept the CPUs busy took the CPU for the rest of
  its time slice, and the driver waited behind it, ready but not
  running, with its device's interrupt waking nothing. An interrupt wakes a
  process later than it does the kernel's handler (a halted CPU, the
  return from `ppoll`), and under QEMU that is most of a cold read's
  extra time. With nothing out it does not look at all; while it looks
  it costs the driver's CPU, 6.6 to 23 µs a request in the storage
  benchmarks, the more the slower the disk. Linux's hybrid polling
  (sleep half the device's recent time first, then look) was measured
  and left out: under KVM the sleep's timer wakes a halted CPU as
  slowly as the interrupt does
  ([numbers](development.md#a-disk-whose-driver-is-a-process)).
- **Its recovery inside it,** as Linux's: a command not
  completed in 30 s is aborted, then the controller reset (CC.EN to 0
  and back, queues made again, the namespace checked to be the same
  disk) and its commands sent again; a status that allows it is sent
  again, at most 5 times; a reset that fails gives the controller up,
  and every request ends with `NoDevice` until the driver is started
  again. The driver wakes every 10 ms while it has commands out
  (`driver_proc`'s wait), to watch their time. A process cannot turn
  bus mastering off; the IOMMU keeps a stopped controller from memory
  that is not a request's. The kernel's 30 s watchdog stays above it.
- **The faults the tests make are not in what ships.** The header the
  kernel and the driver share has eight words of test control
  (`BlockCounters.test_control`): only the test kernel writes them
  (`pcblock.setTestControl`, which fails to compile in any other
  kernel), and only the test build of the driver (`/test/nvmedrv`,
  `nvme_options.faults`) reads them; the driver that ships
  (`/usr/lib/myos/drivers/nvme`) has no code that looks at them. The
  test kernel starts the test build in its place; the benchmark's
  kernel starts the one that ships.
- **A disk's driver that attached is started again after the shortest
  pause** (50 ms), whatever its run's length: it brought its device up,
  and its end was a kill or a crash.

### The display driver as a process

Decided 2026-12-16 (`kernel/pcgpu.zig`, `drivers/virtio_gpu.zig`,
`drivers/virtio_gpu_main.zig`; the interface's version 6 with
`gpu_register`, `gpu_complete`, `gpu_outputs`, `gpu_data` and
`gpu_counters`). The virtio-gpu driver runs as a process, behind the
IOMMU, as the network, input and disk drivers do; nothing of virtio-gpu
is left in ring 0.

- **The kernel keeps what DRM depends on.** DRM's objects and uAPI
  stay in the kernel, and so do the resource numbers (a driver started
  again cannot hand out a number already in use), the mapping of each
  resource's pages (one run of bus addresses, so the backing is one
  entry), the copy of each command stream into a pool of the kernel's
  own (the driver never sees the program's pages), the places of the
  host-visible region (no place is given twice, whatever the driver
  says) and the reading of EDIDs (the driver passes them on as bytes;
  a bad one would otherwise be a parser's input in two places).
- **The driver keeps the device:** its queue, its commands and its
  answers, its interrupts, and what the outputs are. A request is one
  of 256 slots of 256 bytes in memory the two share, its tag in a ring;
  the driver turns it into one or two of the device's commands (a
  resource made and its backing attached, or detached and unreferenced)
  and ends it with the answer.
- **One wait a commit, none for a stream.** The scanout and the
  transfer of a commit are not waited for; the flush is, and the
  driver ends requests in order, so a commit costs one round trip to
  the process. A command stream's request ends when the device answers
  its fence, and that end signals the fence.
- **The firmware's framebuffer and the console stay in ring 0.** A
  panic must be able to draw without any process, so the display
  whose BAR holds the firmware's framebuffer is never handed out; on
  QEMU that is the VGA beside the virtio-gpu.
- **A driver that ends:** its requests end with an error and their
  fences are signalled, so nothing waits on a dead process. Requests
  wait up to 5 s for the next driver, and a driver that holds one
  longer than 10 s is killed. At the next attach the kernel first makes
  the display again (each 2D resource with its number on its pages,
  then each output's scanout, picture and flush), so a compositor's
  outputs come back without it knowing. What the host's renderer held
  cannot be made again (the streams that made it are the programs',
  and are not kept): contexts, 3D resources and blobs are lost, and a
  file whose context was made before gets `ECANCELED` from its 3D calls
  until it closes (Linux has no such case to follow). A place of the
  host-visible region a mapping still holds stays held until the
  mapping goes.
- **Left open for real GPUs.** The requests are the device's commands
  in kind, not in format: a driver for another GPU gives the same
  `driver.GpuRequest`s its own meaning, and the kernel side stays the
  same. Only one display a machine is made for now.

### The kernel starts the driver programs and starts them again

Decided 2026-12-15 (`kernel/driver_programs.zig`). A driver program is
a static program in the initrd, `/usr/lib/myos/drivers/<name>`, that
says what it matches in a section of its own (`.myos_driver`: the
interface version and the device ids), which the kernel reads before
it starts it. For each device it matches among those that can be
handed out, a thread of the kernel's starts it from the initrd's bytes
with the device's node, waits for its end, and starts it again: after
50 ms, twice as long each time one ends within 10 s of its start, at
most 10 s. A killed driver's card is down for that moment and comes up
with the next; TCP sends again what was lost. A driver that finds its
device cannot be driven as it is (a virtio-net whose DMA would pass the
IOMMU by) ends with status 78 (`sysexits.h`'s `EX_CONFIG`) and is not
started again: starting it once more would change nothing.

Why the kernel and not `init`: the network stack these drivers serve is
the kernel's and has its card from boot on; the test kernel and every
boot (a tree laid over the root may bring an `init` of its own) have
the same drivers; and the claim's end, which the kernel sees, is the
driver's end. What it starts is only what the initrd holds. A device
the program matches that no IOMMU covers has no driver, with a line in
the log: none is loaded into the kernel's ring any more.

Chosen over a supervisor in MyOS's `init` (MINIX's reincarnation server
is a process), and over the driver loaded into ring 0 as a binary of
its own, which the e1000e was until then.

### A machine without an IOMMU drives no device from a process

Decided 2026-12-15 (`kernel/driver_programs.zig`,
`scripts/test-qemu.sh`). A driver program is handed only a device an
IOMMU covers; there is no mode in which a process is given a device
whose DMA is not confined. Such a mode would let the process write any
memory of the machine through its device, which is the kernel's
power: the process would be the kernel, without being checked as the
kernel's code is. A network card on such a machine has no driver, and
the log says why.

For virtual machines this means the machine needs an emulated IOMMU
(QEMU's `intel-iommu` or `amd-iommu`) and its virtio devices
`iommu_platform=on` (with `disable-legacy=on`, as a transitional device
refuses it); a virtio-net that does not offer `VIRTIO_F_ACCESS_PLATFORM`
reaches memory past the IOMMU, and its driver ends with status 78 and
is not started again. Every test scenario has the IOMMU. What it costs
there is QEMU's: under KVM, the in-kernel suite took 114 and 119 s
with it and 212 and 138 s without (no slower, within the runs'
spread), and a round trip to the host 6 µs more with translation on
([numbers](development.md#a-network-card-whose-driver-is-a-process)).
A hardware IOMMU caches translations, and costs no such time.

Linux's VFIO has a no-IOMMU mode for this case (`enable_unsafe_noiommu_mode`):
asked for by a module parameter, it taints the kernel, puts the device
in a group of its own marked unsafe, gives it only to a holder of
`CAP_SYS_RAWIO`, and offers no DMA mapping: the program must find
physical addresses itself. It exists for DPDK in VMs without a vIOMMU,
where the program is trusted as the kernel is. MyOS's drivers are the
kernel's own programs, but they are processes so that one that fails
cannot take the machine with it; without an IOMMU that is untrue, and
a driver in ring 0 is gone. Chosen over such a mode, and over keeping
an in-kernel virtio-net for machines without an IOMMU (two drivers of
one card, one of them unconfined in ring 0).

### USB keyboards and mice are driven directly

Decided 2026-12-06 (`drivers/xhci.zig`, `drivers/hid.zig`; a process
since 2026-12-15). Most machines have no PS/2 keyboard, and a
firmware's emulation of one is not to be counted on. The xHCI driver
drives only the interrupt endpoints of HID devices in the boot
protocol, with its fixed reports, which is all a keyboard and a mouse
need; Linux parses report descriptors to drive any device. The USB
tablet, which needs that, is no input device here.

### Input devices are evdev

Decided 2026-12-13 (`kernel/input/`, `drivers/virtio_input.zig`,
`drivers/ps2_mouse.zig`). Every keyboard and pointer is an event
device as Linux's evdev makes it, so libevdev, libinput and evtest run
on them unchanged. The rules of what a device passes on and when are
Linux's own, ported into a file with no kernel dependencies
(`evdev_core.zig`).

What is left out, compared to Linux: every device is
under `/sys/devices/virtual`, no keyboard repeats keys by itself, the
keymap cannot be changed, there is no multi-touch, a device never goes
away. The nodes are root's, [as above](#device-nodes).

### Device events and udev

Decided 2026-12-15 (`netlink.zig`, `uevent.zig`, `bpf.zig`). Devices
are found and told of as on Linux: the kernel's events on a
`NETLINK_KOBJECT_UEVENT` socket, a `uevent` file in each device's
directory in `/sys`, and Debian's own `systemd-udevd` (package `udev`)
making of them the properties and links programs look for. Chosen over
`libudev-zero`, the plan before `apt` kept the tree: Debian has no `libudev-zero` in any release, libinput,
wlroots and sway depend on systemd's `libudev1`, and libinput takes
only the devices udev has given properties (`ID_INPUT`,
`ID_INPUT_KEYBOARD`...), which only `udevd` writes.

- `udevd` runs with no systemd: the Debian side starts it
  (`systemd-udevd --daemon`, `udevadm trigger` for the subsystems and
  the devices, `udevadm settle`), as whatever starts a desktop will.
  MyOS's `init` does not, and nothing of MyOS's own needs it
  ([Debian comes off whole](#debian-is-a-way-to-the-desktop-not-part-of-myos-and-it-comes-off-whole)).
- What a view sees of device events: a message that names a device
  (`DEVPATH=`, the kernel's and udev's alike) goes only to a socket
  whose opener's view shows that device's directory under its `/sys`.
  A view learns of no device its `/sys` does not show; messages that
  name none pass, as sending needs `CAP_NET_ADMIN` anyway.
- A socket's filter is classic BPF, checked as Linux checks it, so
  every program it lets through ends; the interpreter is its own module
  for seccomp to use too.
- Left out, compared to Linux: devices that come and go while the
  system runs (every device is there from boot: a USB port's change is
  not handled and an input device never goes away), so the only events
  after boot are the ones `uevent` writes ask for. `/proc/<pid>/root`
  is not there: systemd's test for a chroot then says there is none,
  which is what udev's tools need in Debian's tree (with the link, they
  would find their root is not init's and do nothing, unless
  `SYSTEMD_IN_CHROOT=0`).

### Wi-Fi's supplicant is wpa_supplicant

The first supplicant MyOS runs unmodified is Debian's `wpa_supplicant`:
it does its own cryptography and runs without D-Bus. `iwd` asks the
kernel for its hashes and ciphers through `AF_ALG` and will not start
without the system D-Bus, which is not planned. Both need generic
netlink with `nl80211`, which MyOS builds either way
([research](research.md#wi-fi)).

### Wi-Fi's station layer is in the kernel

What Linux's mac80211 does for a station (joining, keys, the data
path with CCMP and GCMP, the control port) is in the kernel
(`src/kernel/net/station.zig`, `wlan.zig`), behind `nl80211` as Linux
has it, and not in the card's driver process. Every program's Wi-Fi
data passes through it, and the network device it gives is the
kernel's, as the IP stack is; a card's driver process is to hand it
802.11 frames as they are, as the virtual radio pair does now
([Devices and drivers](#every-driver-is-to-be-a-process)). The
supplicant's work (SAE, the 4-way handshake) stays in the supplicant,
as with mac80211.

Its AES is its own (`src/net/wifi/aes.zig`), not std.crypto's:
std.crypto's software AES, CCM and GCM keep wide batches on the stack,
4 to 17 KiB a frame in a Debug kernel, over the kernel's 16 KiB stack
and its frame limit. Its own is constant-time: no table indexed by a
key or by data (a table's cache lines tell them; Linux's
`lib/crypto/aes.c` only makes that harder by reading the whole table),
the S-box computed for a block's 16 octets at once by Boyar and
Peralta's circuit of logic gates (bitsliced, as BearSSL's `aes_ct`),
GHASH multiplied with masks; every frame a few hundred bytes. It is
checked against FIPS 197's, RFC 3610's and the GCM specification's
vectors, IEEE 802.11's CCMP and GCMP MPDUs, and std.crypto on random
inputs. AES-NI would be faster, but the kernel keeps no vector state of
its own: using it means saving and restoring a thread's around every
use, as Linux's `kernel_fpu_begin` does, and measuring that; it comes
when Wi-Fi's speed asks for it.

### The RTL8922AE: its firmware from upstream, its efuse never written, run by hand until tried

Decided 2026-12-20 (`drivers/rtw89_*.zig`, `scripts/fetch-firmware.sh`).
The test machine's Wi-Fi card is driven as Linux's `rtw89` drives it, by
a process through its node, and written before it ran on the card:

- **Its firmware is upstream's, pinned.** `rtw89/rtw8922a_fw-4.bin`
  comes from `linux-firmware` at a pinned commit, its SHA-256 checked,
  with Realtek's licence (`LICENCE.rtlwifi_firmware.txt`) beside it
  wherever it is shipped; the build puts both in `/usr/lib/firmware/rtw89/`.
  Never from a distribution's packages: MyOS's image does not depend on
  Debian's. The driver reads it from there itself, with its own system
  calls (the driver interface has no file reading).
- **The efuse is read, never written.** The card's efuse is one-time
  memory: its MAC address, its calibration, which firmware key it
  takes. A word programmed there stays. Every register write the driver
  makes goes through one function (`rtw89_io.zig`), which refuses the
  writes that could program it: the efuse controller's register with
  its ready bit or a mode set (a read writes only an address), its data
  register, any bit of its timing register but the two the reads use,
  and any command to the analog die's efuse port. Linux's `rtw89` has no
  efuse write either; the guard makes it a property of the code, which
  a host test checks over the whole bring-up against a model of the card
  with random contents.
- **Not started on its own until it has run on the card.** The kernel
  makes the card a radio driven by a process
  (`kernel/driver_programs.zig`) but does not start its driver: it is
  run by hand, as root, on the card's node. Code that has only
  met a model of the card does not run on a machine unasked.
- **Config space stays the kernel's.** Linux writes two fields of the
  card's PCIe config space while it brings it up (the completion
  timeout, ASPM's L1); the node gives config space read only, so the
  driver goes without them until a driver can be allowed a named,
  kernel-checked set of fields ([roadmap](todo.md)).
- **The radio's tables are the firmware file's, used in place.** The
  register tables and the transmit power tables are elements of the
  file; the driver keeps the file and reads them where they are. A
  power limit is looked up by going through the band's entries (a few
  thousand, once per field of a channel set) instead of filling
  Linux's arrays of every width, rate, country and channel first: less
  memory, the same values, which a host test compares over the real
  file. A board type the tables have no variant for gets none of them,
  as in Linux, and the driver says so.
- **A calibration that does not answer is not waited for longer than
  Linux waits.** Each has its time (5 to 128 ms); when it runs out, or
  the firmware reports a failure, the result is kept and the next
  runs, as Linux warns and goes on. The same for an RF register whose
  serial interface stays busy.
- **The efuse's country stands.** The power limits are those of the
  country the efuse names; only a card whose efuse names none takes
  another, as Linux's `rtw89` does.
- **An L1 error is recovered in the driver's loop, an L2 one ends it.**
  The recovery with the firmware (Linux's `ser.c`: the DMA stopped,
  the rings reset, each of the firmware's steps waited for a second at
  the most) runs where the error was read, nothing else served
  meanwhile; what was in flight is given up and told so. A recovery
  that does not end well is handled as an error the firmware cannot
  recover from: the card powered off, the program ended, the station
  taken away by the kernel. Linux restarts the card in place there;
  here the restart is starting the driver again.
- **The bring-up says where it is.** Each stage is a line of the log,
  and the count of writes the efuse guard refused is in the line a
  bring-up ends with, well or not: the first run on a card is read
  from the log alone.

### A card's radio driven by a process: the station stays in the kernel, a scan is handed whole

Decided 2026-12-20 (`kernel/pcradio.zig`, `wlan.zig`). A Wi-Fi card's
driver process is a radio below the kernel's station layer, as
mac80211's drivers are below it on Linux:

- **The process moves frames, the kernel is the station.** It attaches
  to its device's slot (`WIFI_ATTACH`: its address, its bands, whether
  its firmware scans); the station, `wlan0` and the wiphy are made then
  and taken away when the process lets go of the device (dies, ends,
  is revoked), on a thread of their own, as the station's threads take
  time to stop. The next driver waits for that before it is a radio.
  Nothing of 802.11's state (keys, the join, the control port) is in
  the process.
- **Rings in shared memory, as a network card's.** Frames to send, the
  channel and scans one way, frames heard and a scan's end the other;
  counters running free, each side told only when it put something into
  a ring the other had emptied. The kernel takes nothing from the
  process on trust: a kind it does not know, a frame too short or too
  long and a counter that cannot be are refused and counted, and each
  entry is read once before it is checked. The entries have a version
  the process names when it attaches; the kernel refuses another than
  its own (the driver and the kernel are of one build, and a driver
  that read a network's entry by another layout would tell its card
  something else).
- **A scan a firmware runs is handed to it whole.** The station layer
  keeps the rules: it filters the channels by the regulatory domain,
  marks those where sending first is forbidden as passive, and gives
  the radio the list, the SSIDs and the elements; the radio says when
  the scan ended. Linux's `rtw89` does the same through mac80211's
  hardware scan. A radio without that visits the channels itself.
- **The kernel watches the connection.** A beacon, a frame or an
  acknowledgement from the access point keeps it; silence for seven
  beacon intervals is answered with a probe, five probes half a second
  apart without an answer with leaving (mac80211's numbers for a radio
  without a monitor of its own). The interval is the access point's,
  held between 10 and 10000 time units (cfg80211's range for one) and
  100 where it says none, so that no beacon, which anyone can send,
  makes the watch wait for hours or probe without end. The radio tells
  how frames went (a
  ring entry with two counts) and hands on the BSS's beacons. A card's
  firmware could watch instead (the RTL8922AE's beacon filter); that
  is not turned on: the watch is one, for every radio, in the kernel.
- **A card is told what its firmware needs of the BSS, no more.** With
  the association the rates both sides have, the slot time, and the
  beacon interval and DTIM period: the RTL8922AE's firmware adapts
  the rate and sends acknowledgements by them. The interval is the
  scan's entry's, the DTIM period its beacon's or the first beacon's
  after the association, and no later beacon changes either, as in
  mac80211: a card is told once more at the most. The station layer
  is an 802.11a/b/g station, and that is what a card is told; its
  association request names the rates the access point has too, none
  marked basic, as mac80211's does.
- **Leaving is the frame first, then the card told.** A card forgets
  the access point when it is told there is no network, so the
  deauthentication goes to the driver before that entry, and the
  driver waits for the card to have sent it; joining is the other way
  round, the network told before its first frame.
- **A card that did not take the network says so.** The driver puts
  an entry for it, and the station leaves the network as if asked to,
  so that whoever joined joins again from the start, instead of a
  station that believes in a link its card does not have.
- **One station at a time**: the first radio there (the virtual pair
  in the test kernel, else a card) has it.


## The display and the desktop

### The NVIDIA GB20x: GSP-RM through the FSP, a list of the writes it may make, its firmware fetched

Decided 2026-12-21 (`drivers/nvidia_*.zig`). My RTX 5070 Ti (GB203) is
driven as Linux's nova-core and nouveau drive a GB20x, by a process
through its node, and written before it ran on the card:

- **GSP-RM does the work, booted by the FSP.** The driver hands NVIDIA's
  firmware to the card and talks to GSP-RM over its rings; it programs
  no engine itself. On GB20x the GSP is booted by the FSP, the card's
  root of trust: the driver sends one message, the Chain of Trust,
  naming the FMC, its hash, key and signature, and the FMC's boot
  parameters. Version 570.144, the one linux-firmware has for GB20x.
- **A list of writes, not a list of forbidden ranges.** Every register
  write goes through one function (`nvidia_io.zig`) that lets through
  only the writes on its list, each with the values it may carry: the
  FSP's external memory and queue, the sysmem flush page, the GSP's OS
  register and doorbell. Everything else is refused before it reaches
  the card: the VBIOS's flash window, the fuses, the always-on scratch
  registers, configuration space, the FSP's own registers among it.
  The FSP's messages are checked at their NVDM header, and only the
  Chain of Trust gets through: Product Reconfiguration Control, whose
  settings the InfoROM keeps over a reset, cannot be sent. A host test
  sends random writes at those ranges and at all of BAR 0.
- **No vGPU.** A card whose SR-IOV offers virtual functions is refused.
- **Its firmware is upstream's, pinned, and not shipped.** The three
  files (61 MiB, nearly all GSP-RM's image) come from linux-firmware
  at the commit rtw89's do, each checked by SHA-256, NVIDIA's licence
  beside them, into `nvidia/gb202/gsp/` of `/usr/lib/firmware/updates`,
  which the driver reads before `/usr/lib/firmware`. No image carries
  them: the machine that has the card fetches them with `firmware fetch`
  (above, in the fetcher's section), whose table is the one firmware
  package so far. The host tests and CI keep cached copies
  (`scripts/fetch-firmware.sh`).
- **Its DMA memory under `RLIMIT_MEMLOCK`.** It pins about 62 MiB,
  worked out from the files' sizes (`nvidia_driver.MEMLOCK_570_144`),
  less than nouveau pins for the same boot. Whoever starts it raises the
  limit to that, as libvirt does for QEMU with VFIO.
- **Not started on its own until it has run on the card.** It is run by
  hand, as root, on the card's node, and stops GSP-RM again before it
  ends. A card whose GSP already runs is refused until it is reset.
- **The page tables are the driver's own.** A GPU address space is
  GSP-RM's `FERMI_VASPACE_A` allocated as externally owned, and the
  driver gives it a root page directory it keeps in VRAM
  (`NV0080_CTRL_CMD_DMA_SET_PAGE_DIRECTORY`), as nouveau does for every
  address space a program uses from r535 on and nova-core does: mapping
  and unmapping a program's buffers is then writes to its tables and a
  TLB invalidation, never a call to GSP-RM, which is what NVK's
  `VM_BIND` asks for. GSP-RM keeps the address spaces whose tables are
  its own (BAR 2, its internal ones); its other way, the driver copying
  the directories GSP-RM reserves (`COPY_SERVER_RESERVED_PDES`), nouveau
  uses only for GSP-RM's own contexts and is not needed. BAR 1 keeps
  GSP-RM's root, with the driver's tables under it.
- **VRAM written only where the driver was given it.** The tables are
  written through BAR 0's window onto VRAM, as nova-core writes them,
  and the I/O layer's list takes the window's base and its words only
  inside the ranges the driver registered: the heap, which is GSP-RM's
  usable regions cut below the floor of what the boot reserved, and the
  pages of BAR 1's tables GSP-RM made. GSP-RM's own memory (its WPR, its
  heap, the FRTS) is in none. The TLB invalidation's three registers
  (nouveau's `tu102_vmm_flush`) are on the list with the values they may
  carry. VRAM does not outlive a reset.
- **Channels as nouveau makes them over GSP-RM** (`nvidia_chan.zig`).
  The driver plays the CPU's half of NVIDIA's resource manager. It picks
  each channel's id and gives GSP-RM the channel's instance block, RAMFC
  and USERD in VRAM and its method buffer in system memory. It allocates
  the channel (`BLACKWELL_CHANNEL_GPFIFO_B`), binds and schedules it,
  and puts the engines' objects on it. GSP-RM makes the channel group,
  a TSG of one. The graphics engine's golden context is made once at the
  start. Each graphics channel gets its own context buffers, and the
  global ones are shared and promoted to GSP-RM.

  Work completes through a semaphore: the driver releases it after each
  submit, then raises a non-stall interrupt. The interrupt is taken from
  the interrupt tree's leaf. The 40-bit address a GPFIFO entry carries
  bounds a push.

  GSP-RM's robust-channel error (`EVENT_RC_TRIGGERED`) kills the
  channel. Its pending fences end with `ENODEV`, as nouveau ends them,
  and its objects on GSP-RM are freed at once, so nothing of a broken
  channel is held there. Channel ids run from 2 to 63, far below the
  host's 2048.
- **The run time's writes added to the list, all of them volatile.**
  These are the channels' doorbell (only a work-submit token) and the
  interrupt tree's leaves (pending, enable, disable) with their top's
  enables. They are written as nouveau's `tu102_vfn`/`ga100_vfn` write
  them, each named in `nvidia_regs.zig`. A reset clears every one, and
  the random-write test covers the list as it stands.
- **The render node is nouveau's uAPI as NVK uses it**
  (`nvidia_drm.zig`), so Mesa's NVK runs unmodified. That covers
  GETPARAM, NVIF's device and channel objects, channels, GEM buffers in
  VRAM through BAR 1 or in system memory, and VM_INIT, VM_BIND and EXEC
  with sync objects. Each request is checked as nouveau's
  `nouveau_uvmm.c` and `nouveau_exec.c` check it and gets their errors.

  The served node answers in rounds: the caller's memory, then GEM
  handles and sync points eight at a time. A request that needs more
  than its eight rounds is refused with `E2BIG`. That means more than
  56 buffers in one VM_BIND, more than 56 sync points to wait for, or
  more than eight objects to signal. An EXEC's in-fences are waited for
  on the caller's thread before the work is queued; nouveau queues the
  job and lets its scheduler wait.

  Video channels are refused, so NVK offers no video.
- **Memory through an interface of its own** (`nvidia_memif.zig`). The
  channels and the render node ask the memory part for VRAM (with a BAR
  1 view where wanted), DMA memory, address spaces, and maps and
  unmaps. They never touch the page tables themselves; the memory part
  provides the interface (`Memory.memif`), a stand-in in the channels'
  tests. VRAM is cleared before it is handed out: through its BAR 1
  view, or without one through a window of BAR 1 that is gone again
  after (instance blocks and context buffers, which nouveau makes
  cleared); the channels' context buffers are mapped privileged, as
  nouveau maps them. System memory is mapped in 4 KiB pages only, as
  nouveau maps it. A sparse range is refused: the page tables hold no
  sparse entries yet.
- **One driver, its parts started in order.** Once GSP-RM runs the
  driver program starts the memory, the channels with a copy engine's
  channel of its own (`nvidia_copy.zig`), the render node attached as
  `nouveau` 1.4.3 on the kernel's served node (`nvidia_node.zig`), and
  the display, and serves the node and the display ring from one loop
  (`nvidia_card.zig`); each part that fails leaves the ones before it
  running, and the end lets go of them in the other order. A host test
  runs the whole driver against the card's model, the model's parts
  joined over one VRAM that BAR 1's aperture maps through the driver's
  own tables.

### The GB20x's display through the kernel's DRM card

Decided 2026-12-21 (`drivers/nvidia_disp.zig`, `nvidia_dp.zig`,
`nvidia_present.zig`).
The card's display is written ahead of the card, against a model of it:

- **The display ring that exists, not the served node.** The driver
  offers the display as virtio-gpu's driver does: it attaches a display
  to its node and serves the ring's requests (create, transfer, scanout,
  flush, destroy). The kernel keeps DRM's card: its objects and rules,
  master, events, the modes it makes of each output's EDID, and the
  replay after the driver restarts, all already tested. The served node,
  which forwards a driver's own ioctls, stays for the render side, where
  NVK's ioctls are the card's own.
- **GSP-RM sets up, the driver writes the channels.** As nouveau does on
  GSP: GSP-RM makes the display's objects, reports its heads, windows and
  outputs, reads EDIDs and assigns SORs; the driver writes the core,
  window and immediate channels' methods into push buffers in VRAM and
  moves their `PUT`. Two registers more on the write list, both named:
  the channels' `PUT`s (a 4-byte aligned offset inside 4 KiB) and the
  flush of BAR 1's writes (only its start). Neither outlives a reset, and
  nothing reaches the VBIOS or the monitor's stored settings: no DDC
  writes beyond an EDID read's pointers, no SCDC, no panel settings.
- **The firmware's card is not taken from under a program by a driver
  run by hand.** Linux unplugs simpledrm's card when a real driver
  binds, under whatever has it open, and so does the display's driver
  the kernel starts at boot. A driver run by hand is refused its first
  display attach (`EBUSY`) while a program holds the firmware's card
  open, and given it once none does: a compositor on the firmware's
  screen is ended before the driver is started. The card of a display
  driver run by hand is made at that attach, for a device of PCI's
  display class, and is the firmware's again when the driver is gone
  and no program holds it.
- **Where the references differ, nouveau's way.** nouveau runs these
  cards' displays over GSP-RM 570; nova-core does not reach the display
  yet. So the driver does what nouveau does where a choice is open: the
  internal display controls on GSP-RM's own subdevice, identity look-up
  tables on every window and head, `A8R8G8B8` surfaces blended opaque,
  the backlight state told as "not supported", no AUX transaction of an
  address alone. Two things it does not take over: the push buffers are
  in VRAM (nouveau's choice on Pascal and its `vram_pushbuf` option;
  system memory by default), and each AUX read of an EDID block keeps
  the I2C transaction open until the block's last byte.
- **A flip is done at the vblank it is shown at.** The window's notifier
  is written when the window takes its new surface, at the head's next
  vblank; the driver reads it while the kernel's flush waits (the
  driver's wait ends every 10 ms while one does), and the flush ends
  then, the kernel sending the page flip's event. The display's own
  interrupt is not used yet.
- **The scanout carries no mode, so the driver picks it from the EDID**:
  the first mode of the scanout's size, in the order the kernel lists
  them (the preferred first), with the kernel's EDID parser, the same
  file.
- **VRAM surfaces where the card can copy, the kernel's pages where it
  cannot.** A resource gets a linear surface in VRAM, its pictures copied
  in by the card; without a copy, the window scans the kernel's pages out
  through PCI, coherently.
- **What a mode set drives**: an output whose SOR speaks TMDS (an HDMI
  port, as DVI: no infoframes), up to 340 MHz; and DisplayPort, one SST
  stream at 8 bits a colour.
- **DisplayPort as nouveau drives it over GSP-RM.** The driver reads the
  sink's DPCD and its EDID over AUX (`DP_AUXCH_CTRL`), picks the link
  (the most lanes, then the highest rate, that carry the mode), and has
  GSP-RM train it (`DP_CTRL`, trying the next link when one fails); then
  it sets the SOR's stream up (`DP_CONFIG_STREAM`), with the watermark
  and blanking symbols of NVIDIA's DP library's formula. The only DPCD
  register the driver writes is the sink's power state, and the only
  I2C writes are the EDID's offset and segment pointer, as every
  EDID read makes; neither outlives the monitor's power cycle. MST,
  DSC and repeaters trained one by one are left out.
- **Its memory through an interface of its own.** Allocating VRAM with a
  BAR 1 view, freeing it, and copying into it are three calls
  (`nvidia_vram.zig`), provided by the memory part, its copies made by
  the driver's copy engine channel; a stand-in behind them in the
  display's own tests.

### The desktop, as decided 2026-12-01

After a research session held before any graphics work
([research](research.md#graphics-and-the-desktop)):

1. **Wayland is the only display protocol**, MyOS's own programs
   included; what is MyOS's own goes into Wayland extensions. A
   protocol of my own would cost a bridge or a port for every toolkit
   for ever.
2. **Unmodified compositors from Debian first** (sway, labwc, River),
   as the test of the kernel's side and an early desktop; then a
   compositor of MyOS's own in Zig, speaking
   `river-window-management-v1`, as the default. The window manager is
   then a process confined like any other.
3. **GPU drivers are processes**, as every driver is to be
   ([Devices and drivers](#every-driver-is-to-be-a-process)), their
   DMA confined by the IOMMU; virtio-gpu, the display's driver too,
   is moved out with the other drivers, before its 3D side.
   Linux's drivers through a compatibility layer are not for MyOS.
4. **The first real GPU is NVIDIA's**, from Turing on: a thin driver
   over the GSP firmware, Mesa's NVK on top.
5. **KDE Plasma and GNOME are not a goal**; their programs run as
   programs.

The order of the desktops: sway from Debian first, drawing with the
CPU, which is also what the tests use; then the drivers still in the
kernel moved out to processes; then the GPU (virtio-gpu's 3D side,
then NVIDIA's as a process) and Wi-Fi, the parts that need no one at
the machine first; then niri, as it is, on the GPU. What is left for
the test machine itself is NVIDIA's driver and the Wi-Fi card's.
Where programs come from once Debian is gone (packages of MyOS's
own and where they are kept, or another source) is open and decided after both desktops; a compositor of
MyOS's own comes after that, if it is still wanted.
6. **Wayland programs only**: X11 programs through Xwayland, and a
   session's D-Bus and what is spoken over it, are not planned; neither
   sway nor niri needs them.
7. Pseudo-terminals came first (`pty.zig`).

### Linux's PAT, the framebuffer write-combining, and a console that does not read the screen

Decided 2026-12-13 (`pat.zig`). Every CPU gets Linux's PAT layout, in
which write-combining needs no PAT bit, so a 4 KiB and a 2 MiB page
say it alike. Chosen over Limine's table and over redefining one upper
entry only.

The framebuffer is mapped once, write-combining; a page with two types
at once is undefined. Reading it back is then slow, so the console
keeps the character of each cell and scrolls by drawing the cells that
change, as Linux's fbcon does. A copy of the screen in memory was not
taken: as large as the screen, against 64 KiB of cells.

The console draws a line of pixels at a time across the changed cells
(320 µs a scroll), not a cell at a time (490 µs). Copying the
write-combining screen onto itself took 11.3 ms, against 51 µs cached.

### The display is a KMS device with Linux's uAPI, as `simpledrm`

Decided 2026-12-13 (`src/kernel/drm/`). `/dev/dri/card0` is the
firmware's framebuffer as Linux's `simpledrm` presents it.

- **The screen is never mapped into a program.** A dumb buffer is
  ordinary memory, and what a framebuffer shows is copied into the
  screen through the kernel's one mapping, as `simpledrm`'s shadow
  plane does. So no page has two memory types, and a program cannot
  draw on the console's screen behind DRM's back.
- **The console and DRM share the screen by a rule**: DRM has it while
  a file is master and its CRTC shows a framebuffer, the console
  otherwise. Linux gives the screen back to fbcon only at the last
  close; here it comes back as soon as nobody shows anything, which is
  what a compositor that crashed leaves. A panic takes the screen
  whoever has it (`seizeConsole`).
- A dumb buffer leaves as a `dma-buf` (PRIME), as Linux's GEM helpers
  give one out: wlroots allocates its buffers on a file of its own and
  hands them to the file that shows them only so. The `dma-buf` is the
  buffer's own memory, an ordinary file to map, and comes back as the
  same buffer in any file of the card. It has nothing to synchronize,
  as the CPU is the only one that draws.

### virtio-gpu's display: Linux's driver, no copy

Decided 2026-12-15 (`src/drivers/virtio_gpu.zig`). Where the machine
has a virtio-gpu, `/dev/dri/card0` is it, as Linux's `virtio_gpu`
presents it: a `Virtual` connector, an encoder, a CRTC and a primary
plane for each output, any mode from 32 to 8192 pixels a side, the
modes those of each output's EDID (QEMU gives one), connected while
the host shows the output. The console stays on the firmware's
screen, which the machine keeps beside it.

- **A change of the host's outputs is what Linux makes of it**: on the
  device's configuration event the driver asks for the outputs and
  their EDIDs again and the card sends one hotplug event
  (`HOTPLUG=1`). It does not set a connector's `link-status` to bad,
  which Linux's driver does not either. wlroots looks again only at
  connectors that came or went, so sway takes an output the host turns
  on, and keeps the mode of one the host resizes until told
  (`swaymsg output ... mode`); on Linux it does the same.
- **Each dumb buffer is a resource, shown itself**, as Linux's driver
  has it: made with the buffer (its pages all made then and held,
  given to the device as a list of the runs of pages next to each
  other in memory), let go of with it. A commit has the output show
  the framebuffer's resource, the host take the part written (all of
  it for another framebuffer) and show it. The kernel keeps no picture
  of its own: an output costs no memory besides the programs' buffers.
  So dumb buffers are of 32 bits a pixel, as on Linux, and a
  framebuffer has its buffer's rows and lies inside it (`ADDFB2`
  refuses another, which Linux would show wrongly).
- Commands wait for their answer by polling the control queue, with
  the device's lock held; the configuration event interrupts, and the
  queue does only while a fenced command of the 3D side is out (next
  section).
- Left out, compared to Linux: the cursor plane, and of the 3D side
  what the next section says.

### virtio-gpu's 3D side: a context of the host's renderer for each file

Decided 2026-12-15 (`src/drivers/virtio_gpu.zig`, `src/kernel/drm/drm.zig`).
Where the device has a 3D side (`virtio-gpu-gl-pci`: feature `VIRGL`,
and `CONTEXT_INIT` and `RESOURCE_BLOB` where offered), `/dev/dri/card0` and its render node
`/dev/dri/renderD128` answer Linux's
`virtgpu` ioctls as Linux's driver does: `GETPARAM`, `GET_CAPS` (the capability sets the device
listed at boot), `CONTEXT_INIT`, `RESOURCE_CREATE`, `RESOURCE_INFO`,
`MAP`, `TRANSFER_TO_HOST`, `TRANSFER_FROM_HOST`, `EXECBUFFER`, `WAIT`
and `RESOURCE_CREATE_BLOB`, so Mesa's virgl and Venus run on it
unmodified. The commands in a program's stream go to the host's
renderer (virglrenderer, on the host's OpenGL, or for Venus on its
Vulkan) as they are: the kernel does not
read them.

- **What a program can name is what its file holds.** Every open file
  of the card gets a context of its own on the host, made at its first
  call that needs one (as Linux's `virtio_gpu_create_context`). Each
  buffer the file has a handle on is attached to that context, at its
  first handle, and detached at its last (as Linux's
  `virtio_gpu_gem_object_open` and `_close`); closing the file
  destroys the context. virglrenderer looks up every resource a
  command names among the resources attached to the context that sent
  it, so a stream that names another program's resource by its number
  (the numbers are the device's, and easy to guess) finds nothing: the
  host refuses the command and marks the context in error, and the
  other's resource is unchanged. The guard is the kernel's: what a
  context holds is decided by the kernel from the file's handles
  alone, never from a number in a program's stream (a resource number
  there is a name for the host to look up, not a right), and the
  kernel's own calls go by the file's handles alone (`ENOENT` for one
  it has not). A resource reaches another file only as a `dma-buf`
  (PRIME) the first one gave out. `/test/drm_virgl` checks both sides
  from two processes; with the kernel attaching every buffer to every
  context, its check that the other process's stream left the
  resource as it was fails.
- **The host's renderer is part of the trusted base under QEMU.** What
  is the host's to check is the command stream itself: that each
  command is well formed, its objects and resources are the context's,
  and what it reads and writes lies inside them. virglrenderer does
  that in the emulator's process (Venus in a render server of its
  own); a bug there is the host's to contain, as for every Linux guest
  on QEMU, and the kernel cannot stand in for it without reading every
  command. The kernel's part is to attach only what a file holds, to
  copy a stream into memory of its own before the device reads it (so
  a program cannot change it while the host reads), and to give the
  device only a buffer's own pages as its memory.
- **Every stream with a fence, not waited for.** As Linux's driver,
  each `EXECBUFFER` sends its stream with a fence (`FLAG_FENCE`, on the
  context's ring with `RING_IDX`) and returns once it is queued: the
  host answers a fenced command only when the work it asks for is
  done, and the kernel signals the fence then (`sync_file.zig`). The
  fence is numbered as its stream is put in the display's queue, under
  the queue's lock, so a timeline's numbers go up in the order the
  device takes its streams: a merge keeps the later number of a
  timeline, which must be the fence signalled last. The
  host runs a context's commands in order, so a transfer from the host
  after a stream still sees what it drew. Each buffer a stream names
  holds its fence, which `WAIT` waits for; `FENCE_FD_OUT` gives it out
  as a sync file of that fence, signalled or not (Linux's
  `sync_file_create`), and `FENCE_FD_IN` takes one in, waited for unless it
  is of the timeline the stream goes on. The other commands are sent
  and waited for one at a time, as the 2D side's. The control queue's
  descriptors are taken and given back as commands come and go, and
  the device interrupts (MSI-X entry 1) only while a fenced command is
  out; the driver's thread then takes in the answers.
- **One source for every sync file.** A sync file's waiters hook one
  source that every fence signalled changes, and look at their own
  fences again: fences and their waiters are few, and a fence needs no
  list of the sync files that hold it. Merging leaves out the fences
  already signalled and keeps the later of two on one timeline, as
  Linux's `dma_fence_unwrap_merge`.
- **Blobs, and the host's memory mapped from the device's region.**
  `RESOURCE_CREATE_BLOB` makes a blob of the guest's memory (its pages
  made and held, given to the host as a list of runs, mapped as a dumb
  buffer's), of the host's (the object the file's context made under a
  `blob_id`, by commands sent first as a stream of their own), or both,
  as Linux's `virtio_gpu_resource_create_blob_ioctl`. A mappable blob of
  the host's alone (what Venus maps its host-visible Vulkan memory as)
  is shown, at once, at a place of the device's host-visible region
  (`VIRTIO_GPU_SHM_ID_HOST_VISIBLE`, a BAR the shared-memory capability
  names) that is its alone: the places are given out first fit and a
  place is given again only after the host has unmapped it
  (`RESOURCE_UNMAP_BLOB`). `mmap` maps that place as device memory, a
  region whose pages are never the process's, of the memory type the
  host's `map_info` asks for (write-combining, cached or uncached, as
  Linux's `virtio_gpu_vram_mmap`), and never executable. The buffer and
  each mapping hold the place: the last of them to go has the driver's
  thread unmap it, unreference the resource and give the place back
  (from a thread, since a mapping goes under a process's address-space
  lock, where no command can be waited for). A file maps only a buffer
  it has a handle on (`EACCES`, as Linux's `drm_vma_node_is_allowed`),
  so one program cannot map another's blob by guessing the offset.
  `/test/drm_virgl` checks the place given once (a second blob written
  all over while the first is still mapped leaves the first as it was)
  and that another process is refused the first's blob; with the
  handle check taken out, that check fails.
  Compared to Linux: a mapping of a blob of the host's is not kept by
  `fork`'s child (Linux's is), and a `dma-buf` of one, mapped, gives
  pages of nothing rather than the host's memory.
- **Sync objects as Linux's `virtio_gpu` has them** (`DRIVER_SYNCOBJ`,
  `DRIVER_SYNCOBJ_TIMELINE`, since 6.5; `virtgpu_submit.c`): both
  capabilities say 1, and `EXECBUFFER` takes sync objects in (each
  point's fence waited for before the stream is sent, but one of the
  stream's own timeline, which the host keeps in order; reset after
  with `VIRTGPU_EXECBUF_SYNCOBJ_RESET`) and out (the stream's fence
  put in each, at a point or in place of its fence). A handle to wait
  for that is not there is `ENOENT`, one to signal `EINVAL`, a flag
  unknown `EINVAL`, as Linux checks them. Mesa's virgl and Venus do
  not use them by default; a compositor (wlroots'
  `linux-drm-syncobj-v1`) does.
- **The render node is root's, 0600, as Linux's devtmpfs makes it; the
  rules of the system installed open it.** `/dev/dri/renderD128` is
  there where the virtio-gpu has a 3D side (without one it has nothing
  to render with). A file of it makes the render calls alone
  (`DRM_RENDER_ALLOW`; the rest is `EACCES`), is never master and needs
  no authentication. The kernel does not give it 0666 itself: who may
  use the host's renderer, which then parses that program's command
  streams, is a grant, and the kernel cannot know the group a
  distribution gives it. On Debian, udev's rule (systemd's
  `50-udev-default.rules`) gives it to group `render` with mode 0660
  once `udevadm trigger` has run, as on Linux, and a person's session
  is given the group; under MyOS's own profiles it is a node a view
  shows or does not. `/test/drm_virgl` checks that a process of
  another user is refused it before any rule has run, and the
  `desktop_virgl` scenario that one outside group `render` is refused
  it after.
- **Not there yet**, compared to Linux: blobs shared
  across devices (`CROSS_DEVICE`, resource UUIDs), and a 2D-only
  `RESOURCE_CREATE` on a device without a 3D side.

### DRM's sync objects are the kernel's, on every device that has them

Decided 2026-12-20 (`kernel/drm/syncobj.zig`, `kernel/drm/syncobj_core.zig`,
`kernel/drm/fence.zig`, `kernel/sync_file.zig`). A compositor's explicit
sync (wlroots' `linux-drm-syncobj-v1`) and a Vulkan driver (NVK, Venus)
wait and signal through DRM's sync objects. They are as Linux's
`drm_syncobj.c` has them, on a virtio-gpu's card and render node and on
a node a driver process serves. The firmware's framebuffer has none,
as `simpledrm` has none: its capabilities say 0 and the calls are
`EOPNOTSUPP`.

- **All of Linux's calls**, its checks in its order: `CREATE` (made
  signalled or not), `DESTROY`, `HANDLE_TO_FD` and `FD_TO_HANDLE` (the
  object as a descriptor, or a point of it as a sync file and back,
  `TIMELINE` flags included), `WAIT` and `TIMELINE_WAIT` (all or any,
  an absolute time of `CLOCK_MONOTONIC`, `WAIT_FOR_SUBMIT` and
  `WAIT_AVAILABLE`), `RESET`, `SIGNAL`, `TIMELINE_SIGNAL`, `QUERY`,
  `TRANSFER` and `EVENTFD`. A lookup with `WAIT_FOR_SUBMIT` waits 5
  seconds for a fence to be put in, as Linux's. Every call is a render
  node's (`DRM_RENDER_ALLOW`) and needs no authentication.
- **The fences are the sync files' fences**, and a timeline is a chain
  of nodes as Linux's `dma_fence_chain`. A point added holds its fence
  and the node before it, on the timeline's context if added in order
  (a new one otherwise). Each walk along a chain takes out the nodes
  whose fence is signalled, so a timeline of hours of frames is a few
  nodes. A sync file of several fences holds them as one, as
  `dma_fence_array`, and what goes into a chain is flattened first, so
  letting go of a fence never recurses deeper than one level.
- **One lock and one source.** The chains' links and every object's
  fence change under one spinlock (rank `fence`, inside the poll and
  epoll locks, since a poll asks whether a fence is signalled). Nothing
  is allocated or freed under it. Every signal and every change of an
  object changes the sync files' one source, and each waiter looks at
  its own fences again, as the sync files already did.
- **An `EVENTFD` is watched by one kernel thread**, started at the
  first, which looks at every eventfd waiting at each change and writes
  1 to those whose point is reached (or there, with `WAIT_AVAILABLE`).
  An object let go of drops its eventfds.
- **No limit beyond Linux's**: a call names at most
  `DRM_SYNCOBJ_MAX_HANDLES` (1 << 20) handles; the objects are the
  caller's memory as Linux's are.

Chosen over Linux's per-fence callback lists: fences and waiters are
few here, and one source keeps the fence a plain object that a host test
runs (`tests/host/syncobj_test.zig`).

### The GPU's memory charged to its maker, and a hung context reset alone

Decided 2026-12-20 (`kernel/drm/gpu_account.zig`, `kernel/gpu_watch.zig`,
`kernel/pcgpu.zig`, `kernel/drm/drm.zig`). Linux has neither for
virtio-gpu: its buffers are limited by memory alone (the `dmem` cgroup
is for drivers with memory of their own), and its fences wait for ever.

- **Every buffer is charged to the process that made it**, by its
  size: dumb buffers, 3D resources, and blobs of the guest's memory or
  the host's alike, and a buffer a driver process makes, to the
  program it is first given to. The charge lasts as long as the buffer, also when
  the buffer lives on in another process through a `dma-buf` after its
  maker has ended (a compositor holding a client's frame); a buffer
  taken in through a `dma-buf` is not charged again. Accounts go by
  process ID, which is never given twice.
- **A process may hold half of the machine's memory in buffers**, as
  `tmpfs` takes by default, and less where its profile says
  `limit gpu N[K|M|G]` (the smaller of the two; inherited, and only
  ever narrowed, as the other limits). Its mapped blobs of the host's
  may hold half of the device's host-visible region, which is the
  device's own scarce memory (the VRAM of a real GPU). Past either the
  call is `ENOMEM`, as a GEM allocation Linux cannot make, before the
  host makes anything; a region full for everyone stays `ENOSPC`.
  Chosen over counting buffers into `RLIMIT_DATA`, which Linux never
  does: a program's heap and its GPU memory would then compete, and a
  charge outliving its process does not fit a count of its pages.
- **A context whose stream goes unanswered for 10 s is reset**, the
  time Linux gives amdgpu's graphics rings (`lockup_timeout`). A
  stream is waited for from when it was sent, or from when the device
  answered the stream of its context before it (the host runs a
  context's streams in order). Of several contexts past the time, the
  one waited for longest is blamed, and every other's streams get
  their whole time again, as a hung context may have held them up.
  The kernel's thread watches while streams are out and sleeps
  otherwise.
- **The reset is the context's alone**: its streams are given up on,
  their fences signalled with `ETIME` (amdgpu's error for a guilty
  job, `SYNC_IOC_FILE_INFO` shows it), the context destroyed on the
  host, and the file's 3D calls `ECANCELED` until it is closed (as
  amdgpu's guilty context, and as after a driver that ended). Other
  programs draw on. Chosen over a reset of the whole device for any
  hang, which would cost every program its context.
- **What the device was given stays the device's** until it answers
  it: virtio-gpu cannot take a stream back, so a given-up stream's
  slot and its pages in the pool are freed only then. If such streams
  come to hold a quarter of the slots or of the pool, the driver is
  started again, which resets the whole device and ends them.
- **A hang is made by the driver for the tests.** A device cannot be
  made to hang one context on purpose (llvmpipe stops every loop, and
  a host context busy for hours could stop QEMU), so in the test
  kernel alone the streams of a context made by a thread named
  `virgl-hang` are kept from the device by the driver
  (`GPU_FLAG_HOLD`) until the context is destroyed. No other kernel
  has the switch.

### A desktop session is started from Debian's side

Decided 2026-12-15. MyOS's `init` starts no desktop; Debian's side
starts one from a shell: the seat as user 0, the compositor as a person
logged in ([a session at login](#a-session-at-login)):

1. `systemd-udevd --daemon`, `udevadm trigger` for the subsystems and
   the devices, `udevadm settle`: the input devices and the card get
   the properties libinput and wlroots look for.
2. `seatd -g video` with `SEATD_VTBOUND=0`: MyOS has no virtual
   terminals, so the seat is not bound to one, and one session at a
   time is active on it. Chosen over building Linux's VT `ioctl`s,
   which a seat of MyOS's own will not need.
3. sway, as the person, in a group `seatd` gives the seat to (`video`,
   as Debian's `useradd -G video` puts them in), with the
   `XDG_RUNTIME_DIR` the login made, `LIBSEAT_BACKEND=seatd` and
   `WLR_RENDERER=pixman`: it draws with the CPU into dumb buffers where
   the GPU has no 3D side. Its configuration is Debian's
   `/etc/sway/config`.

Where the virtio-gpu has a 3D side, the person is in group `render`
too and sway runs with `WLR_RENDERER=gles2`: Mesa's virgl draws through
the render node, which udev's rule has given to group `render`, and GBM
there makes the buffers the card shows (a 3D resource's picture is the
host's, so the card only flushes it).

`/dev/shm` is where the compositor's keymap and its clients' buffers
are shared. The input nodes and `/dev/dri/card0` are root's, 0600, as
Linux's devtmpfs makes them, and `seatd` opens them for the
compositor. Left out, compared to Linux: virtual-terminal switching,
devices plugged in while the session runs, and Xwayland, which is not
installed.

### niri is built from its pinned source, and published as a release of MyOS's

Decided 2026-12-17 (the release: 2026-12-21). niri is in no Debian
release. It is built from its release's source and niri's own archive
of its crates, each pinned by SHA-256, in a pinned image of Debian 13
with the build's packages from the archive's snapshots and no network
(`tools/niri/build.sh`). It is not committed: the "niri" workflow
publishes it as the release `niri-<version>` of MyOS's own repository
when it is started by hand on main, and `desktop install niri` takes it
only with the size and SHA-256 built into `desktop`
(`app/desktops/niri.list`). A release's binary is
never replaced, since every MyOS whose list names it has its SHA-256:
a build that comes out different is published under a new version, or
after the release is deleted by hand. niri runs unmodified, on the
GPU's 3D side (it takes no software renderer), started by a person
logged in (`desktop start niri`). Chosen over niri with its renderer
check taken out and over niri inside sway. Nothing of MyOS's own
depends on it.

### A desktop is set up and taken away with one command

Decided 2026-12-21. `desktop install niri`, run by user 0 under Debian,
does what took ten steps by hand: the packages from Debian's archive at
the snapshot I test with (Mesa from trixie-backports), niri's binary
from its release, its default configuration with foot as the terminal
in `/etc/niri/config.kdl` (a person's own `~/.config/niri/config.kdl`
is read in its place and never written), and a mark,
`/var/lib/myos/desktop/boot`, while which `init` runs `desktop boot`
before the first login: udev and seatd, which nothing else starts.
The mark and everything else it writes are in Debian's tree, so with
Debian removed nothing of it is left, and a boot without the mark
starts nothing of it. `desktop remove niri` takes away what the
install brought and nothing else, as far as nothing else needs it: of
the packages installed then that were not before, those apt's
autoremove would take and those apt keeps all the same, purged by name
and only where a simulation shows that nothing else goes with them;
then the binary, the configuration and the source, each only where a
mark says that `desktop` wrote it, and the mark. So it is exactly
undone where nothing was changed in between, and where something was,
what a person did is kept: a package installed by name since stays,
with every package it needs; a package that nothing needed before the
install is not taken with the rest; a `/usr/local/bin/niri` or
`/etc/niri/config.kdl` of the person's own is neither replaced nor
removed. Only the packages the list names are marked as installed for
others (`apt-mark auto`); a removal that apt will not finish says so,
ends with 1 and keeps what it needs to go on. After `login` the person
types `desktop start niri`, which starts it under its own session bus.
So MyOS's own desktop can take niri's place later the same way.

### Atomic mode setting: one state, changed only by commits

Decided 2026-12-14; before, the device presented itself without atomic
commits. There is one state of the plane, the CRTC and the connector
(`kms.State`), and one way to change it: a commit (`kms.Commit`) put
together on a copy, checked whole, and put in place whole or not at
all. The legacy calls build commits, so a client mixing them with
atomic commits sees one truth. The rules and their order are Linux's,
each under the name of the function it is from in `kms.zig`.

- Being such a driver changes answers the legacy calls gave, and I
  took Linux's, with the object and property numbers Linux 6.1 gives.
- A commit is done when the call returns: there is no vertical blank
  to wait for, and showing is a copy.
- Fences are left out, since there are no sync files: the plane's
  `IN_FENCE_FD` takes only -1 and the CRTC has no `OUT_FENCE_PTR`.
- On purpose not as `simpledrm`: a CRTC that is not active shows
  black, where Linux 6.1 leaves the last picture standing.

## Debian as a temporary userland

### Debian is a way to the desktop, not part of MyOS, and it comes off whole

Decided 2026-12-10. Debian's packages are how MyOS gets to a desktop
quickly: a Debian compositor first and the programs inside it, with a
compositor of MyOS's own to follow. It is likely temporary.
Two rules follow, for every task:

- **Nothing of MyOS's own depends on Debian**: no kernel interface,
  boot step, tool or program of MyOS's reads Debian's files or needs a
  Debian program to work.
- **`userland remove debian` takes all of it away**, and MyOS starts
  and works without it as before: its own prompt, its own programs,
  and (once there) its own desktop.

Debian is the one source of packages, for the desktop too (2026-12-07).
Chosen over a package tool of my own (its own repository is a
distribution to maintain), over a smaller base such as Alpine's (musl,
where much that is prebuilt expects glibc), over Arch with the AUR
(which needs a toolchain, `fakeroot` and `sudo` on MyOS and follows no
release) and over a tree for each of several sources.

### The ISO is MyOS alone; a distribution is installed from its prompt

Decided 2026-12-08, in place of two ISOs that differed in a seed. The
release's ISO boots to MyOS's prompt and installs MyOS onto a disk.
`userland install debian` there fetches Debian's smallest tree from
Debian's own archive, each package checked against a SHA-256 the image
carries, then installed by Debian's own `dpkg`
([development](development.md#debian-from-the-prompt)).

So nothing of Debian's is distributed by me, the choice can be undone,
and another distribution needs no change to the ISO. What it costs:
the first install needs a network card MyOS has a driver for.

- Release images carry no C library (2026-11-26): it comes with
  Debian. The tests' images keep one of their own
  (`scripts/fetch-sysroot.sh`), fetched for the tests and never
  published.
- **The seed** (Debian's first tree, unpacked from `/dev/seed`) stays
  for CI's cases, which must not need the network. It is not
  published.

### MyOS's `init` is at a path of its own

Decided 2026-12-07. The kernel starts `/usr/lib/myos/init`, a path no
package of Debian's has, so Debian's tree laid over the image cannot
change what the machine starts. The image's `/bin`, `/sbin`, `/lib`
and `/lib64` are links as Debian 13 has them. Chosen over a list of
paths the state may not hide.

### Where a userland's tree is

Decided 2026-12-08: at `/var/lib/myos/userlands/<name>` on the state
volume, named for laying over the root by the link
`/var/lib/myos/userland`, or by `userland=<name>` on the command line.
The tree is the overlay's writable layer, so all a userland writes is
in it and it can be taken away whole; the volume's `/root` and `/home`
are mounted over it, so the homes outlive it, and so is its
`/usr/lib/firmware/updates` (2026-12-21), so the firmware MyOS
fetched is seen under every userland and outlives it.

`userland=none` lays none (2026-12-13): the installed disk's second
boot entry, "MyOS alone", so a userland whose shell or C library is
broken can still be removed.

Chosen over the volume's root with the tree as a layer below it (what
`apt` writes would land outside the tree) and over the tree at the
volume's top (a directory of MyOS's own at `/`).

### The tree is the userland from the next boot, not at once

Decided 2026-12-09. The kernel lays a tree over the root in one place,
at boot, before any process has a file open. To do it under a running
shell would change what every open file and working directory means
while they are in use, and a restart costs seconds. `dpkg` runs in the
tree by `chroot` meanwhile.

### A userland is removed from MyOS's own root

Decided 2026-12-09. `userland remove debian` at MyOS's prompt deletes
the tree there and then. Under Debian it writes a mark in the tree,
the kernel does not lay a tree with that mark over the root, and
`init` removes it before the first prompt of the next boot.

Chosen over a way to reach the volume's root from under the tree: the
tree is the root every running program has its files in, so it could
not be deleted until a boot without it all the same. With the mark
there is one way a removal is done, and until the restart deleting the
mark takes the request back. The order is the link first, then the
tree renamed, then its files, so whatever cuts it off, the next boot
is never into a tree half deleted
([development](development.md#debian-taken-away-again)).

### What an install trusts, fetches from and leaves behind

- **`apt` fetches from the pinned snapshot only** (2026-12-09, kept
  2026-12-13). The tree's `sources.list` names the snapshot every
  installed package was checked against; Debian's current archive
  stands in it as comments, with what to do written above them. An
  install is the same every time it is made, which its tests rely on.
  What it costs: no security updates until those lines are turned on.
  Debian is a stepping stone, so following a moving archive is not
  worth building in.
- **A list fetched from an address is taken only with its own
  SHA-256** (`--list URL --sha256 HEX`): the list holds the checksum
  every package is checked against and may come over plain HTTP.
- The install ends with Debian's own `apt-get clean` in the tree
  (2026-12-13).
- What `dpkg` says while it installs goes to the tree's
  `/var/log/bootstrap.log`, where `debootstrap` leaves its own; the
  terminal gets a line for each package (2026-12-13).

### CI's `apt` installs from Debian's own files, and the list is approved package by package

Decided 2026-12-09 (`tools/archive/`,
[development](development.md#the-archive-debians-own-packages-for-cis-apt)).
The archive is kept beside the seed, pinned and as little published:
Debian's signed `InRelease` and its whole index at the seed's
snapshot, and the packages the tested names need. The whole index, not
one cut down: only the whole one is what Debian's signature covers, so
only with it does `apt` check the signature as it does for a person.
Recommended packages are not installed.

**The archive's list changes only with my yes, package by package**
(2026-12-10). Approved so far: `curl`, `ca-certificates`, `man-db`,
`python3-minimal`, `openssh-client`, `vim-tiny`; `sudo`, `dbus-daemon`,
`dbus-tests`, `libglib2.0-0t64` (2026-12-10); `openssh-server`, `git`
and a newer `libc6` from a later snapshot of trixie (2026-12-13);
`libdrm-tests` and `udev` (2026-12-14); `sway`, `foot`, `seatd`,
`wayland-utils`, `wlr-randr`, `grim`, `wtype` and `evtest`, the first
desktop's (2026-12-15: 92 packages, 55.5 MiB, among them Mesa's
drivers and LLVM, which come with the EGL and GBM wlroots links and
which rendering with pixman does not load); Mesa's GL, EGL and Vulkan
drivers for clients (`libgl1-mesa-dri`, `libegl-mesa0`, `libegl1`,
`libgles2`, `mesa-vulkan-drivers`, `libvulkan1`), `glmark2-es2-wayland`
and `vulkan-tools` (2026-12-15: 5 packages more, 20.4 MiB);
Mesa 26.1.6 from trixie-backports in place of trixie's 25.0.7 for the
desktops (`mesa-libgallium`, `libgbm1`, `libegl-mesa0`,
`libgl1-mesa-dri`, `mesa-vulkan-drivers`, 2026-12-17: nothing more
with them, as what they need is there at versions that satisfy them;
25.0.7's Venus can leave vkcube waiting on a fence for ever, which
26.0 fixed),
each asked for by name from backports, whose `Release` is not held to
its Valid-Until;
each with what it needs. Not approved: `libinput-tools` (it needs GTK 3,
Python and D-Bus, 87 packages more), `labwc`, `weston`,
`dbus-user-session`, `systemd-sysv`, `libpam-systemd`, GTK4 programs
and Ghostty (not yet), and anything only
recommended.

## Versions

- **0.1**: .NET programs run, serve over the network and keep their
  data (released 2026-12-01).
- **0.2**: MyOS installs onto a disk and Debian's packages install and
  run (reached 2026-12-09). Like 0.1 it is one sentence anyone can
  check. It said what it did not have: everything ran as user 0 with
  permissions not enforced.
- **0.3**: the install's speed, credentials enforced, a mount table
  for each view and the desktop's groundwork (reached 2026-12-14).
- **0.4**: a stable desktop: profiles, sway with a terminal in it, a GPU,
  Wi-Fi, then niri.

## Testing and CI

- **Linux's rules are tested against models written from the manual
  pages**, on the host, over every state of a small set (credentials,
  capabilities, permissions, set-ID programs, KMS's checks), and then
  from ring 3 ([testing](testing.md)).
- **What a Debian program finds missing is made as Linux has it**, not
  worked around in the scenario: the `userland` scenario runs Debian's
  `sudo`, `su`, `setpriv` and D-Bus's own installed tests as shipped.
- **Lock-free protocols are modelled** in every order, with x86's
  store buffers where it matters, by a checker of MyOS's own
  (`tools/modelcheck`, `tests/models/`).
- **CI's cases must not need the network**: the seed and the archive
  are pinned artifacts. The same install from Debian's own archive is
  the scenario `debian`, run by hand.
- **CI shows a version's sentence on the released file**
  (`scripts/test-release.sh`): the release's own ISO boots, installs
  onto an empty disk, installs Debian there, and `apt` installs a
  package that runs.
- **A test checks what the kernel did, not how long it took.**
- LTP is not in CI: it is run on my machine, and what it finds becomes
  ordinary tasks.
