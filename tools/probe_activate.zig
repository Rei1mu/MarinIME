//! Probe the real COM activation path: CoCreateInstance(CLSID_MarinTextService).
//!
//! The log criterion (DllGetClassObject called) never fires in any host, so
//! this distinguishes three worlds that all look like "switching does
//! nothing" from the user's side:
//!   * 0x80040154 REGDB_E_CLASSNOTREG - the class is not resolvable in this
//!     bitness' registry view (a registration problem).
//!   * 0x80004005 / E_NOINTERFACE     - the DLL loaded but the factory failed
//!     (a code problem; DllGetClassObject will have logged).
//!   * S_OK                            - the object was created; the problem is
//!     then in CTF's profile activation, not in our DLL.
//!
//! Build (both bitnesses, same source):
//!   zig build-exe -O Debug --name probe_activate64 tools/probe_activate.zig -lole32 -lkernel32
//!   zig build-exe -target x86-native -O Debug --name probe_activate32 tools/probe_activate.zig -lole32 -lkernel32

const std = @import("std");

extern "ole32" fn CoInitializeEx(pvReserved: ?*const anyopaque, dwCoInit: u32) callconv(.winapi) u32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(rclsid: *const Guid, outer: ?*anyopaque, ctx: u32, riid: *const Guid, ppv: *?*anyopaque) callconv(.winapi) u32;
extern "ole32" fn CoTaskMemFree(pv: ?*anyopaque) callconv(.winapi) void;

const COINIT_APARTMENTTHREADED: u32 = 0x2;
const CLSCTX_INPROC_SERVER: u32 = 0x1;
const S_OK: u32 = 0;

const Guid = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,

    fn make(d1: u32, d2: u16, d3: u16, b: [8]u8) Guid {
        return .{ .data1 = d1, .data2 = d2, .data3 = d3, .data4 = b };
    }
};

const CLSID_MarinTextService = Guid.make(0x7A1B4C9E, 0x2D3F, 0x4E5A, .{ 0x9B, 0x6C, 0x1D, 0x2E, 0x3F, 0x4A, 0x5B, 0x6C });
const IID_IUnknown = Guid.make(0x00000000, 0x0000, 0x0000, .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 });

const IUnknownVtbl = extern struct {
    QueryInterface: *const fn (self: *anyopaque, riid: *const Guid, ppv: *?*anyopaque) callconv(.winapi) u32,
    AddRef: *const fn (self: *anyopaque) callconv(.winapi) u32,
    Release: *const fn (self: *anyopaque) callconv(.winapi) u32,
};

fn name(hr: u32) []const u8 {
    return switch (hr) {
        0 => "S_OK",
        0x80004005 => "E_FAIL",
        0x80070057 => "E_INVALIDARG",
        0x80040111 => "CLASS_E_CLASSNOTAVAILABLE",
        0x80040154 => "REGDB_E_CLASSNOTREG",
        0x8007007E => "ERROR_MOD_NOT_FOUND",
        0x80004002 => "E_NOINTERFACE",
        0x8007000E => "E_OUTOFMEMORY",
        else => "other",
    };
}

pub fn main() void {
    const hr_init = CoInitializeEx(null, COINIT_APARTMENTTHREADED);
    defer if (hr_init == S_OK) CoUninitialize();
    std.debug.print("probe: CoInitializeEx hr=0x{x}\n", .{hr_init});

    var obj: ?*anyopaque = null;
    const hr = CoCreateInstance(&CLSID_MarinTextService, null, CLSCTX_INPROC_SERVER, &IID_IUnknown, &obj);
    std.debug.print("probe: CoCreateInstance(CLSID_MarinTextService) hr=0x{x} ({s})\n", .{ hr, name(hr) });

    if (hr == S_OK and obj != null) {
        const unk: *const IUnknownVtbl = @ptrCast(@alignCast(obj.?));
        const refs = unk.*.AddRef(obj.?);
        std.debug.print("probe: AddRef -> {d}\n", .{refs});
        const rel = unk.*.Release(obj.?);
        std.debug.print("probe: Release -> {d}\n", .{rel});
        std.debug.print("probe: ACTIVATION OK - the DLL and its factory work in this process\n", .{});
    } else {
        std.debug.print("probe: ACTIVATION FAILED - check the log for DllGetClassObject lines\n", .{});
    }
}
