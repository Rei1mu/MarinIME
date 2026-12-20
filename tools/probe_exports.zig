//! x86 probe: does a 32-bit process find the COM entry points in the x86
//! adapter? Zig's `export fn` on x86 emits stdcall-decorated export names
//! (`DllGetClassObject@12`), and COM/regsvr32 ask for the undecorated name.
//! GetProcAddress is documented to tolerate the @n suffix (rundll32 relies on
//! it), but this path decides whether a 32-bit host can ever create the TIP,
//! so it gets measured, not assumed.
//!
//! Build:  zig build-exe -target x86-native -O Debug tools/probe_exports.zig -lkernel32
//! (from the repo root, with ZIG_GLOBAL_CACHE_DIR pointing into the repo)

const std = @import("std");

// Inlined on purpose: a file under tools/ may not import ../src (module
// boundary). Only these three, undecorated, as COM asks for them.
extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn FreeLibrary(module: *anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

fn w(s: []const u8) [*:0]const u16 {
    const buf = std.heap.page_allocator.alloc(u16, s.len + 1) catch unreachable;
    const n = std.unicode.utf8ToUtf16Le(buf[0..s.len], s) catch unreachable;
    buf[n] = 0;
    return @ptrCast(buf);
}

pub fn main() void {
    const lib = LoadLibraryW(w("C:\\Program Files\\MarinIME\\marin_tsf_x86.dll")) orelse {
        std.debug.print("probe: LoadLibrary failed err={d}\n", .{GetLastError()});
        return;
    };
    defer _ = FreeLibrary(lib);
    std.debug.print("probe: LoadLibrary ok (installed copy)\n", .{});

    const names = [_][]const u8{ "DllGetClassObject", "DllCanUnloadNow", "DllRegisterServer" };
    for (names) |n| {
        var buf: [64]u8 = undefined;
        @memcpy(buf[0..n.len], n);
        buf[n.len] = 0;
        const z: [*:0]const u8 = @ptrCast(&buf);
        if (GetProcAddress(lib, z)) |fp| {
            std.debug.print("probe: GetProcAddress(\"{s}\") -> 0x{x}\n", .{ n, @intFromPtr(fp) });
        } else {
            std.debug.print("probe: GetProcAddress(\"{s}\") -> NULL err={d}\n", .{ n, GetLastError() });
        }
    }
}
