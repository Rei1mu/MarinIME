const std = @import("std");

// Minimal, self-contained COM probe built with the bundled 0.17 toolchain.
// No ctypes, no SDK headers: only named `extern`s, mirroring the project style.
// Goal: isolate whether CoCreateInstance returns E_NOINTERFACE at the REAL COM
// layer (a DLL/registry problem) or only inside my Python probe (a marshalling
// bug). It also calls DllGetClassObject directly on the same DLL for contrast.

const HRESULT = i32;
const LPVOID = ?*anyopaque;
const HMODULE = ?*anyopaque;

const CLSID = extern struct {
    Data1: u32,
    Data2: u16,
    Data3: u16,
    Data4: [8]u8,
};
const IID = CLSID;

// IClassFactory vtable layout (IUnknown first), each slot a function pointer.
const IClassFactoryVtbl = extern struct {
    QueryInterface: ?*anyopaque,
    AddRef: ?*anyopaque,
    Release: ?*anyopaque,
    CreateInstance: ?*anyopaque,
    CreateInstanceEx: ?*anyopaque,
};

extern fn CoInitializeEx(pvReserved: LPVOID, dwCoInit: u32) callconv(.winapi) HRESULT;
extern fn CoUninitialize() callconv(.winapi) void;
extern fn CoCreateInstance(rclsid: *const CLSID, punkOuter: LPVOID, dwClsContext: u32, riid: *const IID, ppv: *LPVOID) callconv(.winapi) HRESULT;
extern fn LoadLibraryA(lpFileName: [*:0]const u8) callconv(.winapi) HMODULE;
extern fn GetProcAddress(hModule: HMODULE, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;

const DllGetClassObjectFn = fn (*const CLSID, *const IID, *LPVOID) callconv(.winapi) HRESULT;

fn fmt_hr(hr: HRESULT) []const u8 {
    var buf: [16]u8 = undefined;
    return std.fmt.bufPrint(&buf, "0x{X:0>8}", .{@as(u32, @intCast(hr))}) catch return "?";
}

pub fn main() !void {
    const out = std.fs.File.stdout();
    var w = out.writer();

    // {7A1B4C9E-2D3F-4E5A-9B6C-1D2E3F4A5B6C}
    var clsid = CLSID{ .Data1 = 0x7A1B4C9E, .Data2 = 0x2D3F, .Data3 = 0x4E5A, .Data4 = .{ 0x9B, 0x6C, 0x1D, 0x2E, 0x3F, 0x4A, 0x5B, 0x6C } };
    // IID_IClassFactory {00000001-0000-0000-C000-000000000046}
    var riid_icf = IID{ .Data1 = 0x00000001, .Data2 = 0x0000, .Data3 = 0x0000, .Data4 = .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 } };

    try w.print("CoInitializeEx(MTA) -> {}\n", .{fmt_hr(CoInitializeEx(null, 0))});

    var ppv: LPVOID = null;
    const hr = CoCreateInstance(&clsid, null, 1, &riid_icf, &ppv); // CLSCTX_INPROC_SERVER=1
    try w.print("CoCreateInstance -> {}  ppv={s}\n", .{ fmt_hr(hr), if (ppv) "nonnull" else "NULL" });

    if (hr == 0 and ppv) |p| {
        // Interface pointer's first qword is the vtable pointer.
        const vt = @as(*const IClassFactoryVtbl, @alignCast(p)).*;
        const release = @as(*const fn (?*anyopaque) callconv(.winapi) i32, @ptrFromInt(@intFromPtr(vt.Release)));
        try w.print("IClassFactory.Release -> {}\n", .{release(p)});
    }

    // Contrast: call DllGetClassObject DIRECTLY on the same DLL (bypassing COM).
    const dll_path = "D:\\dev\\MarinIME\\zig-out\\bin\\marin_tsf.dll\x00";
    const hmod = LoadLibraryA(dll_path.ptr);
    if (hmod) |hm| {
        if (GetProcAddress(hm, "DllGetClassObject\x00")) |proc| {
            const dgo = @as(*const DllGetClassObjectFn, @ptrFromInt(@intFromPtr(proc)));
            var ppv2: LPVOID = null;
            const hr2 = dgo(&clsid, &riid_icf, &ppv2);
            try w.print("Direct DllGetClassObject -> {}  ppv={s}\n", .{ fmt_hr(hr2), if (ppv2) "nonnull" else "NULL" });
        } else {
            try w.print("Direct DllGetClassObject: export NOT FOUND\n", .{});
        }
    } else {
        try w.print("LoadLibraryA: FAILED to load DLL\n", .{});
    }

    CoUninitialize();
}
