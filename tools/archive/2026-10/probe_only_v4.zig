fn v4(items: []const u32) u32 {
    var s: u32 = 0;
    for (items, 0...) |x|, i: usize| s += x + i;
    return s;
}

const std = @import("std");
pub fn main() !void {
    const items = [_]u32{ 1, 2, 3 };
    std.debug.print("v4={}\n", .{v4(&items)});
}
