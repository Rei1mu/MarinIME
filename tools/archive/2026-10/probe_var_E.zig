const std = @import("std");

fn e(items: []u32) u32 {
    var s: u32 = 0;
    for (comptime 0..., items) |i, x| {
        s += x + i;
    }
    return s;
}

pub fn main() !void {
    var items = [_]u32{10, 20, 30};
    std.debug.print("E = {d}\n", .{e(&items)});
    std.debug.print("OK\n", .{});
}
