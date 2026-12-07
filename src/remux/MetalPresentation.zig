//! Frame sources for Remux's iOS terminal presentation paths.
const Presentation = @This();
const std = @import("std");
const builtin = @import("builtin");
const objc = @import("objc");
const macos = @import("macos");
const Metal = @import("../renderer/Metal.zig");
const Target = Metal.Target;

enabled: bool,
isolated_surfaces: bool,
frame_serial: u64 = 0,
spare_targets: [Metal.swap_chain_count]?Target = .{null} ** Metal.swap_chain_count,
retire_index: usize = 0,

extern "IOSurface" fn IOSurfaceIsInUse(surface: *macos.iosurface.IOSurface) u8;
extern fn remux_acquire_metal_frame(texture: objc.c.id, surface: *anyopaque, rows: *const anyopaque, count: usize, serial: u64) *anyopaque;

/// The ticket owns the source from encoding until every read finishes.
pub fn acquireFrame(self: *Presentation, target: *const Target) ?*anyopaque {
    if (comptime builtin.os.tag != .ios) return null;
    if (!self.enabled) return null;
    self.frame_serial += 1;
    return remux_acquire_metal_frame(target.texture.value, target.surface, &target.frame_rows, @sizeOf(@TypeOf(target.frame_rows)), self.frame_serial);
}

/// A completed render may still be the source of a display blit or the
/// published readback. The frame-state semaphore only protects GPU encoding.
pub fn acquireWritableTarget(self: *Presentation, metal: *const Metal, target: *Target) !void {
    if (comptime builtin.os.tag != .ios) return;
    if (self.isolated_surfaces) {
        // Core Animation can keep displaying a completed surface after this
        // frame slot is available again. Give the next draw its own pixels.
        const next = try metal.initTarget(target.width, target.height);
        target.deinit();
        target.* = next;
        return;
    }
    if (!self.enabled or IOSurfaceIsInUse(target.surface) == 0) return;
    for (&self.spare_targets) |*slot| {
        if (slot.*) |*spare| {
            if (spare.width == target.width and spare.height == target.height and
                spare.pixel_format == target.pixel_format and IOSurfaceIsInUse(spare.surface) == 0)
            {
                std.mem.swap(Target, target, spare);
                return;
            }
        }
    }
    const replacement = try metal.initTarget(target.width, target.height);
    const slot = &self.spare_targets[self.retire_index];
    if (slot.*) |*old| old.deinit();
    slot.* = target.*;
    target.* = replacement;
    self.retire_index = (self.retire_index + 1) % self.spare_targets.len;
}

pub fn releaseSpareTargets(self: *Presentation) void {
    for (&self.spare_targets) |*slot| {
        if (slot.*) |*old| old.deinit();
        slot.* = null;
    }
}
