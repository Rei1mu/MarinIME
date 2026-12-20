//! Drive `+` 逐音节选字 through the installed adapter, with no host at all.
//!
//! Why: the syllable state machine lives in the DLL (`tsf.zig`), behind a real
//! TSF host. Every fresh host on this machine is a dead end — Windows Terminal
//! and Notepad are long-lived single processes (they keep the previous DLL),
//! and `conhost.exe` via ShellExecute opens an "Open With" dialog instead of a
//! console. So this does what `probe_mode_inproc.zig` does: create a real CTF
//! thread manager, CoCreateInstance the *installed* DLL, activate it and feed
//! ITfKeyEventSink directly.
//!
//! The commit edit is dropped with a null context, but the **learn** half of
//! the commit is not: it is a direct pipe call to the engine. So the proof is
//! the engine's own memory — after typing `jiaxin`, `+`, `1`, `1` here, the
//! user dictionary holds `jiaxin` → the two characters that were picked, and
//! `python tools/probe_readings.py jx` shows it leading.
//!
//! Build: zig build-exe -O Debug --name probe_syllable_inproc tools/probe_syllable_inproc.zig -lole32 -lkernel32
//! Run:   zig-out\bin\probe_syllable_inproc.exe

const std = @import("std");

extern "ole32" fn CoInitializeEx(pvReserved: ?*const anyopaque, dwCoInit: u32) callconv(.winapi) u32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(rclsid: *const Guid, outer: ?*anyopaque, ctx: u32, riid: *const Guid, ppv: *?*anyopaque) callconv(.winapi) u32;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

const COINIT_APARTMENTTHREADED: u32 = 0x2;
const CLSCTX_INPROC_SERVER: u32 = 0x1;
const S_OK: u32 = 0;

const Guid = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,
};

const CLSID_MarinTextService = Guid{ .data1 = 0x7A1B4C9E, .data2 = 0x2D3F, .data3 = 0x4E5A, .data4 = .{ 0x9B, 0x6C, 0x1D, 0x2E, 0x3F, 0x4A, 0x5B, 0x6C } };
const CLSID_TF_ThreadMgr = Guid{ .data1 = 0x529A9E6B, .data2 = 0x6587, .data3 = 0x4F23, .data4 = .{ 0xAB, 0x9E, 0x9C, 0x7D, 0x68, 0x3E, 0x3C, 0x50 } };
const IID_IUnknown = Guid{ .data1 = 0, .data2 = 0, .data3 = 0, .data4 = .{ 0xC0, 0, 0, 0, 0, 0, 0, 0x46 } };
const IID_ITfTextInputProcessor = Guid{ .data1 = 0xAA80E7F7, .data2 = 0x2021, .data3 = 0x11D2, .data4 = .{ 0x93, 0xE0, 0x00, 0x60, 0xB0, 0x67, 0xB8, 0x6E } };
const IID_ITfKeyEventSink = Guid{ .data1 = 0xAA80E7F5, .data2 = 0x2021, .data3 = 0x11D2, .data4 = .{ 0x93, 0xE0, 0x00, 0x60, 0xB0, 0x67, 0xB8, 0x6E } };

const IUnknownVtbl = extern struct {
    QueryInterface: *const fn (self: *anyopaque, riid: *const Guid, ppv: *?*anyopaque) callconv(.winapi) u32,
    AddRef: *const fn (self: *anyopaque) callconv(.winapi) u32,
    Release: *const fn (self: *anyopaque) callconv(.winapi) u32,
};

const TipVtbl = extern struct {
    base: IUnknownVtbl,
    Activate: *const fn (self: *anyopaque, ptim: *anyopaque, tid: u32) callconv(.winapi) u32,
    Deactivate: *const fn (self: *anyopaque) callconv(.winapi) u32,
};

const KeyEventSinkVtbl = extern struct {
    base: IUnknownVtbl,
    OnSetFocus: *const fn (self: *anyopaque, fg: i32) callconv(.winapi) u32,
    OnTestKeyDown: *const fn (self: *anyopaque, pic: ?*anyopaque, wparam: usize, lparam: isize, eaten: *i32) callconv(.winapi) u32,
    OnTestKeyUp: *const fn (self: *anyopaque, pic: ?*anyopaque, wparam: usize, lparam: isize, eaten: *i32) callconv(.winapi) u32,
    OnKeyDown: *const fn (self: *anyopaque, pic: ?*anyopaque, wparam: usize, lparam: isize, eaten: *i32) callconv(.winapi) u32,
    OnKeyUp: *const fn (self: *anyopaque, pic: ?*anyopaque, wparam: usize, lparam: isize, eaten: *i32) callconv(.winapi) u32,
    OnPreservedKey: *const fn (self: *anyopaque, pic: ?*anyopaque, rguid: *const Guid, eaten: *i32) callconv(.winapi) u32,
};

/// A COM pointer points at the object, whose first field is the vtable
/// pointer. Casting the object pointer straight to a vtable struct (as the
/// older probes do) calls the vtable address itself and faults; this
/// dereferences it once, which is what every COM client actually does.
fn iface(comptime T: type, com_obj: *anyopaque) *const T {
    const slot: *const *const T = @ptrCast(@alignCast(com_obj));
    return slot.*;
}

fn vtbl(com_obj: *anyopaque) *const IUnknownVtbl {
    return iface(IUnknownVtbl, com_obj);
}

fn vkFor(ch: u8) usize {
    if (ch >= 'a' and ch <= 'z') return ch - 'a' + 'A';
    if (ch >= '0' and ch <= '9') return ch;
    return 0;
}

pub fn main() void {
    // Hardcoded rather than parsed: std.process's argument API moved in Zig
    // 0.17 and this probe has exactly one job. Edit these three to try another
    // reading or different candidate rows.
    const reading = "jiaxin";
    const pick_a = "1";
    const pick_b = "1";

    const pid = GetCurrentProcessId();
    std.debug.print("probe: pid={d}\n", .{pid});

    const hr_init = CoInitializeEx(null, COINIT_APARTMENTTHREADED);
    defer if (hr_init == S_OK) CoUninitialize();

    var ptim: ?*anyopaque = null;
    const hr_tm = CoCreateInstance(&CLSID_TF_ThreadMgr, null, CLSCTX_INPROC_SERVER, &IID_IUnknown, &ptim);
    if (hr_tm != S_OK or ptim == null) {
        std.debug.print("probe: no thread manager (hr=0x{x})\n", .{hr_tm});
        return;
    }
    const tm: *anyopaque = ptim.?;
    const tid: u32 = 1;

    var obj: ?*anyopaque = null;
    const hr_obj = CoCreateInstance(&CLSID_MarinTextService, null, CLSCTX_INPROC_SERVER, &IID_IUnknown, &obj);
    if (hr_obj != S_OK or obj == null) {
        std.debug.print("probe: the TIP is not registered (hr=0x{x})\n", .{hr_obj});
        return;
    }
    const service: *anyopaque = obj.?;

    var tip_out: ?*anyopaque = null;
    if (vtbl(service).QueryInterface(service, &IID_ITfTextInputProcessor, &tip_out) != S_OK or tip_out == null) {
        std.debug.print("probe: QI(ITfTextInputProcessor) failed\n", .{});
        return;
    }
    const tip: *anyopaque = tip_out.?;
    const tipv: *const TipVtbl = iface(TipVtbl, tip);
    const hr_act = tipv.Activate(tip, tm, tid);
    if (hr_act != S_OK) {
        std.debug.print("probe: Activate failed (hr=0x{x})\n", .{hr_act});
        return;
    }

    var kes_out: ?*anyopaque = null;
    if (vtbl(service).QueryInterface(service, &IID_ITfKeyEventSink, &kes_out) != S_OK or kes_out == null) {
        std.debug.print("probe: QI(ITfKeyEventSink) failed\n", .{});
        return;
    }
    const kes: *anyopaque = kes_out.?;
    const kv: *const KeyEventSinkVtbl = iface(KeyEventSinkVtbl, kes);

    var eaten: i32 = 0;

    std.debug.print("typing '{s}' ...\n", .{reading});
    for (reading) |ch| {
        const vk = vkFor(ch);
        if (vk == 0) continue;
        eaten = 0;
        _ = kv.OnTestKeyDown(kes, null, vk, 0, &eaten);
        _ = kv.OnKeyDown(kes, null, vk, 0, &eaten);
        _ = kv.OnKeyUp(kes, null, vk, 0, &eaten);
        std.debug.print("  {c}: eaten={d}\n", .{ ch, eaten });
        Sleep(120);
    }

    std.debug.print("'+' (逐音节选字) ...\n", .{});
    eaten = 0;
    _ = kv.OnTestKeyDown(kes, null, 0xBB, 0, &eaten);
    _ = kv.OnKeyDown(kes, null, 0xBB, 0, &eaten);
    _ = kv.OnKeyUp(kes, null, 0xBB, 0, &eaten);
    std.debug.print("  '+': eaten={d}\n", .{eaten});
    Sleep(400);

    for ([_][]const u8{ pick_a, pick_b }) |p| {
        if (p.len == 0) continue;
        const vk = vkFor(p[0]);
        eaten = 0;
        _ = kv.OnTestKeyDown(kes, null, vk, 0, &eaten);
        _ = kv.OnKeyDown(kes, null, vk, 0, &eaten);
        _ = kv.OnKeyUp(kes, null, vk, 0, &eaten);
        std.debug.print("  pick {c}: eaten={d}\n", .{ p[0], eaten });
        Sleep(400);
    }
    Sleep(800);

    _ = tipv.Deactivate(tip);
    _ = vtbl(tip).Release(tip);
    _ = vtbl(kes).Release(kes);
    _ = vtbl(service).Release(service);
    std.debug.print("probe: done — now run  python tools/probe_readings.py jx\n", .{});
}
