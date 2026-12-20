//! Manual activation probe: load the installed x64 DLL explicitly and call
//! DllGetClassObject by hand, bypassing COM's class resolution. This splits the
//! mystery "CoCreateInstance returns S_OK but our log never gains a line":
//!   * this logs + returns a sane factory  -> COM was loading some OTHER file
//!     (registry resolution problem);
//!   * this stays silent too               -> log.write is broken in this
//!     process (path/env), independent of who loads the DLL.
//! Also prints the process' LOCALAPPDATA so the log-directory guess is
//! verifiable rather than assumed.

const std = @import("std");

extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buf: [*]u16, size: u32) callconv(.winapi) u32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn WriteFile(file: *anyopaque, buf: [*]const u8, toWrite: u32, written: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(h: *anyopaque) callconv(.winapi) i32;

const GENERIC_READ: u32 = 0x80000000;
const GENERIC_WRITE: u32 = 0x40000000;
const FILE_SHARE_READ: u32 = 1;
const FILE_SHARE_WRITE: u32 = 2;
const OPEN_EXISTING: u32 = 3;
const OPEN_ALWAYS: u32 = 4;
const FILE_APPEND_DATA: u32 = 4;

const Guid = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,
};

const CLSID_MarinTextService = Guid{ .data1 = 0x7A1B4C9E, .data2 = 0x2D3F, .data3 = 0x4E5A, .data4 = .{ 0x9B, 0x6C, 0x1D, 0x2E, 0x3F, 0x4A, 0x5B, 0x6C } };
const IID_IClassFactory = Guid{ .data1 = 0x00000001, .data2 = 0x0000, .data3 = 0x0000, .data4 = .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 } };

const DllGetClassObjectFn = *const fn (rclsid: *const Guid, riid: *const Guid, ppv: *?*anyopaque) callconv(.winapi) u32;

const IClassFactoryVtbl = extern struct {
    QueryInterface: *const fn (self: *anyopaque, riid: *const Guid, ppv: *?*anyopaque) callconv(.winapi) u32,
    AddRef: *const fn (self: *anyopaque) callconv(.winapi) u32,
    Release: *const fn (self: *anyopaque) callconv(.winapi) u32,
    CreateInstance: *const fn (self: *anyopaque, outer: ?*anyopaque, riid: *const Guid, ppv: *?*anyopaque) callconv(.winapi) u32,
};

fn w(s: []const u8) [*:0]const u16 {
    const buf = std.heap.page_allocator.alloc(u16, s.len + 1) catch unreachable;
    const n = std.unicode.utf8ToUtf16Le(buf[0..s.len], s) catch unreachable;
    buf[n] = 0;
    return @ptrCast(buf);
}

fn asciiFromWide(buf: []u8, wide: []const u16) []const u8 {
    var n: usize = 0;
    while (n < wide.len and wide[n] != 0) : (n += 1) buf[n] = @intCast(wide[n]);
    return buf[0..n];
}

pub fn main() void {
    // 0. Replicate log.zig's enablement chain, step by step.
    var envbuf: [1024]u16 = undefined;
    const en = GetEnvironmentVariableW(w("LOCALAPPDATA"), &envbuf, envbuf.len);
    var a: [1024]u8 = undefined;
    const env_ascii = if (en > 0 and en < envbuf.len) asciiFromWide(&a, envbuf[0..]) else "<unset>";
    std.debug.print("probe: LOCALAPPDATA = {s} (n={d})\n", .{ env_ascii, en });

    // The DLL under test: argv[1] if given, else the installed x64 one. Used
    // to compare a suspect build against the previous one (the install keeps
    // `marin_tsf.dll.old-<timestamp>` next to the live copy).
    // The DLL under test: $MARIN_TEST_DLL if set, else the installed x64 one.
    // Used to compare a suspect build against the previous one (the install
    // keeps `marin_tsf.dll.old-<timestamp>` next to the live copy).
    var path_buf: [1024]u8 = undefined;
    var wbuf: [1024]u16 = undefined;
    const nw = GetEnvironmentVariableW(w("MARIN_TEST_DLL"), &wbuf, wbuf.len);
    const dll_path: []const u8 = if (nw > 0 and nw < wbuf.len) blk: {
        const s = asciiFromWide(&path_buf, wbuf[0..]);
        std.debug.print("probe: DLL under test = {s}\n", .{s});
        break :blk s;
    } else "C:\\Program Files\\MarinIME\\marin_tsf.dll";

    const markers = [_][]const u8{
        "C:\\Program Files\\MarinIME\\marin_debug.on",
        "C:\\Users\\user\\AppData\\Local\\MarinIME\\marin_debug.on",
    };
    for (markers) |m| {
        const h = CreateFileW(w(m), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, 0, null);
        if (h == null or @intFromPtr(h) == @as(usize, std.math.maxInt(usize))) {
            std.debug.print("probe: marker MISSING: {s} err={d}\n", .{ m, GetLastError() });
        } else {
            _ = CloseHandle(h.?);
            std.debug.print("probe: marker present: {s}\n", .{m});
        }
    }

    // 0b. Which way of opening the log file fails? PowerShell and python can
    // append, so the file is writable - this finds what differs.
    {
        const logp = w("C:\\Users\\user\\AppData\\Local\\MarinIME\\marin_debug.log");
        const modes = [_]struct { name: []const u8, access: u32, disp: u32 }{
            .{ .name = "GENERIC_READ  + OPEN_EXISTING", .access = GENERIC_READ, .disp = OPEN_EXISTING },
            .{ .name = "GENERIC_WRITE + OPEN_ALWAYS  ", .access = GENERIC_WRITE, .disp = OPEN_ALWAYS },
            .{ .name = "APPEND_DATA   + OPEN_EXISTING", .access = FILE_APPEND_DATA, .disp = OPEN_EXISTING },
            .{ .name = "APPEND_DATA   + OPEN_ALWAYS  ", .access = FILE_APPEND_DATA, .disp = OPEN_ALWAYS },
            .{ .name = "GEN_WRITE|APP + OPEN_ALWAYS  ", .access = GENERIC_WRITE | FILE_APPEND_DATA, .disp = OPEN_ALWAYS },
        };
        for (modes) |m| {
            const h = CreateFileW(logp, m.access, FILE_SHARE_READ | FILE_SHARE_WRITE, null, m.disp, 0, null);
            if (h == null or @intFromPtr(h) == @as(usize, std.math.maxInt(usize))) {
                std.debug.print("probe: open FAILED  ({s}) err={d}\n", .{ m.name, GetLastError() });
            } else {
                std.debug.print("probe: open OK      ({s})\n", .{m.name});
                if (m.access != GENERIC_READ) {
                    const line = "[probe] append test\r\n";
                    var written: u32 = 0;
                    const ok = WriteFile(h.?, line, line.len, &written, null);
                    std.debug.print("probe:   WriteFile ok={d} written={d}\n", .{ ok, written });
                }
                _ = CloseHandle(h.?);
            }
        }
    }

    // 1. Load the DLL under test by absolute path.
    const lib = LoadLibraryW(w(dll_path)) orelse {
        std.debug.print("probe: LoadLibrary FAILED err={d}\n", .{GetLastError()});
        return;
    };
    std.debug.print("probe: LoadLibrary ok\n", .{});

    // 3. Resolve and call DllGetClassObject manually.
    const proc = GetProcAddress(lib, "DllGetClassObject") orelse {
        std.debug.print("probe: GetProcAddress(DllGetClassObject) FAILED err={d}\n", .{GetLastError()});
        return;
    };
    const getClassObject: DllGetClassObjectFn = @ptrCast(@alignCast(proc));

    var factory: ?*anyopaque = null;
    const hr = getClassObject(&CLSID_MarinTextService, &IID_IClassFactory, &factory);
    std.debug.print("probe: DllGetClassObject hr=0x{x} factory=0x{x}\n", .{ hr, @intFromPtr(factory) });

    if (hr != 0 or factory == null) {
        std.debug.print("probe: no factory - check the log for 'DllGetClassObject called'\n", .{});
        return;
    }

    const cf: *const IClassFactoryVtbl = @ptrCast(@alignCast(factory.?));
    const refs = cf.*.AddRef(factory.?);
    std.debug.print("probe: factory AddRef -> {d}\n", .{refs});
    const rel = cf.*.Release(factory.?);
    std.debug.print("probe: factory Release -> {d}\n", .{rel});

    // 4. Create the TIP object and QI it for IUnknown, like COM would.
    var obj: ?*anyopaque = null;
    const IID_IUnknown = Guid{ .data1 = 0, .data2 = 0, .data3 = 0, .data4 = .{ 0xC0, 0, 0, 0, 0, 0, 0, 0x46 } };
    const hr2 = cf.*.CreateInstance(factory.?, null, &IID_IUnknown, &obj);
    std.debug.print("probe: CreateInstance(IUnknown) hr=0x{x} obj=0x{x}\n", .{ hr2, @intFromPtr(obj) });
    if (hr2 == 0 and obj != null) {
        const unk: *const IClassFactoryVtbl = @ptrCast(@alignCast(obj.?)); // same IUnknown prefix
        const r = unk.*.AddRef(obj.?);
        std.debug.print("probe: object AddRef -> {d}\n", .{r});
        const r2 = unk.*.Release(obj.?);
        std.debug.print("probe: object Release -> {d}\n", .{r2});
        std.debug.print("probe: FULL MANUAL ACTIVATION OK\n", .{});
    }
}
