//! COM DLL entry points for the MarinIME TSF text service.
//!
//! Exports the four entry points the COM loader and TSF expect:
//!
//!   * `DllGetClassObject` — hands out the IClassFactory for
//!     `CLSID_MarinTextService`.
//!   * `DllCanUnloadNow`   — S_OK when no factory/service object is alive.
//!   * `DllRegisterServer` / `DllUnregisterServer` — write and remove the
//!     registry state a keyboard TIP needs:
//!
//!       1. HKCR\CLSID\{clsid}\InprocServer32 -> this DLL.
//!       2. The language profile (ITfInputProcessorProfileMgr::RegisterProfile).
//!       3. The `GUID_TFCAT_TIP_KEYBOARD` category
//!          (ITfCategoryMgr::RegisterCategory). Without step 3 CTF never
//!          treats the class as a keyboard input processor, which is why an
//!          earlier build could be selected in the language bar but never
//!          produced a composition.
//!
//! Register with:  regsvr32 /s zig-out\bin\marin_tsf.dll   (as Administrator)
//! Remove with:    regsvr32 /u /s zig-out\bin\marin_tsf.dll

const std = @import("std");
const log = @import("log.zig");
const tsf = @import("tsf.zig");
const win32 = @import("win32.zig");

const HRESULT = tsf.HRESULT;
const HKEY = win32.HKEY;

// ---------------------------------------------------------------------------
// Process-wide class factory
// ---------------------------------------------------------------------------

var g_factory: ?*tsf.ClassFactory = null;
var g_factory_ref: tsf.ULONG = 0;

/// COM DLL export: produce the IClassFactory for the requested CLSID.
pub export fn DllGetClassObject(rclsid: tsf.REFIID, riid: tsf.REFIID, ppv: *tsf.LPVOID) callconv(.winapi) HRESULT {
    // First observable step of a real activation: if this line never appears,
    // CTF never loaded the DLL into the host at all (wrong bitness, AppContainer,
    // or a profile that resolves to nothing) -- which looks identical to "the
    // IME does nothing" from the user's side.
    log.write("DllGetClassObject called", .{});

    if (!rclsid.eql(&tsf.CLSID_MarinTextService)) {
        log.write("DllGetClassObject: wrong CLSID", .{});
        return tsf.E_NOINTERFACE;
    }

    if (g_factory == null) {
        // The OS page allocator needs no C runtime, so this DLL links without
        // libc (linking it would sub-compile mingw-w64's CRT here).
        g_factory = tsf.ClassFactory.init(std.heap.page_allocator) catch return tsf.E_OUTOFMEMORY;
        g_factory_ref = 1;
    } else {
        g_factory_ref += 1;
    }

    const f = g_factory.?;
    const fac: *tsf.IClassFactory = &f.unk;
    return fac.*.QueryInterface(fac, riid, ppv);
}

/// COM DLL export: may the loader unload us?
///
/// Two locks keep the image resident: the process-wide factory handed out by
/// `DllGetClassObject`, and every live text service (advised as a key-event
/// sink inside a host). Unloading while a service is advised sends the next
/// keystroke into freed memory, so the service count is part of the answer.
pub export fn DllCanUnloadNow() callconv(.winapi) HRESULT {
    return if (g_factory_ref == 0 and tsf.service_count == 0) tsf.S_OK else tsf.S_FALSE;
}

// ---------------------------------------------------------------------------
// Registry helpers
// ---------------------------------------------------------------------------

const REG_DWORD: u32 = 4;

fn wide(buf: []u16, s: []const u8) [:0]const u16 {
    const n = win32.toUtf16(buf[0 .. buf.len - 1], s);
    buf[n] = 0;
    return buf[0..n :0];
}

fn guidText(buf: *[40]u8, g: *const tsf.Guid) []const u8 {
    return std.fmt.bufPrint(buf, "{{{X:0>8}-{X:0>4}-{X:0>4}-{X:0>2}{X:0>2}-{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}}}", .{
        g.data1,         g.data2,         g.data3,
        g.data4[0],      g.data4[1],      g.data4[2],
        g.data4[3],      g.data4[4],      g.data4[5],
        g.data4[6],      g.data4[7],
    }) catch "{}";
}

/// `%SystemRoot%\System32\InputMethod\Shared\ResourceDll.dll` as UTF-16, or an
/// empty slice when the file is not present.
///
/// This is the resource DLL every Microsoft TIP uses for its profile icon. It is
/// the only icon source known to be safe on this machine: pointing IconFile at
/// our own DLL crashes `InputSwitch.dll` (0xc0000005) because that DLL has no
/// icon resource, and leaving IconFile unset makes the profile unselectable in
/// the Settings "keyboard layout" list.
///
/// Bitness note, measured on this machine: GetSystemDirectoryA returns the REAL
/// system32 from either bitness, but a 32-bit process' CreateFileW on that path
/// is redirected to SysWOW64, where the icon does not exist - so the x86
/// adapter used to register the profile with NO icon and msctf cleared IconFile
/// from the (single, physical) profile key. Disabling WOW64 file-system
/// redirection for the existence probe fixes that; the path itself stays the
/// real system32, which is what every Microsoft TIP writes.
/// Whether the profile advertises our own `marin.ico` instead of the shared
/// Microsoft Pinyin tile. `var`, not `const`, so the branch stays reachable.
///
/// Re-enabled 2026-10-23 21:21. The ico is now DIB frames up to 48 px and PNG
/// above (see tools/make_icon.py); the all-PNG version was a separate crash
/// source, and the heap corruption turned out to be the language-bar item's
/// thread-local lifetime instead.
var own_icon_enabled: bool = true;

/// True when `path` can be opened for reading. Used only to refuse advertising
/// an IconFile that does not exist.
fn fileExistsW(path: [*:0]const u16) bool {
    const h = win32.CreateFileW(path, win32.GENERIC_READ, 1, null, win32.OPEN_EXISTING, 0, null) orelse return false;
    if (h == win32.INVALID_HANDLE_VALUE) return false;
    _ = win32.CloseHandle(h);
    return true;
}

fn sharedIconPathW(buf: *[320]u16) [:0]const u16 {
    // Our own tile first — `marin.ico` next to this DLL.
    //
    // The taskbar input indicator draws `IconFile` whenever the profile's TIP
    // is not loaded in the foreground process, and Explorer never loads
    // marin_tsf.dll. Borrowing Microsoft Pinyin's ResourceDll therefore showed
    // *its* tile — the one whose glyph reads 拼 — in both modes, which is the
    // "只有拼" report of 2026-10-23. Qingjian ships its own .ico for the same
    // reason; `tools/make_icon.py` generates ours (中拼, eight sizes).
    // DISABLED 2026-10-23 21:10: hosts kept dying with HEAP_CORRUPTION while
    // this branch was live, and an icon file the shell cannot parse is a
    // plausible cause. Back to Microsoft Pinyin's tile until the crash is
    // pinned down; re-enable one variable at a time.
    const module = win32.modulePathOf(@ptrCast(&sharedIconPathW));
    const dir = win32.dirOf(module);
    if (own_icon_enabled and dir.len > 0) {
        var ascii: [320]u8 = undefined;
        const name = "\\marin.ico";
        if (dir.len + name.len < ascii.len) {
            @memcpy(ascii[0..dir.len], dir);
            @memcpy(ascii[dir.len .. dir.len + name.len], name);
            const total = dir.len + name.len;
            const n = win32.toUtf16(buf, ascii[0..total]);
            if (n > 0 and n < buf.len) {
                buf[n] = 0;
                const own: [:0]const u16 = buf[0..n :0];
                if (fileExistsW(own.ptr)) return own;
            }
        }
    }

    var ascii: [320]u8 = undefined;
    const n = win32.GetSystemDirectoryA(&ascii, ascii.len);
    if (n == 0 or n >= buf.len) return &.{};

    const suffix = "\\InputMethod\\Shared\\ResourceDll.dll";
    if (n + suffix.len >= buf.len) return &.{};
    for (ascii[0..n], 0..) |ch, i| buf[i] = ch;
    for (suffix, 0..) |ch, i| buf[n + i] = ch;
    const total = n + suffix.len;
    buf[total] = 0;
    const path: [:0]const u16 = buf[0..total :0];

    // Existence probe with WOW64 file-system redirection disabled, otherwise a
    // 32-bit process' CreateFileW on the real system32 path is silently sent to
    // SysWOW64 (where the icon does not exist) and the profile loses its icon.
    // On x64 the disable call fails and nothing is reverted.
    var old: ?*anyopaque = null;
    const redir_off = win32.Wow64DisableWow64FsRedirection(&old) != 0;
    defer {
        if (redir_off) _ = win32.Wow64RevertWow64FsRedirection(old);
    }

    // Refuse to advertise a path that does not exist - a bogus IconFile is worse
    // than none at all.
    if (!fileExistsW(path.ptr)) return &.{};
    return path;
}

/// Writes `IconFile` / `IconIndex` on a language-profile key so the switcher and
/// the Settings list can render the entry. Falls back to removing both when no
/// safe icon source exists.
fn setIconValues(root: HKEY, path: []const u8) void {
    var buf: [320]u16 = undefined;
    const icon = sharedIconPathW(&buf);
    if (icon.len == 0) {
        deleteValue(root, path, "IconFile");
        deleteValue(root, path, "IconIndex");
        return;
    }
    if (createKey(root, path)) |hk| {
        setSzUtf16(hk, win32.L("IconFile"), icon);
        setDword(hk, win32.L("IconIndex"), 0);
        _ = win32.RegCloseKey(hk);
    }
}

fn createKey(root: HKEY, path: []const u8) ?HKEY {
    var wbuf: [512]u16 = undefined;
    const w = wide(&wbuf, path);
    var hk: HKEY = undefined;
    if (win32.RegCreateKeyExW(root, w.ptr, 0, null, win32.REG_OPTION_NON_VOLATILE, win32.KEY_WRITE, null, &hk, null) != win32.ERROR_SUCCESS) return null;
    return hk;
}

fn setSz(hk: HKEY, name: ?[*:0]const u16, value: []const u8) void {
    var buf: [512]u16 = undefined;
    const n = win32.toUtf16(buf[0 .. buf.len - 1], value);
    buf[n] = 0;
    const bytes: [*]const u8 = @ptrCast(&buf);
    _ = win32.RegSetValueExW(hk, name, 0, win32.REG_SZ, bytes, @intCast((n + 1) * 2));
}

/// `setSz` for a value that is already UTF-16 (a filesystem path obtained from
/// a Win32 API, for instance), avoiding a pointless round trip through UTF-8.
fn setSzUtf16(hk: HKEY, name: ?[*:0]const u16, value: [:0]const u16) void {
    const bytes: [*]const u8 = @ptrCast(value.ptr);
    _ = win32.RegSetValueExW(hk, name, 0, win32.REG_SZ, bytes, @intCast((value.len + 1) * 2));
}

fn setDword(hk: HKEY, name: [*:0]const u16, value: u32) void {
    var v = value;
    const bytes: [*]const u8 = @ptrCast(&v);
    _ = win32.RegSetValueExW(hk, name, 0, REG_DWORD, bytes, 4);
}

/// Same as `setDword`, for a value name that is built at run time (the
/// input-method list key is `{langid}:{clsid}{profile}`, so it cannot be a
/// string literal).
fn setDwordNamed(hk: HKEY, name: [:0]const u16, value: u32) void {
    var v = value;
    const bytes: [*]const u8 = @ptrCast(&v);
    _ = win32.RegSetValueExW(hk, name.ptr, 0, win32.REG_DWORD, bytes, 4);
}

/// Resolve `input.dll!InstallLayoutOrTip` and call it for one profile id.
///
/// The function has no import library - Microsoft's own sample resolves it with
/// `LoadLibrary` + `GetProcAddress`, which is what this does.
///
/// `psz` format: `0x<langid>:{clsid}{guidProfile}`.
fn installLayoutOrTip(psz: []const u8) bool {
    if (psz.len == 0) return false;
    const module = win32.LoadLibraryW(win32.L("input.dll")) orelse return false;
    defer _ = win32.FreeLibrary(module);
    const proc = win32.GetProcAddress(module, "InstallLayoutOrTip") orelse return false;
    const InstallFn = *const fn ([*:0]const u16, u32) callconv(.winapi) i32;
    const install: InstallFn = @ptrCast(@alignCast(proc));
    var wbuf: [192]u16 = undefined;
    const w = wide(&wbuf, psz);
    return install(w.ptr, 0) != 0;
}

/// Add the profile to the **current user's** input-method list.
///
/// `RegisterProfile` only writes `HKLM\...\CTF\TIP`, which makes CTF aware of
/// the profile. What `Win+Space` actually enumerates is a per-user list:
///
///     HKCU\Control Panel\International\User Profile\<language tag>
///         "{langid}:{clsid}{profileGuid}" = DWORD <sort position>
///
/// The documented way to add an entry is `InstallLayoutOrTip`. Writing the
/// DWORD by hand is what this used to do, and it was wrong in a way that is
/// invisible in a registry dump: the value is a **sort position**, not a
/// boolean. Handing MarinIME `1` while Microsoft Pinyin already held `1` left
/// two input methods claiming the same slot - which is exactly the "it is very
/// hard to switch to this IME" symptom. Measured: `InstallLayoutOrTip` returns
/// TRUE and renumbers the value to 2, i.e. it resolves the collision.
fn enableInUserProfile() void {
    var gt: [40]u8 = undefined;
    const clsid_text = guidText(&gt, &tsf.CLSID_MarinTextService);
    var pt: [40]u8 = undefined;
    const profile_text = guidText(&pt, &tsf.GUID_PROFILE_MarinIME);

    var name_buf: [128]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "0x{X:0>4}:{s}{s}", .{ tsf.LANGID_ZH_CN, clsid_text, profile_text }) catch "";

    if (!installLayoutOrTip(name)) {
        log.write("register: InstallLayoutOrTip({s}) FAILED - falling back to raw list write", .{name});
        // input.dll unavailable (or the export vanished): fall back to writing
        // the list entry so the IME is at least visible in the switcher. Only
        // the zh-CN list is touched - creating an "en-US" list would add an
        // English input language the user never asked for.
        if (createKey(win32.HKEY_CURRENT_USER, "Control Panel\\International\\User Profile\\zh-Hans-CN")) |hk| {
            var list_buf: [128]u8 = undefined;
            const list_name = std.fmt.bufPrint(&list_buf, "{X:0>4}:{s}{s}", .{ tsf.LANGID_ZH_CN, clsid_text, profile_text }) catch "";
            var wname_buf: [128]u16 = undefined;
            const wname = wide(&wname_buf, list_name);
            setDwordNamed(hk, wname, 1);
            _ = win32.RegCloseKey(hk);
        }
    } else {
        log.write("register: InstallLayoutOrTip({s}) -> TRUE", .{name});
    }

    // CTF also keeps a **per-user** copy of "which profiles are enabled":
    //
    //     HKCU\SOFTWARE\Microsoft\CTF\TIP\{clsid}\LanguageProfile\{langid}\{profile}
    //         Enable = DWORD 1
    //
    // Microsoft's own TIPs carry it (e.g. Microsoft Pinyin has exactly this key
    // with just `Enable`). Without it CTF treats the profile as unusable for
    // this user and never instantiates the text service.
    var ctf_buf: [320]u8 = undefined;
    if (std.fmt.bufPrint(&ctf_buf, "SOFTWARE\\Microsoft\\CTF\\TIP\\{s}\\LanguageProfile\\0x{X:0>8}\\{s}", .{ clsid_text, tsf.LANGID_ZH_CN, profile_text })) |path| {
        if (createKey(win32.HKEY_CURRENT_USER, path)) |hk_ctf| {
            setDword(hk_ctf, win32.L("Enable"), 1);
            _ = win32.RegCloseKey(hk_ctf);
        }
    } else |_| {}

    // Drop the stale per-user profile keyed by the CLSID (what the first broken
    // build wrote). It points at a profile that no longer exists in HKLM, so
    // leaving it only confuses CTF.
    var stale_buf: [320]u8 = undefined;
    if (std.fmt.bufPrint(&stale_buf, "SOFTWARE\\Microsoft\\CTF\\TIP\\{s}\\LanguageProfile\\0x{X:0>8}\\{s}", .{ clsid_text, tsf.LANGID_ZH_CN, clsid_text })) |path| {
        deleteTree(win32.HKEY_CURRENT_USER, path);
    } else |_| {}

    // ... and the en-US list entry an older build added.
    var en_buf: [128]u8 = undefined;
    if (std.fmt.bufPrint(&en_buf, "{X:0>4}:{s}{s}", .{ tsf.LANGID_EN_US, clsid_text, profile_text })) |en_name| {
        var wen_buf: [128]u16 = undefined;
        const wen = wide(&wen_buf, en_name);
        var lk_buf: [512]u16 = undefined;
        const wl = wide(&lk_buf, "Control Panel\\International\\User Profile\\en-US");
        _ = win32.RegDeleteKeyValueW(win32.HKEY_CURRENT_USER, wl.ptr, wen.ptr);
    } else |_| {}
}

/// Delete a registry subtree (used to drop the legacy profile whose GUID was
/// the CLSID itself; leaving it behind would show "MarinIME" twice in Win+Space).
fn deleteTree(root: HKEY, path: []const u8) void {
    var wbuf: [512]u16 = undefined;
    const w = wide(&wbuf, path);
    _ = win32.RegDeleteTreeW(root, w.ptr);
}

/// Delete a key only if it has no subkeys left.
///
/// `RegDeleteKeyW` fails with ERROR_ACCESS_DENIED / ERROR_DIR_NOT_EMPTY when the
/// key still has children, which is exactly the guard wanted here: the category
/// parent `Category\Category\{cat}` is shared namespace, so it must survive
/// while any other TIP still registers that category. Ignoring the return value
/// turns "delete if now empty" into a no-op otherwise.
fn deleteKeyIfEmpty(root: HKEY, path: []const u8) void {
    var wbuf: [512]u16 = undefined;
    const w = wide(&wbuf, path);
    _ = win32.RegDeleteKeyW(root, w.ptr);
}

/// Delete a single value under `root\path`.
///
/// Used to drop `IconFile` / `IconIndex` from the language profile. Pointing
/// `IconFile` at this DLL is actively harmful: the DLL has no icon resource,
/// and the Windows 11 input switcher (`InputSwitch.dll`) dereferences the
/// missing icon and crashes with 0xc0000005 the moment the user presses
/// Win+Space - which reads as "switching input methods does nothing".
/// An icon-less profile is perfectly valid; Microsoft Pinyin only has one
/// because its icon lives in a real resource DLL.
fn deleteValue(root: HKEY, path: []const u8, name: []const u8) void {
    var pbuf: [512]u16 = undefined;
    const wp = wide(&pbuf, path);
    var nbuf: [128]u16 = undefined;
    const wn = wide(&nbuf, name);
    _ = win32.RegDeleteKeyValueW(root, wp.ptr, wn.ptr);
}

/// Absolute path of this DLL, as UTF-8.
///
/// Must go through `modulePathOf`: `GetModuleFileNameW(null, …)` returns the
/// *host executable's* path, and `DllRegisterServer` runs inside
/// `regsvr32.exe`. Writing that into `InprocServer32` registers regsvr32 as
/// the text service, which then never loads — a silent, total failure.
fn modulePath() []const u8 {
    return win32.modulePathOf(@ptrCast(&DllRegisterServer));
}

// ---------------------------------------------------------------------------
// TSF registration interfaces (only the slots we call)
// ---------------------------------------------------------------------------

const Slot = *const fn () callconv(.winapi) void;

const ITfInputProcessorProfileMgrVtbl = extern struct {
    QueryInterface: Slot,
    AddRef: Slot,
    Release: *const fn (self: *ITfInputProcessorProfileMgr) callconv(.winapi) tsf.ULONG,
    ActivateProfile: Slot,
    DeactivateProfile: Slot,
    GetProfile: Slot,
    EnumProfiles: Slot,
    ReleaseInputProcessor: Slot,
    /// ITfInputProcessorProfileMgr::RegisterProfile — the **twelve** parameters
    /// msctf.idl declares:
    ///
    ///   (rclsid, langid, guidProfile, pchDesc, cchDesc,
    ///    pchIconFile, cchFile, uIconIndex,
    ///    hklsubstitute, dwPreferredLayout, bEnabledByDefault, dwFlags)
    ///
    /// An earlier version stopped after `uIconIndex`, having mistaken the last
    /// four for help-text parameters. On x64 the first four arguments travel in
    /// RCX/RDX/R8/R9 and the rest on the stack, so the two trailing slots were
    /// never written and the callee read whatever the caller happened to leave
    /// there — `dwFlags` in particular can carry TF_RP_HIDDENINSETTINGUI, which
    /// hides the profile from the Settings "keyboard layout" list.
    RegisterProfile: *const fn (
        self: *ITfInputProcessorProfileMgr,
        rclsid: *const tsf.Guid,
        langid: u16,
        guidProfile: *const tsf.Guid,
        pchDesc: [*]const u16,
        cchDesc: u32,
        pchIconFile: ?[*]const u16,
        cchFile: u32,
        uIconIndex: u32,
        hklSubstitute: win32.HKL,
        dwPreferredLayout: u32,
        bEnabledByDefault: tsf.BOOL,
        dwFlags: u32,
    ) callconv(.winapi) HRESULT,
    UnregisterProfile: *const fn (self: *ITfInputProcessorProfileMgr, rclsid: *const tsf.Guid, langid: u16, guidProfile: *const tsf.Guid, dwFlags: u32) callconv(.winapi) HRESULT,
};

const ITfInputProcessorProfileMgr = *const ITfInputProcessorProfileMgrVtbl;

const ITfCategoryMgrVtbl = extern struct {
    QueryInterface: Slot,
    AddRef: Slot,
    Release: *const fn (self: *ITfCategoryMgr) callconv(.winapi) tsf.ULONG,
    RegisterCategory: *const fn (self: *ITfCategoryMgr, rclsid: *const tsf.Guid, rcatid: *const tsf.Guid, rguid: *const tsf.Guid) callconv(.winapi) HRESULT,
    UnregisterCategory: *const fn (self: *ITfCategoryMgr, rclsid: *const tsf.Guid, rcatid: *const tsf.Guid, rguid: *const tsf.Guid) callconv(.winapi) HRESULT,
};

const ITfCategoryMgr = *const ITfCategoryMgrVtbl;

const CLSID_TF_InputProcessorProfiles = tsf.Guid.make(0x33C53A50, 0xF456, 0x4884, .{ 0xB0, 0x49, 0x85, 0xFD, 0x64, 0x3E, 0xCF, 0xED });
const CLSID_TF_CategoryMgr = tsf.Guid.make(0xA4B544A1, 0x438D, 0x4B41, .{ 0x93, 0x25, 0x86, 0x95, 0x23, 0xE2, 0xD6, 0xC7 });
const IID_ITfInputProcessorProfileMgr = tsf.Guid.make(0x71C6E74C, 0x0F28, 0x11D8, .{ 0xA8, 0x2A, 0x00, 0x06, 0x5B, 0x84, 0x43, 0x5C });
const IID_ITfCategoryMgr = tsf.Guid.make(0xC3ACEFB5, 0xF69D, 0x4905, .{ 0x93, 0x8F, 0xFC, 0xAD, 0xCF, 0x4B, 0xE8, 0x30 });

const CLSCTX_INPROC_SERVER: u32 = 1;

extern "ole32" fn CoCreateInstance(rclsid: *const tsf.Guid, outer: ?*anyopaque, ctx: u32, riid: *const tsf.Guid, ppv: *tsf.LPVOID) callconv(.winapi) HRESULT;

/// Language profiles this build registers. **Chinese only.**
///
/// An en-US profile used to be registered as well, which surfaced in Win+Space
/// as a second "MarinIME" entry with no English mode behind it — users read
/// that as a duplicate bug. Switching between Chinese and English input is
/// what the language bar / Ctrl+Space is for, not a second profile.
const LANGIDS = [_]u16{tsf.LANGID_ZH_CN};

/// Every profile older builds may have left behind. The unregister path walks
/// this so a stale en-US entry is cleaned up too.
const LANGIDS_ALL = [_]u16{ tsf.LANGID_ZH_CN, tsf.LANGID_EN_US };

/// Write the HKCR\CLSID keys that make this DLL a COM in-proc server.
fn registerComClass(dll_path: []const u8) bool {
    var gt: [40]u8 = undefined;
    const clsid_text = guidText(&gt, &tsf.CLSID_MarinTextService);
    var path_buf: [256]u8 = undefined;
    const clsid_key = std.fmt.bufPrint(&path_buf, "CLSID\\{s}", .{clsid_text}) catch return false;

    const hk = createKey(win32.HKEY_CLASSES_ROOT, clsid_key) orelse return false;
    setSz(hk, null, "MarinIME Text Service");
    _ = win32.RegCloseKey(hk);

    var sub_buf: [256]u8 = undefined;
    const sub = std.fmt.bufPrint(&sub_buf, "CLSID\\{s}\\InprocServer32", .{clsid_text}) catch return false;
    const hk_sub = createKey(win32.HKEY_CLASSES_ROOT, sub) orelse return false;
    setSz(hk_sub, null, dll_path);
    setSz(hk_sub, win32.L("ThreadingModel"), "Apartment");
    _ = win32.RegCloseKey(hk_sub);
    return true;
}

/// Ask TSF to register the language profile and the keyboard category.
/// Returns false when the COM objects are unavailable (ctfmon not running),
/// in which case the caller writes the equivalent keys itself.
fn registerWithTsf(dll_path: []const u8) bool {
    // The DLL path is not used here: the profile's icon points at the shared
    // system resource DLL, never at our own (which has no icon resource).
    _ = dll_path;
    const co = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED);
    defer if (co == win32.S_OK) win32.CoUninitialize();

    var mgr_raw: tsf.LPVOID = null;
    const co_hr = CoCreateInstance(&CLSID_TF_InputProcessorProfiles, null, CLSCTX_INPROC_SERVER, &IID_ITfInputProcessorProfileMgr, &mgr_raw);
    if (co_hr != tsf.S_OK or mgr_raw == null) {
        // A wrong IID here is silent: CoCreateInstance just says E_NOINTERFACE,
        // the caller falls back to writing registry keys, and the profile looks
        // fine in the registry while never having been through CTF at all. Log
        // it so "did RegisterProfile actually run?" is answerable.
        log.write("register: CoCreateInstance(ProfileMgr) hr=0x{x} - falling back to raw registry", .{@as(u32, @bitCast(co_hr))});
        return false;
    }
    const mgr: *ITfInputProcessorProfileMgr = @ptrCast(@alignCast(mgr_raw.?));
    defer _ = mgr.*.Release(mgr);

    var desc_buf: [128]u16 = undefined;
    const desc = wide(&desc_buf, "MarinIME");

    // Icon: `<System32>\InputMethod\Shared\ResourceDll.dll`, index 0.
    //
    // Two failure modes bracket this value, both seen on this machine:
    //   - pointing at our own DLL crashes InputSwitch.dll (0xc0000005) because
    //     the DLL carries no icon resource at all;
    //   - leaving it empty leaves the entry unrenderable, so the Settings
    //     "keyboard layout" list cannot select it.
    // Every Microsoft TIP points here instead, which is the known-good shape.
    var icon_buf: [320]u16 = undefined;
    const icon = sharedIconPathW(&icon_buf);

    var ok = true;
    for (LANGIDS) |langid| {
        const hr = mgr.*.RegisterProfile(
            mgr,
            &tsf.CLSID_MarinTextService,
            langid,
            &tsf.GUID_PROFILE_MarinIME,
            desc.ptr,
            @intCast(desc.len), // character count, not bytes — this is a WCHAR API
            if (icon.len > 0) icon.ptr else null,
            @intCast(icon.len),
            0, // uIconIndex — 0 is Microsoft Pinyin's icon in that resource DLL
            // hklsubstitute MUST stay 0. Passing the real layout (0x08040804)
            // makes the profile claim it substitutes zh-CN's layout, which
            // collides with the language's own Preload entry and breaks the
            // Win+Space switcher outright. No Microsoft TIP sets a substitute
            // layout: their profiles carry no SubstituteLayout value at all.
            0,
            0, // dwPreferredLayout
            tsf.TRUE, // bEnabledByDefault
            0, // dwFlags — must be 0; TF_RP_HIDDENINSETTINGUI would hide the profile
        );
        if (hr != tsf.S_OK) ok = false;
        log.write("register: RegisterProfile(langid=0x{x}, icon={s}) hr=0x{x}", .{ langid, if (icon.len > 0) "ResourceDll" else "none", @as(u32, @bitCast(hr)) });
    }

    var cat_raw: tsf.LPVOID = null;
    if (CoCreateInstance(&CLSID_TF_CategoryMgr, null, CLSCTX_INPROC_SERVER, &IID_ITfCategoryMgr, &cat_raw) != tsf.S_OK or cat_raw == null) return ok;
    const cat: *ITfCategoryMgr = @ptrCast(@alignCast(cat_raw.?));
    defer _ = cat.*.Release(cat);

    // The eight-category set, identical to what QingJian registers. Registering
    // only GUID_TFCAT_TIP_KEYBOARD is exactly the state that makes Win+Space
    // list the IME while switching to it does nothing on Win8+. These are the
    // standard keyboard-TIP capabilities; the extra Weasel categories we used to
    // write are deleted by pruneLegacyCategories below.
    for (tsf.CATEGORIES) |c| {
        _ = cat.*.RegisterCategory(cat, &tsf.CLSID_MarinTextService, &c, &tsf.CLSID_MarinTextService);
    }
    log.write("register: {d} categories registered", .{tsf.CATEGORIES.len});
    return ok;
}

/// Delete the eight categories the 16-category build registered, in both
/// places CTF reads them:
///   1. ITfCategoryMgr::UnregisterCategory (best effort — needs COM),
///   2. HKLM\SOFTWARE\Microsoft\CTF\TIP\{clsid}\Category\Category\{cat}\{clsid}
///      and the matching \Item\{clsid}\{cat} key.
/// Both directions are written by the old registry fallback, so both have to
/// go. Called from DllRegisterServer (self-heal an old install) and from
/// DllUnregisterServer (which used to walk only CATEGORIES).
///
/// The registration data is the LEAF key ({clsid} under {cat}); deleting it
/// leaves an empty parent behind. An empty parent still shows up when you count
/// `Category\Category`'s children, which reads as "the category is still
/// registered" — measured 2026-10-22, it cost a false FAIL in register.ps1's
/// verification. So the parents are dropped too, but only when empty: the
/// {cat} parent is shared namespace and other TIPs may still own it.
fn pruneLegacyCategories() void {
    const co = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED);
    defer if (co == win32.S_OK) win32.CoUninitialize();

    var cat_raw: tsf.LPVOID = null;
    if (CoCreateInstance(&CLSID_TF_CategoryMgr, null, CLSCTX_INPROC_SERVER, &IID_ITfCategoryMgr, &cat_raw) == tsf.S_OK and cat_raw != null) {
        const cat: *ITfCategoryMgr = @ptrCast(@alignCast(cat_raw.?));
        for (tsf.LEGACY_CATEGORIES) |c| {
            _ = cat.*.UnregisterCategory(cat, &tsf.CLSID_MarinTextService, &c, &tsf.CLSID_MarinTextService);
        }
        _ = cat.*.Release(cat);
    }

    var gt: [40]u8 = undefined;
    const clsid_text = guidText(&gt, &tsf.CLSID_MarinTextService);
    var base_buf: [320]u8 = undefined;
    const cat_base = std.fmt.bufPrint(&base_buf, "SOFTWARE\\Microsoft\\CTF\\TIP\\{s}\\Category", .{clsid_text}) catch return;
    for (tsf.LEGACY_CATEGORIES) |c| {
        var cb: [40]u8 = undefined;
        const cat_text = guidText(&cb, &c);
        // Category\Category\{cat}\{clsid}, then the {cat} parent if it is now
        // empty. Shared namespace: another TIP's leaf keeps it alive.
        var kc: [512]u8 = undefined;
        const cat_key = std.fmt.bufPrint(&kc, "{s}\\Category\\{s}\\{s}", .{ cat_base, cat_text, clsid_text }) catch continue;
        deleteTree(win32.HKEY_LOCAL_MACHINE, cat_key);
        var kp: [512]u8 = undefined;
        const cat_parent = std.fmt.bufPrint(&kp, "{s}\\Category\\{s}", .{ cat_base, cat_text }) catch continue;
        deleteKeyIfEmpty(win32.HKEY_LOCAL_MACHINE, cat_parent);
        // Category\Item\{clsid}\{cat}, then our own {clsid} parent — that one is
        // ours alone, so it goes as soon as its last leaf is gone.
        var ki: [512]u8 = undefined;
        const item_key = std.fmt.bufPrint(&ki, "{s}\\Item\\{s}\\{s}", .{ cat_base, clsid_text, cat_text }) catch continue;
        deleteTree(win32.HKEY_LOCAL_MACHINE, item_key);
        var ip: [512]u8 = undefined;
        const item_parent = std.fmt.bufPrint(&ip, "{s}\\Item\\{s}", .{ cat_base, clsid_text }) catch continue;
        deleteKeyIfEmpty(win32.HKEY_LOCAL_MACHINE, item_parent);
    }
    log.write("register: pruned {d} legacy categories", .{tsf.LEGACY_CATEGORIES.len});
}

/// Registry fallback: the exact key layout CTF reads when the COM objects are
/// not available (same layout Microsoft's own TIPs use).
fn registerWithRegistry(dll_path: []const u8) void {
    // `dll_path` is only used by the COM class registration; the language
    // profile deliberately carries no icon file.
    _ = dll_path;
    var gt: [40]u8 = undefined;
    const clsid_text = guidText(&gt, &tsf.CLSID_MarinTextService);
    var pt: [40]u8 = undefined;
    const profile_text = guidText(&pt, &tsf.GUID_PROFILE_MarinIME);

    for (LANGIDS) |langid| {
        var buf: [320]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "SOFTWARE\\Microsoft\\CTF\\TIP\\{s}\\LanguageProfile\\0x{X:0>8}\\{s}", .{ clsid_text, langid, profile_text }) catch continue;
        const hk = createKey(win32.HKEY_LOCAL_MACHINE, key) orelse continue;
        setSz(hk, win32.L("Description"), "MarinIME");
        setDword(hk, win32.L("Enable"), 1);
        _ = win32.RegCloseKey(hk);
        // Icon + no SubstituteLayout, same shape as the Microsoft TIPs.
        setIconValues(win32.HKEY_LOCAL_MACHINE, key);
        deleteValue(win32.HKEY_LOCAL_MACHINE, key, "SubstituteLayout");
    }

    var buf2: [320]u8 = undefined;
    const cat_base = std.fmt.bufPrint(&buf2, "SOFTWARE\\Microsoft\\CTF\\TIP\\{s}\\Category", .{clsid_text}) catch return;
    for (tsf.CATEGORIES) |c| {
        var cb: [40]u8 = undefined;
        const cat_text = guidText(&cb, &c);
        var kc: [512]u8 = undefined;
        const cat_key = std.fmt.bufPrint(&kc, "{s}\\Category\\{s}\\{s}", .{ cat_base, cat_text, clsid_text }) catch continue;
        if (createKey(win32.HKEY_LOCAL_MACHINE, cat_key)) |hk| _ = win32.RegCloseKey(hk);
        var ki: [512]u8 = undefined;
        const item_key = std.fmt.bufPrint(&ki, "{s}\\Item\\{s}\\{s}", .{ cat_base, clsid_text, cat_text }) catch continue;
        if (createKey(win32.HKEY_LOCAL_MACHINE, item_key)) |hk| _ = win32.RegCloseKey(hk);
    }
}

// ---------------------------------------------------------------------------
// COM DLL exports
// ---------------------------------------------------------------------------

pub export fn DllRegisterServer() callconv(.winapi) HRESULT {
    const dll_path = modulePath();
    if (dll_path.len == 0) return tsf.E_UNEXPECTED;

    if (!registerComClass(dll_path)) return tsf.E_UNEXPECTED;

    // The first (broken) build registered a profile whose GUID was the CLSID.
    // Remove it so only GUID_PROFILE_MarinIME remains.
    var legacy_buf: [320]u8 = undefined;
    var lgt: [40]u8 = undefined;
    const lclsid = guidText(&lgt, &tsf.CLSID_MarinTextService);
    const legacy_key = std.fmt.bufPrint(&legacy_buf, "SOFTWARE\\Microsoft\\CTF\\TIP\\{s}\\LanguageProfile\\0x00000804\\{s}", .{ lclsid, lclsid }) catch "";
    if (legacy_key.len > 0) deleteTree(win32.HKEY_LOCAL_MACHINE, legacy_key);

    // Older builds also registered an en-US profile. Chinese-only is the
    // intended shape, so remove that whole language subtree on every register.
    var en_buf: [320]u8 = undefined;
    const en_key = std.fmt.bufPrint(&en_buf, "SOFTWARE\\Microsoft\\CTF\\TIP\\{s}\\LanguageProfile\\0x{X:0>8}", .{ lclsid, tsf.LANGID_EN_US }) catch "";
    if (en_key.len > 0) deleteTree(win32.HKEY_LOCAL_MACHINE, en_key);

    if (!registerWithTsf(dll_path)) {
        // COM path unavailable: write the CTF keys directly so the profile and
        // the keyboard category still exist.
        registerWithRegistry(dll_path);
    }

    // Self-heal an install made by the 16-category build: remove the eight
    // extra category registrations in both the COM store and HKLM. Runs after
    // either path above so it cannot be skipped by an early return.
    pruneLegacyCategories();

    // Final profile hygiene, whichever path ran:
    //   - drop SubstituteLayout. An earlier build wrote 0x08040804 here, which
    //     makes the profile claim it substitutes zh-CN's own layout. That
    //     collides with the language's Preload entry and stops Win+Space from
    //     showing the switcher at all. No Microsoft TIP has this value.
    //   - make sure the icon values point at a DLL that has icon resources.
    {
        var key_buf: [320]u8 = undefined;
        var pgt: [40]u8 = undefined;
        const pclsid = guidText(&pgt, &tsf.CLSID_MarinTextService);
        var ppt: [40]u8 = undefined;
        const pprofile = guidText(&ppt, &tsf.GUID_PROFILE_MarinIME);
        if (std.fmt.bufPrint(&key_buf, "SOFTWARE\\Microsoft\\CTF\\TIP\\{s}\\LanguageProfile\\0x{X:0>8}\\{s}", .{ pclsid, tsf.LANGID_ZH_CN, pprofile })) |path| {
            deleteValue(win32.HKEY_LOCAL_MACHINE, path, "SubstituteLayout");
            setIconValues(win32.HKEY_LOCAL_MACHINE, path);
        } else |_| {}
    }

    // Both paths above only touch HKLM. The per-user list is what Win+Space
    // reads, so it has to be written explicitly or the IME stays invisible.
    enableInUserProfile();

    return tsf.S_OK;
}

pub export fn DllUnregisterServer() callconv(.winapi) HRESULT {
    const co = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED);
    defer if (co == win32.S_OK) win32.CoUninitialize();

    var mgr_raw: tsf.LPVOID = null;
    if (CoCreateInstance(&CLSID_TF_InputProcessorProfiles, null, CLSCTX_INPROC_SERVER, &IID_ITfInputProcessorProfileMgr, &mgr_raw) == tsf.S_OK and mgr_raw != null) {
        const mgr: *ITfInputProcessorProfileMgr = @ptrCast(@alignCast(mgr_raw.?));
        for (LANGIDS_ALL) |langid| {
            _ = mgr.*.UnregisterProfile(mgr, &tsf.CLSID_MarinTextService, langid, &tsf.GUID_PROFILE_MarinIME, 0);
        }
        _ = mgr.*.Release(mgr);
    }

    var cat_raw: tsf.LPVOID = null;
    if (CoCreateInstance(&CLSID_TF_CategoryMgr, null, CLSCTX_INPROC_SERVER, &IID_ITfCategoryMgr, &cat_raw) == tsf.S_OK and cat_raw != null) {
        const cat: *ITfCategoryMgr = @ptrCast(@alignCast(cat_raw.?));
        for (tsf.CATEGORIES) |c| {
            _ = cat.*.UnregisterCategory(cat, &tsf.CLSID_MarinTextService, &c, &tsf.CLSID_MarinTextService);
        }
        _ = cat.*.Release(cat);
    }

    // The 16-category build left eight more behind; CATEGORIES no longer
    // contains them, so walk the legacy list explicitly.
    pruneLegacyCategories();

    var gt: [40]u8 = undefined;
    const clsid_text = guidText(&gt, &tsf.CLSID_MarinTextService);
    var path_buf: [256]u8 = undefined;
    const clsid_key = std.fmt.bufPrint(&path_buf, "CLSID\\{s}", .{clsid_text}) catch return tsf.S_OK;
    var wkey: [512]u16 = undefined;
    const w = wide(&wkey, clsid_key);
    _ = win32.RegDeleteTreeW(win32.HKEY_CLASSES_ROOT, w.ptr);

    var tip_buf: [320]u8 = undefined;
    const tip_key = std.fmt.bufPrint(&tip_buf, "SOFTWARE\\Microsoft\\CTF\\TIP\\{s}", .{clsid_text}) catch return tsf.S_OK;
    var wtip: [512]u16 = undefined;
    const wt = wide(&wtip, tip_key);
    _ = win32.RegDeleteTreeW(win32.HKEY_LOCAL_MACHINE, wt.ptr);

    // Drop the per-user list entry as well, otherwise Win+Space keeps offering
    // an IME whose DLL no longer exists.
    var pt: [40]u8 = undefined;
    const profile_text = guidText(&pt, &tsf.GUID_PROFILE_MarinIME);
    var name_buf: [128]u8 = undefined;
    if (std.fmt.bufPrint(&name_buf, "{X:0>4}:{s}{s}", .{ tsf.LANGID_ZH_CN, clsid_text, profile_text })) |name| {
        var wname: [128]u16 = undefined;
        const wn = wide(&wname, name);
        var lk: [512]u16 = undefined;
        const wl = wide(&lk, "Control Panel\\International\\User Profile\\zh-Hans-CN");
        _ = win32.RegDeleteKeyValueW(win32.HKEY_CURRENT_USER, wl.ptr, wn.ptr);
    } else |_| {}

    return tsf.S_OK;
}
