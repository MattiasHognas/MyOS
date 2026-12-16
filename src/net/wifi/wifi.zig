//! The parts of Wi-Fi that need no radio: 802.11 frames and elements,
//! WPA2's and WPA3's key derivations, the supplicant's 4-way and group
//! key handshakes, SAE, the CCMP and GCMP ciphers, and BIP. Pure code over
//! byte buffers, with no allocation and no randomness of its own, so a
//! kernel part or a driver process can use it as it is. Tested on the
//! host against published vectors (`tests/host/wifi_*_test.zig`).

pub const frame = @import("frame.zig");
pub const ie = @import("ie.zig");
pub const kdf = @import("kdf.zig");
pub const eapol = @import("eapol.zig");
pub const cipher = @import("cipher.zig");
pub const aes = @import("aes.zig");
pub const sae = @import("sae.zig");
pub const bip = @import("bip.zig");
