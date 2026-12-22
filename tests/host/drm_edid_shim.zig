//! The kernel's EDID parser (`src/kernel/drm/edid.zig`) as the NVIDIA
//! driver imports it (`drm_edid`), here through the tests' own `drm_kms`
//! module, which already holds the file: one file, one module.

const kms = @import("drm_kms");

pub const valid = kms.edid.valid;
pub const trimmed = kms.edid.trimmed;
pub const modes = kms.edid.modes;
pub const info = kms.edid.info;
