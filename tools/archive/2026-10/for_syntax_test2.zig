// zig 0.17 for-loop multi-operand / multi-capture syntax probe (batch 2)
const std = @import("std");

fn v2(items: []const i32) i32 {
    var s: i32 = 0;
    for (items) |x, i: usize| s += x + i;
    return s;
}

fn v3(items: []const i32) i32 {
    var s: i32 = 0;
    for (items) |x|, i: usize| s += x + i;
    return s;
}

fn v4(items: []const i32) i32 {
    var s: i32 = 0;
    for (items, 0...) |x|, i: usize| s += x + i;
    return s;
}

fn v5(items: []const i32) i32 {
    var s: i32 = 0;
    for (items, 0...) |x, i| s += x + i;
    return s;
}

pub fn main() !void {
    const items = [4]i32{1, 2, 3, 4};
    std.debug.print("v2={d}\n", .{v2(&items)});
    std.debug.print("v3={d}\n", .{v3(&items)});
    std.debug.print("v4={d}\n", .{v4(&items)});
    std.debug.print("v5={d}\n", .{v5(&items)});
}
