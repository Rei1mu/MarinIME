const std = @import("std");

fn b(items: []u32) u32 {
    var s: u32 = 0;
    for (items, 0...) |x, i| {
        s += x + i;
    }
    return s;
}

pub fn main() !void {
    var items = [_]u32{10, 20, 30};
    std.debug.print("B = {d}\n", .{b(&items)});
    std.debug.print("OK\n", .{});
}
