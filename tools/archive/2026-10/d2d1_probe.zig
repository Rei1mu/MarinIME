//! Minimal D2D1 factory probe: isolates whether D2D1CreateFactory itself
//! crashes in this environment, independent of the project's win32.zig bindings.
const std = @import("std");

const HRESULT = i32;
const LPVOID = ?*anyopaque;

const IID = extern struct {
    Data1: u32,
    Data2: u16,
    Data3: u16,
    Data4: [8]u8,
};

extern fn CoInitializeEx(pvReserved: LPVOID, dwCoInit: u32) callconv(.winapi) HRESULT;
extern fn CoUninitialize() callconv(.winapi) void;
extern fn D2D1CreateFactory(factoryType: u32, riid: *const IID, factory: *LPVOID) callconv(.winapi) HRESULT;

fn fmt_hr(hr: HRESULT) []const u8 {
    var buf: [16]u8 = undefined;
    return std.fmt.bufPrint(&buf, "0x{X:0>8}", .{@as(u32, @intCast(hr))}) catch return "?";
}

pub fn main() !void {
    std.debug.print("CoInitializeEx(APT) -> {s}\n", .{fmt_hr(CoInitializeEx(null, 0x2))});

    // IID_ID2D1Factory {06B34EE3-D8A2-4387-A073-A9C4C02873AB}
    var riid = IID{ .Data1 = 0x06B3_4EE3, .Data2 = 0xD8A2, .Data3 = 0x4387, .Data4 = .{ 0xA0, 0x73, 0xA9, 0xC4, 0xC0, 0x28, 0x73, 0xAB } };
    var ppv: LPVOID = null;
    std.debug.print("calling D2D1CreateFactory(SINGLE_THREADED)...\n", .{});
    const hr = D2D1CreateFactory(0, &riid, &ppv);
    std.debug.print("D2D1CreateFactory -> {s}  ppv={s}\n", .{ fmt_hr(hr), if (ppv != null) "nonnull" else "NULL" });

    CoUninitialize();
}
