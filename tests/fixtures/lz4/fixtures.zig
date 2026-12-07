//! LZ4 blocks the LZ4 project's own `lz4` (v1.11.1) made, for the tests
//! of the kernel's decoder (`tests/host/lz4_test.zig`): `text.txt`
//! (lines of text, 3000 zero bytes, more lines), compressed as frames of
//! one block each with
//!
//!     lz4 -1 -q --no-frame-crc -B4 text.txt text.lz4
//!     lz4 -12 -q --no-frame-crc -B4 text.txt text-hc.lz4
//!
//! (the fast compressor and the high-compression one, as `mkfs.erofs
//! -zlz4` and `-zlz4hc` use them). The frame around the block is taken
//! apart by the tests.

pub const text = @embedFile("text.txt");
pub const text_lz4 = @embedFile("text.lz4");
pub const text_hc_lz4 = @embedFile("text-hc.lz4");
