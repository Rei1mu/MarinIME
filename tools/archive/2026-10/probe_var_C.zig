const std = @import("std");

fn c(items: []u32) u32 {
    var s: u32 = 0;
    for (items, 0..) |x, i| {
        s += x + i;
    }
    return s;
}

pub fn main() !void {
    var items = [_]u32{10, 20, 30};
    std.debug.print("C = {d}\n", .{c(&items)});
    std.debug.print("OK\n", .{});
}
