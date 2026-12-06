//! Optional Core Text host policy. The host installs a process-lifetime,
//! thread-safe callback before creating the first grid. Each grid owns its faces.
const Self = @This();
const std = @import("std");
const font = @import("../font/main.zig");
const macos = @import("macos");
const enabled = @import("builtin").os.tag == .ios and !font.options.backend.hasFreetype();
const Callback = *const fn (*anyopaque, u32, u8, bool) callconv(.c) ?*anyopaque;
pub var callback: ?Callback = null;
extern "c" fn CFEqual(*const anyopaque, *const anyopaque) u8;

policy: ?bool = null,
faces: std.ArrayList(struct { ct: *macos.text.Font, index: font.Collection.Index }) = .empty,

pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
    if (comptime !enabled) return;
    for (self.faces.items) |face| face.ct.release();
    self.faces.deinit(alloc);
}

pub fn index(self: *Self, alloc: std.mem.Allocator, collection: *font.Collection, cp: u32, style: font.Style, presentation: ?font.Presentation) !?font.Collection.Index {
    if (comptime !enabled) return null;
    if (cp < 0x80) return null;
    const policy = self.policy orelse return null;
    const resolve = callback orelse return null;
    const primary: font.Collection.Index = .{ .style = if (collection.faces.get(style).count() > 0) style else .regular };
    const base = try collection.getFace(primary);
    const selected: *macos.text.Font = @ptrCast(resolve(base.font, cp, if (presentation) |p| (if (p == .text) @as(u8, 1) else @as(u8, 2)) else 0, policy) orelse return null);
    defer selected.release();
    if (CFEqual(base.font, selected) != 0) return primary;
    for (self.faces.items) |face| {
        if (face.index.style == primary.style and CFEqual(selected, face.ct) != 0) return face.index;
    }
    try self.faces.ensureUnusedCapacity(alloc, 1);
    selected.retain();
    errdefer selected.release();
    const idx = try collection.addDeferred(alloc, .{ .ct = .{ .font = selected, .variations = &.{} } }, .{
        .style = primary.style,
        .fallback = true,
        .host_only = true,
        .size_adjustment = font.default_fallback_adjustment,
    });
    // Deferred loading normally normalizes fonts to grid size. Preserve an
    // explicit font-size choice made by existing hosts.
    const ratio = selected.getSize() / base.font.getSize();
    if (ratio > 0 and ratio != 1 and std.math.isFinite(ratio))
        (collection.getEntry(idx) catch unreachable).scale_factor = .{ .scale = ratio };
    selected.retain();
    self.faces.appendAssumeCapacity(.{ .ct = selected, .index = idx });
    return idx;
}

pub fn manages(self: *const Self, collection: *font.Collection, index_: font.Collection.Index) bool {
    if (self.policy == null) return false;
    const entry = collection.getEntry(index_) catch return false;
    return entry.host_only;
}

/// Operate on the actual rasterizer ink in cell coordinates. No character,
/// font, or whitespace-dependent size target enters this calculation.
pub fn fitInk(ink: font.Glyph.Size, width: f64, height: f64) font.Glyph.Size {
    if (ink.width <= 0 or ink.height <= 0 or width <= 0 or height <= 0) return ink;
    if (ink.x >= 0 and ink.y >= 0 and ink.x + ink.width <= width and ink.y + ink.height <= height) return ink;
    const scale = @min(1, width / ink.width, height / ink.height);
    const w = ink.width * scale;
    const h = ink.height * scale;
    return .{ .width = w, .height = h, .x = (width - w) / 2, .y = (height - h) / 2 };
}

test "fitInk leaves contained outlines alone and uniformly fits overflow" {
    const S = font.Glyph.Size;
    const inside: S = .{ .x = 1, .y = 3, .width = 4, .height = 2 };
    try std.testing.expectEqual(inside, fitInk(inside, 24, 40));
    try std.testing.expectEqual(S{ .x = 0, .y = 14, .width = 24, .height = 12 }, fitInk(.{ .x = 3, .y = 6, .width = 40, .height = 20 }, 24, 40));
    try std.testing.expectEqual(S{ .x = 3, .y = 16, .width = 18, .height = 8 }, fitInk(.{ .x = -1, .y = 3, .width = 18, .height = 8 }, 24, 40));
    try std.testing.expectEqual(S{ .x = 7, .y = 0, .width = 10, .height = 40 }, fitInk(.{ .x = 0, .y = 0, .width = 20, .height = 80 }, 24, 40));
}
