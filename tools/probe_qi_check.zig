//! Minimal diagnostic: what exactly does CoCreateInstance hand back?
//!
//! probe_activate (AddRef right after CoCreateInstance) started faulting at
//! address 0x0 inside marin_tsf.dll, which means the object's vtable pointer
//! slot reads as NULL. This prints the object pointer and the first words of
//! the object so the two candidate causes are told apart:
//!   * *(void**)obj == 0            -> the factory handed out an object whose
//!                                    vtable slot is null (a DLL-side bug)
//!   * obj itself is fine but the   -> the object is fine and the fault is in
//!     slots are wild                  the wrapper (fieldParentPtr offset)
//!
//! Build: zig build-exe -O Debug -femit-bin=probe_qi_check tools/probe_qi_check.zig -lole32 -lkernel32

const std = @import("std");

extern "ole32" fn CoInitializeEx(pvReserved: ?*const anyopaque, dwCoInit: u32) callconv(.winapi) u32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(rclsid: *const Guid, outer: ?*anyopaque, ctx: u32, riid: *const Guid, ppv: *?*anyopaque) callconv(.winapi) u32;
extern "kernel32" fn GetModuleHandleW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;

fn w16(s: []const u8) [*:0]const u16 {
    const buf = std.heap.page_allocator.alloc(u16, s.len + 1) catch unreachable;
    const n = std.unicode.utf8ToUtf16Le(buf[0..s.len], s) catch unreachable;
    buf[n] = 0;
    return @ptrCast(buf);
}

const COINIT_APARTMENTTHREADED: u32 = 0x2;
const CLSCTX_INPROC_SERVER: u32 = 0x1;

const Guid = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,
};

const CLSID_MarinTextService = Guid{ .data1 = 0x7A1B4C9E, .data2 = 0x2D3F, .data3 = 0x4E5A, .data4 = .{ 0x9B, 0x6C, 0x1D, 0x2E, 0x3F, 0x4A, 0x5B, 0x6C } };
const IID_IUnknown = Guid{ .data1 = 0, .data2 = 0, .data3 = 0, .data4 = .{ 0xC0, 0, 0, 0, 0, 0, 0, 0x46 } };

pub fn main() void {
    const hr_init = CoInitializeEx(null, COINIT_APARTMENTTHREADED);
    defer if (hr_init == 0) CoUninitialize();
    std.debug.print("check: CoInitializeEx hr=0x{x}\n", .{hr_init});

    var obj: ?*anyopaque = null;
    const hr = CoCreateInstance(&CLSID_MarinTextService, null, CLSCTX_INPROC_SERVER, &IID_IUnknown, &obj);
    std.debug.print("check: CoCreateInstance hr=0x{x} obj={any}\n", .{ hr, obj });
    if (hr != 0 or obj == null) return;

    const p: *anyopaque = obj.?;
    const words: [*]const usize = @ptrCast(@alignCast(p));
    std.debug.print("check: object at {*}\n", .{p});
    std.debug.print("check: word[0] (vtable ptr) = {any}\n", .{@as(?*anyopaque, @ptrFromInt(words[0]))});
    std.debug.print("check: word[1]             = {any}\n", .{@as(?*anyopaque, @ptrFromInt(words[1]))});
    std.debug.print("check: word[2]             = {any}\n", .{@as(?*anyopaque, @ptrFromInt(words[2]))});
    std.debug.print("check: word[3]             = {any}\n", .{@as(?*anyopaque, @ptrFromInt(words[3]))});

    if (words[0] == 0) {
        std.debug.print("check: VERDICT - vtable slot is NULL; the factory handed out a broken object\n", .{});
        return;
    }
    const slots: [*]const usize = @ptrFromInt(words[0]);
    std.debug.print("check: vtable slot[0] QueryInterface = {any}\n", .{@as(?*anyopaque, @ptrFromInt(slots[0]))});
    std.debug.print("check: vtable slot[1] AddRef         = {any}\n", .{@as(?*anyopaque, @ptrFromInt(slots[1]))});
    std.debug.print("check: vtable slot[2] Release        = {any}\n", .{@as(?*anyopaque, @ptrFromInt(slots[2]))});

    const IUnknownVtbl = extern struct {
        QueryInterface: *const fn (self: *anyopaque, riid: *const Guid, ppv: *?*anyopaque) callconv(.winapi) u32,
        AddRef: *const fn (self: *anyopaque) callconv(.winapi) u32,
        Release: *const fn (self: *anyopaque) callconv(.winapi) u32,
    };
    const unk: *const IUnknownVtbl = @ptrCast(@alignCast(p));

    // Print the DLL base so a crash inside it can be symbolized afterwards
    // (offset = fault address - base).
    if (GetModuleHandleW(w16("marin_tsf.dll"))) |h| {
        std.debug.print("check: marin_tsf.dll base = {any}\n", .{h});
    } else {
        std.debug.print("check: GetModuleHandleW(marin_tsf.dll) failed\n", .{});
    }

    std.debug.print("check: calling AddRef...\n", .{});
    const refs = unk.AddRef(p);
    std.debug.print("check: AddRef -> {d}\n", .{refs});

    std.debug.print("check: calling QueryInterface(IID_IUnknown)...\n", .{});
    var out: ?*anyopaque = null;
    const hr_qi = unk.QueryInterface(p, &IID_IUnknown, &out);
    std.debug.print("check: QueryInterface -> hr=0x{x} out={any}\n", .{ hr_qi, out });

    std.debug.print("check: calling Release...\n", .{});
    const rel = unk.Release(p);
    std.debug.print("check: Release -> {d}\n", .{rel});
    std.debug.print("check: ALL CALLS SURVIVED\n", .{});
}
