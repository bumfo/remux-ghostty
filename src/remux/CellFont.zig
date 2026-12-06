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
    // explicit optical fit from the host for a single-column fallback mark.
    const ratio = selected.getSize() / base.font.getSize();
    if (ratio > 0 and ratio != 1 and std.math.isFinite(ratio))
        (collection.getEntry(idx) catch unreachable).scale_factor = .{ .scale = ratio };
    selected.retain();
    self.faces.appendAssumeCapacity(.{ .ct = selected, .index = idx });
    return idx;
}
