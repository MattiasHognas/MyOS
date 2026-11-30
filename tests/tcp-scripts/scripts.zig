//! The scripts `tests/host/tcp_script_test.zig` plays against the TCP
//! core: packetdrill's language, written for MyOS (`tests/host/
//! tcp_script.zig` says what of it is taken). Each says at its top what
//! it shows. A new script goes in this list.

pub const Script = struct { name: []const u8, text: []const u8 };

fn s(comptime name: []const u8) Script {
    return .{ .name = name, .text = @embedFile(name) };
}

pub const all = [_]Script{
    s("handshake-passive.pkt"),
    s("handshake-active.pkt"),
    s("simultaneous-open.pkt"),
    s("connect-refused.pkt"),
    s("syn-timeout.pkt"),
    s("rto-backoff.pkt"),
    s("zero-window.pkt"),
    s("keepalive.pkt"),
    s("time-wait.pkt"),
    s("resets.pkt"),
    s("nagle-delack.pkt"),
    s("dsack-receiver.pkt"),
    s("sack-recovery.pkt"),
    s("rack-reordering.pkt"),
    s("tlp-tail-loss.pkt"),
    s("tlp-new-data.pkt"),
    s("prr.pkt"),
};
