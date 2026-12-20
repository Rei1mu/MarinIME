//! What does each "system directory" API return from each bitness?
//! The icon path depends on it: InputMethod\Shared\ResourceDll.dll exists only
//! in the real System32, and a wrong answer silently strips IconFile from the
//! profile (which the Settings keyboard list needs to render the entry).

const std = @import("std");

extern "kernel32" fn GetSystemDirectoryA(buf: [*]u8, size: u32) callconv(.winapi) u32;
extern "kernel32" fn GetSystemWow64DirectoryW(buf: [*]u16, size: u32) callconv(.winapi) u32;
extern "kernel32" fn GetSystemDirectoryW(buf: [*]u16, size: u32) callconv(.winapi) u32;
extern "kernel32" fn GetWindowsDirectoryW(buf: [*]u16, size: u32) callconv(.winapi) u32;

pub fn main() void {
    var abuf: [320]u8 = undefined;
    const an = GetSystemDirectoryA(&abuf, abuf.len);
    std.debug.print("GetSystemDirectoryA     -> {s} (n={d})\n", .{ abuf[0..an], an });

    var wbuf: [320]u16 = undefined;
    const wn = GetSystemWow64DirectoryW(&wbuf, wbuf.len);
    std.debug.print("GetSystemWow64DirectoryW -> n={d}\n", .{wn});
    if (wn > 0 and wn < wbuf.len) {
        var u8buf: [320]u8 = undefined;
        var n8: usize = 0; while (n8 < wn) : (n8 += 1) u8buf[n8] = @intCast(wbuf[n8]);
        std.debug.print("    = {s}\n", .{u8buf[0..n8]});
    }

    var sbuf: [320]u16 = undefined;
    const sn = GetSystemDirectoryW(&sbuf, sbuf.len);
    if (sn > 0 and sn < sbuf.len) {
        var u8buf: [320]u8 = undefined;
        var n8: usize = 0; while (n8 < sn) : (n8 += 1) u8buf[n8] = @intCast(sbuf[n8]);
        std.debug.print("GetSystemDirectoryW      = {s}\n", .{u8buf[0..n8]});
    }

    var kbuf: [320]u16 = undefined;
    const kn = GetWindowsDirectoryW(&kbuf, kbuf.len);
    if (kn > 0 and kn < kbuf.len) {
        var u8buf: [320]u8 = undefined;
        var n8: usize = 0; while (n8 < kn) : (n8 += 1) u8buf[n8] = @intCast(kbuf[n8]);
        std.debug.print("GetWindowsDirectoryW     = {s}\n", .{u8buf[0..n8]});
    }
}
