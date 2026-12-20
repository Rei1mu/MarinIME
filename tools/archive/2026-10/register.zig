//! TSF registration via COM APIs.
//! Calls ITfInputProcessorProfileMgr::RegisterProfile + ITfCategoryMgr::RegisterCategory.
//! Must be run as Administrator.

const std = @import("std");
const win = @import("win32.zig");

const CLSID_MarinIME = win.guid(0x7a1b4c9e, 0x2d3f, 0x4e5a, 0x9b6c, 0x1d2e3f4a5b6c);
const LANGID_ZH_CN = 0x0804;
const PROFILE_NAME = "MarinIME";
const ICON_FILE = "D:\\dev\\MarinIME\\zig-out\\bin\\marin_tsf.dll";

// ITfInputProcessorProfileMgr
const IID_ITfInputProcessorProfileMgr = win.guid(0xE70DB61D, 0x4312, 0x4cfe, 0x92, 0x11, 0x89, 0x9d, 0x2f, 0xc7, 0x2b, 0x33);
// ITfCategoryMgr
const IID_ITfCategoryMgr = win.guid(0x8D64E275, 0x444E, 0x4c37, 0x87, 0x63, 0xF3, 0x2C, 0x3E, 0x67, 0x7E, 0x61);

const TFCAT_TIP_KEYBOARD = win.guid(0x046b8c80, 0x1647, 0x40f7, 0x9b21, 0xb93b, 0x81, 0xaa, 0xbc, 0x1b);
const TFCAT_TIP_EMOJI = win.guid(0x3af314a2, 0xd79f, 0x4b1b, 0x9992, 0x1508, 0x6d, 0x33, 0x9b, 0x05);
const TFCAT_TIP_IME = win.guid(0x13a016df, 0x560b, 0x46cd, 0x947a, 0x4c3a, 0xf1, 0xe0, 0xe3, 0x5d);
const TFCAT_TIP_TTS = win.guid(0x364215d9, 0x75bc, 0x11d7, 0xa6ef, 0x0006, 0x5b, 0x84, 0x43, 0x5c);
const TFCAT_TIP_HANDWRITING = win.guid(0x49d2f9cf, 0x1f5e, 0x11d7, 0xa6d3, 0x0006, 0x5b, 0x84, 0x43, 0x5c);
const TFCAT_TIP_GESTURE = win.guid(0x49d2f9ce, 0x1f5e, 0x11d7, 0xa6d3, 0x0006, 0x5b, 0x84, 0x43, 0x5c);
const TFCAT_TIP_DISPLAY_ATTRIBUTES = win.guid(0x34745c63, 0xb2f0, 0x4784, 0x8b67, 0x5e12, 0xc8, 0x70, 0x1a, 0x31);
const TFCAT_TIP_CUSTOM_PROPERTIES = win.guid(0x74769ee9, 0x4a66, 0x4f9d, 0x90d6, 0xbf8b, 0x7c, 0x3e, 0xb4, 0x61);
const TFCAT_TIP_CONTEXT_SENSITIVITY = win.guid(0xccf05dd7, 0x4a87, 0x11d7, 0xa6e2, 0x0006, 0x5b, 0x84, 0x43, 0x5c);
const TFCAT_TIP_INPUT_PROCESSOR = win.guid(0x25504fb4, 0x7bab, 0x4bc1, 0x9c69, 0xcf81, 0x89, 0x0f, 0x0e, 0xf5);

const categories = [_]win.GUID{
    TFCAT_TIP_KEYBOARD,
    TFCAT_TIP_EMOJI,
    TFCAT_TIP_IME,
    TFCAT_TIP_TTS,
    TFCAT_TIP_HANDWRITING,
    TFCAT_TIP_GESTURE,
    TFCAT_TIP_DISPLAY_ATTRIBUTES,
    TFCAT_TIP_CUSTOM_PROPERTIES,
    TFCAT_TIP_CONTEXT_SENSITIVITY,
    TFCAT_TIP_INPUT_PROCESSOR,
};

// ITfInputProcessorProfileMgr vtable (first 12 entries from IUnknown + 3 methods)
const ITfInputProcessorProfileMgrVtbl = extern struct {
    IUnknown: *win.IUnknownVtbl,
    RegisterProfile: *const fn (
        this: *anyopaque,
        rclsid: *win.GUID,
        langid: u32,
        guidProfile: *win.GUID,
        pchDesc: [*:0]u16,
        cchDesc: c_int,
        pchIconFile: [*:0]u16,
        cchFile: c_int,
        uIconIndex: c_int,
        hklSubstitute: win.HKL,
        dwPreferredLayout: u32,
        bEnabledByDefault: i32,
        dwFlags: u32,
    ) callconv(.winapi) win.HRESULT,
    UnregisterProfile: *const fn (this: *anyopaque, rclsid: *win.GUID, langid: u32, guidProfile: *win.GUID) callconv(.winapi) win.HRESULT,
    ChangeProfile: *const fn (this: *anyopaque, rclsid: *win.GUID, langid: u32, guidProfile: *win.GUID, pchDesc: [*:0]u16, cchDesc: c_int, pchIconFile: [*:0]u16, cchFile: c_int, uIconIndex: c_int, hklSubstitute: win.HKL, dwPreferredLayout: u32, bEnabledByDefault: i32, dwFlags: u32) callconv(.winapi) win.HRESULT,
};

// ITfCategoryMgr vtable
const ITfCategoryMgrVtbl = extern struct {
    IUnknown: *win.IUnknownVtbl,
    RegisterCategory: *const fn (this: *anyopaque, rclsid: *win.GUID, guidCategory: *win.GUID, guidItem: *win.GUID) callconv(.winapi) win.HRESULT,
    UnregisterCategory: *const fn (this: *anyopaque, rclsid: *win.GUID, guidCategory: *win.GUID, guidItem: *win.GUID) callconv(.winapi) win.HRESULT,
};

fn toWide(s: []const u8) []u16 {
    var buf: [256]u16 = undefined;
    const n = win.wide_to_utf8(buf[0..], s);
    return buf[0..n];
}

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    _ = allocator;

    // Initialize COM
    const hr = win.CoInitializeEx(null, win.COINIT_APARTMENTTHREADED);
    if (hr != win.S_OK) {
        std.debug.print("CoInitializeEx failed: 0x{X}\n", .{hr});
        return error.ComInitFailed;
    }
    defer win.CoUninitialize();

    std.debug.print("=== TSF Registration: MarinIME ===\n", .{});

    // --- Step 1: RegisterProfile ---
    var pProfileMgr: ?*anyopaque = null;
    const hr1 = win.CoCreateInstance(
        &CLSID_MarinIME, // wrong - should be CLSID of ITfInputProcessorProfileMgr
        null,
        win.CLSCTX_INPROC_SERVER,
        &IID_ITfInputProcessorProfileMgr,
        &pProfileMgr,
    );
    // Actually we need the CLSID for ITfInputProcessorProfileMgr, not our IME CLSID.
    // The CLSID is {627C1C00-6423-11D0-A960-0060080593E8} (CLSID_TF_InputProcessorProfileMgr)
    const CLSID_TF_InputProcessorProfileMgr = win.guid(0x627c1c00, 0x6423, 0x11d0, 0xa960, 0x0060, 0x08, 0x05, 0x93, 0xe8);
    const hr1b = win.CoCreateInstance(
        &CLSID_TF_InputProcessorProfileMgr,
        null,
        win.CLSCTX_INPROC_SERVER,
        &IID_ITfInputProcessorProfileMgr,
        &pProfileMgr,
    );
    if (hr1b != win.S_OK) {
        std.debug.print("CoCreateInstance(ITfInputProcessorProfileMgr) failed: 0x{X}\n", .{hr1b});
        return error.CoCreateFailed;
    }
    const profileMgr = @as(*ITfInputProcessorProfileMgrVtbl, @ptrCast(pProfileMgr.?));

    const desc_wide = toWide(PROFILE_NAME);
    const icon_wide = toWide(ICON_FILE);

    const hr2 = profileMgr.RegisterProfile(
        profileMgr,
        &CLSID_MarinIME,
        LANGID_ZH_CN,
        null, // guidProfile = null means use CLSID as profile ID
        desc_wide.ptr,
        @intCast(desc_wide.len),
        icon_wide.ptr,
        @intCast(icon_wide.len),
        0, // icon index
        null, // no substitute keyboard layout
        0, // dwPreferredLayout
        1, // bEnabledByDefault = true
        0, // dwFlags
    );
    if (hr2 != win.S_OK) {
        std.debug.print("RegisterProfile failed: 0x{X}\n", .{hr2});
    } else {
        std.debug.print("RegisterProfile OK\n", .{});
    }
    profileMgr.IUnknown.QueryInterface(profileMgr, &IID_ITfInputProcessorProfileMgr, &pProfileMgr);
    profileMgr.IUnknown.Release(profileMgr);

    // --- Step 2: RegisterCategory for each category ---
    var pCatMgr: ?*anyopaque = null;
    const CLSID_TF_CategoryMgr = win.guid(0x627c1c00, 0x6423, 0x11d0, 0xa960, 0x0060, 0x08, 0x05, 0x93, 0xe8);
    const hr3 = win.CoCreateInstance(
        &CLSID_TF_CategoryMgr,
        null,
        win.CLSCTX_INPROC_SERVER,
        &IID_ITfCategoryMgr,
        &pCatMgr,
    );
    if (hr3 != win.S_OK) {
        std.debug.print("CoCreateInstance(ITfCategoryMgr) failed: 0x{X}\n", .{hr3});
        return error.CoCreateFailed;
    }
    const catMgr = @as(*ITfCategoryMgrVtbl, @ptrCast(pCatMgr.?));

    for (categories) |cat| {
        const hr4 = catMgr.RegisterCategory(catMgr, &CLSID_MarinIME, &cat, &CLSID_MarinIME);
        if (hr4 == win.S_OK) {
            std.debug.print("  Category registered: {any}\n", .{cat});
        } else {
            std.debug.print("  Category FAILED: 0x{X}\n", .{hr4});
        }
    }
    catMgr.IUnknown.QueryInterface(catMgr, &IID_ITfCategoryMgr, &pCatMgr);
    catMgr.IUnknown.Release(catMgr);

    std.debug.print("=== Done. Restart ctfmon or log off/on. ===\n", .{});
}
