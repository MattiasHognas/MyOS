#!/usr/bin/env python3
"""The other end of the kernel's TCP test, on the host (scripts/test-qemu.sh).

Two things, both on the loopback interface:

- An echo server on a port of its own choosing: the kernel connects to
  it through QEMU's user networking (10.0.2.2 is the host) and gets back
  every byte it sends.
- The same for UDP, on the same port number: every datagram goes back
  to where it came from.
- A web client: when a connection to the echo server begins with the
  line "http-ready", a server in the guest says it listens on the
  forwarded port: its "/" is fetched, then "/quit", and what came is
  written to the log ("http: ok" if it is what the server should say).
- A caller: it connects to the port QEMU forwards into the guest, sends
  a line and expects the kernel's answer. It starts when the echo server
  has had its first connection, which the kernel makes with its listener
  already there: before that, each try would be a frame for a kernel
  that is running other tests (ones that time things).

Usage: peer.py <ports-file> <log-file>

Writes "<echo port> <forwarded port>" to the ports file once the echo
server listens, and what happened to the log file, which the test script
reads: "echo: N bytes" for each connection echoed, "caller: ok" when the
kernel answered. Runs until it is killed.
"""

import os
import socket
import sys
import threading
import time
import urllib.request

PING = b"ping from the host\n"
PONG = b"pong from MyOS\n"


def main() -> None:
    ports_path, log_path = sys.argv[1], sys.argv[2]
    log_lock = threading.Lock()

    def log(line: str) -> None:
        with log_lock, open(log_path, "a", encoding="ascii") as f:
            f.write(line + "\n")

    server = socket.socket()
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(("127.0.0.1", 0))
    server.listen(8)
    # A port that is free now, for QEMU to forward from (it binds it when
    # it starts, a moment later).
    probe = socket.socket()
    probe.bind(("127.0.0.1", 0))
    forwarded = probe.getsockname()[1]
    probe.close()
    with open(ports_path + ".tmp", "w", encoding="ascii") as f:
        f.write(f"{server.getsockname()[1]} {forwarded}\n")
    os.replace(ports_path + ".tmp", ports_path)

    echoed = threading.Event()
    http_ready = threading.Semaphore(0)
    http_kinds: list[str] = []

    def echo(conn: socket.socket) -> None:
        total = 0
        try:
            while True:
                data = conn.recv(65536)
                if not data:
                    break
                if total == 0 and data.startswith(b"http-ready "):
                    http_kinds.append(data.split()[1].decode())
                    http_ready.release()
                conn.sendall(data)
                total += len(data)
            log(f"echo: {total} bytes")
        except OSError as e:
            log(f"echo: failed after {total} bytes: {e}")
        finally:
            conn.close()
            echoed.set()

    def udp_echo() -> None:
        udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        udp.bind(("127.0.0.1", server.getsockname()[1]))
        count = 0
        while True:
            data, sender = udp.recvfrom(65536)
            udp.sendto(data, sender)
            count += 1
            log(f"udp echo: datagram {count}, {len(data)} bytes")

    def caller() -> None:
        echoed.wait()
        while True:
            try:
                with socket.create_connection(("127.0.0.1", forwarded), timeout=5) as c:
                    c.settimeout(5)
                    c.sendall(PING)
                    got = b""
                    while len(got) < len(PONG):
                        more = c.recv(4096)
                        if not more:
                            break
                        got += more
                if got == PONG:
                    log("caller: ok")
                    return
                if got:
                    log(f"caller: wrong answer {got!r}")
                    return
            except OSError:
                pass
            # Nobody listens in the guest (any more: the test is over).
            time.sleep(0.2)

    def http_client() -> None:
        while True:
            http_ready.acquire()
            kind = http_kinds.pop(0)
            # What each server is asked, and what its answer must hold.
            path, expected = {
                "go": ("/some/page", "MyOS: GET /some/page from the host\n"),
                "aspnet": ("/api/hello/host", '"message":"hello host from ASP.NET Core on MyOS","askedBy":"the host"'),
            }.get(kind, ("/", "no such server"))
            try:
                request = urllib.request.Request(
                    f"http://127.0.0.1:{forwarded}{path}", headers={"X-Asked-By": "the host"}
                )
                with urllib.request.urlopen(request, timeout=30) as r:
                    page = r.read().decode()
                with urllib.request.urlopen(f"http://127.0.0.1:{forwarded}/quit", timeout=30) as r:
                    bye = r.read().decode()
                if expected in page and bye.startswith("bye after 1"):
                    log(f"http: ok {kind}: " + page.strip())
                else:
                    log(f"http: wrong answers from {kind}: {page!r} {bye!r}")
            except OSError as e:
                log(f"http: failed with {kind}: {e}")

    threading.Thread(target=http_client, daemon=True).start()
    threading.Thread(target=caller, daemon=True).start()
    threading.Thread(target=udp_echo, daemon=True).start()
    while True:
        conn, _ = server.accept()
        threading.Thread(target=echo, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    main()
