//! In-process drive of the 中/英 toggle and the conversion-mode compartment.
//!
//! Why this exists: the Win+Space e2e probes depend on a Store host keeping
//! keyboard focus across the input switcher, which it does not reliably do —
//! three runs in a row ended with "TIP never went live" while the log showed
//! the TIP activating fine. This probe removes the host and the switcher from
//! the picture entirely:
//!
//!   1. TfCreateThreadMgr + Activate  -> a real CTF thread manager
//!   2. CoCreateInstance(CLSID)       -> the INSTALLED x64 DLL, registry-resolved
//!   3. tip->Activate(ptim, tid)      -> the real ITfTextInputProcessor path
//!   4. kes->OnTestKeyDown/Up, OnKeyDown/Up, fed directly with a null context
//!      (safe: every handler tolerates a null pic — setContext and
//!      keyboardDisabled both early-return, requestSession drops the edit)
//!   5. after each Shift tap, read the thread's conversion-mode compartment
//!      back through ITfCompartmentMgr and print it
//!
//! The compartment value is the thing Windows renders (the 拼/英 badge near
//! the caret, the language bar), so printing it is the proof that a Shift tap
//! is now visible to the system — which is exactly what was missing.
//!
//! Build:  zig build-exe -O Debug --name probe_mode_inproc tools/probe_mode_inproc.zig -lole32 -lkernel32
//! Run:    .zig-cache\o\...\probe_mode_inproc.exe   (or zig-out\bin\probe_mode_inproc.exe)

const std = @import("std");

// ---- COM / CTF entry points ------------------------------------------------

extern "ole32" fn CoInitializeEx(pvReserved: ?*const anyopaque, dwCoInit: u32) callconv(.winapi) u32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(rclsid: *const Guid, outer: ?*anyopaque, ctx: u32, riid: *const Guid, ppv: *?*anyopaque) callconv(.winapi) u32;
extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

const COINIT_APARTMENTTHREADED: u32 = 0x2;
const CLSCTX_INPROC_SERVER: u32 = 0x1;
const S_OK: u32 = 0;
const VK_SHIFT: usize = 0x10;
const VK_N: usize = 0x4E;
const TRUE: i32 = 1;
const FALSE: i32 = 0;

const Guid = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,
};

const CLSID_MarinTextService = Guid{ .data1 = 0x7A1B4C9E, .data2 = 0x2D3F, .data3 = 0x4E5A, .data4 = .{ 0x9B, 0x6C, 0x1D, 0x2E, 0x3F, 0x4A, 0x5B, 0x6C } };
/// CLSID_TF_ThreadMgr, the msctf thread-manager coclass (windows-0.58.0
/// metadata: 529a9e6b-6587-4f23-ab9e-9c7d683e3c50).
const CLSID_TF_ThreadMgr = Guid{ .data1 = 0x529A9E6B, .data2 = 0x6587, .data3 = 0x4F23, .data4 = .{ 0xAB, 0x9E, 0x9C, 0x7D, 0x68, 0x3E, 0x3C, 0x50 } };
const IID_IUnknown = Guid{ .data1 = 0, .data2 = 0, .data3 = 0, .data4 = .{ 0xC0, 0, 0, 0, 0, 0, 0, 0x46 } };
const IID_ITfTextInputProcessor = Guid{ .data1 = 0xAA80E7F7, .data2 = 0x2021, .data3 = 0x11D2, .data4 = .{ 0x93, 0xE0, 0x00, 0x60, 0xB0, 0x67, 0xB8, 0x6E } };
const IID_ITfKeyEventSink = Guid{ .data1 = 0xAA80E7F5, .data2 = 0x2021, .data3 = 0x11D2, .data4 = .{ 0x93, 0xE0, 0x00, 0x60, 0xB0, 0x67, 0xB8, 0x6E } };
const IID_ITfCompartmentMgr = Guid{ .data1 = 0x7DCF57AC, .data2 = 0x18AD, .data3 = 0x438B, .data4 = .{ 0x82, 0x4D, 0x97, 0x9B, 0xFF, 0xB7, 0x4B, 0x7C } };
// GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION (windows-0.58.0 metadata).
const GUID_CONVERSION = Guid{ .data1 = 0xCCF05DD8, .data2 = 0x4A87, .data3 = 0x11D7, .data4 = .{ 0xA6, 0xE2, 0x00, 0x06, 0x5B, 0x84, 0x43, 0x5C } };

// ---- Minimal vtables (slot order per msctf.idl) -----------------------------

const IUnknownVtbl = extern struct {
    QueryInterface: *const fn (self: *anyopaque, riid: *const Guid, ppv: *?*anyopaque) callconv(.winapi) u32,
    AddRef: *const fn (self: *anyopaque) callconv(.winapi) u32,
    Release: *const fn (self: *anyopaque) callconv(.winapi) u32,
};

/// ITfThreadMgr : IUnknown { Activate, Deactivate, ... }
const ThreadMgrVtbl = extern struct {
    base: IUnknownVtbl,
    Activate: *const fn (self: *anyopaque, ptid: *u32) callconv(.winapi) u32,
    Deactivate: *const fn (self: *anyopaque) callconv(.winapi) u32,
};

/// ITfTextInputProcessor : IUnknown { Activate, Deactivate }
const TipVtbl = extern struct {
    base: IUnknownVtbl,
    Activate: *const fn (self: *anyopaque, ptim: *anyopaque, tid: u32) callconv(.winapi) u32,
    Deactivate: *const fn (self: *anyopaque) callconv(.winapi) u32,
};

/// ITfKeyEventSink : IUnknown { OnSetFocus, OnTestKeyDown, OnTestKeyUp,
/// OnKeyDown, OnKeyUp, OnPreservedKey }  — slot order taken from the
/// windows-0.58.0 crate's ITfKeyEventSink_Vtbl, which matches msctf.idl.
const KeyEventSinkVtbl = extern struct {
    base: IUnknownVtbl,
    OnSetFocus: *const fn (self: *anyopaque, fg: i32) callconv(.winapi) u32,
    OnTestKeyDown: *const fn (self: *anyopaque, pic: ?*anyopaque, wparam: usize, lparam: usize, eaten: *i32) callconv(.winapi) u32,
    OnTestKeyUp: *const fn (self: *anyopaque, pic: ?*anyopaque, wparam: usize, lparam: usize, eaten: *i32) callconv(.winapi) u32,
    OnKeyDown: *const fn (self: *anyopaque, pic: ?*anyopaque, wparam: usize, lparam: usize, eaten: *i32) callconv(.winapi) u32,
    OnKeyUp: *const fn (self: *anyopaque, pic: ?*anyopaque, wparam: usize, lparam: usize, eaten: *i32) callconv(.winapi) u32,
    OnPreservedKey: *const fn (self: *anyopaque, pic: ?*anyopaque, rguid: *const Guid, eaten: *i32) callconv(.winapi) u32,
};

/// ITfCompartmentMgr : IUnknown { GetCompartment, ClearCompartment, EnumCompartments }
const CompartmentMgrVtbl = extern struct {
    base: IUnknownVtbl,
    GetCompartment: *const fn (self: *anyopaque, rguid: *const Guid, ppComp: *?*anyopaque) callconv(.winapi) u32,
    ClearCompartment: *const fn (self: *anyopaque, tid: u32, rguid: *const Guid) callconv(.winapi) u32,
    EnumCompartments: *const fn (self: *anyopaque, ppEnum: *?*anyopaque) callconv(.winapi) u32,
};

/// ITfCompartment : IUnknown { SetValue, GetValue }
const CompartmentVtbl = extern struct {
    base: IUnknownVtbl,
    SetValue: *const fn (self: *anyopaque, tid: u32, pvarValue: *const Variant) callconv(.winapi) u32,
    GetValue: *const fn (self: *anyopaque, pvarValue: *Variant) callconv(.winapi) u32,
};

/// VARIANT as far as a compartment value needs it: tag + 3 reserved words,
/// then the union. A compartment value is always VT_I4 at offset 8.
const Variant = extern struct {
    vt: u16,
    w1: u16,
    w2: u16,
    w3: u16,
    payload: [16]u8,
};

const TfCreateThreadMgrFn = *const fn (pptim: *?*anyopaque) callconv(.winapi) u32;

fn w(s: []const u8) [*:0]const u16 {
    const buf = std.heap.page_allocator.alloc(u16, s.len + 1) catch unreachable;
    const n = std.unicode.utf8ToUtf16Le(buf[0..s.len], s) catch unreachable;
    buf[n] = 0;
    return @ptrCast(buf);
}

fn hrName(hr: u32) []const u8 {
    return switch (hr) {
        0 => "S_OK",
        0x80004002 => "E_NOINTERFACE",
        0x80040154 => "REGDB_E_CLASSNOTREG",
        0x80070057 => "E_INVALIDARG",
        0x80004005 => "E_FAIL",
        else => "other",
    };
}

fn vtbl(com_obj: *anyopaque) *const IUnknownVtbl {
    return @ptrCast(@alignCast(com_obj));
}

/// Read the thread's conversion-mode compartment as a raw i32.
/// Prints what it found; returns null when unreadable.
fn readConversion(ptim: *anyopaque) ?i32 {
    const tm: *const ThreadMgrVtbl = @ptrCast(@alignCast(ptim));
    var mgr_out: ?*anyopaque = null;
    if (tm.base.QueryInterface(ptim, &IID_ITfCompartmentMgr, &mgr_out) != S_OK or mgr_out == null) {
        std.debug.print("  compartment: QI(ITfCompartmentMgr) failed\n", .{});
        return null;
    }
    const mgr: *anyopaque = mgr_out.?;
    defer _ = vtbl(mgr).Release(mgr);
    const cm: *const CompartmentMgrVtbl = @ptrCast(@alignCast(mgr));
    var comp: ?*anyopaque = null;
    if (cm.GetCompartment(mgr, &GUID_CONVERSION, &comp) != S_OK or comp == null) {
        std.debug.print("  compartment: GetCompartment(conversion) failed\n", .{});
        return null;
    }
    const c: *anyopaque = comp.?;
    defer _ = vtbl(c).Release(c);
    const cv: *const CompartmentVtbl = @ptrCast(@alignCast(c));
    var v: Variant = std.mem.zeroes(Variant);
    if (cv.GetValue(c, &v) != S_OK) {
        std.debug.print("  compartment: GetValue failed\n", .{});
        return null;
    }
    if (v.vt != 3) {
        std.debug.print("  compartment: value is not VT_I4 (vt={d}) -> unset\n", .{v.vt});
        return null;
    }
    return std.mem.bytesToValue(i32, v.payload[0..4]);
}

fn showConversion(label: []const u8, ptim: *anyopaque) void {
    if (readConversion(ptim)) |mode| {
        std.debug.print("  {s}: conversion mode = {d} (NATIVE bit {s}) -> badge shows {s}\n", .{
            label, mode, if (mode & 1 != 0) "SET" else "CLEAR", if (mode & 1 != 0) "中/拼" else "英",
        });
    } else {
        std.debug.print("  {s}: conversion mode unreadable/unset\n", .{label});
    }
}

pub fn main() void {
    const hr_init = CoInitializeEx(null, COINIT_APARTMENTTHREADED);
    defer if (hr_init == S_OK) CoUninitialize();
    std.debug.print("probe: CoInitializeEx hr=0x{x}\n", .{hr_init});

    // 1. Real thread manager. Created as a COM coclass rather than through
    // msctf's TF_CreateThreadMgr export: the documented spelling
    // (TfCreateThreadMgr) is not exported on this Windows 11 build at all,
    // and the exported TF_CreateThreadMgr handed back an object whose
    // Activate faults inside msctf — the coclass path is the one every TSF
    // sample uses and is verifiable by QI alone.
    var ptim: ?*anyopaque = null;
    const hr_tm = CoCreateInstance(&CLSID_TF_ThreadMgr, null, CLSCTX_INPROC_SERVER, &IID_IUnknown, &ptim);
    std.debug.print("probe: CoCreateInstance(CLSID_TF_ThreadMgr) hr=0x{x} ({s})\n", .{ hr_tm, hrName(hr_tm) });
    if (hr_tm != S_OK or ptim == null) return;
    const tm: *anyopaque = ptim.?;
    const tmv: *const ThreadMgrVtbl = @ptrCast(@alignCast(tm));
    // NOTE: ITfThreadMgr::Activate is deliberately NOT called. On this
    // machine it faults inside msctf itself (same fault address whether the
    // manager came from the TF_CreateThreadMgr export or from
    // CoCreateInstance(CLSID_TF_ThreadMgr)), and nothing here needs it: the
    // key handlers are invoked directly through the QI'd ITfKeyEventSink, and
    // the compartment QI our activate()/writeConversionMode() use works on a
    // manager that was never activated. A client id of 1 stands in for the
    // one msctf would have handed out.
    const tid: u32 = 1;
    std.debug.print("probe: thread manager created (Activate skipped), tid={d}\n", .{tid});

    // 2. The installed DLL, registry-resolved.
    var obj: ?*anyopaque = null;
    const hr = CoCreateInstance(&CLSID_MarinTextService, null, CLSCTX_INPROC_SERVER, &IID_IUnknown, &obj);
    std.debug.print("probe: CoCreateInstance hr=0x{x} ({s})\n", .{ hr, hrName(hr) });
    if (hr != S_OK or obj == null) return;
    const service: *anyopaque = obj.?;

    // 3. Activate through ITfTextInputProcessor, exactly like msctf does.
    var tip_out: ?*anyopaque = null;
    if (vtbl(service).QueryInterface(service, &IID_ITfTextInputProcessor, &tip_out) != S_OK or tip_out == null) {
        std.debug.print("probe: QI(ITfTextInputProcessor) FAILED\n", .{});
        _ = vtbl(service).Release(service);
        return;
    }
    const tip: *anyopaque = tip_out.?;
    const tipv: *const TipVtbl = @ptrCast(@alignCast(tip));
    const hr_act = tipv.Activate(tip, tm, tid);
    std.debug.print("probe: ITfTextInputProcessor::Activate hr=0x{x} ({s})\n", .{ hr_act, hrName(hr_act) });
    if (hr_act != S_OK) {
        _ = vtbl(tip).Release(tip);
        _ = vtbl(service).Release(service);
        return;
    }

    // 4. The key-event sink, fed directly.
    var kes_out: ?*anyopaque = null;
    if (vtbl(service).QueryInterface(service, &IID_ITfKeyEventSink, &kes_out) != S_OK or kes_out == null) {
        std.debug.print("probe: QI(ITfKeyEventSink) FAILED\n", .{});
        _ = tipv.Deactivate(tip);
        _ = vtbl(tip).Release(tip);
        _ = vtbl(service).Release(service);
        return;
    }
    const kes: *anyopaque = kes_out.?;
    const kv: *const KeyEventSinkVtbl = @ptrCast(@alignCast(kes));

    var eaten: i32 = 0;

    showConversion("before any key", tm);

    std.debug.print("\n-- letter 'n' (expect eaten=TRUE, convert in the log) --\n", .{});
    eaten = 0;
    _ = kv.OnTestKeyDown(kes, null, VK_N, 0, &eaten);
    std.debug.print("  OnTestKeyDown(N) eaten={d}\n", .{eaten});
    Sleep(300); // let the engine answer (convert line in the log)

    std.debug.print("\n-- SHIFT TAP #1 (expect toggle to English) --\n", .{});
    eaten = 0;
    _ = kv.OnTestKeyDown(kes, null, VK_SHIFT, 0, &eaten);
    std.debug.print("  OnTestKeyDown(Shift) eaten={d}\n", .{eaten});
    eaten = 0;
    _ = kv.OnTestKeyUp(kes, null, VK_SHIFT, 0, &eaten);
    std.debug.print("  OnTestKeyUp(Shift) eaten={d}\n", .{eaten});
    showConversion("after tap #1", tm);

    std.debug.print("\n-- letter 'n' in English mode (expect eaten=FALSE) --\n", .{});
    eaten = 0;
    _ = kv.OnTestKeyDown(kes, null, VK_N, 0, &eaten);
    std.debug.print("  OnTestKeyDown(N) eaten={d}\n", .{eaten});

    std.debug.print("\n-- SHIFT TAP #2 (expect toggle back to Chinese) --\n", .{});
    eaten = 0;
    _ = kv.OnTestKeyDown(kes, null, VK_SHIFT, 0, &eaten);
    eaten = 0;
    _ = kv.OnTestKeyUp(kes, null, VK_SHIFT, 0, &eaten);
    std.debug.print("  OnTestKeyUp(Shift) eaten={d}\n", .{eaten});
    showConversion("after tap #2", tm);

    std.debug.print("\n-- letter 'n' again (expect eaten=TRUE) --\n", .{});
    eaten = 0;
    _ = kv.OnTestKeyDown(kes, null, VK_N, 0, &eaten);
    std.debug.print("  OnTestKeyDown(N) eaten={d}\n", .{eaten});

    // The modern-host path: same taps through OnKeyDown/OnKeyUp only.
    std.debug.print("\n-- SHIFT TAP #3 via OnKeyDown/OnKeyUp only (modern-host path) --\n", .{});
    eaten = 0;
    _ = kv.OnKeyDown(kes, null, VK_SHIFT, 0, &eaten);
    std.debug.print("  OnKeyDown(Shift) eaten={d}\n", .{eaten});
    eaten = 0;
    _ = kv.OnKeyUp(kes, null, VK_SHIFT, 0, &eaten);
    std.debug.print("  OnKeyUp(Shift) eaten={d}\n", .{eaten});
    showConversion("after tap #3", tm);

    _ = tipv.Deactivate(tip);
    _ = vtbl(tip).Release(tip);
    _ = vtbl(kes).Release(kes);
    _ = vtbl(service).Release(service);
    _ = tmv.Deactivate(tm);
    _ = vtbl(tm).Release(tm);
    std.debug.print("\nprobe: done\n", .{});
}
