const std = @import("std");

// Variant A: original v5 — multi-operand, infinite range, no braces on body
fn a(items: []u32) u32 {
    var s: u32 = 0;
    for (items, 0...) |x, i| s += x + i;
    return s;
}

// Variant B: multi-operand, infinite range, braces on body
fn b(items: []u32) u32 {
    var s: u32 = 0;
    for (items, 0...) |x, i| {
        s += x + i;
    }
    return s;
}

// Variant C: multi-operand, bounded range, braces on body
fn c(items: []u32) u32 {
    var s: u32 = 0;
    for (items, 0..) |x, i| {
        s += x + i;
    }
    return s;
}

// Variant D: single operand, second loop var taken as index
fn d(items: []u32) u32 {
    var s: u32 = 0;
    for (items) |x, i| {
        s += x + i;
    }
    return s;
}

// Variant E: comptime infinite range first, operand second, braces on body
fn e(items: []u32) u32 {
    var s: u32 = 0;
    for (comptime 0..., items) |i, x| {
        s += x + i;
    }
    return s;
}

pub fn main() void {
    const items = [_]u32{1, 2, 3};
    std.debug.print("A={d} B={d} C={d} D={d} E={d}\n", .{ a(items), b(items), c(items), d(items), e(items) });
}
