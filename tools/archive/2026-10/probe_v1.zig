const std = @import("std");

fn v1(items: []const i32) i32 {
    var s: i32 = 0;
    for (items, 0...) |x, i: usize| s += x + i;
    return s;
}

pub fn main() !void {
    const items = [4]i32{1, 2, 3, 4};
    std.debug.print("v1={d}\n", .{v1(&items)});
}
