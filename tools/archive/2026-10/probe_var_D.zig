const std = @import("std");

fn d(items: []u32) u32 {
    var s: u32 = 0;
    for (items) |x, i| {
        s += x + i;
    }
    return s;
}

pub fn main() !void {
    var items = [_]u32{10, 20, 30};
    std.debug.print("D = {d}\n", .{d(&items)});
    std.debug.print("OK\n", .{});
}
