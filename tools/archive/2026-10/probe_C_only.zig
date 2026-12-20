const std = @import("std");

// Variant C, body fixed to cast the usize index.
fn c(items: []u32) u32 {
    var s: u32 = 0;
    for (items, 0..) |x, i| {
        const idx: u32 = @intCast(i);
        s += x + idx;
    }
    return s;
}

pub fn main() !void {
    var items = [_]u32{10, 20, 30};
    std.debug.print("C = {d}\n", .{c(&items)});
    std.debug.print("OK\n", .{});
}
