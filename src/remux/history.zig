//! Match the top of an offline viewport against a new tmux capture. A row
//! index alone changes when tmux trims history or the client changes width.
const std = @import("std");
const PageList = @import("../terminal/PageList.zig");
const Pin = PageList.Pin;

// An extra spacer before a double-width character does not occupy a column
// in the unwrapped line. Its trailing cell, on the other hand, does.
fn width(pin: Pin) usize {
    const cells = pin.cells(.all);
    return cells.len - @as(usize, @intFromBool(cells[cells.len - 1].wide == .spacer_head));
}

const Line = struct {
    key: u64,
    next: ?Pin,
    row: usize,
};

// Compare text including grapheme extensions, independent of attributes
// assigned by a new capture. No history text leaves the terminal lock.
fn line(first: Pin, column: usize) Line {
    var hash = std.hash.Wyhash.init(0);
    var pin = first;
    var row: usize = 0;
    var offset: usize = 0;
    var blanks: usize = 0;
    while (true) {
        for (pin.cells(.all)) |*cell| {
            if (cell.wide == .spacer_head or cell.wide == .spacer_tail) continue;
            if (!cell.hasText() or cell.codepoint() == ' ') {
                blanks += 1;
                continue;
            }
            const cp: u32 = cell.codepoint();
            hash.update(std.mem.asBytes(&blanks));
            hash.update(std.mem.asBytes(&cp));
            blanks = 0;
            if (cell.hasGrapheme()) {
                if (pin.grapheme(cell)) |extra| {
                    for (extra) |c| {
                        const ext: u32 = c;
                        hash.update(std.mem.asBytes(&ext));
                    }
                }
            }
        }
        if (!pin.rowAndCell().row.wrap) break;
        const next = pin.down(1) orelse break;
        offset += width(pin);
        if (offset <= column) row += 1;
        pin = next;
    }
    return .{ .key = hash.final(), .next = pin.down(1), .row = row };
}

fn following(pin: ?Pin) ?u64 {
    return line(pin orelse return null, 0).key;
}

pub fn findRow(from: *PageList, to: *PageList) ?usize {
    const old = from.scrollbar();
    if (old.offset + old.len >= old.total) return null;
    var first = from.getTopLeft(.viewport);
    var column: usize = first.x;
    first.x = 0;
    while (first.rowAndCell().row.wrap_continuation) {
        first = first.up(1) orelse break;
        column += width(first);
    }
    const target = line(first, column);
    const context = following(target.next);
    // With unchanged history, appended output leaves the same row in place.
    if (from.cols == to.cols and old.offset >= target.row) {
        if (to.pin(.{ .screen = .{ .y = @intCast(old.offset - target.row) } })) |p| {
            const candidate = line(p, column);
            if (!p.rowAndCell().row.wrap_continuation and candidate.key == target.key and
                following(candidate.next) == context) return old.offset;
        }
    }

    // Prefer a matching neighbor, then the nearest occurrence. Walk each
    // logical line once without repeatedly scrolling the live renderer.
    var best: ?usize = null;
    var matched_context = false;
    var it = to.rowIterator(.right_down, .{ .screen = .{} }, null);
    var index: usize = 0;
    while (it.next()) |p| : (index += 1) {
        if (p.rowAndCell().row.wrap_continuation) continue;
        const candidate = line(p, column);
        if (candidate.key != target.key) continue;
        const matches = following(candidate.next) == context;
        const row = index + candidate.row;
        if (best) |previous| {
            if (matched_context and !matches) continue;
            if (matches == matched_context and
                @abs(@as(i128, row) - old.offset) >=
                    @abs(@as(i128, previous) - old.offset)) continue;
        }
        best = row;
        matched_context = matches;
        if (matches and row == old.offset) break;
    }
    return best;
}
