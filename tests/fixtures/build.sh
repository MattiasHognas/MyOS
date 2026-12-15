#!/usr/bin/env bash
# Build the fixture programs: MyOS's test programs for Linux, from the
# sources in tests/fixtures/src, with stock toolchains and nothing of MyOS
# in them. The kernel tests run them unmodified.
#
# They are built, not stored: the repository holds the sources only, and
# what the toolchains put into a binary is the business of whoever builds
# it. scripts/build.sh runs this script when it packs a test image.
#
# Usage: tests/fixtures/build.sh [--force]
#
# Each group needs its toolchain; a group whose toolchain is missing is
# left out with a note, and the kernel tests that need it say they were
# skipped. Nothing is rebuilt while the sources, this script and the
# toolchains' versions are as they were (bin/.stamp); --force rebuilds.
#
#   musl-hello-static   C, statically linked against musl (Zig's bundled
#                       musl and clang: `zig cc -target x86_64-linux-musl`)
#   musl-threads-static C with pthreads: mutex, condition variable, barrier,
#                       thread-local storage, join, a timed wait
#   musl-hello-static-pie
#                       the C program as a static PIE: loaded at a random
#                       address, relocated by its own start-up code
#   glibc-hello-dynamic the C program linked dynamically against glibc
#                       (Zig's stand-in for glibc 2.36 at link time; the
#                       real one comes from scripts/fetch-sysroot.sh)
#   musl-resolve-static, glibc-resolve-dynamic
#                       a name looked up with getaddrinfo, by musl's
#                       resolver and by glibc's
#   musl-ifaddrs-static, glibc-ifaddrs-dynamic
#                       the machine's interfaces and addresses, with
#                       getifaddrs and if_nameindex (route netlink)
#   musl-shm-open-static, glibc-shm-open-dynamic
#                       POSIX shared memory: shm_open, mmap shared by a
#                       parent and its child, shm_unlink
#   glib-child-watch    GLib's watch of a child, through a pidfd: GLib
#                       loaded when it runs (Debian's libglib2.0-0t64),
#                       linked against glibc as above
#   musl-posix-timers-static, glibc-posix-timers-dynamic
#                       POSIX timers by each C library's timer_create:
#                       SIGEV_SIGNAL with a handler, and SIGEV_THREAD,
#                       which each does with a thread of its own
#   c-hello-gcc         the C program built with plain `gcc` (needs gcc)
#   rust-hello-static, rust-hello-static-pie
#                       Rust with its standard library, statically linked
#                       against musl, at a fixed address and as a static
#                       PIE (needs rustc with the x86_64-unknown-linux-musl
#                       target)
#   rust-hello-cargo    the Rust program built with plain `cargo build`
#   go-hello-static     Go: goroutines, a channel, the garbage collector,
#                       built without cgo and stripped
#   go-hello-plain      the same with plain `go build` (needs go)
#   go-httpd-static     Go's net/http server and a client connection: what
#                       the test's peer on the host fetches pages from
#   dotnet-hello-static .NET compiled ahead of time (Native AOT) for
#                       linux-musl, statically linked at a fixed address,
#                       with Zig as the linker (zig-link). Not how a .NET
#                       developer builds (dotnet-hello-app is): it shows what
#                       the runtime's core asks of the kernel
#   dotnet-persist-static  the "persist" scenario's .NET program
#                       (`src/dotnet-persist`), static as the one above
#   dotnet-hello-aot    `dotnet publish -r linux-x64 -p:PublishAot=true`:
#                       dynamically linked against glibc
#   dotnet-realapp/     the same of an app (`src/dotnet-realapp`): the generic
#                       host, configuration reload, FileSystemWatcher,
#                       Process.Start, File.Copy, a named Mutex, raw console.
#   dotnet-hello-app/   `dotnet publish -r linux-x64 --self-contained`,
#                       trimmed: a folder with the JIT runtime (needs the
#                       .NET SDK)
#   debian/             not built: Debian 13's `script`, tmux (with its
#                       libraries and terminfo) and static busybox, fetched
#                       and checked against pinned checksums
#                       (debian/fetch.sh, debian/packages.txt). A test
#                       image has them where Debian installs them, beside
#                       the C library (scripts/build.sh); needs a network
set -euo pipefail
cd "$(dirname "$0")"

have() { command -v "$1" >/dev/null 2>&1; }
note() { echo "fixtures: $*" >&2; }

# What the result depends on: sources, this script and its linker
# wrapper, and the versions of the toolchains there are.
versions() {
    for tool in zig gcc rustc cargo go dotnet; do
        if have "$tool"; then printf '%s: %s\n' "$tool" "$("$tool" version 2>/dev/null || "$tool" --version 2>/dev/null | head -1)"; fi
    done
}
stamp="$( (cat build.sh zig-link debian/fetch.sh debian/packages.txt; find src -type f | sort | xargs cat; versions) | sha256sum | cut -d' ' -f1)"
if [[ "${1:-}" != --force && -f bin/.stamp && "$(cat bin/.stamp)" == "$stamp" ]]; then
    echo "fixtures: tests/fixtures/bin (up to date)"
    exit 0
fi

rm -rf bin
mkdir -p bin
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# --- C, with Zig: always there, it builds MyOS.
zig cc -target x86_64-linux-musl -static -no-pie -O2 -s -o bin/musl-hello-static src/hello.c
zig cc -target x86_64-linux-musl -static -no-pie -O2 -s -pthread -o bin/musl-threads-static src/threads.c
zig cc -target x86_64-linux-musl -static -fPIE -pie -O2 -s -o bin/musl-hello-static-pie src/hello.c
zig cc -target x86_64-linux-gnu.2.36 -O2 -s -o bin/glibc-hello-dynamic src/hello.c
# A name looked up with each C library's own resolver.
zig cc -target x86_64-linux-musl -static -no-pie -O2 -s -o bin/musl-resolve-static src/resolve.c
zig cc -target x86_64-linux-gnu.2.36 -O2 -s -o bin/glibc-resolve-dynamic src/resolve.c
# The machine's interfaces as each C library reads them (getifaddrs).
zig cc -target x86_64-linux-musl -static -no-pie -O2 -s -o bin/musl-ifaddrs-static src/ifaddrs.c
zig cc -target x86_64-linux-gnu.2.36 -O2 -s -o bin/glibc-ifaddrs-dynamic src/ifaddrs.c
# POSIX shared memory through each C library (shm_open in /dev/shm).
zig cc -target x86_64-linux-musl -static -no-pie -O2 -s -o bin/musl-shm-open-static src/shm-open.c
zig cc -target x86_64-linux-gnu.2.36 -O2 -s -o bin/glibc-shm-open-dynamic src/shm-open.c
# GLib's watch of a child: GLib is loaded at run time, where it is installed.
zig cc -target x86_64-linux-gnu.2.36 -O2 -s -o bin/glib-child-watch src/glib-child-watch.c
# POSIX timers through each C library's timer_create (SIGEV_THREAD is theirs).
zig cc -target x86_64-linux-musl -static -no-pie -O2 -s -pthread -o bin/musl-posix-timers-static src/posix-timers.c
zig cc -target x86_64-linux-gnu.2.36 -O2 -s -pthread -o bin/glibc-posix-timers-dynamic src/posix-timers.c

if have gcc; then
    gcc -O2 -o bin/c-hello-gcc src/hello.c
else
    note "no gcc: c-hello-gcc left out"
fi

# --- Rust.
if have rustc && rustc --print target-libdir --target x86_64-unknown-linux-musl >/dev/null 2>&1 &&
    [[ -d "$(rustc --print target-libdir --target x86_64-unknown-linux-musl)" ]]; then
    rustc -O --target x86_64-unknown-linux-musl -C relocation-model=static \
        -C strip=symbols -o bin/rust-hello-static src/hello.rs
    rustc -O --target x86_64-unknown-linux-musl -C strip=symbols \
        -o bin/rust-hello-static-pie src/hello.rs
else
    note "no rustc with the x86_64-unknown-linux-musl target: rust-hello-static(-pie) left out"
fi
if have cargo; then
    mkdir -p "$work/cargo/src"
    printf '[package]\nname = "hello"\nversion = "0.1.0"\nedition = "2021"\n' >"$work/cargo/Cargo.toml"
    cp src/hello.rs "$work/cargo/src/main.rs"
    (cd "$work/cargo" && cargo build -q --release)
    cp "$work/cargo/target/release/hello" bin/rust-hello-cargo
else
    note "no cargo: rust-hello-cargo left out"
fi

# --- Go.
if have go; then
    CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags='-s -w' \
        -o bin/go-hello-static src/hello.go
    mkdir -p "$work/go"
    printf 'module hello\n\ngo 1.22\n' >"$work/go/go.mod"
    cp src/hello.go "$work/go/"
    (cd "$work/go" && go build -o "$OLDPWD/bin/go-hello-plain" .)
    CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags='-s -w' \
        -o bin/go-httpd-static src/httpd.go
else
    note "no go: go-hello-static, go-hello-plain and go-httpd-static left out"
fi

# --- .NET.
if have dotnet; then
    project="$work/dotnet"
    publish() { # <output> <dotnet publish arguments...>: the hello-world
        local out="$1"
        shift
        publishFrom src/dotnet-hello hello.csproj "$out" "$@"
    }
    publishFrom() { # <source folder> <project file> <output> <dotnet publish arguments...>
        local src="$1" proj="$2" out="$3"
        shift 3
        rm -rf "$project"
        mkdir -p "$project"
        cp "$src"/* "$project/"
        dotnet publish "$project/$proj" -c Release "$@" -o "$project/out" >/dev/null
        rm -f "$project/out"/*.pdb "$project/out"/*.dbg
        cp -r "$project/out" "$out"
    }
    # Static against musl: Zig as the linker, for want of an installed musl.
    ZIG_LINK_TARGET=x86_64-linux-musl publish "$work/static" -r linux-musl-x64 \
        -p:PublishAot=true -p:StaticExecutable=true -p:PositionIndependentExecutable=false \
        -p:CppCompilerAndLinker="$PWD/zig-link" -p:LinkerFlavor=lld
    cp "$work/static/hello" bin/dotnet-hello-static
    # The "persist" scenario's .NET program (`src/dotnet-persist`), static
    # the same way: it saves as .NET programs do, and the crash replay
    # checks what it may count on.
    ZIG_LINK_TARGET=x86_64-linux-musl publishFrom src/dotnet-persist persist.csproj "$work/persist" -r linux-musl-x64 \
        -p:PublishAot=true -p:StaticExecutable=true -p:PositionIndependentExecutable=false \
        -p:CppCompilerAndLinker="$PWD/zig-link" -p:LinkerFlavor=lld
    cp "$work/persist/persist" bin/dotnet-persist-static
    # As its tools build it, linked against a plain glibc instead of this
    # machine's: a distribution built for newer CPUs only (x86-64-v3, -v4)
    # marks every program linked on it as needing such a CPU, which would
    # keep it from QEMU's emulated CPU.
    ZIG_LINK_TARGET=x86_64-linux-gnu.2.36 publish "$work/aot" -r linux-x64 -p:PublishAot=true \
        -p:CppCompilerAndLinker="$PWD/zig-link" -p:LinkerFlavor=lld
    cp "$work/aot/hello" bin/dotnet-hello-aot
    # Self-contained with the JIT runtime, trimmed: 23 MB instead of 80.
    publish bin/dotnet-hello-app -r linux-x64 --self-contained -p:PublishTrimmed=true
    # An app rather than a hello-world: the generic host with configuration
    # that reloads, file watching, a child process, a named mutex (25 MB).
    rm -rf bin/dotnet-realapp
    publishFrom src/dotnet-realapp realapp.csproj bin/dotnet-realapp -r linux-x64 --self-contained -p:PublishTrimmed=true
    # An ASP.NET Core API on Kestrel, as its template makes it (30 MB).
    rm -rf bin/dotnet-webapi
    publishFrom src/dotnet-webapi webapi.csproj bin/dotnet-webapi -r linux-x64 --self-contained -p:PublishTrimmed=true
else
    note "no dotnet: dotnet-hello-static, dotnet-hello-aot and dotnet-hello-app left out"
fi

# --- Debian's programs: fetched, not built.
if ! bash debian/fetch.sh bin/debian; then
    rm -rf bin/debian
    note "could not fetch Debian's programs (debian/fetch.sh): script, tmux and busybox left out"
fi

echo "$stamp" >bin/.stamp
ls -l bin
