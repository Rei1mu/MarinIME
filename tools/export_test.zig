//! Minimal experiment: does @export with an explicit name produce an
//! UNDECORATED export name on x86 (where `pub export fn` + callconv(.winapi)
//! yields stdcall-decorated `Name@N`)?

const std = @import("std");

// Case A: classic pub export, winapi -> expect Name@N on x86.
pub export fn classicExport() callconv(.winapi) void {}

// Case B: @export with explicit name -> export table candidate.
const b = struct {
    fn theFn() callconv(.winapi) void {}
};
comptime {
    @export(&b.theFn, .{ .name = "ChosenName", .linkage = .strong });
}

// Case C: same but the function is plain cdecl.
const c = struct {
    fn theFn() callconv(.c) void {}
};
comptime {
    @export(&c.theFn, .{ .name = "ChosenNameC", .linkage = .strong });
}
