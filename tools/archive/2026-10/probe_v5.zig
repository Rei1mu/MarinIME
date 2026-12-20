const std = @import("std");

fn v5(items: []const i32) i32 {
    var s: i32 = 0;
    for (items, 0...) |x, i| s += x + i;
    return s;
}

pub fn main() !void {
    const items = [4]i32{1, 2, 3, 4};
    std.debug.print("v5={d}\n", .{v5(&items)});
}
