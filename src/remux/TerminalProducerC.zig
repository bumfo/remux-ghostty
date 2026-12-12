//! Generic libghostty C boundary for producing terminal state without a PTY.
//!
//! A producer owns one shared terminal and one persistent VT stream. It is a
//! writer/lifetime boundary only: rendering and transport remain host concerns.

const std = @import("std");
const global = @import("../global.zig");
const SharedTerminal = @import("Shared.zig");
const TerminalStream = @import("../terminal/stream_terminal.zig").Stream;

pub const Result = enum(c_int) {
    ok,
    invalid_input,
    out_of_memory,
    semantic_failure,
};

pub const Config = extern struct {
    columns: u16 = 80,
    rows: u16 = 24,
    max_scrollback: usize = 10_000,
};

const ReplyCallback = *const fn (?*anyopaque, [*]const u8, usize) callconv(.c) void;

pub const Producer = struct {
    reply_cb: ?ReplyCallback = null,
    userdata: ?*anyopaque = null,
    alloc: std.mem.Allocator,
    terminal: *SharedTerminal,
    stream: TerminalStream,

    /// Set once the terminal may no longer reflect the fed sequence: the
    /// stream reported a semantic failure or a resize failed partway. A
    /// poisoned producer rejects further feeds and resizes; its terminal
    /// stays valid for display until the host replaces the producer.
    poisoned: bool = false,
    history_copy: bool = false,

    fn init(
        alloc: std.mem.Allocator,
        config: Config,
    ) std.mem.Allocator.Error!*Producer {
        const self = try alloc.create(Producer);
        errdefer alloc.destroy(self);

        const terminal = try SharedTerminal.init(global.io(), alloc, .{
            .cols = config.columns,
            .rows = config.rows,
            .max_scrollback_bytes = config.max_scrollback,
        });
        errdefer terminal.release();

        self.* = .{
            .alloc = alloc,
            .terminal = terminal,
            .stream = terminal.terminal.vtStream(),
        };
        return self;
    }

    fn deinit(self: *Producer) void {
        const alloc = self.alloc;
        self.stream.deinit();
        self.terminal.release();
        alloc.destroy(self);
    }

    fn writeReply(handler: *TerminalStream.Handler, bytes: []const u8) void {
        const stream: *TerminalStream = @fieldParentPtr("handler", handler);
        const self: *Producer = @fieldParentPtr("stream", stream);
        if (self.reply_cb) |cb| cb(self.userdata, bytes.ptr, bytes.len);
    }

    fn attributes(_: *TerminalStream.Handler) @import("../terminal/device_attributes.zig").Attributes {
        return .{};
    }

    fn size(handler: *TerminalStream.Handler) ?@import("../terminal/size_report.zig").Size {
        const t = handler.terminal;
        return .{ .rows = t.rows, .columns = t.cols, .cell_width = t.width_px / t.cols, .cell_height = t.height_px / t.rows };
    }

    fn feed(self: *Producer, bytes: []const u8) Result {
        self.terminal.mutex.lockUncancelable(self.terminal.terminal.io());
        defer self.terminal.mutex.unlock(self.terminal.terminal.io());
        return self.feedLocked(bytes);
    }

    fn resize(
        self: *Producer,
        columns: u16,
        rows: u16,
        cell_width_px: u32,
        cell_height_px: u32,
    ) Result {
        self.terminal.mutex.lockUncancelable(self.terminal.terminal.io());
        defer self.terminal.mutex.unlock(self.terminal.terminal.io());
        return self.resizeLocked(columns, rows, cell_width_px, cell_height_px);
    }

    /// Resizes and feeds under one hold of the terminal lock, so a renderer
    /// never observes the resized terminal before the bytes written for the
    /// new size.
    fn resizeAndFeed(
        self: *Producer,
        columns: u16,
        rows: u16,
        cell_width_px: u32,
        cell_height_px: u32,
        bytes: []const u8,
    ) Result {
        self.terminal.mutex.lockUncancelable(self.terminal.terminal.io());
        defer self.terminal.mutex.unlock(self.terminal.terminal.io());
        const resized = self.resizeLocked(columns, rows, cell_width_px, cell_height_px);
        if (resized != .ok) return resized;
        return self.feedLocked(bytes);
    }

    fn feedLocked(self: *Producer, bytes: []const u8) Result {
        if (self.poisoned) return .semantic_failure;
        self.stream.nextSlice(bytes);
        if (self.stream.handler.semantic_failure) {
            self.poisoned = true;
            return .semantic_failure;
        }
        return .ok;
    }

    fn resizeLocked(
        self: *Producer,
        columns: u16,
        rows: u16,
        cell_width_px: u32,
        cell_height_px: u32,
    ) Result {
        if (self.poisoned) return .semantic_failure;
        // PageList shrinks columns after growing the active area. Its live
        // cursor policy can then reserve the height delta below the cursor
        // a second time. Reflow the offline reader at its current height
        // first. Both steps run under the same lock, with no PTY callbacks.
        const t = &self.terminal.terminal;
        if (self.history_copy and columns < t.cols and rows > t.rows) {
            const resized = self.resizeLocked(columns, t.rows, cell_width_px, cell_height_px);
            if (resized != .ok) return resized;
        }
        self.stream.handler.resize(.{
            .cols = columns,
            .rows = rows,
            .cell_size_px = .{ .width = cell_width_px, .height = cell_height_px },
        }) catch |err| switch (err) {
            // Rejected before any terminal state changes.
            error.InvalidValue => return .invalid_input,
            // The grid may not match the requested size, so later input
            // written for that size can't be applied safely.
            error.OutOfMemory => {
                self.poisoned = true;
                return .semantic_failure;
            },
        };
        return .ok;
    }
};

pub export fn ghostty_terminal_producer_config_new() Config {
    return .{};
}

pub export fn ghostty_terminal_producer_new(
    config_ptr: ?*const Config,
    out_ptr: ?*?*Producer,
) Result {
    const out = out_ptr orelse return .invalid_input;
    out.* = null;
    const config = config_ptr orelse return .invalid_input;
    if (config.columns == 0 or config.rows == 0) return .invalid_input;

    out.* = Producer.init(global.alloc(), config.*) catch return .out_of_memory;
    return .ok;
}

pub export fn ghostty_terminal_find_history_row(
    retained: ?*SharedTerminal,
    replacement: ?*SharedTerminal,
    row: ?*u64,
) bool {
    const from = retained orelse return false;
    const to = replacement orelse return false;
    const out = row orelse return false;
    if (from == to) return false;
    // Take both locks in address order. Neither screen is moved during the lookup.
    const first, const second = if (@intFromPtr(from) < @intFromPtr(to)) .{ from, to } else .{ to, from };
    first.mutex.lockUncancelable(first.terminal.io());
    defer first.mutex.unlock(first.terminal.io());
    second.mutex.lockUncancelable(second.terminal.io());
    defer second.mutex.unlock(second.terminal.io());
    if (from.terminal.screens.active_key != .primary or to.terminal.screens.active_key != .primary) return false;
    out.* = @import("history.zig").findRow(
        &from.terminal.screens.active.pages,
        &to.terminal.screens.active.pages,
    ) orelse return false;
    return true;
}

pub export fn ghostty_terminal_producer_clone_history(
    source: ?*SharedTerminal,
    out_ptr: ?*?*Producer,
) Result {
    const out = out_ptr orelse return .invalid_input;
    out.* = null;
    const shared = source orelse return .invalid_input;
    shared.mutex.lockUncancelable(shared.terminal.io());
    defer shared.mutex.unlock(shared.terminal.io());
    const original = &shared.terminal;
    if (original.screens.active_key != .primary) return .invalid_input;

    const copy = Producer.init(shared.alloc, .{
        .columns = original.cols,
        .rows = original.rows,
    }) catch return .out_of_memory;
    const terminal = &copy.terminal.terminal;
    const screen = original.screens.active.clone(
        original.io(),
        shared.alloc,
        .{ .screen = .{} },
        null,
    ) catch {
        copy.deinit();
        return .out_of_memory;
    };
    terminal.screens.active.deinit();
    terminal.screens.active.* = screen;
    // A non-default palette owns its original colors. The copy and the
    // control client can be destroyed in either order.
    terminal.colors.palette.changeDefault(shared.alloc, original.colors.palette.original.*) catch {
        copy.deinit();
        return .out_of_memory;
    };
    terminal.colors.palette.current = original.colors.palette.current;
    terminal.colors.palette.mask = original.colors.palette.mask;
    terminal.colors.background = original.colors.background;
    terminal.colors.foreground = original.colors.foreground;
    terminal.colors.cursor = original.colors.cursor;
    terminal.width_px = original.width_px;
    terminal.height_px = original.height_px;
    // There is no remote shell to redraw the last prompt after reflow.
    copy.history_copy = true;
    terminal.flags.shell_redraws_prompt = .false;
    terminal.modes.set(.cursor_visible, original.modes.get(.cursor_visible));
    const scroll = original.screens.active.pages.scrollbar();
    if (scroll.offset + scroll.len < scroll.total)
        terminal.scrollViewport(.{ .row = scroll.offset });
    out.* = copy;
    return .ok;
}

pub export fn ghostty_terminal_producer_set_reply_callback(producer: ?*Producer, cb: ?ReplyCallback, userdata: ?*anyopaque) void {
    const p = producer orelse return;
    p.reply_cb = cb;
    p.userdata = userdata;
    p.stream.handler.effects.write_pty = if (cb != null) Producer.writeReply else null;
    p.stream.handler.effects.device_attributes = if (cb != null) Producer.attributes else null;
    p.stream.handler.effects.size = if (cb != null) Producer.size else null;
}

pub export fn ghostty_terminal_producer_retain_terminal(
    producer: ?*Producer,
    out_ptr: ?*?*SharedTerminal,
) Result {
    const out = out_ptr orelse return .invalid_input;
    out.* = null;
    const value = producer orelse return .invalid_input;
    out.* = value.terminal.retain();
    return .ok;
}

pub export fn ghostty_terminal_producer_feed(
    producer: ?*Producer,
    data_ptr: ?[*]const u8,
    len: usize,
) Result {
    const value = producer orelse return .invalid_input;
    const bytes: []const u8 = if (len == 0)
        &.{}
    else
        (data_ptr orelse return .invalid_input)[0..len];
    return value.feed(bytes);
}

pub export fn ghostty_terminal_producer_resize(
    producer: ?*Producer,
    columns: u16,
    rows: u16,
    cell_width_px: u32,
    cell_height_px: u32,
) Result {
    const value = producer orelse return .invalid_input;
    if (columns == 0 or rows == 0 or cell_width_px == 0 or cell_height_px == 0) {
        return .invalid_input;
    }
    return value.resize(columns, rows, cell_width_px, cell_height_px);
}

pub export fn ghostty_terminal_producer_resize_and_feed(
    producer: ?*Producer,
    columns: u16,
    rows: u16,
    cell_width_px: u32,
    cell_height_px: u32,
    data_ptr: ?[*]const u8,
    len: usize,
) Result {
    const value = producer orelse return .invalid_input;
    if (columns == 0 or rows == 0 or cell_width_px == 0 or cell_height_px == 0) {
        return .invalid_input;
    }
    const bytes: []const u8 = if (len == 0)
        &.{}
    else
        (data_ptr orelse return .invalid_input)[0..len];
    return value.resizeAndFeed(columns, rows, cell_width_px, cell_height_px, bytes);
}

pub export fn ghostty_terminal_producer_free(producer: ?*Producer) void {
    if (producer) |value| value.deinit();
}

pub export fn ghostty_terminal_release(terminal: ?*SharedTerminal) void {
    if (terminal) |value| value.release();
}

fn expectStructLayout(comptime Zig: type, comptime C: type) !void {
    try std.testing.expectEqual(@sizeOf(Zig), @sizeOf(C));
    try std.testing.expectEqual(@alignOf(Zig), @alignOf(C));
    inline for (std.meta.fields(Zig)) |field| {
        try std.testing.expectEqual(
            @offsetOf(Zig, field.name),
            @offsetOf(C, field.name),
        );
    }
}

test "terminal producer C ABI matches ghostty header" {
    const testing = std.testing;
    const c = @import("ghostty.h");

    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_config_new"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_new"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_clone_history"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_find_history_row"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_retain_terminal"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_feed"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_resize"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_resize_and_feed"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_producer_free"));
    try testing.expect(@hasDecl(c, "ghostty_terminal_release"));
    try testing.expectEqual(
        @sizeOf(c_int),
        @sizeOf(c.ghostty_terminal_producer_result_e),
    );
    try testing.expectEqual(
        @as(c_int, @intFromEnum(Result.ok)),
        @as(c_int, c.GHOSTTY_TERMINAL_PRODUCER_RESULT_OK),
    );
    try testing.expectEqual(
        @as(c_int, @intFromEnum(Result.invalid_input)),
        @as(c_int, c.GHOSTTY_TERMINAL_PRODUCER_RESULT_INVALID_INPUT),
    );
    try testing.expectEqual(
        @as(c_int, @intFromEnum(Result.out_of_memory)),
        @as(c_int, c.GHOSTTY_TERMINAL_PRODUCER_RESULT_OUT_OF_MEMORY),
    );
    try testing.expectEqual(
        @as(c_int, @intFromEnum(Result.semantic_failure)),
        @as(c_int, c.GHOSTTY_TERMINAL_PRODUCER_RESULT_SEMANTIC_FAILURE),
    );
    try expectStructLayout(Config, c.ghostty_terminal_producer_config_s);
}

test "terminal producer C defaults and validation" {
    const testing = std.testing;

    const defaults = ghostty_terminal_producer_config_new();
    try testing.expectEqual(@as(u16, 80), defaults.columns);
    try testing.expectEqual(@as(u16, 24), defaults.rows);
    try testing.expectEqual(@as(usize, 10_000), defaults.max_scrollback);

    var out: ?*Producer = undefined;
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_new(null, &out),
    );
    try testing.expect(out == null);
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_new(&defaults, null),
    );

    var invalid = defaults;
    invalid.columns = 0;
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_new(&invalid, &out),
    );
    try testing.expect(out == null);
    invalid.columns = defaults.columns;
    invalid.rows = 0;
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_new(&invalid, &out),
    );
    try testing.expect(out == null);

    try testing.expectEqual(Result.ok, ghostty_terminal_producer_new(&defaults, &out));
    const producer = out.?;
    defer ghostty_terminal_producer_free(producer);

    var retained: ?*SharedTerminal = undefined;
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_retain_terminal(null, &retained),
    );
    try testing.expect(retained == null);
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_retain_terminal(producer, null),
    );
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_feed(null, null, 0),
    );
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_feed(producer, null, 1),
    );
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_feed(producer, null, 0),
    );
    ghostty_terminal_producer_free(null);
    ghostty_terminal_release(null);
}

test "terminal producer records the modifyOtherKeys level" {
    const testing = std.testing;
    const producer = try Producer.init(testing.allocator, .{ .columns = 10, .rows = 2 });
    defer producer.deinit();
    const flags = &producer.terminal.terminal.flags;

    try testing.expectEqual(Result.ok, producer.feed("\x1b[>4;1m"));
    try testing.expect(flags.modify_other_keys_1 and !flags.modify_other_keys_2);
    try testing.expectEqual(Result.ok, producer.feed("\x1b[>4;2m"));
    try testing.expect(!flags.modify_other_keys_1 and flags.modify_other_keys_2);
    // Each way a program turns it off, and both resets.
    for ([_][]const u8{ "\x1b[>4m", "\x1b[>4;0m", "\x1b[>4;m", "\x1b[>m", "\x1b[>4n", "\x1b[!p", "\x1bc" }) |off| {
        try testing.expectEqual(Result.ok, producer.feed("\x1b[>4;1m"));
        try testing.expect(flags.modify_other_keys_1);
        try testing.expectEqual(Result.ok, producer.feed(off));
        try testing.expect(!flags.modify_other_keys_1 and !flags.modify_other_keys_2);
    }
}

test "terminal producer modifyOtherKeys level survives a snapshot" {
    const testing = std.testing;
    const snapshot = @import("../terminal/snapshot/main.zig");
    for ([_]struct { feed: []const u8, level_1: bool, level_2: bool }{
        .{ .feed = "", .level_1 = false, .level_2 = false },
        .{ .feed = "\x1b[>4;1m", .level_1 = true, .level_2 = false },
        .{ .feed = "\x1b[>4;2m", .level_1 = false, .level_2 = true },
    }) |c| {
        const producer = try Producer.init(testing.allocator, .{ .columns = 10, .rows = 2 });
        defer producer.deinit();
        try testing.expectEqual(Result.ok, producer.feed(c.feed));

        var destination: std.Io.Writer.Allocating = .init(testing.allocator);
        defer destination.deinit();
        var stream: snapshot.record.Writer = .init(testing.allocator, &destination.writer);
        defer stream.deinit();
        try snapshot.terminal.encode(&producer.terminal.terminal, &stream);

        var source: std.Io.Reader = .fixed(destination.written());
        var restored = try snapshot.terminal.decode(&source, testing.io, testing.allocator);
        defer restored.deinit(testing.allocator);
        try testing.expectEqual(c.level_1, restored.flags.modify_other_keys_1);
        try testing.expectEqual(c.level_2, restored.flags.modify_other_keys_2);
    }
}

test "terminal producer preserves parser state across feeds" {
    const testing = std.testing;
    const producer = try Producer.init(testing.allocator, .{
        .columns = 8,
        .rows = 3,
    });
    defer producer.deinit();

    try std.testing.expectEqual(Result.ok, producer.feed("\x1b[2;"));
    try testing.expectEqual(@as(usize, 0), producer.terminal.terminal.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 0), producer.terminal.terminal.screens.active.cursor.y);

    try std.testing.expectEqual(Result.ok, producer.feed("3HX"));
    try testing.expectEqual(@as(usize, 3), producer.terminal.terminal.screens.active.cursor.x);
    try testing.expectEqual(@as(usize, 1), producer.terminal.terminal.screens.active.cursor.y);
    const contents = try producer.terminal.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("\n  X", contents);
}

test "terminal producer feed preserves embedded NUL and explicit length" {
    const testing = std.testing;
    const config: Config = .{
        .columns = 8,
        .rows = 2,
    };
    var producer: ?*Producer = null;
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_new(&config, &producer),
    );
    defer ghostty_terminal_producer_free(producer);

    const bytes = "a\x00bignored";
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_feed(producer, bytes.ptr, 3),
    );
    const contents = try producer.?.terminal.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("ab", contents);
}

test "terminal producer config controls size and scrollback" {
    const testing = std.testing;

    const without_scrollback = try Producer.init(testing.allocator, .{
        .columns = 7,
        .rows = 2,
        .max_scrollback = 0,
    });
    defer without_scrollback.deinit();
    try testing.expectEqual(@as(u16, 7), without_scrollback.terminal.terminal.cols);
    try testing.expectEqual(@as(u16, 2), without_scrollback.terminal.terminal.rows);
    try testing.expect(without_scrollback.terminal.terminal.screens.active.no_scrollback);
    try std.testing.expectEqual(Result.ok, without_scrollback.feed("one\r\ntwo\r\nthree"));
    try testing.expectEqual(
        @as(usize, 2),
        without_scrollback.terminal.terminal.screens.active.pages.scrollbar().total,
    );

    const with_scrollback = try Producer.init(testing.allocator, .{
        .columns = 7,
        .rows = 2,
        .max_scrollback = 64 * 1024,
    });
    defer with_scrollback.deinit();
    try testing.expect(!with_scrollback.terminal.terminal.screens.active.no_scrollback);
    try std.testing.expectEqual(Result.ok, with_scrollback.feed("one\r\ntwo\r\nthree"));
    try testing.expect(
        with_scrollback.terminal.terminal.screens.active.pages.scrollbar().total > 2,
    );
}

test "terminal producer and retained terminal have independent lifetimes" {
    const testing = std.testing;

    const producer_first = try Producer.init(testing.allocator, .{});
    var retained_after: ?*SharedTerminal = null;
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_retain_terminal(producer_first, &retained_after),
    );
    try std.testing.expectEqual(Result.ok, producer_first.feed("producer first"));
    ghostty_terminal_producer_free(producer_first);
    {
        defer ghostty_terminal_release(retained_after);
        retained_after.?.mutex.lockUncancelable(testing.io);
        defer retained_after.?.mutex.unlock(testing.io);
        const contents = try retained_after.?.terminal.plainString(testing.allocator);
        defer testing.allocator.free(contents);
        try testing.expectEqualStrings("producer first", contents);
    }

    const producer_last = try Producer.init(testing.allocator, .{});
    var retained_before: ?*SharedTerminal = null;
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_retain_terminal(producer_last, &retained_before),
    );
    ghostty_terminal_release(retained_before);
    try std.testing.expectEqual(Result.ok, producer_last.feed("producer last"));
    const contents = try producer_last.terminal.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("producer last", contents);
    ghostty_terminal_producer_free(producer_last);
}

test "terminal producer partial initialization is allocation safe" {
    const testing = std.testing;
    var observed_success = false;

    for (0..256) |fail_index| {
        var failing = testing.FailingAllocator.init(
            testing.allocator,
            .{ .fail_index = fail_index },
        );
        const producer = Producer.init(failing.allocator(), .{}) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        producer.deinit();
        observed_success = true;
        break;
    }

    try testing.expect(observed_success);
}

test "terminal producer resize keeps ownership, parser state and pixel geometry" {
    const testing = std.testing;
    const producer = try Producer.init(testing.allocator, .{ .columns = 8, .rows = 3 });
    defer producer.deinit();
    var retained: ?*SharedTerminal = null;
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_retain_terminal(producer, &retained),
    );
    defer ghostty_terminal_release(retained);

    // A sequence split across a resize still completes on the same parser.
    try testing.expectEqual(Result.ok, producer.feed("\x1b[2;"));
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_resize(producer, 12, 4, 9, 18),
    );
    try testing.expect(retained.? == producer.terminal);
    try testing.expectEqual(Result.ok, producer.feed("3HX"));

    const terminal = &retained.?.terminal;
    try testing.expectEqual(@as(u16, 12), terminal.cols);
    try testing.expectEqual(@as(u16, 4), terminal.rows);
    try testing.expectEqual(@as(u32, 108), terminal.width_px);
    try testing.expectEqual(@as(u32, 72), terminal.height_px);
    const contents = try terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("\n  X", contents);

    // A same-size resize still applies new cell pixel geometry.
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_resize(producer, 12, 4, 10, 20),
    );
    try testing.expectEqual(@as(u32, 120), terminal.width_px);
    try testing.expectEqual(@as(u32, 80), terminal.height_px);
}

test "terminal producer resize validates input without poisoning" {
    const testing = std.testing;
    const producer = try Producer.init(testing.allocator, .{ .columns = 8, .rows = 3 });
    defer producer.deinit();

    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_resize(null, 8, 3, 9, 18),
    );
    for ([_][4]u32{
        .{ 0, 3, 9, 18 },
        .{ 8, 0, 9, 18 },
        .{ 8, 3, 0, 18 },
        .{ 8, 3, 9, 0 },
    }) |args| {
        try testing.expectEqual(
            Result.invalid_input,
            ghostty_terminal_producer_resize(
                producer,
                @intCast(args[0]),
                @intCast(args[1]),
                args[2],
                args[3],
            ),
        );
    }
    try testing.expectEqual(@as(u16, 8), producer.terminal.terminal.cols);
    try testing.expectEqual(@as(u16, 3), producer.terminal.terminal.rows);
    try testing.expectEqual(Result.ok, producer.feed("still live"));
}

test "terminal producer failed resize rejects later mutations" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const producer = try Producer.init(failing.allocator(), .{ .columns = 8, .rows = 3 });
    defer producer.deinit();
    try testing.expectEqual(Result.ok, producer.feed("before"));

    failing.fail_index = failing.alloc_index;
    try testing.expectEqual(
        Result.semantic_failure,
        ghostty_terminal_producer_resize(producer, 1000, 1000, 9, 18),
    );
    failing.fail_index = std.math.maxInt(usize);

    try testing.expectEqual(Result.semantic_failure, producer.feed("after"));
    try testing.expectEqual(
        Result.semantic_failure,
        ghostty_terminal_producer_resize(producer, 8, 3, 9, 18),
    );

    // The terminal stays readable for display; it just doesn't advance.
    const contents = try producer.terminal.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("before", contents);
}

test "terminal producer reports a stream semantic failure and stays poisoned" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const producer = try Producer.init(failing.allocator(), .{ .columns = 10, .rows = 2 });
    defer producer.deinit();

    // Setting the title is a terminal-owned update; force its allocation
    // to fail, as upstream's stream_terminal test does.
    failing.fail_index = failing.alloc_index;
    try testing.expectEqual(
        Result.semantic_failure,
        producer.feed("\x1B]2;unavailable\x1B\\"),
    );
    failing.fail_index = std.math.maxInt(usize);

    try testing.expectEqual(Result.semantic_failure, producer.feed("ignored"));
    try testing.expectEqual(
        Result.semantic_failure,
        ghostty_terminal_producer_resize(producer, 10, 2, 9, 18),
    );
    const contents = try producer.terminal.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("", contents);
}

test "terminal producer resize and feed applies content written for the new size" {
    const testing = std.testing;
    const producer = try Producer.init(testing.allocator, .{ .columns = 8, .rows = 3 });
    defer producer.deinit();
    var retained: ?*SharedTerminal = null;
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_retain_terminal(producer, &retained),
    );
    defer ghostty_terminal_release(retained);

    // A sequence split before the call completes on the same parser.
    try testing.expectEqual(Result.ok, producer.feed("\x1b[3;"));
    const repaint = "5Hnew";
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_resize_and_feed(producer, 12, 4, 9, 18, repaint.ptr, repaint.len),
    );

    const terminal = &retained.?.terminal;
    try testing.expectEqual(@as(u16, 12), terminal.cols);
    try testing.expectEqual(@as(u16, 4), terminal.rows);
    try testing.expectEqual(@as(u32, 108), terminal.width_px);
    try testing.expectEqual(@as(u32, 72), terminal.height_px);
    const contents = try terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("\n\n    new", contents);

    // Empty data resizes only.
    try testing.expectEqual(
        Result.ok,
        ghostty_terminal_producer_resize_and_feed(producer, 12, 4, 10, 20, null, 0),
    );
    try testing.expectEqual(@as(u32, 120), terminal.width_px);
}

test "terminal producer resize and feed validates input without changing the terminal" {
    const testing = std.testing;
    const producer = try Producer.init(testing.allocator, .{ .columns = 8, .rows = 3 });
    defer producer.deinit();
    try testing.expectEqual(Result.ok, producer.feed("before"));

    const data = "after";
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_resize_and_feed(null, 8, 3, 9, 18, data.ptr, data.len),
    );
    for ([_][4]u32{
        .{ 0, 3, 9, 18 },
        .{ 8, 0, 9, 18 },
        .{ 8, 3, 0, 18 },
        .{ 8, 3, 9, 0 },
    }) |args| {
        try testing.expectEqual(
            Result.invalid_input,
            ghostty_terminal_producer_resize_and_feed(
                producer,
                @intCast(args[0]),
                @intCast(args[1]),
                args[2],
                args[3],
                data.ptr,
                data.len,
            ),
        );
    }
    try testing.expectEqual(
        Result.invalid_input,
        ghostty_terminal_producer_resize_and_feed(producer, 12, 4, 9, 18, null, 1),
    );

    try testing.expectEqual(@as(u16, 8), producer.terminal.terminal.cols);
    try testing.expectEqual(@as(u16, 3), producer.terminal.terminal.rows);
    const contents = try producer.terminal.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("before", contents);
    try testing.expectEqual(Result.ok, producer.feed(" still live"));
}

test "terminal producer resize and feed feeds nothing when the resize fails" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const producer = try Producer.init(failing.allocator(), .{ .columns = 8, .rows = 3 });
    defer producer.deinit();
    try testing.expectEqual(Result.ok, producer.feed("before"));

    const data = "\x1b[H\x1b[2Jafter";
    failing.fail_index = failing.alloc_index;
    try testing.expectEqual(
        Result.semantic_failure,
        ghostty_terminal_producer_resize_and_feed(producer, 1000, 1000, 9, 18, data.ptr, data.len),
    );
    failing.fail_index = std.math.maxInt(usize);

    try testing.expectEqual(Result.semantic_failure, producer.feed("ignored"));
    try testing.expectEqual(
        Result.semantic_failure,
        ghostty_terminal_producer_resize_and_feed(producer, 8, 3, 9, 18, data.ptr, data.len),
    );
    const contents = try producer.terminal.terminal.plainString(testing.allocator);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("before", contents);
}

test "terminal producer resize and feed poisons on a feed failure after the resize" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const producer = try Producer.init(failing.allocator(), .{ .columns = 10, .rows = 2 });
    defer producer.deinit();

    // A same-size resize allocates nothing, so the forced failure lands on the
    // title update in the feed, as in the plain feed test above.
    const data = "\x1B]2;unavailable\x1B\\";
    failing.fail_index = failing.alloc_index;
    try testing.expectEqual(
        Result.semantic_failure,
        ghostty_terminal_producer_resize_and_feed(producer, 10, 2, 11, 22, data.ptr, data.len),
    );
    failing.fail_index = std.math.maxInt(usize);

    // The resize applied before the feed failed.
    try testing.expectEqual(@as(u32, 110), producer.terminal.terminal.width_px);
    try testing.expectEqual(Result.semantic_failure, producer.feed("ignored"));
}

test "terminal producer resize and feed is never observed between its steps" {
    const testing = std.testing;
    const producer = try Producer.init(testing.allocator, .{
        .columns = 10,
        .rows = 3,
        .max_scrollback = 0,
    });
    defer producer.deinit();
    try testing.expectEqual(Result.ok, producer.feed("ten"));

    // Plays the renderer: takes the terminal lock and checks that the content
    // on screen is the content written for the size on screen.
    const Observer = struct {
        shared: *SharedTerminal,
        stop: std.atomic.Value(bool) = .init(false),
        observed: std.atomic.Value(usize) = .init(0),
        mismatches: std.atomic.Value(usize) = .init(0),

        fn run(self: *@This()) void {
            const io = self.shared.terminal.io();
            while (!self.stop.load(.acquire)) {
                self.shared.mutex.lockUncancelable(io);
                defer self.shared.mutex.unlock(io);
                const contents = self.shared.terminal.plainString(std.testing.allocator) catch continue;
                defer std.testing.allocator.free(contents);
                const expected: []const u8 = if (self.shared.terminal.cols == 10) "ten" else "twelve";
                if (!std.mem.eql(u8, contents, expected)) _ = self.mismatches.fetchAdd(1, .monotonic);
                _ = self.observed.fetchAdd(1, .monotonic);
            }
        }
    };
    var observer: Observer = .{ .shared = producer.terminal };
    const thread = try std.Thread.spawn(.{}, Observer.run, .{&observer});
    // A failed assertion must not free the producer under the running observer.
    errdefer {
        observer.stop.store(true, .release);
        thread.join();
    }
    while (observer.observed.load(.monotonic) == 0) {}

    const twelve = "\x1b[H\x1b[2Jtwelve";
    const ten = "\x1b[H\x1b[2Jten";
    for (0..2_000) |_| {
        try testing.expectEqual(
            Result.ok,
            ghostty_terminal_producer_resize_and_feed(producer, 12, 3, 9, 18, twelve.ptr, twelve.len),
        );
        try testing.expectEqual(
            Result.ok,
            ghostty_terminal_producer_resize_and_feed(producer, 10, 3, 9, 18, ten.ptr, ten.len),
        );
    }
    observer.stop.store(true, .release);
    thread.join();

    try testing.expect(observer.observed.load(.monotonic) > 0);
    try testing.expectEqual(@as(usize, 0), observer.mismatches.load(.monotonic));
}

test "terminal producer delivers query replies only to an opted-in host" {
    const Sink = struct {
        bytes: std.ArrayList(u8) = .empty,
        fn write(userdata: ?*anyopaque, ptr: [*]const u8, len: usize) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.bytes.appendSlice(std.testing.allocator, ptr[0..len]) catch unreachable;
        }
    };
    var sink: Sink = .{};
    defer sink.bytes.deinit(std.testing.allocator);
    const p = try Producer.init(std.testing.allocator, .{});
    defer p.deinit();
    ghostty_terminal_producer_set_reply_callback(p, &Sink.write, &sink);
    try std.testing.expectEqual(Result.ok, p.resize(91, 37, 8, 16));
    try std.testing.expectEqual(Result.ok, p.feed("ab\x1b["));
    try std.testing.expectEqual(Result.ok, p.feed("6n\x1b[18t\x1b[c"));
    try std.testing.expectEqualStrings("\x1b[1;3R\x1b[8;37;91t\x1b[?62;22c", sink.bytes.items);
    ghostty_terminal_producer_set_reply_callback(p, null, null);
    sink.bytes.clearRetainingCapacity();
    try std.testing.expectEqual(Result.ok, p.feed("\x1b[6n"));
    try std.testing.expectEqual(@as(usize, 0), sink.bytes.items.len);
}

test "terminal producer clones primary history for independent reflow" {
    const testing = std.testing;
    const source = try Producer.init(testing.allocator, .{ .columns = 8, .rows = 3, .max_scrollback = 1024 * 1024 });
    defer source.deinit();
    try testing.expectEqual(Result.ok, source.feed("first\r\n\x1b[31mABCDEFGHIJKL\x1b[0m\r\nsecond\r\nthird\r\nfourth"));
    const original = &source.terminal.terminal;
    var palette = original.colors.palette.current;
    palette[1] = .{ .r = 12, .g = 13, .b = 14 };
    try original.colors.palette.changeDefault(testing.allocator, palette);
    original.colors.palette.set(2, .{ .r = 91, .g = 92, .b = 93 });
    original.scrollViewport(.{ .row = 1 });
    var copy: ?*Producer = null;
    try testing.expectEqual(Result.ok, ghostty_terminal_producer_clone_history(source.terminal, &copy));
    defer copy.?.deinit();
    const clone = &copy.?.terminal.terminal;
    try testing.expectEqual(original.colors.palette.current, clone.colors.palette.current);
    try testing.expect(original.colors.palette.original != clone.colors.palette.original);
    try testing.expectEqual(1, clone.screens.active.pages.scrollbar().offset);
    try testing.expectEqual(Result.ok, copy.?.resize(16, 3, 8, 16));
    const row = clone.screens.active.pages.getTopLeft(.viewport);
    try testing.expectEqual(@as(u21, 'A'), row.cells(.all)[0].codepoint());
    try testing.expectEqual(@as(u21, 'L'), row.cells(.all)[11].codepoint());
    try testing.expect(row.cells(.all)[11].style_id != 0);
    try testing.expectEqual(@as(u21, 's'), row.down(1).?.cells(.all)[0].codepoint());
    try testing.expectEqual(Result.ok, copy.?.resize(8, 3, 8, 16));
    try testing.expect(clone.screens.active.pages.getTopLeft(.viewport).rowAndCell().row.wrap);
    try testing.expectEqual(8, original.cols);
    try testing.expectEqual(1, original.screens.active.pages.scrollbar().offset);
    try testing.expectEqual(Result.ok, source.feed("\x1b[?1049hprivate"));
    var hidden: ?*Producer = null;
    try testing.expectEqual(Result.invalid_input, ghostty_terminal_producer_clone_history(source.terminal, &hidden));
    try testing.expect(hidden == null);
}

test "terminal producer maps an offline viewport after trimming and rewrap" {
    const testing = std.testing;
    const a = try Producer.init(testing.allocator, .{ .columns = 8, .rows = 3, .max_scrollback = 1024 * 1024 });
    defer a.deinit();
    const b = try Producer.init(testing.allocator, .{ .columns = 6, .rows = 3, .max_scrollback = 1024 * 1024 });
    defer b.deinit();
    try testing.expectEqual(Result.ok, a.feed("drop1\r\ndrop2\r\nabcdefghijk\r\nsame\r\nnext\r\nmore\r\nend"));
    try testing.expectEqual(Result.ok, b.feed("abcdefghijk\r\nsame\r\nnext\r\nmore\r\nend\r\nnew"));
    var row: u64 = 0;
    try testing.expect(!ghostty_terminal_find_history_row(a.terminal, b.terminal, &row));
    a.terminal.terminal.scrollViewport(.{ .row = 3 });
    try testing.expect(ghostty_terminal_find_history_row(a.terminal, b.terminal, &row));
    try testing.expectEqual(1, row);
    a.terminal.terminal.scrollViewport(.{ .row = 4 });
    try testing.expect(ghostty_terminal_find_history_row(a.terminal, b.terminal, &row));
    try testing.expectEqual(2, row);
    a.terminal.terminal.scrollViewport(.top);
    try testing.expect(!ghostty_terminal_find_history_row(a.terminal, b.terminal, &row));
    try testing.expectEqual(4, b.terminal.terminal.screens.active.pages.scrollbar().offset);
    try testing.expectEqual(Result.ok, b.feed("\x1b[?1049h"));
    try testing.expect(!ghostty_terminal_find_history_row(a.terminal, b.terminal, &row));
}

test "terminal producer offline round trip preserves active rows" {
    const testing = std.testing;
    const source = try Producer.init(testing.allocator, .{ .columns = 83, .rows = 44, .max_scrollback = 1024 * 1024 });
    defer source.deinit();
    for (0..179) |_| try testing.expectEqual(Result.ok, source.feed("colored\r\n"));
    try testing.expectEqual(Result.ok, source.feed("last"));
    source.terminal.terminal.scrollViewport(.{ .row = 8 });
    var copy: ?*Producer = null;
    try testing.expectEqual(Result.ok, ghostty_terminal_producer_clone_history(source.terminal, &copy));
    defer copy.?.deinit();
    try testing.expectEqual(Result.ok, copy.?.resize(120, 32, 8, 16));
    try testing.expectEqual(Result.ok, copy.?.resize(83, 44, 8, 16));
    const scroll = copy.?.terminal.terminal.screens.active.pages.scrollbar();
    try testing.expectEqual(180, scroll.total);
    try testing.expectEqual(8, scroll.offset);
}
