//! Windows TSF (Text Services Framework) text service — the thin adapter.
//!
//! The service is a COM in-proc server registered as a *keyboard TIP*. CTF
//! (ctfmon.exe) creates it inside the focused application, calls
//! `ITfTextInputProcessor::Activate`, and from then on routes every keystroke
//! through the advised `ITfKeyEventSink`.
//!
//! Composition is edited the way TSF requires: never by writing to the screen
//! buffer directly, but through an edit session on the focused `ITfContext`.
//! The session is **asynchronous** (`TF_ES_ASYNC | TF_ES_READWRITE`): a
//! synchronous session crashes immersive hosts (Win11 Notepad and friends)
//! whose text store lives across a process boundary — textinputframework.dll
//! faults inside the host. Because the callback then runs *after* `OnKeyDown`
//! returned, each request allocates its own `EditSession` carrying the text;
//! the service's own sub-objects cannot be reused for that.
//! Inside `DoEditSession` the service starts an `ITfComposition`
//! over the current selection and calls `ITfRange::SetText`. Committing ends
//! the composition with the chosen text; cancelling ends it with an empty
//! string.
//!
//! # Why this file has no dictionaries
//!
//! A TIP is loaded *into the application*, so a 64-bit DLL never runs inside a
//! 32-bit host (32-bit Chrome, QQ, WeChat). The usual fix is two complete
//! builds. Instead this file keeps only the TSF plumbing and asks
//! `marin_engine.exe` (x64) for candidates over a named pipe — see
//! `protocol.zig`. Everything below is bitness-independent, so the x86 build
//! is the same source with a different target and no duplicated language data.
//!
//! What stays here on purpose: the reading buffer, the candidate list, the
//! selection, and the candidate window. All of them need the focused context —
//! the caret position for the window comes from `ITfContextView::GetTextExt`,
//! which only exists in this process. Moving them out would cost a second
//! round trip per keystroke and make the window lag the caret.
//!
//! Every GUID and every vtable slot order below is the one from msctf.idl. An
//! earlier revision of this file used invented IIDs and invented vtable
//! layouts, so CTF's `QueryInterface` for `IID_ITfTextInputProcessor` failed
//! and no key event ever reached the service — the IME produced no
//! composition and no candidate window.

const std = @import("std");
const builtin = @import("builtin");
const cw = @import("candidate_window.zig");
const keymap = @import("keymap.zig");
const log = @import("log.zig");
const pipe = @import("pipe.zig");
const proto = @import("protocol.zig");
const settings = @import("settings.zig");
const variant = @import("variant.zig");
const win32 = @import("win32.zig");

pub const is_windows = builtin.os.tag == .windows;

// ---------------------------------------------------------------------------
// COM / TSF scalar types
// ---------------------------------------------------------------------------
pub const HRESULT = i32;
pub const ULONG = u32;
pub const BOOL = i32;
pub const DWORD = u32;
pub const WORD = u16;
pub const LONG = i32;

pub const S_OK: HRESULT = 0;
pub const S_FALSE: HRESULT = 1;
pub const E_FAIL: HRESULT = @bitCast(@as(u32, 0x80004005));
pub const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));
pub const E_NOTIMPL: HRESULT = @bitCast(@as(u32, 0x80004001));
pub const E_INVALIDARG: HRESULT = @bitCast(@as(u32, 0x80070057));
pub const E_OUTOFMEMORY: HRESULT = @bitCast(@as(u32, 0x8007000E));
pub const E_UNEXPECTED: HRESULT = @bitCast(@as(u32, 0x8000FFFF));

pub const TRUE: BOOL = 1;
pub const FALSE: BOOL = 0;

pub const TfClientId = u32;
pub const TfEditCookie = u32;

/// TF_DEFAULT_SELECTION (TS_DEFAULT_SELECTION)
pub const TF_DEFAULT_SELECTION: ULONG = 0xFFFF_FFFF;
/// TF_ANCHOR_START
pub const TF_ANCHOR_START: i32 = 0;
/// TF_ANCHOR_END
pub const TF_ANCHOR_END: i32 = 1;
/// TF_AE_END — the active sel end flag for TF_SELECTION.style.ase.
pub const TF_AE_END: i32 = 2;
/// TF_ES_ASYNC | TF_ES_READWRITE (msctf.idl: TF_ES_SYNC=0x1, TF_ES_READ=0x2,
/// TF_ES_READWRITE=0x6, TF_ES_ASYNC=0x8). Async is not optional here — see
/// the file header. The sync flag crashes immersive hosts.
pub const TF_ES_ASYNC_READWRITE: DWORD = 0x8 | 0x6;

pub const Guid = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,

    pub fn make(l: u32, w1: u16, w2: u16, b: [8]u8) Guid {
        return .{ .data1 = l, .data2 = w1, .data3 = w2, .data4 = b };
    }

    pub fn eql(self: *const Guid, other: *const Guid) bool {
        return self.data1 == other.data1 and self.data2 == other.data2 and
            self.data3 == other.data3 and std.mem.eql(u8, &self.data4, &other.data4);
    }
};

pub const REFIID = *const Guid;
pub const REFCLSID = *const Guid;
pub const LPVOID = ?*anyopaque;

// ---------------------------------------------------------------------------
// IIDs — all values from msctf.idl / the live registry on this machine.
// ---------------------------------------------------------------------------
pub const IID_IUnknown = Guid.make(0x00000000, 0x0000, 0x0000, .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 });
pub const IID_IClassFactory = Guid.make(0x00000001, 0x0000, 0x0000, .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 });

pub const IID_ITfTextInputProcessor = Guid.make(0xAA80E7F7, 0x2021, 0x11D2, .{ 0x93, 0xE0, 0x00, 0x60, 0xB0, 0x67, 0xB8, 0x6E });
pub const IID_ITfKeyEventSink = Guid.make(0xAA80E7F5, 0x2021, 0x11D2, .{ 0x93, 0xE0, 0x00, 0x60, 0xB0, 0x67, 0xB8, 0x6E });
pub const IID_ITfEditSession = Guid.make(0xAA80E803, 0x2021, 0x11D2, .{ 0x93, 0xE0, 0x00, 0x60, 0xB0, 0x67, 0xB8, 0x6E });
pub const IID_ITfThreadMgr = Guid.make(0xAA80E801, 0x2021, 0x11D2, .{ 0x93, 0xE0, 0x00, 0x60, 0xB0, 0x67, 0xB8, 0x6E });
pub const IID_ITfKeystrokeMgr = Guid.make(0xAA80E7F0, 0x2021, 0x11D2, .{ 0x93, 0xE0, 0x00, 0x60, 0xB0, 0x67, 0xB8, 0x6E });
pub const IID_ITfContext = Guid.make(0xAA80E7FD, 0x2021, 0x11D2, .{ 0x93, 0xE0, 0x00, 0x60, 0xB0, 0x67, 0xB8, 0x6E });
pub const IID_ITfRange = Guid.make(0xAA80E7FF, 0x2021, 0x11D2, .{ 0x93, 0xE0, 0x00, 0x60, 0xB0, 0x67, 0xB8, 0x6E });

pub const IID_ITfContextComposition = Guid.make(0xD40C8AAE, 0xAC92, 0x4FC7, .{ 0x9A, 0x11, 0x0E, 0xE0, 0xE2, 0x3A, 0xA3, 0x9B });
pub const IID_ITfComposition = Guid.make(0x20168D64, 0x5A8F, 0x4A5A, .{ 0xB7, 0xBD, 0xCF, 0xA2, 0x9F, 0x4D, 0x0F, 0xD9 });
/// QI'd on ITfContext. `InsertTextAtSelection(TF_IAS_QUERYONLY)` is how a
/// composition is started: it yields the insertion-point range without
/// touching the document. `GetSelection` cannot replace it — it returns zero
/// selections in contexts that have no explicit selection (many edit controls),
/// and every composition would then be silently dropped.
pub const IID_ITfInsertAtSelection = Guid.make(0x55CE16BA, 0x3014, 0x41C1, .{ 0x9C, 0xEB, 0xFA, 0xDE, 0x14, 0x46, 0xAC, 0x6C });
/// QI'd on ITfContext for the per-context compartments (keyboard-disabled
/// flag of password boxes).
pub const IID_ITfCompartmentMgr = Guid.make(0x7DCF57AC, 0x18AD, 0x438B, .{ 0x82, 0x4D, 0x97, 0x9B, 0xFF, 0xB7, 0x4B, 0x7C });
pub const IID_ITfCompartment = Guid.make(0xBB08F7A9, 0x607A, 0x4384, .{ 0x86, 0x23, 0x05, 0x68, 0x92, 0xB6, 0x43, 0x71 });
pub const IID_ITfContextView = Guid.make(0x2433BF8E, 0x0F9B, 0x435C, .{ 0xBA, 0x2C, 0x18, 0x06, 0x11, 0x97, 0x8C, 0x30 });
pub const IID_ITfCompositionSink = Guid.make(0xA781718C, 0x579A, 0x4B15, .{ 0xA2, 0x80, 0x32, 0xB8, 0x57, 0x7A, 0xCC, 0x5E });
/// Sink for thread-level focus. `ITfKeyEventSink::OnSetFocus` fires on
/// document changes only; switching to another *application* fires
/// `OnKillThreadFocus` and never reaches `OnSetFocus`. Both paths must land
/// in the same handler or an open reading survives a window switch.
pub const IID_ITfThreadFocusSink = Guid.make(0xC0F1DB0C, 0x3A20, 0x405C, .{ 0xA3, 0x03, 0x96, 0xB6, 0x01, 0x0A, 0x88, 0x5F });
/// msctf.idl: uuid(2af2d06a-dd5b-4927-a0b4-54f19c91fade). Context-level sink,
/// advised on the ITfContext's ITfSource. OnLayoutChange fires when the
/// document layout (caret move, scroll, text reflow) changes — the signal that
/// lets the candidate window follow the caret when it moves without a keystroke.
pub const IID_ITfTextLayoutSink = Guid.make(0x2AF2D06A, 0xDD5B, 0x4927, .{ 0xA0, 0xB4, 0x54, 0xF1, 0x9C, 0x91, 0xFA, 0xDE });
/// msctf.idl: uuid(743abd5f-f26d-48df-8cc5-238492419b64). Advised on a
/// *compartment's* ITfSource. `OnChange(rguid)` is the only way a TIP learns
/// that the system flipped a thread compartment, and that includes Ctrl+Space:
/// msctf treats it as its own "输入法/非输入法切换" hotkey and never dispatches
/// that keydown to an ITfKeyEventSink (see `adviseCompartments`).
///
/// The last three groups used to read `FC2E-4EB5-8FAB-966738E8C78B` — invented,
/// not copied from msctf.h. Every AdviseSink on a compartment answered
/// TF_E_NOOBJECT (0x80040202) because of it, which is why Ctrl+Space did
/// nothing at all until 2026-10-31. Cross-checked against windows-0.58.0
/// (`define_interface!(ITfCompartmentEventSink, …, 0x743abd5f_f26d_48df_8cc5_238492419b64)`).
pub const IID_ITfCompartmentEventSink = Guid.make(0x743ABD5F, 0xF26D, 0x48DF, .{ 0x8C, 0xC5, 0x23, 0x84, 0x92, 0x41, 0x9B, 0x64 });
/// The source interface the thread manager exposes; used to advise the
/// thread focus sink above.
pub const IID_ITfSource = Guid.make(0x4EA48A35, 0x60AE, 0x446F, .{ 0x8F, 0xD6, 0xE6, 0xA8, 0xD8, 0x24, 0x59, 0xF7 });
/// `IID_IAgileObject` (objidl.h). Answering it is what makes msctf accept a
/// sink handed to a *compartment's* ITfSource: the compartment lives in the
/// CTF apartment, so the sink has to be marshal-free or the advise fails with
/// TF_E_NOOBJECT (0x80040202 — measured 2026-10-31, see `adviseCompartments`).
pub const IID_IAgileObject = Guid.make(0x94EA2B94, 0xE9CC, 0x49E0, .{ 0xC0, 0xFF, 0xEE, 0x64, 0xCA, 0x8F, 0x5B, 0x90 });

// ---------------------------------------------------------------------------
// Language bar item — the 中/英 indicator in the taskbar tray (bottom-right).
//
// Values from the windows-0.58.0 crate metadata, which is generated from the
// Windows SDK (msctf.idl / ctfutb.h). The shape follows the working
// third-party TIP windows-chewing-tsf (GPL-3.0), whose tray button these
// definitions were cross-checked against.
//
// Windows 8+ displays only the FIRST item whose GetInfo returns
// GUID_LBI_INPUTMODE (documented on ITfLangBarItemMgr::AddItem), so this GUID
// is not a choice — it is the only slot a third-party IME may show in.
// ---------------------------------------------------------------------------
pub const IID_ITfLangBarItem = Guid.make(0x73540D69, 0xEDEB, 0x4EE9, .{ 0x96, 0xC9, 0x23, 0xAA, 0x30, 0xB2, 0x59, 0x16 });
pub const IID_ITfLangBarItemButton = Guid.make(0x28C7F1D0, 0xDE25, 0x11D2, .{ 0xAF, 0xDD, 0x00, 0x10, 0x5A, 0x27, 0x99, 0xB5 });
pub const IID_ITfLangBarItemMgr = Guid.make(0xBA468C55, 0x9956, 0x4FB1, .{ 0xA5, 0x9D, 0x52, 0xA7, 0xDD, 0x7C, 0xC6, 0xAA });
pub const IID_ITfLangBarItemSink = Guid.make(0x57DBE1A0, 0xDE25, 0x11D2, .{ 0xAF, 0xDD, 0x00, 0x10, 0x5A, 0x27, 0x99, 0xB5 });
pub const CLSID_TF_LangBarItemMgr = Guid.make(0xB9931692, 0xA2B3, 0x4FAB, .{ 0xBF, 0x33, 0x9E, 0xC6, 0xF9, 0xFB, 0x96, 0xAC });
pub const GUID_LBI_INPUTMODE = Guid.make(0x2C77A81E, 0x41CC, 0x4178, .{ 0xA3, 0xA7, 0x5F, 0x8A, 0x98, 0x75, 0x68, 0xE6 });

/// A text button (what the 中/英 indicator is) that is also shown in the
/// taskbar tray — the "bottom-right corner" the user compares MarinIME against.
pub const TF_LBI_STYLE_BTN_BUTTON: DWORD = 0x0001_0000;
/// ctfutb.h: TF_LBI_STYLE_BTN_MENU = 0x20000. Without it the shell never calls
/// InitMenu, so right-clicking the 中/英 tile opens no menu.
pub const TF_LBI_STYLE_BTN_MENU: DWORD = 0x0002_0000;
pub const TF_LBI_STYLE_SHOWNINTRAY: DWORD = 0x0000_0002;
/// ctfutb.h: TF_LBI_STYLE_TEXTCOLORICON = 0x20. "The item is drawn with the
/// system text color instead of an icon." This is the flag that makes a tile
/// render `GetText` — a text tile without it has no icon and no text, so the
/// indicator draws an empty box (the "item added, nothing appears" state of
/// 2026-10-23). Microsoft Pinyin's 中/英 tile carries it.
pub const TF_LBI_STYLE_TEXTCOLORICON: DWORD = 0x0000_0020;
pub const TF_LBI_STATUS_HIDDEN: DWORD = 0x0000_0001;
pub const TF_LBI_STATUS_DISABLED: DWORD = 0x0000_0002;
/// "Something about the item changed" flags passed to ITfLangBarItemSink::
/// OnUpdate. TF_LBI_ICON forces the language bar to re-query the item, which
/// is how a new 中/英 label (and icon) reaches the tray.
pub const TF_LBI_ICON: DWORD = 0x0000_0001;
/// ctfutb.h: the item's text changed — re-query `GetText`.
pub const TF_LBI_TEXT: DWORD = 0x0000_0002;
pub const TF_LBI_STATUS: DWORD = 0x0001_0000;
pub const TF_LBI_CLK_RIGHT: i32 = 1;
pub const TF_LBI_CLK_LEFT: i32 = 2;

/// Set on a context compartment when the host disabled the keyboard for it —
/// a password box. Non-zero means every key must pass through untouched and
/// no composition may be started (TSF requires keyboard TIPs to honor this;
/// Chromium sets it on password fields).
pub const GUID_COMPARTMENT_KEYBOARD_DISABLED = Guid.make(0x71A5B253, 0x1951, 0x466B, .{ 0x9F, 0xBC, 0x9C, 0x88, 0x08, 0xFA, 0x84, 0xF2 });
/// Same meaning, set by hosts that provide an empty context (no text store).
pub const GUID_COMPARTMENT_EMPTYCONTEXT = Guid.make(0xD7487DBF, 0x804E, 0x41C5, .{ 0x89, 0x4D, 0xAD, 0x96, 0xFD, 0x4E, 0xEA, 0x13 });

/// The 中/英 conversion-mode compartment of the *thread* (obtained by QI'ing
/// the thread manager to ITfCompartmentMgr). This is the value Windows
/// renders: the little input-mode badge near the caret, the language bar and
/// the taskbar indicator all follow it, and Ctrl+Space flips it. Without
/// writing it, a Shift tap changes a bool inside this DLL and nothing the user
/// can see — exactly the "no 中英切换" report of 2026-10-22.
///
/// GUID from the windows-0.58.0 crate metadata (ccf05dd8-4a87-11d7-a6e2-
/// 00065b84435c); same GUID family as GUID_TFCAT_TIPCAP_INPUTMODECOMPARTMENT
/// (ccf05dd7…) registered in CATEGORIES above.
pub const GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION = Guid.make(0xCCF05DD8, 0x4A87, 0x11D7, .{ 0xA6, 0xE2, 0x00, 0x06, 0x5B, 0x84, 0x43, 0x5C });
/// The IME on/off compartment the system's own 输入法/非输入法切换 (Ctrl+Space)
/// flips. Defined for reference; not written yet.
pub const GUID_COMPARTMENT_KEYBOARD_OPENCLOSE = Guid.make(0x58273AAD, 0x01BB, 0x4164, .{ 0x95, 0xC6, 0x75, 0x5B, 0xA0, 0xB5, 0x16, 0x2D });

/// `TF_CONVERSION_MODE_NATIVE`: the bit that means "native (Chinese) input".
/// Cleared = English/alphanumeric, set = Chinese. It is the only bit we
/// touch — half/full width and friends are preserved by read-modify-write.
pub const TF_CONVERSIONMODE_NATIVE: i32 = 0x0001;

/// `TF_IAS_QUERYONLY`: do not modify the document, but hand back the range
/// the insertion would occupy — the starting range for a composition.
pub const TF_IAS_QUERYONLY: DWORD = 0x2;
/// `VT_I4`, the only VARIANT type a compartment value ever has.
pub const VT_I4: u16 = 3;

/// Our COM class id. Also written to HKCR\CLSID by DllRegisterServer.
pub const CLSID_MarinTextService = Guid.make(0x7A1B4C9E, 0x2D3F, 0x4E5A, .{ 0x9B, 0x6C, 0x1D, 0x2E, 0x3F, 0x4A, 0x5B, 0x6C });
/// The language-profile id registered under the CLSID above.
pub const GUID_PROFILE_MarinIME = Guid.make(0x9E7C4B1A, 0x3D2F, 0x4E5A, .{ 0x8B, 0x6C, 0x1D, 0x2E, 0x3F, 0x4A, 0x5B, 0x6D });

/// GUID_TFCAT_TIP_KEYBOARD — without this category CTF never treats the class
/// as a keyboard input processor, so it is never activated by Win+Space.
pub const GUID_TFCAT_TIP_KEYBOARD = Guid.make(0x34745C63, 0xB2F0, 0x4784, .{ 0x8B, 0x67, 0x5E, 0x12, 0xC8, 0x70, 0x1A, 0x31 });

// ---------------------------------------------------------------------------
// Category registration set.
//
// The set below is byte-for-byte the same eight categories that QingJian
// (qingjian_tsf-0.2.1.dll) registers — the only third-party TSF IME verified
// working in this machine's Windows Terminal and Electron hosts. Every one of
// them is a standard keyboard-TIP capability:
//
//   34745C63  TIP_KEYBOARD                it is a keyboard TIP (key events)
//   49D2F9CE  TIPCAP_SECUREMODE           works on the secure desktop
//   49D2F9CF  TIPCAP_UIELEMENTENABLED     may show UI (candidate window)
//   CCF05DD7  TIPCAP_INPUTMODECOMPARTMENT understands the conversion-mode compartment
//   364215D9  TIPCAP_COMLESS              COM-less capable
//   13A016DF  TIPCAP_IMMERSIVESUPPORT     tested for immersive/Store apps
//   25504FB4  TIPCAP_SYSTRAYSUPPORT       system-tray input indicator
//   046B8C80  DISPLAYATTRIBUTEPROVIDER    provides display attributes
//
// Earlier builds registered 16, copying Rime Weasel: eight more that declare
// capabilities we do not implement (CATEGORY_OF_TIP, TIPCAP_WOW16,
// PROP_AUDIODATA, PROP_INKDATA, PROPSTYLE_*, DISPLAYATTRIBUTEPROPERTY). Those
// are listed in LEGACY_CATEGORIES below purely so DllRegisterServer can delete
// the keys the old builds wrote; they must NOT be registered again. See
// "Windows输入法规则.md" for the full comparison.
// ---------------------------------------------------------------------------

/// CATEGORY_OF_TIP. Registered by Rime Weasel and by the internal CTF TIP
/// {78CB5B0E-26ED-4FCC-854C-77E8F3D1AA80}, but NOT by Microsoft Pinyin and NOT
/// by QingJian. We do not implement it - see LEGACY_CATEGORIES.
pub const GUID_TFCAT_CATEGORY_OF_TIP = Guid.make(0x534C48C1, 0x0607, 0x4098, .{ 0xA5, 0x21, 0x4F, 0xC8, 0x99, 0xC7, 0x3E, 0x90 });
/// This is a keyboard TIP. Required for key events.
/// (constant is GUID_TFCAT_TIP_KEYBOARD, declared above)
/// Works inside secure desktops (UAC prompts, Ctrl+Alt+Del screen). Without
/// it the TIP does not activate there.
pub const GUID_TFCAT_TIPCAP_SECUREMODE = Guid.make(0x49D2F9CE, 0x1F5E, 0x11D7, .{ 0xA6, 0xD3, 0x00, 0x06, 0x5B, 0x84, 0x43, 0x5C });
/// Shows UI elements (our candidate window). Required for the UI to be usable.
pub const GUID_TFCAT_TIPCAP_UIELEMENTENABLED = Guid.make(0x49D2F9CF, 0x1F5E, 0x11D7, .{ 0xA6, 0xD3, 0x00, 0x06, 0x5B, 0x84, 0x43, 0x5C });
/// Understands the conversion-mode compartment (IME on/off state).
pub const GUID_TFCAT_TIPCAP_INPUTMODECOMPARTMENT = Guid.make(0xCCF05DD7, 0x4A87, 0x11D7, .{ 0xA6, 0xE2, 0x00, 0x06, 0x5B, 0x84, 0x43, 0x5C });
/// Can run "COM-less" in some hosts.
pub const GUID_TFCAT_TIPCAP_COMLESS = Guid.make(0x364215D9, 0x75BC, 0x11D7, .{ 0xA6, 0xEF, 0x00, 0x06, 0x5B, 0x84, 0x43, 0x5C });
/// Activatable on 16-bit tasks. Only Chinese Traditional DaYi
/// {E429B25A-E5D3-4D1F-9BE3-0C608477E3A1} registers this on this machine; we do
/// not implement it - see LEGACY_CATEGORIES.
pub const GUID_TFCAT_TIPCAP_WOW16 = Guid.make(0x364215DA, 0x75BC, 0x11D7, .{ 0xA6, 0xEF, 0x00, 0x06, 0x5B, 0x84, 0x43, 0x5C });
/// Tested for immersive/Store applications — required for the Win8+ Win+Space
/// switcher to activate the profile.
pub const GUID_TFCAT_TIPCAP_IMMERSIVESUPPORT = Guid.make(0x13A016DF, 0x560B, 0x46CD, .{ 0x94, 0x7A, 0x4C, 0x3A, 0xF1, 0xE0, 0xE3, 0x5D });
/// Appears in the system-tray input indicator.
pub const GUID_TFCAT_TIPCAP_SYSTRAYSUPPORT = Guid.make(0x25504FB4, 0x7BAB, 0x4BC1, .{ 0x9C, 0x69, 0xCF, 0x81, 0x89, 0x0F, 0x0E, 0xF5 });
/// Property/style/display-attribute categories. Registered by Weasel, but on
/// this machine only by non-keyboard TIPs: PROP_AUDIODATA by Speech
/// Recognition, PROP_INKDATA and PROPSTYLE_* by CPenIMX (pen input),
/// DISPLAYATTRIBUTEPROPERTY by the internal CTF TIP. We provide none of these
/// properties - see LEGACY_CATEGORIES.
pub const GUID_TFCAT_PROP_AUDIODATA = Guid.make(0x9B7BE3A9, 0xE8AB, 0x4D47, .{ 0xA8, 0xFE, 0x25, 0x4F, 0xA4, 0x23, 0x43, 0x6D });
pub const GUID_TFCAT_PROP_INKDATA = Guid.make(0x7C6A82AE, 0xB0D7, 0x4F14, .{ 0xA7, 0x45, 0x14, 0xF2, 0x8B, 0x00, 0x9D, 0x61 });
pub const GUID_TFCAT_PROPSTYLE_CUSTOM = Guid.make(0x24AF3031, 0x852D, 0x40A2, .{ 0xBC, 0x09, 0x89, 0x92, 0x89, 0x8C, 0xE7, 0x22 });
pub const GUID_TFCAT_PROPSTYLE_STATIC = Guid.make(0x565FB8D8, 0x6BD4, 0x4CA1, .{ 0xB2, 0x23, 0x0F, 0x2C, 0xCB, 0x8F, 0x4F, 0x96 });
pub const GUID_TFCAT_PROPSTYLE_STATICCOMPACT = Guid.make(0x85F9794B, 0x4D19, 0x40D8, .{ 0x88, 0x64, 0x4E, 0x74, 0x73, 0x71, 0xA6, 0x6D });
pub const GUID_TFCAT_DISPLAYATTRIBUTEPROVIDER = Guid.make(0x046B8C80, 0x1647, 0x40F7, .{ 0x9B, 0x21, 0xB9, 0x3B, 0x81, 0xAA, 0xBC, 0x1B });
pub const GUID_TFCAT_DISPLAYATTRIBUTEPROPERTY = Guid.make(0xB95F181B, 0xEA4C, 0x4AF1, .{ 0x80, 0x56, 0x7C, 0x32, 0x1A, 0xBB, 0xB0, 0x91 });

/// The complete category registration set for this TIP. Used by the COM path
/// (ITfCategoryMgr::RegisterCategory), the registry fallback, and the
/// unregister path — one list, so the three can never drift apart.
pub const CATEGORIES = [_]Guid{
    GUID_TFCAT_TIP_KEYBOARD,
    GUID_TFCAT_TIPCAP_SECUREMODE,
    GUID_TFCAT_TIPCAP_UIELEMENTENABLED,
    GUID_TFCAT_TIPCAP_INPUTMODECOMPARTMENT,
    GUID_TFCAT_TIPCAP_COMLESS,
    GUID_TFCAT_TIPCAP_IMMERSIVESUPPORT,
    GUID_TFCAT_TIPCAP_SYSTRAYSUPPORT,
    GUID_TFCAT_DISPLAYATTRIBUTEPROVIDER,
};

/// Categories written by builds before the QingJian alignment. Never
/// registered again; only ever deleted (see pruneLegacyCategories in
/// tsf_dll.zig). Without this list an old install keeps the stale keys
/// forever, because DllUnregisterServer only walks CATEGORIES.
pub const LEGACY_CATEGORIES = [_]Guid{
    GUID_TFCAT_CATEGORY_OF_TIP,
    GUID_TFCAT_TIPCAP_WOW16,
    GUID_TFCAT_PROP_AUDIODATA,
    GUID_TFCAT_PROP_INKDATA,
    GUID_TFCAT_PROPSTYLE_CUSTOM,
    GUID_TFCAT_PROPSTYLE_STATIC,
    GUID_TFCAT_PROPSTYLE_STATICCOMPACT,
    GUID_TFCAT_DISPLAYATTRIBUTEPROPERTY,
};

/// LANGID for zh-CN and en-US: the profile is registered under both so the
/// IME shows up whether the user's list is Chinese or English based.
pub const LANGID_ZH_CN: u16 = 0x0804;
pub const LANGID_EN_US: u16 = 0x0409;

// ---------------------------------------------------------------------------
// Host interfaces (the ones we call). Slot order follows msctf.idl exactly;
// unused slots are same-size placeholders.
// ---------------------------------------------------------------------------

/// An unused vtable slot: any function pointer is one machine word.
pub const Slot = *const fn () callconv(.winapi) void;

pub const IUnknownVtbl = extern struct {
    QueryInterface: *const fn (self: *IUnknown, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *IUnknown) callconv(.winapi) ULONG,
    Release: *const fn (self: *IUnknown) callconv(.winapi) ULONG,
};

pub const ITfThreadMgrVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfThreadMgr, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfThreadMgr) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfThreadMgr) callconv(.winapi) ULONG,
    Activate: Slot,
    Deactivate: Slot,
    CreateDocumentMgr: Slot,
    EnumDocumentMgrs: Slot,
    GetFocus: Slot,
    SetFocus: Slot,
    AssociateFocus: Slot,
    IsThreadFocus: Slot,
    GetFunctionProvider: Slot,
    EnumFunctionProviders: Slot,
    GetGlobalCompartment: Slot,
};

pub const ITfKeystrokeMgrVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfKeystrokeMgr, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfKeystrokeMgr) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfKeystrokeMgr) callconv(.winapi) ULONG,
    AdviseKeyEventSink: *const fn (self: *ITfKeystrokeMgr, tid: TfClientId, sink: ITfKeyEventSink, fForeground: BOOL) callconv(.winapi) HRESULT,
    UnadviseKeyEventSink: *const fn (self: *ITfKeystrokeMgr, tid: TfClientId) callconv(.winapi) HRESULT,
    GetForeground: Slot,
    TestKeyDown: Slot,
    TestKeyUp: Slot,
    KeyDown: Slot,
    KeyUp: Slot,
    GetPreservedKey: Slot,
    IsPreservedKey: Slot,
    PreserveKey: Slot,
    UnpreserveKey: Slot,
    SetPreservedKeyDescription: Slot,
    GetPreservedKeyDescription: Slot,
    SimulatePreservedKey: Slot,
};

/// TF_SELECTION: { ITfRange *range; TfActiveSelEnd ase; BOOL fInterimChar; }
pub const TF_SELECTION = extern struct {
    range: ?*ITfRange,
    ase: i32,
    fInterimChar: i32,
};

pub const ITfContextVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfContext, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfContext) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfContext) callconv(.winapi) ULONG,
    RequestEditSession: *const fn (self: *ITfContext, tid: TfClientId, pes: *ITfEditSession, dwFlags: DWORD, phrSession: *HRESULT) callconv(.winapi) HRESULT,
    InWriteSession: Slot,
    GetSelection: *const fn (self: *ITfContext, ec: TfEditCookie, ulIndex: ULONG, ulCount: ULONG, pSelection: [*]TF_SELECTION, pcFetched: *ULONG) callconv(.winapi) HRESULT,
    SetSelection: *const fn (self: *ITfContext, ec: TfEditCookie, ulCount: ULONG, pSelection: *const TF_SELECTION) callconv(.winapi) HRESULT,
    GetStart: Slot,
    GetEnd: Slot,
    GetActiveView: *const fn (self: *ITfContext, ppView: *?*ITfContextView) callconv(.winapi) HRESULT,
    EnumViews: Slot,
    GetStatus: Slot,
    GetProperty: Slot,
    GetAppProperty: Slot,
    TrackProperties: Slot,
    EnumProperties: Slot,
    GetDocumentMgr: Slot,
    CreateRangeBackup: Slot,
};

pub const ITfContextCompositionVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfContextComposition, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfContextComposition) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfContextComposition) callconv(.winapi) ULONG,
    StartComposition: *const fn (self: *ITfContextComposition, ecWrite: TfEditCookie, range: *ITfRange, sink: ?*anyopaque, ppComposition: *?*ITfComposition) callconv(.winapi) HRESULT,
    EnumCompositions: Slot,
    FindComposition: Slot,
    TakeOwnership: Slot,
};

pub const ITfRangeVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfRange, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfRange) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfRange) callconv(.winapi) ULONG,
    GetText: Slot,
    SetText: *const fn (self: *ITfRange, ec: TfEditCookie, dwFlags: DWORD, pchText: ?[*]const u16, cch: LONG) callconv(.winapi) HRESULT,
    GetFormattedText: Slot,
    GetEmbedded: Slot,
    InsertEmbedded: Slot,
    ShiftStart: Slot,
    ShiftEnd: Slot,
    ShiftStartToRange: Slot,
    ShiftEndToRange: Slot,
    ShiftStartRegion: Slot,
    ShiftEndRegion: Slot,
    IsEmpty: Slot,
    Collapse: *const fn (self: *ITfRange, ec: TfEditCookie, aPos: i32) callconv(.winapi) HRESULT,
    IsEqualStart: Slot,
    IsEqualEnd: Slot,
    CompareStart: Slot,
    CompareEnd: Slot,
    AdjustForInsert: Slot,
    GetGravity: Slot,
    SetGravity: Slot,
    /// A second range over the same span. Used to collapse a *copy* for the
    /// new selection while the composition keeps its original range.
    Clone: *const fn (self: *ITfRange, ppClone: *?*ITfRange) callconv(.winapi) HRESULT,
    GetContext: Slot,
};

pub const ITfCompositionVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfComposition, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfComposition) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfComposition) callconv(.winapi) ULONG,
    GetRange: *const fn (self: *ITfComposition, ppRange: *?*ITfRange) callconv(.winapi) HRESULT,
    ShiftStart: Slot,
    ShiftEnd: Slot,
    EndComposition: *const fn (self: *ITfComposition, ecWrite: TfEditCookie) callconv(.winapi) HRESULT,
};

pub const ITfContextViewVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfContextView, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfContextView) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfContextView) callconv(.winapi) ULONG,
    GetRangeFromPoint: Slot,
    GetTextExt: *const fn (self: *ITfContextView, ec: TfEditCookie, range: *ITfRange, rect: *win32.RECT, clipped: *BOOL) callconv(.winapi) HRESULT,
    GetScreenExt: *const fn (self: *ITfContextView, rect: *win32.RECT) callconv(.winapi) HRESULT,
    GetWnd: Slot,
};

pub const ITfTextInputProcessor = *const ITfTextInputProcessorVtbl;
pub const ITfKeyEventSink = *const ITfKeyEventSinkVtbl;
pub const ITfEditSession = *const ITfEditSessionVtbl;
pub const ITfCompositionSink = *const ITfCompositionSinkVtbl;
pub const ITfThreadFocusSink = *const ITfThreadFocusSinkVtbl;
pub const ITfTextLayoutSink = *const ITfTextLayoutSinkVtbl;
pub const ITfCompartmentEventSink = *const ITfCompartmentEventSinkVtbl;
pub const ITfSource = *const ITfSourceVtbl;
pub const ITfThreadMgr = *const ITfThreadMgrVtbl;
pub const ITfKeystrokeMgr = *const ITfKeystrokeMgrVtbl;
pub const ITfContext = *const ITfContextVtbl;
pub const ITfContextComposition = *const ITfContextCompositionVtbl;
pub const ITfRange = *const ITfRangeVtbl;
pub const ITfComposition = *const ITfCompositionVtbl;
pub const ITfContextView = *const ITfContextViewVtbl;
pub const ITfInsertAtSelection = *const ITfInsertAtSelectionVtbl;
pub const ITfCompartmentMgr = *const ITfCompartmentMgrVtbl;
pub const ITfCompartment = *const ITfCompartmentVtbl;
pub const IUnknown = *const IUnknownVtbl;
pub const IClassFactory = *const IClassFactoryVtbl;

pub const ITfTextInputProcessorVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfTextInputProcessor, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfTextInputProcessor) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfTextInputProcessor) callconv(.winapi) ULONG,
    Activate: *const fn (self: *ITfTextInputProcessor, ptim: ?*ITfThreadMgr, tid: TfClientId) callconv(.winapi) HRESULT,
    Deactivate: *const fn (self: *ITfTextInputProcessor) callconv(.winapi) HRESULT,
};

pub const ITfKeyEventSinkVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfKeyEventSink, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfKeyEventSink) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfKeyEventSink) callconv(.winapi) ULONG,
    OnSetFocus: *const fn (self: *ITfKeyEventSink, fForeground: BOOL) callconv(.winapi) HRESULT,
    OnTestKeyDown: *const fn (self: *ITfKeyEventSink, pic: ?*ITfContext, wParam: usize, lParam: isize, pfEaten: *BOOL) callconv(.winapi) HRESULT,
    OnTestKeyUp: *const fn (self: *ITfKeyEventSink, pic: ?*ITfContext, wParam: usize, lParam: isize, pfEaten: *BOOL) callconv(.winapi) HRESULT,
    OnKeyDown: *const fn (self: *ITfKeyEventSink, pic: ?*ITfContext, wParam: usize, lParam: isize, pfEaten: *BOOL) callconv(.winapi) HRESULT,
    OnKeyUp: *const fn (self: *ITfKeyEventSink, pic: ?*ITfContext, wParam: usize, lParam: isize, pfEaten: *BOOL) callconv(.winapi) HRESULT,
    OnPreservedKey: *const fn (self: *ITfKeyEventSink, pic: ?*ITfContext, rguid: REFIID, pfEaten: *BOOL) callconv(.winapi) HRESULT,
};

pub const ITfEditSessionVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfEditSession, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfEditSession) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfEditSession) callconv(.winapi) ULONG,
    DoEditSession: *const fn (self: *ITfEditSession, ec: TfEditCookie) callconv(.winapi) HRESULT,
};

pub const ITfCompositionSinkVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfCompositionSink, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfCompositionSink) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfCompositionSink) callconv(.winapi) ULONG,
    OnCompositionTerminated: *const fn (self: *ITfCompositionSink, ecWrite: TfEditCookie, pComposition: ?*ITfComposition) callconv(.winapi) HRESULT,
};

/// msctf.idl: ITfSource : IUnknown { AdviseSink(riid, punk, pdwCookie); UnadviseSink(dwCookie); }
pub const ITfSourceVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfSource, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfSource) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfSource) callconv(.winapi) ULONG,
    AdviseSink: *const fn (self: *ITfSource, riid: REFIID, punk: ?*anyopaque, pdwCookie: *DWORD) callconv(.winapi) HRESULT,
    UnadviseSink: *const fn (self: *ITfSource, dwCookie: DWORD) callconv(.winapi) HRESULT,
};

/// msctf.idl: ITfThreadFocusSink : IUnknown { OnSetThreadFocus(); OnKillThreadFocus(); }
pub const ITfThreadFocusSinkVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfThreadFocusSink, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfThreadFocusSink) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfThreadFocusSink) callconv(.winapi) ULONG,
    OnSetThreadFocus: *const fn (self: *ITfThreadFocusSink) callconv(.winapi) HRESULT,
    OnKillThreadFocus: *const fn (self: *ITfThreadFocusSink) callconv(.winapi) HRESULT,
};

/// msctf.idl: ITfTextLayoutSink : IUnknown { OnLayoutChange(pic, lcode, pView); }
/// TfLayoutCode: TF_LC_CREATE=0, TF_LC_CHANGE=1, TF_LC_DESTROY=2.
pub const ITfTextLayoutSinkVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfTextLayoutSink, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfTextLayoutSink) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfTextLayoutSink) callconv(.winapi) ULONG,
    OnLayoutChange: *const fn (self: *ITfTextLayoutSink, pic: ?*ITfContext, lcode: i32, pView: ?*ITfContextView) callconv(.winapi) HRESULT,
};

/// msctf.idl: ITfCompartmentEventSink : IUnknown { OnChange(rguid); }
/// One method, and it carries the compartment GUID — the same sink object is
/// advised once per compartment, so the GUID is how the callback tells which
/// one moved.
pub const ITfCompartmentEventSinkVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfCompartmentEventSink, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfCompartmentEventSink) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfCompartmentEventSink) callconv(.winapi) ULONG,
    OnChange: *const fn (self: *ITfCompartmentEventSink, rguid: REFIID) callconv(.winapi) HRESULT,
};

// ---------------------------------------------------------------------------
// Language bar item interfaces (ctfutb.h). Slot order verified against the
// windows-0.58.0 crate metadata (generated from the Windows SDK IDL).
// ---------------------------------------------------------------------------

/// ctfutb.h: TF_LANGBARITEMINFO — what GetInfo hands the language bar.
/// `szDescription` is the button label for a text button; `guidItem` MUST be
/// GUID_LBI_INPUTMODE or Windows 8+ ignores the item entirely.
pub const TF_LANGBARITEMINFO = extern struct {
    clsidService: Guid,
    guidItem: Guid,
    dwStyle: DWORD,
    ulSort: DWORD,
    szDescription: [32]u16,
};

/// ctfutb.h: ITfLangBarItem : IUnknown
/// { GetInfo; GetStatus; Show; GetTooltipString; }
pub const ITfLangBarItem = *const ITfLangBarItemVtbl;
pub const ITfLangBarItemVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfLangBarItem, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfLangBarItem) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfLangBarItem) callconv(.winapi) ULONG,
    GetInfo: *const fn (self: *ITfLangBarItem, pInfo: *TF_LANGBARITEMINFO) callconv(.winapi) HRESULT,
    GetStatus: *const fn (self: *ITfLangBarItem, pdwStatus: *DWORD) callconv(.winapi) HRESULT,
    Show: *const fn (self: *ITfLangBarItem, fShow: BOOL) callconv(.winapi) HRESULT,
    GetTooltipString: *const fn (self: *ITfLangBarItem, pbstrText: *win32.BSTR) callconv(.winapi) HRESULT,
};

/// ctfutb.h: ITfLangBarItemButton : ITfLangBarItem
/// { OnClick; InitMenu; OnMenuSelect; GetIcon; GetText; }
pub const ITfLangBarItemButton = *const ITfLangBarItemButtonVtbl;
pub const ITfLangBarItemButtonVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfLangBarItemButton, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfLangBarItemButton) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfLangBarItemButton) callconv(.winapi) ULONG,
    GetInfo: *const fn (self: *ITfLangBarItemButton, pInfo: *TF_LANGBARITEMINFO) callconv(.winapi) HRESULT,
    GetStatus: *const fn (self: *ITfLangBarItemButton, pdwStatus: *DWORD) callconv(.winapi) HRESULT,
    Show: *const fn (self: *ITfLangBarItemButton, fShow: BOOL) callconv(.winapi) HRESULT,
    GetTooltipString: *const fn (self: *ITfLangBarItemButton, pbstrText: *win32.BSTR) callconv(.winapi) HRESULT,
    OnClick: *const fn (self: *ITfLangBarItemButton, click: i32, pt: win32.POINT, prcArea: *const win32.RECT) callconv(.winapi) HRESULT,
    /// ITfMenu — the popup menu the language bar builds on right-click.
    InitMenu: *const fn (self: *ITfLangBarItemButton, pMenu: ?*const ITfMenu) callconv(.winapi) HRESULT,
    OnMenuSelect: *const fn (self: *ITfLangBarItemButton, wID: DWORD) callconv(.winapi) HRESULT,
    GetIcon: *const fn (self: *ITfLangBarItemButton, phIcon: *win32.HICON) callconv(.winapi) HRESULT,
    GetText: *const fn (self: *ITfLangBarItemButton, pbstrText: *win32.BSTR) callconv(.winapi) HRESULT,
};

/// msctf.idl: IID_ITfMenu = 6f8a98e4-aaa0-4f15-8c5b-07e0df0a3dd8.
/// ITfMenu : IUnknown { AddMenuItem; }. Only the first method is needed.
pub const ITfMenu = extern union {
    pub const VTable = extern struct {
        base: IUnknownVtbl,
        AddMenuItem: *const fn (
            self: *const ITfMenu,
            uId: u32,
            dwFlags: u32,
            hbmp: ?*anyopaque,
            hbmpMask: ?*anyopaque,
            pch: [*:0]const u16,
            cch: u32,
            ppMenu: ?*?*const ITfMenu,
        ) callconv(.winapi) HRESULT,
    };
    vtable: *const VTable,
};

/// ctfutb.h: ITfLangBarItemSink : IUnknown { OnUpdate(dwFlags); }
pub const ITfLangBarItemSink = *const ITfLangBarItemSinkVtbl;
pub const ITfLangBarItemSinkVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfLangBarItemSink, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfLangBarItemSink) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfLangBarItemSink) callconv(.winapi) ULONG,
    OnUpdate: *const fn (self: *ITfLangBarItemSink, dwFlags: DWORD) callconv(.winapi) HRESULT,
};

/// ctfutb.h: ITfLangBarItemMgr : IUnknown
/// { EnumItems; GetItem; AddItem; RemoveItem; AdviseItemSink; UnadviseItemSink;
///   GetItemFloatingRect; GetItemsStatus; GetItemNum; GetItems;
///   AdviseItemsSink; UnadviseItemsSink; }
pub const ITfLangBarItemMgr = *const ITfLangBarItemMgrVtbl;
pub const ITfLangBarItemMgrVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfLangBarItemMgr, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfLangBarItemMgr) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfLangBarItemMgr) callconv(.winapi) ULONG,
    EnumItems: Slot,
    GetItem: Slot,
    AddItem: *const fn (self: *ITfLangBarItemMgr, punk: ?*anyopaque) callconv(.winapi) HRESULT,
    RemoveItem: *const fn (self: *ITfLangBarItemMgr, punk: ?*anyopaque) callconv(.winapi) HRESULT,
    AdviseItemSink: Slot,
    UnadviseItemSink: Slot,
    GetItemFloatingRect: Slot,
    GetItemsStatus: Slot,
    GetItemNum: Slot,
    GetItems: Slot,
    AdviseItemsSink: Slot,
    UnadviseItemsSink: Slot,
};

pub const IClassFactoryVtbl = extern struct {
    QueryInterface: *const fn (self: *IClassFactory, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *IClassFactory) callconv(.winapi) ULONG,
    Release: *const fn (self: *IClassFactory) callconv(.winapi) ULONG,
    CreateInstance: *const fn (self: *IClassFactory, punkOuter: ?*anyopaque, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    LockServer: *const fn (self: *IClassFactory, fLock: BOOL) callconv(.winapi) HRESULT,
};

/// msctf.idl: ITfInsertAtSelection : IUnknown
/// { InsertTextAtSelection(ec, dwFlags, pchText, cch, ppRange);
///   InsertEmbeddedAtSelection(ec, dwFlags, pDataObject, ppRange); }
pub const ITfInsertAtSelectionVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfInsertAtSelection, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfInsertAtSelection) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfInsertAtSelection) callconv(.winapi) ULONG,
    InsertTextAtSelection: *const fn (self: *ITfInsertAtSelection, ec: TfEditCookie, dwFlags: DWORD, pchText: ?[*]const u16, cch: LONG, ppRange: *?*ITfRange) callconv(.winapi) HRESULT,
    InsertEmbeddedAtSelection: Slot,
};

/// msctf.idl: ITfCompartmentMgr : IUnknown
/// { GetCompartment(rguid, ppComp); ClearCompartment(tid, rguid); EnumCompartments(ppEnum); }
pub const ITfCompartmentMgrVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfCompartmentMgr, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfCompartmentMgr) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfCompartmentMgr) callconv(.winapi) ULONG,
    GetCompartment: *const fn (self: *ITfCompartmentMgr, rguid: *const Guid, ppComp: *?*ITfCompartment) callconv(.winapi) HRESULT,
    ClearCompartment: Slot,
    EnumCompartments: Slot,
};

/// msctf.idl: ITfCompartment : IUnknown { SetValue(tid, pvarValue); GetValue(pvarValue); }
pub const ITfCompartmentVtbl = extern struct {
    QueryInterface: *const fn (self: *ITfCompartment, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT,
    AddRef: *const fn (self: *ITfCompartment) callconv(.winapi) ULONG,
    Release: *const fn (self: *ITfCompartment) callconv(.winapi) ULONG,
    /// `tid` is our own client id (from ITfTextInputProcessor::Activate) — the
    /// write is attributed to this TIP, which is what lets msctf echo it back
    /// to the language bar and the input-mode badge.
    SetValue: *const fn (self: *ITfCompartment, tid: TfClientId, pvarValue: *const Variant) callconv(.winapi) HRESULT,
    GetValue: *const fn (self: *ITfCompartment, pvarValue: *Variant) callconv(.winapi) HRESULT,
};

/// VARIANT, only as far as reading a compartment value needs it: a 2-byte
/// tag, three reserved words, then a union. A compartment value is always
/// VT_I4, whose i32 sits at offset 8.
pub const Variant = extern struct {
    vt: u16,
    wReserved1: u16,
    wReserved2: u16,
    wReserved3: u16,
    payload: [16]u8,

    /// The value as i32 when the tag says VT_I4, else null.
    pub fn long(self: *const Variant) ?i32 {
        if (self.vt != VT_I4) return null;
        return std.mem.bytesToValue(i32, self.payload[0..4]);
    }

    /// A VT_I4 VARIANT — the only kind a compartment value ever has. Built
    /// zeroed so the tag words and the unused union bytes are all zero, which
    /// is what a hand-initialised VARIANT would look like.
    /// (Named `fromI32`, not `i4`: `i4` is a Zig primitive type and a method
    /// may not shadow it.)
    pub fn fromI32(value: i32) Variant {
        var v = std.mem.zeroes(Variant);
        v.vt = VT_I4;
        std.mem.writeInt(i32, v.payload[0..4], value, .little);
        return v;
    }
};

// ---------------------------------------------------------------------------
// Key classification
// ---------------------------------------------------------------------------
//
// The rule itself lives in `keymap.zig` so the adapter and the engine cannot
// drift apart. It is pure, which is what makes it unit-testable without COM,
// without a pipe and without a window station.

pub const Action = keymap.Action;

/// Adapter-side view of `keymap.keyAction`: this process owns the buffer and
/// the candidate count, so it can answer "is a reading open" exactly rather
/// than by proxy. That matters because TSF calls `OnTestKeyDown` before
/// `OnKeyDown` — the decision has to be made locally, with no round trip.
///
/// `english` is the 中英 conversion state (toggled by a Shift tap or by
/// Ctrl+Space). In English mode every key passes straight to the host — so
/// lowercase letters type directly instead of starting a pinyin reading — with
/// one exception: Ctrl+Space, which is the way back to Chinese.
///
/// `ctrl` is passed in for the same reason `shift` is: the decision is made in
/// OnTestKeyDown, before any round trip, so the modifier state has to travel
/// with the call.
fn classify(vk: u16, shift: bool, ctrl: bool, alt: bool, buffer_len: usize, cand_count: usize, english: bool) Action {
    // Ctrl+Space is the standard 中/英 hotkey — Microsoft Pinyin, Sogou and QQ
    // all eat it and flip their own mode, and the system does not toggle a
    // profile for a third-party TIP, so a TIP that does not handle it simply
    // swallows the shortcut. Checked before the English pass-all (in English
    // mode it is the only way back to Chinese) and before `keymap` (during a
    // composition a bare Space would commit the candidate instead).
    if (ctrl and vk == @as(u16, @truncate(win32.VK_SPACE))) return .toggle;
    if (english) return .pass;
    // Chinese mode turns `,` and `.` into full-width punctuation, the way every
    // Chinese IME does. Shift/Ctrl/Alt combos (`<` `>` and shortcuts) go to
    // the host.
    if (!shift and !ctrl and !alt) {
        if (vk == keymap.VK_OEM_COMMA) return .punct_comma;
        if (vk == keymap.VK_OEM_PERIOD) return .punct_period;
    }
    return keymap.keyAction(vk, shift, ctrl, alt, buffer_len != 0, cand_count != 0);
}

/// A Shift tap is reported as VK_SHIFT by classic hosts, but as VK_LSHIFT /
/// VK_RSHIFT by others. Checking only 0x10 left the detector unarmed there.
fn isShiftVk(vk: u16) bool {
    return vk == @as(u16, @truncate(win32.VK_SHIFT)) or vk == 0xA0 or vk == 0xA1;
}

// ---------------------------------------------------------------------------
// The text service
// ---------------------------------------------------------------------------

// Sized from the wire format: the adapter never holds more than the engine can
// answer for, so a candidate can never be silently truncated in transit.
const MAX_BUF: usize = proto.max_reading;
const MAX_CAND: usize = proto.max_candidates;
const MAX_TEXT: usize = proto.max_text;
/// 逐音节选字 bookkeeping: how many syllables one reading can hold, and the
/// longest single syllable the engine can report.
const MAX_PICKS: usize = 16;
const MAX_SYL: usize = 6;
/// Candidates that can carry a built-in 英/日 gloss — matches the engine's
/// `proto.max_translated`.
const MAX_TRANS: usize = proto.max_translated;

const Pending = enum { none, update, commit, cancel };

/// Live text-service objects. `DllCanUnloadNow` in tsf_dll.zig reads this
/// together with the factory count: without it the loader may unload the DLL
/// while a service object is still advised as a key-event sink, and every
/// later keystroke lands in freed memory.
pub var service_count: u32 = 0;

/// Conversion state shared by every text-service object alive on one thread.
///
/// Why this exists: msctf does **not** reuse a TIP object across profile
/// activations. Every time the MarinIME profile is (re)selected it calls
/// `DllGetClassObject` again and gets a brand-new `TextService`, while the
/// previous objects are released lazily — a host process routinely holds
/// several of them at once (10 were counted live in one Notepad on
/// 2026-10-22, two of them each owning a `MarinCandidateW` window). Keys are
/// routed to whichever instance msctf currently considers active, and that
/// choice flips at unpredictable moments.
///
/// With the reading inside the object, a keystroke landing on a freshly
/// created instance saw an empty buffer and opened no window — the candidate
/// box worked only for as long as msctf kept feeding the same object. That is
/// the "时好时坏" report. TSF's own scope for this state is the thread (one
/// thread manager per thread), so it lives in a `threadlocal`: every instance
/// on a thread drives one reading, one candidate list and one window, and
/// instances on different threads stay independent.
const Shared = struct {
    // The reading being converted, and the candidates the engine answered
    // with. `pool` backs `cand_view`; both are only read up to `cand_count`.
    buffer: [MAX_BUF]u8 = undefined,
    buffer_len: usize = 0,
    /// The reading as the composition shows it: the engine's segmented form
    /// when it sent one (`aw` → `a'w`), the raw buffer otherwise. A length of
    /// 0 means "nothing computed yet" and the edit session falls back to the
    /// buffer, so a reading typed before the engine answered still shows.
    display: [MAX_BUF]u8 = undefined,
    display_len: usize = 0,
    /// Letters the engine could not read yet — the last syllable is still
    /// being typed (`hewoz` → candidates for `hewo`, tail `z`). Appended to
    /// the committed text so a mid-word pick loses no keystroke.
    tail: [MAX_BUF]u8 = undefined,
    tail_len: usize = 0,
    /// 逐音节选字 (`+`). While on, the reading is converted one syllable at a
    /// time: `picked` holds the characters chosen so far, `buffer` the reading
    /// that is left, and `syl_len` the length of its first syllable.
    syl_mode: bool = false,
    syl_len: usize = 0,
    picked: [MAX_TEXT]u8 = undefined,
    picked_len: usize = 0,
    /// One entry per pick, so Backspace can put back both the character and
    /// the syllable it consumed.
    pick_text_len: [MAX_PICKS]usize = undefined,
    pick_syl_len: [MAX_PICKS]usize = undefined,
    pick_syl: [MAX_PICKS][MAX_SYL]u8 = undefined,
    pick_count: usize = 0,
    pool: [MAX_CAND][MAX_TEXT]u8 = undefined,
    cand_view: [MAX_CAND][]const u8 = undefined,
    /// True when that candidate already contains the unread tail (the engine
    /// completed the half-typed syllable itself). Parallel to `cand_view`.
    cand_tail_done: [MAX_CAND]bool = undefined,
    /// The candidate came out of the user dictionary, so Shift+digit may
    /// delete it. Parallel to `cand_view`.
    cand_user: [MAX_CAND]bool = undefined,
    /// Built-in 英/日 gloss, parallel to the first `MAX_TRANS` candidates.
    gloss_en: [MAX_TRANS][proto.max_gloss]u8 = undefined,
    gloss_en_len: [MAX_TRANS]u8 = undefined,
    gloss_ja: [MAX_TRANS][proto.max_gloss]u8 = undefined,
    gloss_ja_len: [MAX_TRANS]u8 = undefined,
    gloss_pos: [MAX_TRANS][proto.max_pos]u8 = undefined,
    gloss_pos_len: [MAX_TRANS]u8 = undefined,
    /// What the window draws, one entry per candidate on screen. Rebuilt on
    /// every `syncWindow` because it is a slice of the arrays above.
    gloss_view: [MAX_TRANS]cw.Gloss = undefined,
    cand_count: usize = 0,
    selection: usize = 0,
    /// Index of the first candidate on screen. The window shows `PAGE_ROWS`
    /// rows of the vertical list at a time; `-` / `+` move this, and it is
    /// what makes digit selection mean the row the user can actually see.
    page: usize = 0,
    commit_buf: [MAX_TEXT]u8 = undefined,
    commit_len: usize = 0,

    // Candidate window. `window_users` counts the instances that have laid a
    // claim on it: the window outlives any single instance and is closed only
    // when the last claimant dies.
    caret_x: i32 = 200,
    caret_y: i32 = 300,
    window: ?*cw.App = null,
    window_users: u32 = 0,
    use_window: bool = is_windows,

    // 中英 conversion state.
    // `english_mode` is the persistent toggle a Shift tap flips: off = Chinese
    // (letters start readings), on = English/ASCII (letters pass straight
    // through). `shift_down`/`shift_used` distinguish a bare Shift *tap*
    // (toggle) from Shift+key (uppercase / shortcut — no toggle): `shift_used`
    // is set the moment any non-Shift key lands while Shift is held, and a tap
    // is the only case where it is still false at Shift key-up.
    //
    // Shared because a tap can be armed by one instance and released by
    // another: with the detector inside the object the toggle was simply lost
    // whenever msctf switched instances between the down and the up.
    english_mode: bool = false,
    shift_down: bool = false,
    shift_used: bool = false,
    /// Set once the activation-time mode has been settled, so a later
    /// activation cannot undo a mode the user chose with a Shift tap.
    mode_known: bool = false,
    /// Set once the first keystroke has checked the compartment against our
    /// state (see the one-shot check in `onTestKeyDown`).
    mode_verified: bool = false,
    /// Last value read from the keyboard open/close compartment, or -1 when
    /// this thread has not read it yet. A fresh thread starts with the
    /// compartment closed (0), which must NOT be mistaken for "the user just
    /// pressed Ctrl+Space", so the first read only records the value and a
    /// later *change* is what gets adopted.
    system_open: i32 = -1,
    /// The engine's `click_seq` this thread has already adopted. A higher
    /// value in a reply means the user clicked the tray icon since we last
    /// looked, and this thread must follow — that is how a click on the
    /// bottom-right indicator reaches the window the user is typing in.
    click_seen: u32 = 0,

    /// 全角/半角 and 简中/繁体 adopted from the engine's reply. The engine
    /// stamps both on every reply, so a tray-menu toggle reaches every window
    /// through the poll it already runs. They are applied to committed text at
    /// the edit session, never to the reading or the candidates.
    width_full: bool = false,
    variant_trad: bool = false,

    // Engine tray-icon polling. The pipe is strictly synchronous
    // request→reply, so the engine cannot push "the tray was clicked" at us;
    // a thread timer asks instead. `SetTimer(null, …)` with a callback is
    // dispatched by the host's own message loop on this very thread, which is
    // the only place the TSF state may be touched — no extra thread, no
    // marshalling, no window.
    tray_timer: usize = 0,
    /// The instance the timer polls through. Refreshed on every activation
    /// and cleared in `destroy`, so it never outlives the object it points at
    /// (the timer itself is stopped before that).
    tray_svc: ?*TextService = null,

    // The focused context and the composition opened on it. The single
    // reference held here belongs to the thread, not to an instance: it is
    // dropped when the reading goes idle, and every edit session takes its
    // own reference before it is queued.
    context: ?*ITfContext = null,
    composition: ?*ITfComposition = null,

    /// How many instances on this thread are currently activated. The shared
    /// reading is torn down only when the last one goes, so one instance's
    /// `Deactivate` cannot wipe a reading another instance is still typing.
    active_users: u32 = 0,
    /// True while `writeComposition` is mid-update. Our own SetText fires
    /// OnLayoutChange re-entrantly; that path must not reposition the window
    /// (it has no edit cookie and would use the coarser GetCaretPos), because
    /// `writeComposition` repositions accurately right after via GetTextExt.
    /// Only genuine external layout changes (scroll, caret jump) set this false
    /// and therefore reach the OnLayoutChange handler.
    in_composition_update: bool = false,
    /// True when `caret_x/y` reflect the window that currently has focus.
    /// Reset on a context switch / focus gain, set again once an async
    /// GetTextExt has measured the real caret. While false the synchronous
    /// pre-draw in `onKeyDown` is skipped, so the box never appears at the
    /// previous window's spot on the first keystroke.
    position_fresh: bool = true,
};

threadlocal var shared: Shared = .{};

/// Copy what the composition should show into `shared.display`: the engine's
/// segmented reading when it sent one, the raw buffer otherwise (English
/// mode, an engine older than protocol v4, or a failed pipe call).
fn setDisplayFrom(src: []const u8) void {
    const n = @min(MAX_BUF, src.len);
    @memcpy(shared.display[0..n], src[0..n]);
    shared.display_len = n;
}

/// Copy a reply's candidates into the shared list. The texts point into
/// `shared.pool`, so they stay valid until the next conversion.
fn fillCandidates(rep: *const proto.Reply) void {
    const n = @min(@as(usize, rep.count), MAX_CAND);
    for (0..n) |idx| {
        const text = rep.text(idx);
        if (text.len == 0) continue;
        const k = @min(MAX_TEXT, text.len);
        @memcpy(shared.pool[idx][0..k], text[0..k]);
        shared.cand_view[idx] = shared.pool[idx][0..k];
        shared.cand_tail_done[idx] = rep.tailDone(idx);
        shared.cand_user[idx] = rep.isUserWord(idx);
        shared.cand_count = idx + 1;
    }
    // Glosses cover only the first `MAX_TRANS` candidates; the rest keep
    // whatever they had, but nothing reads past `cand_count`.
    for (0..MAX_TRANS) |idx| {
        const en = rep.enGloss(idx);
        const ja = rep.jaGloss(idx);
        const pos = rep.posOf(idx);
        const el: usize = @min(en.len, proto.max_gloss);
        @memcpy(shared.gloss_en[idx][0..el], en[0..el]);
        shared.gloss_en_len[idx] = @intCast(el);
        const jl: usize = @min(ja.len, proto.max_gloss);
        @memcpy(shared.gloss_ja[idx][0..jl], ja[0..jl]);
        shared.gloss_ja_len[idx] = @intCast(jl);
        const pl: usize = @min(pos.len, proto.max_pos);
        @memcpy(shared.gloss_pos[idx][0..pl], pos[0..pl]);
        shared.gloss_pos_len[idx] = @intCast(pl);
    }
}

/// Composition while converting syllable by syllable: the characters already
/// picked, then the reading that is left (`和'bi`).
fn setDisplayWithPicked(rest: []const u8) void {
    if (shared.picked_len == 0) {
        setDisplayFrom(rest);
        return;
    }
    var buf: [MAX_TEXT + MAX_BUF + 1]u8 = undefined;
    @memcpy(buf[0..shared.picked_len], shared.picked[0..shared.picked_len]);
    var n = shared.picked_len;
    if (rest.len > 0) {
        buf[n] = 0x27;
        n += 1;
        const k = @min(rest.len, buf.len - n);
        @memcpy(buf[n .. n + k], rest[0..k]);
        n += k;
    }
    setDisplayFrom(buf[0..n]);
}

pub const TextService = struct {
    // Interface fields: each holds a pointer to its static vtable, so the
    // address of the field is a valid COM `this` (first qword = vtable).
    unk: IUnknown,
    tip: ITfTextInputProcessor,
    kes: ITfKeyEventSink,
    tfs: ITfThreadFocusSink,
    cs: ITfCompositionSink,
    tls: ITfTextLayoutSink,
    ccs: ITfCompartmentEventSink,

    ref: ULONG,
    alloc: std.mem.Allocator,

    // TSF wiring. Per instance: each object advises its own sinks and holds
    // its own references, exactly as msctf expects.
    thread_mgr: ?*ITfThreadMgr,
    keystroke_mgr: ?*ITfKeystrokeMgr,
    client_id: TfClientId,
    active: bool,
    /// Thread focus subscription (advised on `ITfSource` from the thread
    /// manager in `activate`). Unadvised in `deactivate`.
    focus_source: ?*ITfSource,
    focus_cookie: DWORD,
    /// Per-context layout subscription (advised on the context's ITfSource in
    /// `setContext`). OnLayoutChange lets the candidate window follow the caret
    /// when it moves without a keystroke (scroll, caret jump). Unadvised in
    /// `deactivate` and whenever the context is replaced.
    layout_source: ?*ITfSource,
    layout_cookie: DWORD,
    /// Thread-compartment subscriptions (advised on each compartment's own
    /// ITfSource in `adviseCompartments`). Slot 0 = keyboard open/close (the
    /// one the system's Ctrl+Space flips), slot 1 = conversion mode (the 中/英
    /// tile of the input indicator). Unadvised in `deactivate`.
    mode_sources: [2]?*ITfSource,
    mode_cookies: [2]DWORD,
    /// Whether this instance has laid a claim on `shared.window`.
    owns_window: bool,

    // Conversion state (reading, candidates, window, 中英 mode) lives in
    // `shared` — see the comment on `Shared` for why. What stays here is the
    // engine connection: it is per instance so that one object's `Deactivate`
    // closing its pipe cannot cut the engine off under another live instance.
    client: ?pipe.Client,
    lang: proto.Lang,

    pub fn init(alloc: std.mem.Allocator) !*TextService {
        const self = try alloc.create(TextService);
        self.* = .{
            .unk = &text_service_iunknown_vt,
            .tip = &text_service_tip_vt,
            .kes = &text_service_kes_vt,
            .tfs = &text_service_tfs_vt,
            .cs = &text_service_cs_vt,
            .tls = &text_service_tls_vt,
            .ccs = &text_service_ccs_vt,
            .ref = 1,
            .alloc = alloc,
            .thread_mgr = null,
            .keystroke_mgr = null,
            .client_id = 0,
            .active = false,
            .focus_source = null,
            .focus_cookie = 0,
            .layout_source = null,
            .layout_cookie = 0,
            .mode_sources = .{ null, null },
            .mode_cookies = .{ 0, 0 },
            .client = null,
            .lang = .zh,
            .owns_window = false,
        };
        // The engine connection is opened lazily in `activate`: creating a
        // pipe client here would run before CTF has even decided to use us.
        service_count += 1;
        return self;
    }

    fn destroy(self: *TextService) void {
        service_count -= 1;
        if (self.client) |*c| c.close();
        self.client = null;
        // The tray timer polls through this pointer; it is stopped before an
        // instance can die, but drop the reference all the same so nothing
        // can ever read a freed object.
        if (shared.tray_svc == self) shared.tray_svc = null;
        self.releaseWindow();
    }

    /// Drop this instance's claim on the shared candidate window, closing the
    /// window only when the last claimant on the thread lets go. msctf
    /// destroys the duplicate instances one at a time; a window closed by an
    /// early death would leave the survivors drawing into a dead HWND.
    fn releaseWindow(self: *TextService) void {
        if (!self.owns_window) return;
        self.owns_window = false;
        if (shared.window_users > 0) shared.window_users -= 1;
        if (shared.window_users == 0) {
            if (shared.window) |w| {
                w.close();
                w.destroy();
                shared.window = null;
            }
        }
    }

    /// Make sure the shared candidate window exists and that this instance
    /// holds a claim on it. Both creation sites (`syncWindow`,
    /// `maybeToggleShift`) go through here so the claim cannot be forgotten.
    fn ensureWindow(self: *TextService) bool {
        if (!cw.is_windows or !shared.use_window) return false;
        if (shared.window == null) {
            shared.window = cw.open(self.alloc) catch {
                shared.use_window = false;
                return false;
            };
        }
        if (!self.owns_window) {
            self.owns_window = true;
            shared.window_users += 1;
        }
        return true;
    }

    fn refAdd(self: *TextService) ULONG {
        self.ref += 1;
        return self.ref;
    }

    fn refRelease(self: *TextService) ULONG {
        if (self.ref == 0) return 0;
        self.ref -= 1;
        const remaining = self.ref;
        if (remaining == 0) {
            const alloc = self.alloc;
            self.destroy();
            alloc.destroy(self);
        }
        return remaining;
    }

    fn qiDispatch(self: *TextService, riid: REFIID, ppv: *LPVOID) HRESULT {
        const target: ?*anyopaque = if (riid.eql(&IID_IUnknown))
            @ptrCast(&self.unk)
        else if (riid.eql(&IID_ITfTextInputProcessor))
            @ptrCast(&self.tip)
        else if (riid.eql(&IID_ITfKeyEventSink))
            @ptrCast(&self.kes)
        else if (riid.eql(&IID_ITfCompositionSink))
            @ptrCast(&self.cs)
        else if (riid.eql(&IID_ITfThreadFocusSink))
            @ptrCast(&self.tfs)
        else if (riid.eql(&IID_ITfTextLayoutSink))
            @ptrCast(&self.tls)
        else if (riid.eql(&IID_ITfCompartmentEventSink))
            @ptrCast(&self.ccs)
        else if (riid.eql(&IID_IAgileObject))
            @ptrCast(&self.unk)
        else blk: {
            ppv.* = null;
            break :blk null;
        };
        if (target) |t| {
            ppv.* = t;
            _ = self.refAdd();
            return S_OK;
        }
        return E_NOINTERFACE;
    }

    // ---- TSF lifecycle -------------------------------------------------

    fn activate(self: *TextService, ptim: ?*ITfThreadMgr, tid: TfClientId) HRESULT {
        const tim = ptim orelse return E_INVALIDARG;
        self.thread_mgr = tim;
        self.client_id = tid;

        var out: LPVOID = null;
        if (tim.*.QueryInterface(tim, &IID_ITfKeystrokeMgr, &out) == S_OK and out != null) {
            self.keystroke_mgr = @ptrCast(@alignCast(out.?));
            // fForeground = TRUE: the service wants keys even when its
            // profile is not the "foreground" TIP.
            const k = self.keystroke_mgr.?;
            // `&self.kes` (address of the sub-object), NOT `self.kes` (the
            // vtable address). CTF hands the sink pointer back to
            // `OnKeyDown`, and the wrapper recovers the TextService with
            // `@fieldParentPtr("kes", i)` — that only works for the address of
            // the field. Passing the vtable address made AdviseKeyEventSink
            // fail with E_INVALIDARG, so no keystroke ever reached the service.
            const hr = k.*.AdviseKeyEventSink(k, tid, @ptrCast(&self.kes), TRUE);
            log.write("activate: AdviseKeyEventSink hr=0x{x}", .{@as(u32, @bitCast(hr))});
            if (hr != S_OK) {
                _ = k.*.Release(k);
                self.keystroke_mgr = null;
            }
        } else {
            log.write("activate: QueryInterface(ITfKeystrokeMgr) FAILED - no keys will arrive", .{});
        }
        // Opening the pipe is cheap and failure is not fatal: without an
        // engine the IME still shows the reading as composition, it just has
        // no candidates. `recompute` retries on the next keystroke.
        self.ensureEngine();

        // The engine owns the tray icon in the bottom-right corner, and with
        // it the authoritative 中/英 state. Start polling it now; the adopt
        // and the report happen once the activation-time mode below is
        // settled, so a forced default cannot be pushed outwards first.
        shared.tray_svc = self;
        startTrayTimer();

        // Thread focus: switching to another application does NOT go through
        // ITfKeyEventSink::OnSetFocus, so the only way to notice it (and to
        // commit an open reading) is ITfThreadFocusSink advised on the
        // thread manager's ITfSource. Failure is not fatal: the service just
        // keeps a reading open across window switches.
        var src_out: LPVOID = null;
        if (tim.*.QueryInterface(tim, &IID_ITfSource, &src_out) == S_OK and src_out != null) {
            self.focus_source = @ptrCast(@alignCast(src_out.?));
            const src = self.focus_source.?;
            var cookie: DWORD = 0;
            const adv_hr = src.*.AdviseSink(src, &IID_ITfThreadFocusSink, @ptrCast(&self.tfs), &cookie);
            log.write("activate: AdviseSink(ITfThreadFocusSink) hr=0x{x}", .{@as(u32, @bitCast(adv_hr))});
            if (adv_hr == S_OK) {
                self.focus_cookie = cookie;
            } else {
                _ = src.*.Release(src);
                self.focus_source = null;
            }
        } else {
            log.write("activate: QueryInterface(ITfSource) failed - no thread focus events", .{});
        }

        // The two compartments the system can change behind our back. Without
        // these, Ctrl+Space is simply invisible (see `adviseCompartments`).
        self.adviseCompartments();

        self.active = true;
        shared.active_users += 1;

        // Start every session in Chinese, and push that into the compartment
        // so the badge near the caret agrees with the keyboard from the first
        // keystroke.
        //
        // Do NOT read the compartment back here. msctf restores a per-profile
        // value when a thread activates, and that value survives across
        // processes: a leftover English from an earlier session (a test run
        // once left one behind) made every newly opened window start in
        // English — letters passed straight through, no candidates, and a
        // Shift tap switched to Chinese, the opposite of what the user asked
        // for. Importing the stale value is the bug; writing our own default
        // is the fix.
        //
        // Only ever done once per thread: msctf also restores the profile's
        // mode a few hundred ms *after* Activate, and it re-activates the TIP
        // on every input-method switch. Re-forcing on each of those would
        // undo a mode the user picked with a Shift tap — the badge and the
        // keyboard flipping back on their own.
        if (!shared.mode_known) {
            shared.mode_known = true;
            if (shared.english_mode) {
                shared.english_mode = false;
                log.write("mode: forced chinese at activation (was english)", .{});
            }
            writeConversionMode(self, shared.english_mode);
            // writeOpenClose disabled while pinning down the 2026-10-23 heap
            // corruption; see the note on `btn_get_icon`.
            if (openclose_enabled) writeOpenClose(self, shared.english_mode);
        }

        // Now that the activation-time mode is settled, join the engine's
        // tray state: adopt whatever changed while this thread was away (a
        // tray click reaches every window within one poll interval), then
        // report our own so the icon follows the window just switched to.
        _ = self.pullEngineMode();
        self.pushEngineMode(false);

        // Returning to a thread that is already in English mode — the IME was
        // switched away and back without the app losing focus, so no focus
        // event fires and the badge (hidden with the window) must be restored
        // here instead.
        if (shared.english_mode) self.showEnglishBadge();

        // The 中/英 tray button (bottom-right). Added once per thread; the
        // item object is shared and points at this instance for OnClick.
        if (langbar_item_enabled) langbarEnsureItem(self);

        log.write("activate: done, tid={d}, engine={s}", .{ tid, if (self.client != null) "connected" else "none" });
        return S_OK;
    }

    fn deactivate(self: *TextService) HRESULT {
        log.write("tip: deactivate (sink will be unadvised)", .{});
        if (self.keystroke_mgr) |k| {
            _ = k.*.UnadviseKeyEventSink(k, self.client_id);
            _ = k.*.Release(k);
            self.keystroke_mgr = null;
        }
        if (self.focus_source) |src| {
            if (self.focus_cookie != 0) _ = src.*.UnadviseSink(src, self.focus_cookie);
            _ = src.*.Release(src);
            self.focus_source = null;
            self.focus_cookie = 0;
        }
        // Drop the per-context layout subscription too; leaving it advised past
        // Deactivate keeps a ref on the (possibly dying) context's source.
        self.unadviseLayout();
        self.unadviseCompartments();
        // Drop the engine connection so the engine's client count falls to
        // zero when the user switches away; its idle watchdog then lets it
        // exit instead of lingering for the rest of the session.
        if (self.client) |*c| c.close();
        self.client = null;
        self.thread_mgr = null;
        self.active = false;
        if (shared.active_users > 0) shared.active_users -= 1;
        // The reading, the composition and the context belong to the thread,
        // not to this object. Tearing them down while another instance is
        // still activated would wipe a reading the user is in the middle of
        // typing — msctf deactivates the duplicates one at a time, seconds
        // apart, so this is the common case, not a corner case.
        if (shared.active_users > 0) return S_OK;
        // Last instance on this thread: the tray 中/英 button goes away with
        // it (another IME takes over the GUID_LBI_INPUTMODE slot), and so does
        // the engine tray-icon poll — the thread stops hosting the IME.
        if (langbar_item_enabled) langbarRemoveItem();
        stopTrayTimer();
        if (shared.composition != null) self.cancelComposition();
        self.hideWindow();
        self.resetBuffer();
        return S_OK;
    }

    /// Cache the context a key event arrived on, holding a reference so a
    /// later edit session cannot touch freed memory.
    ///
    /// The reference belongs to the thread (see `Shared`): it is taken here
    /// and given back by `resetBuffer` once the reading goes idle, so a
    /// deactivating instance cannot pull the context out from under a live
    /// one.
    fn setContext(self: *TextService, pic: ?*ITfContext) void {
        const p = pic orelse return;
        if (shared.context == p) {
            // Same context object, but this instance's subscription may have
            // been dropped by a Deactivate/Activate cycle: the context outlives
            // the TextService instance, and `deactivate` unadvises. Without this
            // re-arm the sink stays dead for the whole time the user types in one
            // document — the "window never follows the caret" bug. Cheap check:
            // already-advised instances skip straight through.
            if (self.layout_source == null) self.adviseLayout(p);
            return;
        }
        // The layout subscription is per-context: drop the old one before we
        // forget which context its cookie belonged to, then advise the new one.
        self.unadviseLayout();
        if (shared.context) |c| _ = c.*.Release(c);
        shared.context = p;
        _ = p.*.AddRef(p);
        // New document/window: the cached caret belongs to the old one. Force
        // the first draw to wait for a real GetTextExt measurement instead of
        // reusing the previous window's position.
        shared.position_fresh = false;
        self.adviseLayout(p);
    }

    /// Advise our ITfTextLayoutSink on `ctx`'s ITfSource. Non-fatal on failure:
    /// without it the window just repositions on keystrokes only, as before.
    fn adviseLayout(self: *TextService, ctx: *ITfContext) void {
        var out: LPVOID = null;
        if (ctx.*.QueryInterface(ctx, &IID_ITfSource, &out) != S_OK or out == null) {
            log.write("layout: QI(ITfSource) on context FAILED", .{});
            return;
        }
        const src: *ITfSource = @ptrCast(@alignCast(out.?));
        var cookie: DWORD = 0;
        const hr = src.*.AdviseSink(src, &IID_ITfTextLayoutSink, @ptrCast(&self.tls), &cookie);
        if (hr == S_OK) {
            self.layout_source = src;
            self.layout_cookie = cookie;
            log.write("layout: AdviseSink(ITfTextLayoutSink) hr=0x{x}", .{@as(u32, @bitCast(hr))});
        } else {
            log.write("layout: AdviseSink(ITfTextLayoutSink) FAILED hr=0x{x}", .{@as(u32, @bitCast(hr))});
            _ = src.*.Release(src);
        }
    }

    fn unadviseLayout(self: *TextService) void {
        if (self.layout_source) |src| {
            if (self.layout_cookie != 0) _ = src.*.UnadviseSink(src, self.layout_cookie);
            _ = src.*.Release(src);
            self.layout_source = null;
            self.layout_cookie = 0;
        }
    }

    /// Subscribe to the two thread compartments the system changes behind our
    /// back: the keyboard open/close flag and the 中/英 conversion mode.
    ///
    /// This is the *only* way Ctrl+Space is ever observed. msctf owns that
    /// key: it is the system's "输入法/非输入法切换" hotkey, so msctf flips
    /// GUID_COMPARTMENT_KEYBOARD_OPENCLOSE itself and never dispatches the
    /// keydown to an ITfKeyEventSink. The 2026-10-30 log proves it — Ctrl
    /// keydown arrives, then the Space *key-up* arrives, with no Space
    /// keydown between them, so `classify`'s `.toggle` branch is dead code in
    /// real hosts and the mode has to be adopted from the compartment instead.
    ///
    /// Advised on each compartment's own ITfSource (that is where msctf
    /// expects an ITfCompartmentEventSink), one sink object, two cookies.
    /// Failure is not fatal: the mode just stays on the key path.
    fn adviseCompartments(self: *TextService) void {
        const tim = self.thread_mgr orelse return;
        const targets = [2]*const Guid{
            &GUID_COMPARTMENT_KEYBOARD_OPENCLOSE,
            &GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION,
        };
        for (targets, 0..) |guid, idx| {
            const comp = threadCompartment(tim, guid) orelse {
                log.write("mode: compartment {d} unavailable for sink", .{idx});
                continue;
            };
            defer _ = comp.*.Release(comp);
            var out: LPVOID = null;
            if (comp.*.QueryInterface(comp, &IID_ITfSource, &out) != S_OK or out == null) {
                log.write("mode: QI(ITfSource) on compartment {d} FAILED", .{idx});
                continue;
            }
            const src: *ITfSource = @ptrCast(@alignCast(out.?));
            var cookie: DWORD = 0;
            const hr = src.*.AdviseSink(src, &IID_ITfCompartmentEventSink, @ptrCast(&self.ccs), &cookie);
            if (hr == S_OK) {
                self.mode_sources[idx] = src;
                self.mode_cookies[idx] = cookie;
                log.write("mode: AdviseSink(compartment {d}) hr=0x{x}", .{ idx, @as(u32, @bitCast(hr)) });
            } else {
                log.write("mode: AdviseSink(compartment {d}) FAILED hr=0x{x}", .{ idx, @as(u32, @bitCast(hr)) });
                _ = src.*.Release(src);
            }
        }
    }

    fn unadviseCompartments(self: *TextService) void {
        var idx: usize = 0;
        while (idx < self.mode_sources.len) : (idx += 1) {
            if (self.mode_sources[idx]) |src| {
                if (self.mode_cookies[idx] != 0) _ = src.*.UnadviseSink(src, self.mode_cookies[idx]);
                _ = src.*.Release(src);
            }
            self.mode_sources[idx] = null;
            self.mode_cookies[idx] = 0;
        }
    }

    /// A thread compartment changed. Adopt the value the system now holds.
    ///
    /// Read-only on purpose: the callback runs inside msctf's own SetValue
    /// call, and writing a compartment from inside its change notification is
    /// how a mode ping-pong starts. `setEnglish` skips the write when the
    /// value already matches, so our own writes land here as no-ops.
    fn onCompartmentChange(self: *TextService, guid: *const Guid) void {
        const tim = self.thread_mgr orelse return;
        var english: bool = undefined;
        if (guid.eql(&GUID_COMPARTMENT_KEYBOARD_OPENCLOSE)) {
            const c = threadCompartment(tim, &GUID_COMPARTMENT_KEYBOARD_OPENCLOSE) orelse return;
            defer _ = c.*.Release(c);
            var v: Variant = std.mem.zeroes(Variant);
            if (c.*.GetValue(c, &v) != S_OK) return;
            const open = v.long() orelse return;
            // 1 = keyboard open (中文), 0 = closed (英文), same convention every
            // Microsoft IME uses.
            english = open == 0;
            log.write("mode: system open/close={d} -> english={}", .{ open, english });
        } else if (guid.eql(&GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION)) {
            const mode = readConversionMode(tim) orelse return;
            english = (mode & TF_CONVERSIONMODE_NATIVE) == 0;
            log.write("mode: system conversion=0x{x} -> english={}", .{ mode, english });
        } else return;
        if (english == shared.english_mode) return;
        // `setEnglish` pushes the mode to the engine itself.
        self.setEnglish(english);
    }

    // ---- Key handling --------------------------------------------------

    /// Raw GetKeyState(VK_SHIFT) for the calling thread.
    ///
    /// Returned raw (not collapsed to a bool) because it is logged: a letter
    /// coming back as `.pass` means this value had bit 15 set, and without the
    /// number in the log the only way to tell "the host really has Shift held"
    /// from "the thread's key state is stale after injected input" is to guess.
    /// Two rounds of guessing happened on 2026-10-22 before this was logged.
    fn shiftRaw() u16 {
        if (!is_windows) return 0;
        return @bitCast(win32.GetKeyState(@intCast(win32.VK_SHIFT)));
    }

    fn shiftDown() bool {
        return (shiftRaw() & 0x8000) != 0;
    }

    /// Raw GetKeyState for both physical Ctrl keys. VK_CONTROL is the generic
    /// code and some hosts only report the left key through it, so the
    /// right-hand key is OR-ed in — losing Right-Ctrl+Space on half the
    /// keyboards would be a silent, maddening bug.
    fn ctrlRaw() u16 {
        if (!is_windows) return 0;
        const l: u16 = @bitCast(win32.GetKeyState(@intCast(win32.VK_CONTROL)));
        const r: u16 = @bitCast(win32.GetKeyState(@intCast(win32.VK_RCONTROL)));
        return l | r;
    }

    fn ctrlDown() bool {
        return (ctrlRaw() & 0x8000) != 0;
    }

    /// Alt, for Alt+digit (commit the secondary gloss). `VK_MENU` is the
    /// generic code; some hosts only report the side-specific one, so both are
    /// OR-ed in like Ctrl above.
    fn altDown() bool {
        if (!is_windows) return false;
        const l: u16 = @bitCast(win32.GetKeyState(@intCast(win32.VK_MENU)));
        const r: u16 = @bitCast(win32.GetKeyState(@intCast(win32.VK_RMENU)));
        return ((l | r) & 0x8000) != 0;
    }

    /// Does this context have the keyboard switched off (password box, empty
    /// context)? TSF requires keyboard TIPs to honor the compartment: every
    /// key passes through untouched and no composition starts. Checked only
    /// while no reading is open — once a composition exists it is ours, and a
    /// host that wants the keyboard back terminates the composition first.
    fn keyboardDisabled(_: *TextService, pic: ?*ITfContext) bool {
        if (shared.buffer_len != 0) return false;
        const p = pic orelse return false;
        var out: LPVOID = null;
        if (p.*.QueryInterface(p, &IID_ITfCompartmentMgr, &out) != S_OK or out == null) return false;
        const mgr: *ITfCompartmentMgr = @ptrCast(@alignCast(out.?));
        defer _ = mgr.*.Release(mgr);
        return compartmentFlag(mgr, &GUID_COMPARTMENT_KEYBOARD_DISABLED) or
            compartmentFlag(mgr, &GUID_COMPARTMENT_EMPTYCONTEXT);
    }

    /// Adopt the 中/英 state the system holds, once per keystroke.
    ///
    /// The compartment sink is the intended way to hear Ctrl+Space, but msctf
    /// refused the advise on this machine (TF_E_NOOBJECT), so the flag is also
    /// read here: the key that follows Ctrl+Space has to run in the new mode,
    /// and one GetValue per keystroke is cheap in-proc.
    ///
    /// Only a *change* is adopted. A thread that never had the compartment
    /// written starts closed (English by our convention), and treating that
    /// first read as a user action would force every new window into English.
    fn adoptSystemMode(self: *TextService) void {
        const tim = self.thread_mgr orelse return;
        const open = readOpenClose(tim) orelse return;
        if (shared.system_open < 0) {
            shared.system_open = open;
            return;
        }
        if (open == shared.system_open) return;
        shared.system_open = open;
        const system_english = open == 0;
        if (system_english == shared.english_mode) return;
        log.write("mode: system open/close={d} -> english={} (adopted on key)", .{ open, system_english });
        self.setEnglish(system_english);
    }

    fn onTestKeyDown(self: *TextService, pic: ?*ITfContext, wparam: usize, eaten: *BOOL) HRESULT {
        self.setContext(pic);
        if (self.keyboardDisabled(pic)) {
            eaten.* = FALSE;
            return S_OK;
        }
        self.adoptSystemMode();
        // One-shot sanity check on the first keystroke of a session: msctf is
        // documented (and observed) to restore the profile's stored conversion
        // mode a few hundred ms *after* Activate, which can land after the
        // write `activate` just did. If the badge and our state disagree here,
        // the log says so — that divergence is invisible otherwise and looks
        // exactly like "the 中英 switch does nothing".
        if (shared.mode_known and !shared.mode_verified) {
            shared.mode_verified = true;
            if (self.thread_mgr) |tim| {
                if (readConversionMode(tim)) |mode| {
                    const badge_english = (mode & TF_CONVERSIONMODE_NATIVE) == 0;
                    if (badge_english != shared.english_mode) {
                        log.write("mode: compartment diverged after activation: badge english={} ours={}", .{ badge_english, shared.english_mode });
                    }
                }
            }
        }
        const vk: u16 = @truncate(wparam);
        log.write("testdown vk=0x{x} buf={d} cand={d} en={}", .{ vk, shared.buffer_len, shared.cand_count, shared.english_mode });
        // Shift is never eaten by the TIP: it belongs to the host (shortcuts,
        // Shift+click). Track it here — `OnTestKeyDown` is the per-key filter
        // and is called for *every* key, whereas `OnKeyDown` only fires for
        // keys a sink already ate, and Shift is passed through.
        if (isShiftVk(vk)) {
            shared.shift_down = true;
            shared.shift_used = false;
            log.write("testdown shift-armed vk=0x{x}", .{vk});
            eaten.* = FALSE;
            return S_OK;
        }
        // Any non-Shift key landing while Shift is held means this was not a
        // bare tap (it is Shift+key: uppercase, Shift+Tab, …), so no toggle.
        if (shared.shift_down) shared.shift_used = true;
        // A real keystroke retires a lingering 中 toast. Done here (every key), not
        // in OnKeyDown, because English-mode letters are passed through and may
        // never reach OnKeyDown at all.
        //
        // The 英 badge is deliberately exempt — and self-healed here: the
        // window is refcounted per instance and msctf releases duplicates
        // lazily, so a claimant can die between keystrokes and close the
        // window. English mode must never be left without its indicator.
        if (shared.english_mode) {
            self.showEnglishBadge();
        } else if (shared.window) |w| {
            if (w.showingToast()) w.hideModeToast();
        }
        const act = classify(vk, shiftDown(), ctrlDown(), altDown(), shared.buffer_len, shared.cand_count, shared.english_mode);
        eaten.* = if (act == .pass) FALSE else TRUE;
        return S_OK;
    }

    fn onKeyDown(self: *TextService, pic: ?*ITfContext, wparam: usize, eaten: *BOOL) HRESULT {
        self.setContext(pic);
        if (self.keyboardDisabled(pic)) {
            eaten.* = FALSE;
            return S_OK;
        }
        const vk: u16 = @truncate(wparam);

        // Shift never starts a reading and is never eaten. The tap→toggle
        // decision is made in `onTestKeyDown`/`onTestKeyUp` (see `maybeToggleShift`).
        //
        // The arming is duplicated here on purpose: modern (CoreWindow) hosts —
        // Win11 Notepad is the one everybody types in — call OnKeyDown/OnKeyUp
        // but never OnTestKeyDown/OnTestKeyUp, so a detector fed only from the
        // Test pair is dead exactly where it matters. OnKeyDown fires in both
        // stacks, and arming twice for the same key press is idempotent (same
        // key, same state). QingJian feeds its tap detector from all four
        // handlers for the same reason.
        if (isShiftVk(vk)) {
            shared.shift_down = true;
            shared.shift_used = false;
            log.write("keydown shift-armed vk=0x{x}", .{vk});
            eaten.* = FALSE;
            return S_OK;
        }
        // Same self-heal as in `onTestKeyDown`: modern (CoreWindow) hosts —
        // the ones this very log shows calling only the Key pair — never fire
        // the Test pair, so a badge restored only there stays gone for the
        // rest of the English session once a lazily-released duplicate
        // instance closes the window between keystrokes.
        if (shared.english_mode) self.showEnglishBadge();
        // A key landing while Shift is held means this was not a bare tap.
        if (shared.shift_down) shared.shift_used = true;

        const sh = shiftRaw();
        const act = classify(vk, (sh & 0x8000) != 0, ctrlDown(), altDown(), shared.buffer_len, shared.cand_count, shared.english_mode);
        log.write("keydown vk=0x{x} act={s} sh=0x{x} buf={d} cand={d} ctx={s} en={}", .{
            vk, @tagName(act), sh, shared.buffer_len, shared.cand_count, if (pic != null) "yes" else "NULL", shared.english_mode,
        });

        switch (act) {
            .cycle_gloss => {
                // Ctrl cycles which text the gloss line shows:
                // 原文 → 英文 → 日文 → 原文. Without a window there is nothing
                // to cycle, so the key goes back to the host.
                if (shared.window) |w| {
                    w.cycleGloss();
                    eaten.* = TRUE;
                } else {
                    eaten.* = FALSE;
                }
                return S_OK;
            },
            .pass => {
                // A key we don't handle clears a lingering 中 toast so it
                // cannot stay on screen while the user keeps typing in English
                // — but never the 英 badge, which must survive exactly that.
                if (!shared.english_mode) {
                    if (shared.window) |w| {
                        if (w.showingToast()) w.hideModeToast();
                    }
                }
                eaten.* = FALSE;
                return S_OK;
            },
            .letter => {
                if (shared.buffer_len < MAX_BUF) {
                    shared.buffer[shared.buffer_len] = @intCast(vk - 0x41 + 'a');
                    shared.buffer_len += 1;
                }
                if (shared.syl_mode) self.recomputeSyllable() else self.recompute();
                self.requestSession(.update);
            },
            .separator => {
                // `'` splits syllables: xi'an is 西安, xian is 先. It joins
                // the reading (the converter treats it as a hard boundary
                // between syllables) and the document keeps showing it.
                if (shared.buffer_len < MAX_BUF) {
                    shared.buffer[shared.buffer_len] = '\'';
                    shared.buffer_len += 1;
                }
                if (shared.syl_mode) self.recomputeSyllable() else self.recompute();
                self.requestSession(.update);
            },
            .backspace => {
                // 逐音节选字: Backspace takes back the last character chosen,
                // and leaves the mode once nothing is left to take back.
                if (shared.syl_mode) {
                    self.unpickLast();
                } else if (shared.buffer_len > 0) {
                    shared.buffer_len -= 1;
                    if (shared.buffer_len == 0) {
                        self.cancelComposition();
                        self.resetBuffer();
                    } else {
                        self.recompute();
                        self.requestSession(.update);
                    }
                }
            },
            .escape => {
                self.cancelComposition();
                self.resetBuffer();
            },
            .commit => {
                if (shared.syl_mode) self.pickSyllable(null) else self.commit(null);
            },
            .digit => {
                // The visible row, not the absolute one: on the second page
                // "3" means the third row on screen.
                const idx: usize = shared.page + @as(usize, @intCast(vk - 0x31));
                if (shared.syl_mode) {
                    self.pickSyllable(if (idx < shared.cand_count) idx else null);
                } else {
                    self.commit(if (idx < shared.cand_count) idx else null);
                }
            },
            // Ctrl+digit / Alt+digit: commit the *translation* of the row
            // instead of the Chinese. Which modifier picks which language
            // follows the settings order, so "Japanese first" moves both the
            // text on screen and the keys.
            .gloss_primary, .gloss_secondary => {
                const idx: usize = shared.page + @as(usize, @intCast(vk - 0x31));
                if (idx < shared.cand_count) {
                    const ja_first = settings.cached().first == settings.first_ja;
                    const want_ja = (act == .gloss_primary) == ja_first;
                    const text = if (idx < MAX_TRANS)
                        (if (want_ja) shared.gloss_ja[idx][0..shared.gloss_ja_len[idx]] else shared.gloss_en[idx][0..shared.gloss_en_len[idx]])
                    else
                        "";
                    if (text.len > 0) {
                        self.commitLiteral(text);
                    } else {
                        var msg: [96]u8 = undefined;
                        const label = std.fmt.bufPrint(&msg, "候选{d} 没有{s}释义", .{
                            idx + 1, if (want_ja) "日语" else "英语",
                        }) catch "没有释义";
                        self.flashMessage(label);
                    }
                }
            },
            // Shift+digit: delete the user-dictionary entry behind the row.
            // Anything the user did not teach is refused, with the reason on
            // screen — silently doing nothing looks like a broken key.
            .forget => {
                const idx: usize = shared.page + @as(usize, @intCast(vk - 0x31));
                if (idx < shared.cand_count) self.forgetCandidate(idx);
            },
            .up, .down => {
                if (shared.cand_count > 0) {
                    if (act == .up) {
                        shared.selection = (shared.selection + shared.cand_count - 1) % shared.cand_count;
                    } else {
                        shared.selection = (shared.selection + 1) % shared.cand_count;
                    }
                    // Follow the highlight across pages so it is never
                    // scrolled out of the visible window.
                    if (shared.selection < shared.page) {
                        shared.page = shared.selection;
                    } else if (shared.selection >= shared.page + cw.PAGE_ROWS) {
                        shared.page = shared.selection + 1 - cw.PAGE_ROWS;
                    }
                }
            },
            .page_up, .page_down => {
                // `+` on a multi-syllable reading starts 逐音节选字: the first
                // syllable's characters come first, then the next syllable's.
                // Single-syllable readings keep the plain page-down behaviour.
                if (act == .page_down and vk == keymap.VK_OEM_PLUS and !shared.syl_mode and
                    shared.syl_len > 0 and shared.syl_len < shared.buffer_len)
                {
                    self.enterSyllableMode();
                } else if (shared.cand_count > 0) {
                    if (act == .page_up) {
                        if (shared.page >= cw.PAGE_ROWS) shared.page -= cw.PAGE_ROWS;
                    } else {
                        const end = @min(shared.page + cw.PAGE_ROWS, shared.cand_count);
                        if (end < shared.cand_count) shared.page = end;
                    }
                    // Keep the selection on the page we landed on.
                    if (shared.selection < shared.page) {
                        shared.selection = shared.page;
                    } else if (shared.selection >= shared.page + cw.PAGE_ROWS) {
                        const last = @min(shared.page + cw.PAGE_ROWS, shared.cand_count);
                        shared.selection = last - 1;
                    }
                }
            },
            .toggle => {
                // Ctrl+Space: the classic 中/英 hotkey. It goes through the
                // same path as the Shift tap and the tray-icon click, so all
                // three always agree on the mode.
                self.applyEnglishToggle();
            },
            // Chinese punctuation: commit whatever reading is open (or nothing)
            // and append the full-width mark in the same edit.
            .punct_comma => self.commitWith(null, "，"),
            .punct_period => self.commitWith(null, "。"),
        }

        eaten.* = TRUE;
        // Draw here only when the cached caret is known to belong to the
        // current window. After a window/context switch it is stale, so we skip
        // this synchronous pre-draw and let the async edit session measure the
        // real caret (GetTextExt) and draw there. That is what stops the box
        // from flashing at the previous window's position on the first
        // keystroke; within one window `position_fresh` stays true, so the
        // caret still follows a click or scroll immediately.
        if (shared.position_fresh) {
            // Do NOT refresh from the Win32 thread caret here: while a TSF
            // composition is open the host's system caret is not kept in sync
            // with the composition end, so GetCaretPos returns a stale spot
            // and the window jumps away for one frame, then jumps back when
            // writeComposition's GetTextExt re-positions it — the "box flashes
            // to another spot while typing" bug. The cached position (set by
            // the last GetTextExt in writeComposition) is authoritative for the
            // current window, so just repaint in place; the async edit session
            // re-positions accurately on the next frame.
            self.syncWindow();
        }
        return S_OK;
    }

    /// Flip the 中英 mode on a bare Shift tap (Shift down → up with no other
    /// key in between). Idempotent: it clears `shift_down`, so calling it from
    /// both OnTestKeyUp and OnKeyUp is safe — whichever fires first does the
    /// work and the other sees it already consumed. A Shift+key combo sets
    /// `shift_used` in OnTestKeyDown and therefore never toggles.
    fn maybeToggleShift(self: *TextService) void {
        if (shared.shift_down and !shared.shift_used) {
            self.applyEnglishToggle();
        }
        shared.shift_down = false;
        shared.shift_used = false;
    }

    /// Do the actual 中英 flip. Also called by the language bar item's OnClick
    /// and by the engine's tray-icon poll, so all three share one code path.
    fn applyEnglishToggle(self: *TextService) void {
        // `setEnglish` pushes the new state to the engine, so the tray icon
        // follows this window without a second round trip here.
        self.setEnglish(!shared.english_mode);
    }

    /// Send the in-progress reading to the host as literal English text and
    /// clear the reading. Mirrors Microsoft Pinyin: pressing Ctrl+Space (or the
    /// Shift tap) while `zybhb` is half-typed commits `zybhb` as ASCII instead
    /// of throwing the letters away or converting them. No learning - the
    /// letters are not a Chinese word.
    fn commitRawAsEnglish(self: *TextService) void {
        if (shared.buffer_len > 0) {
            const n = @min(MAX_TEXT, shared.buffer_len);
            @memcpy(shared.commit_buf[0..n], shared.buffer[0..n]);
            shared.commit_len = n;
            self.requestSession(.commit);
        } else if (shared.composition != null) {
            self.cancelComposition();
        }
        self.resetBuffer();
    }

    /// Put the thread into English (`true`) or Chinese (`false`) mode and make
    /// every visible trace of the mode agree: the badge near the caret, the
    /// conversion-mode compartment (which the system indicator and Ctrl+Space
    /// read) and the language bar item. A no-op when the mode already matches.
    fn setEnglish(self: *TextService, english: bool) void {
        if (shared.english_mode == english) return;
        shared.english_mode = english;
        if (shared.english_mode) {
            // Entering English with an open Chinese reading: commit the letters
            // as literal English (so Ctrl+Space mid-typing keeps `zybhb`) rather
            // than discarding them.
            if (shared.buffer_len > 0 or shared.composition != null) {
                self.commitRawAsEnglish();
            }
        }
        log.write("mode set: english={}", .{shared.english_mode});
        // No floating 中/英 popup. The taskbar indicator and the tray icon are
        // the mode display; a box that appears over the text was reported as
        // noise on 2026-10-31 and is gone.
        //
        // Tell the system as well. Windows renders the conversion-mode
        // compartment, not our bool: without this write the input-mode
        // badge near the caret and the language bar keep showing the old
        // mode — the "拼" box that never moved, i.e. the user saw no
        // 中英切换 at all even though the toggle itself worked.
        writeConversionMode(self, shared.english_mode);
        // The taskbar indicator paints 中 / 英 from *this* compartment, not
        // from the conversion mode above.
        if (openclose_enabled) writeOpenClose(self, shared.english_mode);
        // And the taskbar tray item (bottom-right 中/英) follows. Done here
        // rather than at each call site: a mode change that skipped this left
        // the tray icon on the old glyph (reported 2026-10-31 as "中文的时候
        // 还显示英"), and every caller wanted it anyway.
        langbarUpdateText();
        self.pushEngineMode(false);
    }

    fn onTestKeyUp(self: *TextService, wparam: usize, eaten: *BOOL) HRESULT {
        // OnTestKeyUp is the key-up filter and is called for every key-up, so
        // this is the reliable place to catch the Shift tap.
        eaten.* = FALSE;
        const vk: u16 = @truncate(wparam);
        log.write("testup vk=0x{x} shift_down={} shift_used={}", .{ vk, shared.shift_down, shared.shift_used });
        if (isShiftVk(vk)) {
            self.maybeToggleShift();
        }
        return S_OK;
    }

    fn onKeyUp(self: *TextService, _: ?*ITfContext, wparam: usize, eaten: *BOOL) HRESULT {
        // Never consume a key-up: the host is free to let it through.
        eaten.* = FALSE;
        const vk: u16 = @truncate(wparam);
        log.write("keyup vk=0x{x} shift_down={} shift_used={}", .{ vk, shared.shift_down, shared.shift_used });
        if (isShiftVk(vk)) {
            self.maybeToggleShift();
        }
        return S_OK;
    }

    // ---- Engine connection ---------------------------------------------

    /// `GetTickCount` of the last attempt to raise the elevation dialog.
    /// `ShellExecuteW("runas")` does not return until the user answers the
    /// consent prompt, so without this a burst of keystrokes would stack one
    /// blocked call — and one dialog — per key. One attempt per few seconds is
    /// plenty; the registered logon task normally makes the dialog unnecessary.
    var last_runas_tick: u32 = 0;
    const runas_retry_ms: u32 = 5000;

    /// Make sure a usable connection to the engine exists.
    ///
    /// Three outcomes, all tolerable:
    ///   * already connected — nothing to do;
    ///   * not running — spawn `marin_engine.exe` from this DLL's directory
    ///     and connect (the engine is a singleton, so spawning a second one
    ///     while it is alive is harmless: it exits immediately);
    ///   * still not reachable — leave `client` null and type without
    ///     candidates. Never fail the keystroke: a dead engine must not make
    ///     the host application stop accepting input.
    fn ensureEngine(self: *TextService) void {
        if (self.client) |*c| {
            if (c.alive()) return;
            c.close();
        }
        self.client = pipe.Client.connect() catch {
            log.write("engine: connect failed, spawning", .{});
            if (!spawnEngine()) {
                log.write("engine: spawn FAILED (marin_engine.exe missing next to the DLL?)", .{});
                return;
            }
            // Give up quietly if the second attempt fails too; the next
            // keystroke tries again.
            self.client = pipe.Client.connect() catch {
                log.write("engine: connect still failing after spawn", .{});
                return;
            };
            log.write("engine: connected after spawn", .{});
            return;
        };
        log.write("engine: already running", .{});
    }

    /// Start the engine process next to this DLL. Returns false when the
    /// engine binary is missing or the process cannot be created.
    ///
    /// The engine's manifest says `requireAdministrator`, so from a normal
    /// Medium-integrity host `CreateProcessW` fails with
    /// ERROR_ELEVATION_REQUIRED (740) — by design, before the process is even
    /// created. The only way through is `ShellExecuteW("runas")`, which routes
    /// the request through the shell and makes Windows show its consent
    /// dialog. Any other failure means the binary really is unusable (missing,
    /// corrupt, blocked by policy) and is reported as such.
    fn spawnEngine() bool {
        if (!is_windows) return false;
        const dll = win32.modulePathOf(@ptrCast(&spawnEngine));
        if (dll.len == 0) return false;
        const dir = win32.dirOf(dll);
        if (dir.len == 0) return false;

        var path_buf: [1024]u8 = undefined;
        const exe = std.fmt.bufPrint(&path_buf, "{s}\\marin_engine.exe", .{dir}) catch return false;

        var wide: [1024]u16 = undefined;
        const n = win32.toUtf16(wide[0 .. wide.len - 1], exe);
        if (n == 0) return false;
        wide[n] = 0;

        var startup = win32.STARTUPINFOW{};
        startup.cb = @sizeOf(win32.STARTUPINFOW);
        var info = win32.PROCESS_INFORMATION{};
        // CREATE_NO_WINDOW: the engine is a GUI-subsystem binary with no
        // window of its own, so it must never flash a console.
        if (win32.CreateProcessW(wide[0..n :0].ptr, null, null, null, 0, win32.CREATE_NO_WINDOW, null, null, &startup, &info) == 0) {
            const err = win32.GetLastError();
            if (err != win32.ERROR_ELEVATION_REQUIRED) {
                log.write("engine: CreateProcessW failed err={}", .{err});
                return false;
            }
            log.write("engine: elevation required, re-launching via runas", .{});
            const now = win32.GetTickCount();
            if (last_runas_tick != 0 and now -% last_runas_tick < runas_retry_ms) {
                log.write("engine: runas already pending, not asking again", .{});
                return false;
            }
            last_runas_tick = now;
            const rc = win32.ShellExecuteW(null, win32.L("runas"), wide[0..n :0].ptr, null, null, win32.SW_HIDE);
            // ShellExecuteW reports success as a value greater than 32; every
            // SE_ERR_* code is 32 or below, so `@intFromPtr` is the test.
            if (@intFromPtr(rc) <= win32.SE_ERR_SUCCESS) {
                log.write("engine: runas refused rc={}", .{@intFromPtr(rc)});
                return false;
            }
            // "Launched", not "connected": the consent dialog is modal and the
            // user may sit on it for a while, so waiting here would freeze the
            // host's input thread. The caller fails this keystroke and retries
            // on the next one, by which time the pipe is normally there.
            return true;
        }

        // We own both handles and never wait on the process: close them so a
        // long-lived app does not leak a handle per engine restart.
        _ = win32.CloseHandle(info.hThread);
        _ = win32.CloseHandle(info.hProcess);

        // Give the engine a moment to create its first pipe instance. If it
        // is slower than this, `connect` still retries on its own.
        _ = win32.WaitNamedPipeW(proto.pipe_name, 2000);
        return true;
    }

    // ---- Engine connection: 中/英 mode sync ------------------------------

    /// A connection that is usable right now, or null. Never reconnects and
    /// never spawns: the mode sync is best-effort and must not be able to
    /// stall (or start) anything on a keystroke or a focus change.
    fn liveClient(self: *TextService) ?*pipe.Client {
        if (self.client) |*c| {
            if (c.alive()) return c;
            c.close();
        }
        self.client = null;
        return null;
    }

    /// Ask the engine for the 中/英 state its tray icon is showing, and adopt
    /// it when the user clicked that icon since this thread last looked.
    ///
    /// This is the whole delivery path for a tray click: the pipe is strictly
    /// synchronous request→reply, so the engine cannot push an event at a
    /// window, and a background thread could not touch TSF state anyway. The
    /// thread timer below asks instead, every 250 ms.
    ///
    /// Never adopts mid-reading: a click while the user is typing pinyin waits
    /// for the reading to finish rather than cancelling it.
    fn pullEngineMode(self: *TextService) bool {
        if (!is_windows) return false;
        const client = self.liveClient() orelse return false;
        var req = proto.Request{ .kind = @intFromEnum(proto.Kind.get_mode) };
        var rep = proto.Reply{};
        if (client.call(&req, &rep)) |_| {} else |_| {
            client.close();
            self.client = null;
            return false;
        }
        if (!adoptClick(rep.click_seq, &shared.click_seen, shared.buffer_len > 0 or shared.composition != null)) return false;
        // 全角/半角 and 简中/繁体 are global toggles: adopt them from every
        // reply, regardless of whether a tray click was adoptable.
        shared.width_full = rep.width == proto.width_full;
        shared.variant_trad = rep.variant == proto.variant_trad;
        log.write("mode: tray click seen (seq={d}) english={}", .{ rep.click_seq, rep.mode == proto.mode_english });
        self.setEnglish(rep.mode == proto.mode_english);
        return true;
    }

    /// Report this thread's 中/英 state to the engine, so the tray icon shows
    /// what the window the user is in is actually doing. `spawn` allows
    /// starting the engine and is only ever set from `Activate`, where a short
    /// stall is invisible.
    ///
    /// Also adopts: if a tray click landed between our last look and this
    /// call, the reply says so and the click wins — the user's most recent
    /// action is the one that counts.
    fn pushEngineMode(self: *TextService, spawn: bool) void {
        if (!is_windows) return;
        if (spawn) self.ensureEngine();
        const client = self.liveClient() orelse return;
        var req = proto.Request{
            .kind = @intFromEnum(proto.Kind.set_mode),
            .mode = @intFromBool(shared.english_mode),
        };
        var rep = proto.Reply{};
        if (client.call(&req, &rep)) |_| {} else |_| {
            client.close();
            self.client = null;
            return;
        }
        // Adopt a click that landed between polls, but only when this thread
        // is free to follow it: recording the sequence on a busy thread would
        // drop the click without switching, so the mode stays on the old side.
        if (adoptClick(rep.click_seq, &shared.click_seen, shared.buffer_len == 0 and shared.composition == null)) {
            self.setEnglish(rep.mode == proto.mode_english);
        }
    }

    // ---- Conversion ----------------------------------------------------

    /// Ask the engine for candidates for the current reading.
    ///
    /// A failure here means the engine died (or was never there). The
    /// connection is dropped so the next keystroke reconnects, and the reading
    /// is left without candidates — the composition still shows what was
    /// typed, which is the honest state.
    fn recompute(self: *TextService) void {
        shared.cand_count = 0;
        shared.selection = 0;
        shared.tail_len = 0;
        // A new reading restarts at the top of the list.
        shared.page = 0;
        if (shared.buffer_len == 0) return;

        var rep = proto.Reply{};
        if (!self.ask(shared.buffer[0..shared.buffer_len], &rep)) {
            setDisplayFrom(shared.buffer[0..shared.buffer_len]);
            return;
        }
        log.write("convert '{s}' -> {d} candidates", .{ shared.buffer[0..shared.buffer_len], rep.count });

        // Where the first syllable ends — 逐音节选字 splits on it.
        shared.syl_len = rep.sylLen();

        // What the composition shows: the engine's segmented reading when it
        // sent one (`aw` -> `a'w`), the raw buffer otherwise.
        const shown = rep.displaySlice();
        setDisplayFrom(if (shown.len > 0) shown else shared.buffer[0..shared.buffer_len]);

        // Letters the engine could not read yet: the user is still typing the
        // last syllable, and the candidates describe the readable prefix
        // only. They are part of what was typed, so a commit carries them.
        const tail = rep.tailSlice();
        const tn = @min(tail.len, MAX_BUF);
        @memcpy(shared.tail[0..tn], tail[0..tn]);
        shared.tail_len = tn;

        fillCandidates(&rep);
    }

    /// One convert round trip. False when the engine is gone; the connection is
    /// dropped so the next keystroke reconnects, and the caller shows the raw
    /// reading — the honest state.
    fn ask(self: *TextService, reading: []const u8, rep: *proto.Reply) bool {
        self.ensureEngine();
        const client = if (self.client) |*c| c else return false;
        var req = proto.Request{
            .kind = @intFromEnum(proto.Kind.convert),
            .lang = @intFromEnum(self.lang),
        };
        req.setReading(reading);
        client.call(&req, rep) catch {
            log.write("convert '{s}': pipe call failed, dropping connection", .{reading});
            client.close();
            self.client = null;
            return false;
        };
        return true;
    }

    /// 逐音节选字: convert the first syllable of what is left, keep the rest.
    ///
    /// Two round trips on purpose. The whole remaining reading gives the split
    /// point and the composition form (`he'bi`); the first syllable alone
    /// gives the characters the user is choosing between (和/河/喝/合).
    fn recomputeSyllable(self: *TextService) void {
        shared.cand_count = 0;
        shared.selection = 0;
        shared.page = 0;
        shared.tail_len = 0;
        if (shared.buffer_len == 0) return;

        var full = proto.Reply{};
        if (!self.ask(shared.buffer[0..shared.buffer_len], &full)) {
            shared.syl_mode = false;
            setDisplayFrom(shared.buffer[0..shared.buffer_len]);
            return;
        }
        // The engine only reports a split when there is one: a reading that is
        // a single syllable (`hao`, the last one left) answers 0, exactly like
        // an unparsable one. Both are asked for characters below — a syllable
        // has them, junk does not — so the last syllable is picked like the
        // others instead of ending the mode. Ending it here is what dropped
        // the characters already picked: `jiahao` + `+` picked 嘉, then `hao`
        // was converted normally and picking 豪 committed 豪 alone
        // (reported 2026-11-01).
        const cut = if (full.sylLen() == 0 or full.sylLen() >= shared.buffer_len)
            shared.buffer_len
        else
            full.sylLen();
        shared.syl_len = cut;
        setDisplayWithPicked(full.displaySlice());

        // One character per syllable is what this mode picks. Words that
        // merely start with the syllable (和蔼 for `he`) would swallow the
        // rest of the reading — `嘉` + 好像 is not what anyone typed — so they
        // are not offered here.
        if (!self.loadSyllable(shared.buffer[0..cut])) {
            // No single character for it: not a syllable after all. Convert
            // what is left the ordinary way and let the commit path put the
            // picks back in front.
            shared.syl_mode = false;
            self.recompute();
        }
    }

    /// Convert one syllable and keep only its characters. False when it yields
    /// none, which is how the caller tells a syllable from a leftover.
    fn loadSyllable(self: *TextService, reading: []const u8) bool {
        var syl = proto.Reply{};
        if (!self.ask(reading, &syl)) return false;
        log.write("syllable '{s}' -> {d} candidates", .{ reading, syl.count });
        fillCandidates(&syl);
        var keep: usize = 0;
        for (0..shared.cand_count) |i| {
            const t = shared.cand_view[i];
            if (t.len < 3 or t.len > 4) continue; // one non-ASCII character
            if (keep != i) {
                @memcpy(shared.pool[keep][0..t.len], t);
                shared.cand_view[keep] = shared.pool[keep][0..t.len];
                shared.cand_tail_done[keep] = shared.cand_tail_done[i];
            }
            keep += 1;
        }
        shared.cand_count = keep;
        return keep > 0;
    }

    /// `+` while a multi-syllable reading is open: convert it one syllable at a
    /// time, starting with the first (和 for `hebi`).
    fn enterSyllableMode(self: *TextService) void {
        if (shared.syl_mode) return;
        if (shared.syl_len == 0 or shared.syl_len >= shared.buffer_len) return;
        shared.syl_mode = true;
        shared.picked_len = 0;
        shared.pick_count = 0;
        self.recomputeSyllable();
        self.requestSession(.update);
    }

    /// Take the candidate for the current syllable, remember it, and move on.
    /// The last pick commits everything at once.
    fn pickSyllable(self: *TextService, index: ?usize) void {
        if (shared.cand_count == 0) return;
        const i = index orelse shared.selection;
        if (i >= shared.cand_count) return;
        const text = shared.cand_view[i];

        if (shared.pick_count >= MAX_PICKS or shared.picked_len + text.len > MAX_TEXT) {
            // No room for another pick. Insert what has been chosen plus this
            // character and start over rather than dropping a keystroke.
            var n: usize = 0;
            @memcpy(shared.commit_buf[0..shared.picked_len], shared.picked[0..shared.picked_len]);
            n = shared.picked_len;
            const k = @min(text.len, MAX_TEXT - n);
            @memcpy(shared.commit_buf[n .. n + k], text[0..k]);
            n += k;
            if (n > 0) {
                shared.commit_len = n;
                self.requestSession(.commit);
            }
            self.resetBuffer();
            return;
        }

        {
            const p = shared.pick_count;
            shared.pick_text_len[p] = text.len;
            @memcpy(shared.picked[shared.picked_len..][0..text.len], text);
            shared.picked_len += text.len;
            const sl = @min(shared.syl_len, MAX_SYL);
            @memcpy(shared.pick_syl[p][0..sl], shared.buffer[0..sl]);
            shared.pick_syl_len[p] = sl;
            shared.pick_count += 1;
        }

        // Consume the syllable, and a `'` the user typed after it.
        var rest = shared.buffer[shared.syl_len..shared.buffer_len];
        if (rest.len > 0 and rest[0] == 0x27) rest = rest[1..];
        @memcpy(shared.buffer[0..rest.len], rest);
        shared.buffer_len = rest.len;

        if (shared.buffer_len == 0) {
            self.commitPicked();
            return;
        }
        self.recomputeSyllable();
        self.requestSession(.update);
    }

    /// Undo the last pick, putting its syllable back in front of the reading.
    /// With nothing picked, leave the mode and convert the rest normally.
    fn unpickLast(self: *TextService) void {
        if (shared.pick_count == 0) {
            shared.syl_mode = false;
            self.recompute();
            self.requestSession(.update);
            return;
        }
        const p = shared.pick_count - 1;
        shared.pick_count = p;
        const tl = @min(shared.pick_text_len[p], shared.picked_len);
        shared.picked_len -= tl;

        const sl = @min(shared.pick_syl_len[p], MAX_BUF - shared.buffer_len);
        var buf: [MAX_BUF]u8 = undefined;
        @memcpy(buf[0..sl], shared.pick_syl[p][0..sl]);
        @memcpy(buf[sl .. sl + shared.buffer_len], shared.buffer[0..shared.buffer_len]);
        const n = sl + shared.buffer_len;
        @memcpy(shared.buffer[0..n], buf[0..n]);
        shared.buffer_len = n;

        self.recomputeSyllable();
        self.requestSession(.update);
    }

    /// Everything has been picked: insert it as one edit.
    fn commitPicked(self: *TextService) void {
        if (shared.picked_len > 0) {
            shared.commit_len = shared.picked_len;
            @memcpy(shared.commit_buf[0..shared.picked_len], shared.picked[0..shared.picked_len]);
            var rbuf: [MAX_BUF]u8 = undefined;
            // `jiahao` → 嘉豪 is the pair that makes `jh` find it next time.
            // The picks and the buffer still hold it; `resetBuffer` below is
            // what discards them, so this has to run first.
            self.learnWith(self.fullReading(&rbuf), shared.commit_buf[0..shared.picked_len]);
            self.requestSession(.commit);
        }
        self.resetBuffer();
    }

    /// Tell the engine the user picked `word` for the current reading, so it
    /// ranks higher next time and is remembered in the user dictionary.
    /// Best effort: a synchronous round trip because the reply must be drained
    /// before the next request, but its contents are ignored.
    fn learn(self: *TextService, word: []const u8) void {
        self.learnWith(shared.buffer[0..shared.buffer_len], word);
    }

    /// The same, for a reading that is not (or no longer) the buffer: 逐音节
    /// 选字 consumes the reading as it goes, so what is left is the last
    /// syllable only.
    fn learnWith(self: *TextService, reading: []const u8, word: []const u8) void {
        const client = if (self.client) |*c| c else return;
        var req = proto.Request{
            .kind = @intFromEnum(proto.Kind.learn),
            .lang = @intFromEnum(self.lang),
        };
        // Both halves of the commit: the pinyin that was typed and the text
        // the user chose. The engine turns the pair into a user-dictionary
        // entry (and drops it when the two are equal — a raw commit).
        req.setReading(reading);
        req.setChoice(word);
        var rep = proto.Reply{};
        client.call(&req, &rep) catch {
            client.close();
            self.client = null;
        };
    }

    /// The whole spelling a 逐音节 commit stands for: the syllables already
    /// picked, followed by whatever is still in the buffer. `jiahao` is picked
    /// as `jia` then `hao`; only their concatenation is the reading the user
    /// typed, and only that reading is worth remembering.
    fn fullReading(_: *TextService, buf: *[MAX_BUF]u8) []const u8 {
        var n: usize = 0;
        for (0..shared.pick_count) |i| {
            const sl = @min(shared.pick_syl_len[i], MAX_BUF - n);
            @memcpy(buf[n..][0..sl], shared.pick_syl[i][0..sl]);
            n += sl;
        }
        const bl = @min(shared.buffer_len, MAX_BUF - n);
        @memcpy(buf[n..][0..bl], shared.buffer[0..bl]);
        n += bl;
        return buf[0..n];
    }

    fn commit(self: *TextService, index: ?usize) void {
        self.commitWith(index, "");
    }

    /// Commit the chosen candidate (or the raw reading), optionally followed by
    /// a punctuation mark. The `,` / `.` keys in Chinese mode use this so the
    /// reading commits *and* the full-width mark lands in one edit, the way
    /// mainstream IMEs behave.
    fn commitWith(self: *TextService, index: ?usize, suffix: []const u8) void {
        var text: ?[]const u8 = null;
        // True when `text` came from the candidate list rather than the raw
        // reading: only then does the engine's unread tail belong after it.
        var from_candidate = false;
        var cand_index: usize = 0;
        if (index) |i| {
            if (i < shared.cand_count) {
                text = shared.cand_view[i];
                from_candidate = true;
                cand_index = i;
            }
        } else if (shared.cand_count > 0) {
            text = shared.cand_view[shared.selection];
            from_candidate = true;
            cand_index = shared.selection;
        } else if (shared.buffer_len > 0) {
            text = shared.buffer[0..shared.buffer_len];
        }
        var n: usize = 0;
        // 逐音节选字: the characters picked before this one belong to the same
        // commit. Without this the picks vanish whenever the commit does not
        // go through `commitPicked` (`jiahao` inserted 豪 instead of 嘉豪).
        if (shared.picked_len > 0) {
            n = @min(shared.picked_len, MAX_TEXT);
            @memcpy(shared.commit_buf[0..n], shared.picked[0..n]);
        }
        if (text) |t| {
            const k = @min(t.len, MAX_TEXT - n);
            @memcpy(shared.commit_buf[n..][0..k], t[0..k]);
            n += k;
        }
        // Learn the whole word, not the last syllable: `jiahao` → 嘉豪 is the
        // pair that lets `jh` find it next time.
        if (n > 0) {
            if (shared.picked_len > 0) {
                var rbuf: [MAX_BUF]u8 = undefined;
                self.learnWith(self.fullReading(&rbuf), shared.commit_buf[0..n]);
            } else if (text) |t| {
                self.learn(t);
            }
        }
        // The candidates described a prefix of the reading because the last
        // syllable was still being typed (`hewoz` → 和我 + `z`). Put the rest
        // back so picking mid-word loses nothing — unless this candidate is
        // one that already completed that syllable (和我在), where the letters
        // are part of its text.
        const tail_needed = from_candidate and shared.tail_len > 0 and !shared.cand_tail_done[cand_index];
        if (tail_needed and n + shared.tail_len <= MAX_TEXT) {
            @memcpy(shared.commit_buf[n .. n + shared.tail_len], shared.tail[0..shared.tail_len]);
            n += shared.tail_len;
        }
        if (suffix.len > 0 and n + suffix.len <= MAX_TEXT) {
            @memcpy(shared.commit_buf[n .. n + suffix.len], suffix);
            n += suffix.len;
        }
        if (n > 0) {
            shared.commit_len = n;
            // The edit session inserts the text whether or not a composition
            // is open: with one it replaces the reading, without one it opens
            // a one-shot composition and ends it immediately.
            self.requestSession(.commit);
        }
        self.resetBuffer();
    }

    /// Commit a literal string that is not a candidate — the English or
    /// Japanese gloss picked with Ctrl/Alt+digit. No learning: the gloss is
    /// not a Chinese word, and teaching it would pollute the user dictionary.
    fn commitLiteral(self: *TextService, text: []const u8) void {
        if (text.len == 0) return;
        const n = @min(text.len, MAX_TEXT);
        @memcpy(shared.commit_buf[0..n], text[0..n]);
        shared.commit_len = n;
        self.requestSession(.commit);
        self.resetBuffer();
    }

    /// Show a short notice in the candidate window (measured to the text).
    fn flashMessage(self: *TextService, label: []const u8) void {
        if (!cw.is_windows or !shared.use_window) return;
        if (!self.ensureWindow()) return;
        if (shared.window) |w| {
            w.set_position(shared.caret_x, shared.caret_y);
            w.flash_message(label);
        }
    }

    /// Ask the engine to drop the user-dictionary entry behind row `idx`.
    ///
    /// Only a candidate the engine flagged as a user word is deletable; for
    /// anything else the window says so instead of doing nothing, because a
    /// key that appears dead is worse than a refusal.
    fn forgetCandidate(self: *TextService, idx: usize) void {
        var msg: [96]u8 = undefined;
        if (!shared.cand_user[idx]) {
            const label = std.fmt.bufPrint(&msg, "候选{d} 为非记忆候选，无法删除", .{idx + 1}) catch "无法删除";
            self.flashMessage(label);
            return;
        }
        const text = shared.cand_view[idx];
        const reading = shared.buffer[0..shared.buffer_len];
        if (!self.forgetWord(reading, text)) {
            const label = std.fmt.bufPrint(&msg, "候选{d} 为非记忆候选，无法删除", .{idx + 1}) catch "无法删除";
            self.flashMessage(label);
            return;
        }
        // Re-convert: the engine's list is now one entry shorter, and only it
        // can rebuild the ranking and the per-candidate flags in one go. The
        // row disappearing is the confirmation.
        if (shared.syl_mode) self.recomputeSyllable() else self.recompute();
        self.requestSession(.update);
    }

    /// Send a `forget` request. Returns true when the engine actually removed
    /// an entry.
    fn forgetWord(self: *TextService, reading: []const u8, text: []const u8) bool {
        const client = if (self.client) |*c| c else return false;
        var req = proto.Request{
            .kind = @intFromEnum(proto.Kind.forget),
            .lang = @intFromEnum(self.lang),
        };
        req.setReading(reading);
        req.setChoice(text);
        var rep = proto.Reply{};
        client.call(&req, &rep) catch {
            client.close();
            self.client = null;
            return false;
        };
        return (rep.flags2[0] & proto.Reply.forgotten) != 0;
    }

    fn resetBuffer(self: *TextService) void {
        shared.buffer_len = 0;
        shared.display_len = 0;
        shared.tail_len = 0;
        shared.syl_mode = false;
        shared.syl_len = 0;
        shared.picked_len = 0;
        shared.pick_count = 0;
        shared.cand_count = 0;
        shared.selection = 0;
        self.hideWindow();
        releaseContextIfIdle();
    }

    /// Give the thread's context reference back once nothing is waiting on
    /// it: no open composition and no reading. The reference belongs to the
    /// thread (see `Shared`), and every queued edit session took its own
    /// before it was queued, so dropping it cannot pull the ground out from
    /// under a session that is still waiting to run.
    ///
    /// Called from two places because the composition ends *inside* an
    /// asynchronous session: `resetBuffer` (the synchronous half) and
    /// `endComposition` (the half that runs later). Missing the second one
    /// leaks a context reference on every commit and every cancel.
    fn releaseContextIfIdle() void {
        if (shared.composition != null or shared.buffer_len != 0) return;
        if (shared.context) |c| {
            _ = c.*.Release(c);
            shared.context = null;
        }
    }

    fn cancelComposition(self: *TextService) void {
        if (shared.composition != null) {
            self.requestSession(.cancel);
        } else {
            self.hideWindow();
        }
    }

    // ---- Edit sessions -------------------------------------------------

    /// Request one asynchronous edit session.
    ///
    /// Each session is its own allocation: with `TF_ES_ASYNC` the framework
    /// queues the request and runs `DoEditSession` from the message loop,
    /// possibly several keystrokes later. The text therefore has to travel
    /// *inside* the session object — reading `shared.buffer` in the callback
    /// would apply whatever the user typed in between.
    fn requestSession(self: *TextService, p: Pending) void {
        const ctx = shared.context orelse {
            log.write("session: no context cached, edit dropped ({s})", .{@tagName(p)});
            return;
        };
        const s = self.alloc.create(EditSession) catch {
            log.write("session: alloc failed, edit dropped ({s})", .{@tagName(p)});
            return;
        };
        s.* = .{
            .vtbl = &text_edit_session_vt,
            .ref = 1,
            .alloc = self.alloc,
            .svc = self,
            .context = ctx,
            .pending = p,
            .text = undefined,
            .text_len = 0,
        };
        // References: the session holds one on the context (so it survives
        // `deactivate` releasing ours) and one on the service (so the service
        // cannot be freed while the callback is still pending). Both are
        // dropped when the session's refcount reaches zero.
        _ = ctx.*.AddRef(ctx);
        _ = self.refAdd();
        switch (p) {
            .none => {},
            .update => {
                // The composition shows the segmented reading when one has
                // been computed; before the first convert answers (or with no
                // engine at all) the raw reading is what there is to show.
                const src = if (shared.display_len > 0) shared.display[0..shared.display_len] else shared.buffer[0..shared.buffer_len];
                const n = @min(MAX_TEXT, src.len);
                @memcpy(s.text[0..n], src[0..n]);
                s.text_len = n;
            },
            .commit => {
                // Apply the engine's 全角/半角 and 简中/繁体 state to the text
                // at the last moment, before it reaches the document. Both are
                // pure text transforms, so they are a single call here rather
                // than a change to every commit path.
                const raw = shared.commit_buf[0 .. @min(MAX_TEXT, shared.commit_len)];
                s.text_len = @intCast(variant.apply(raw, &s.text, shared.width_full, shared.variant_trad).len);
            },
            .cancel => {},
        }
        var hr: HRESULT = E_FAIL;
        const call_hr = ctx.*.RequestEditSession(ctx, self.client_id, @ptrCast(s), TF_ES_ASYNC_READWRITE, &hr);
        if (call_hr != S_OK) {
            // The framework never took its reference and will never call
            // DoEditSession; release ours so the object does not leak.
            log.write("session {s}: RequestEditSession=0x{x} sessionHr=0x{x}", .{
                @tagName(p), @as(u32, @bitCast(call_hr)), @as(u32, @bitCast(hr)),
            });
            _ = s.*.vtbl.Release(@ptrCast(s));
        }
    }

    /// Focus lost (document switch or application switch). An open reading is
    /// committed as-is — typing "nihao" in one app and switching away must not
    /// leave the letters waiting in another app's edit buffer.
    fn setFocus(self: *TextService, foreground: bool) void {
        if (foreground) {
            // Focus is back on this thread: restore the English badge if the
            // session is still in English mode (focus loss hid it with the
            // window).
            if (shared.english_mode) self.showEnglishBadge();
            // And tell the engine, so its tray icon shows what this window is
            // actually in. Never spawns: a focus change must not start a
            // process. A tray click that landed while we were away is
            // adopted here too.
            self.pushEngineMode(false);
            // New focus target: drop the stale caret so the next window draw
            // waits for GetTextExt instead of reusing the old window's spot.
            shared.position_fresh = false;
            return;
        }
        log.write("focus lost: committing open reading (buf={d})", .{shared.buffer_len});
        if (shared.buffer_len > 0) self.commit(null);
        self.hideWindow();
    }

    /// Replace the composition text, keeping the caret at its end. Starts the
    /// composition over the current selection when there is none yet.
    fn writeComposition(self: *TextService, ctx: *ITfContext, ec: TfEditCookie, text: []const u8) void {
        shared.in_composition_update = true;
        defer shared.in_composition_update = false;
        if (shared.composition == null) {
            const base = insertAtSelection(ctx, ec, "", true) orelse return;
            defer _ = base.*.Release(base);

            var comp_iface: LPVOID = null;
            if (ctx.*.QueryInterface(ctx, &IID_ITfContextComposition, &comp_iface) != S_OK or comp_iface == null) {
                log.write("composition: QueryInterface(ITfContextComposition) failed", .{});
                return;
            }
            const cc: *ITfContextComposition = @ptrCast(@alignCast(comp_iface.?));
            defer _ = cc.*.Release(cc);

            var comp: ?*ITfComposition = null;
            const hr = cc.*.StartComposition(cc, ec, base, @ptrCast(&self.cs), &comp);
            if (hr != S_OK or comp == null) {
                log.write("composition: StartComposition hr=0x{x}", .{@as(u32, @bitCast(hr))});
                return;
            }
            shared.composition = comp;
            log.write("composition: started", .{});
        }

        var range: ?*ITfRange = null;
        const comp = shared.composition.?;
        if (comp.*.GetRange(comp, &range) != S_OK or range == null) {
            log.write("composition: GetRange failed", .{});
            return;
        }
        const r = range.?;
        defer _ = r.*.Release(r);

        // SetText wants a non-null pointer even for an empty string; cch = 0
        // is what clears the range.
        var wide: [MAX_TEXT * 2]u16 = undefined;
        const n = win32.toUtf16(&wide, text);
        const set_hr = r.*.SetText(r, ec, 0, wide[0..].ptr, @intCast(n));
        if (set_hr != S_OK) log.write("composition: SetText hr=0x{x}", .{@as(u32, @bitCast(set_hr))});

        // Park the caret at the end of the composition using a collapsed
        // *copy*, so the composition keeps its original range for the next
        // update and the next keystroke extends it.
        var end: ?*ITfRange = null;
        if (r.*.Clone(r, &end) == S_OK and end != null) {
            const e = end.?;
            defer _ = e.*.Release(e);
            _ = e.*.Collapse(e, ec, TF_ANCHOR_END);
            var new_sel = [1]TF_SELECTION{.{ .range = e, .ase = TF_AE_END, .fInterimChar = 0 }};
            _ = ctx.*.SetSelection(ctx, ec, 1, &new_sel[0]);
        }

        // Anchor the candidate window to the *start* of the composition, not
        // its end: if it tracked the caret it would slide one character to the
        // right on every keystroke — the "候选框老乱动" bug. Pin it under the
        // first pinyin character like every mainstream IME, so only the typed
        // text grows and the box stays put. `r` is still the full composition
        // range here (we never collapse it in place), so clone a start-anchored
        // copy for the measurement.
        var start: ?*ITfRange = null;
        if (r.*.Clone(r, &start) == S_OK and start != null) {
            const s = start.?;
            defer _ = s.*.Release(s);
            _ = s.*.Collapse(s, ec, TF_ANCHOR_START);
            self.updateCaret(ctx, ec, s);
        }
        // `updateCaret` just recomputed shared.caret_x/y from the composition's
        // real screen position (GetTextExt). Reposition now: the synchronous
        // syncWindow in onKeyDown drew the box at the *previous* keystroke's
        // caret, so without this the window lags one character behind (first
        // char shows at the old spot, second char catches up). This runs on the
        // same edit-session thread as the window, so MoveWindow is safe here.
        self.syncWindow();
    }

    fn endComposition(_: *TextService, ec: TfEditCookie) void {
        if (shared.composition) |c| {
            _ = c.*.EndComposition(c, ec);
            _ = c.*.Release(c);
            shared.composition = null;
            releaseContextIfIdle();
        }
    }

    /// Ask the context view where the caret is, in screen pixels, so the
    /// candidate window can sit right under it.
    fn updateCaret(_: *TextService, ctx: *ITfContext, ec: TfEditCookie, range: *ITfRange) void {
        // Any position measured inside an edit session is authoritative for the
        // current window, so re-enable the synchronous pre-draw for later keys.
        shared.position_fresh = true;
        var view: ?*ITfContextView = null;
        if (ctx.*.GetActiveView(ctx, &view) == S_OK and view != null) {
            const v = view.?;
            defer _ = v.*.Release(v);
            var rc = win32.RECT{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
            var clipped: BOOL = 0;
            if (v.*.GetTextExt(v, ec, range, &rc, &clipped) == S_OK and (rc.right > rc.left or rc.bottom > rc.top)) {
                shared.caret_x = rc.left;
                shared.caret_y = rc.bottom + 2;
                return;
            }
            var screen = win32.RECT{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
            if (v.*.GetScreenExt(v, &screen) == S_OK and screen.bottom > screen.top) {
                shared.caret_x = screen.left + 8;
                shared.caret_y = screen.top + 24;
                return;
            }
        }
        // Last resort: the window caret or the mouse position.
        if (is_windows) {
            var pt = win32.POINT{ .x = 0, .y = 0 };
            if (win32.GetCaretPos(&pt) != 0) {
                if (win32.GetFocus()) |hwnd| _ = win32.ClientToScreen(hwnd, &pt);
                shared.caret_x = pt.x;
                shared.caret_y = pt.y + 20;
                return;
            }
            var cur = win32.POINT{ .x = 0, .y = 0 };
            if (win32.GetCursorPos(&cur) != 0) {
                shared.caret_x = cur.x;
                shared.caret_y = cur.y + 20;
            }
        }
    }

    /// Recompute the caret from the thread's own caret — no edit cookie
    /// needed, so it is callable from anywhere on the UI thread (the
    /// synchronous onKeyDown tail, ITfTextLayoutSink::OnLayoutChange).
    /// Only overwrites the cached position when this thread actually has a
    /// caret: hosts that draw their own caret (browsers, some editors) make
    /// GetCaretPos fail, and falling back to the mouse there would teleport
    /// the box, so the cached (GetTextExt) position is kept instead.
    fn refreshCaretFromThread() void {
        if (!is_windows) return;
        var pt = win32.POINT{ .x = 0, .y = 0 };
        if (win32.GetCaretPos(&pt) == 0) return;
        if (win32.GetFocus()) |hwnd| _ = win32.ClientToScreen(hwnd, &pt);
        shared.caret_x = pt.x;
        shared.caret_y = pt.y + 20;
    }

    /// CTF tells us when the application (or another TIP) ended our
    /// composition. Drop the reference and the cached state, otherwise the
    /// next keystroke would write through a dead ITfComposition.
    fn onCompositionTerminated(self: *TextService, comp: ?*ITfComposition) HRESULT {
        if (comp) |c| {
            if (c == shared.composition) {
                _ = c.*.Release(c);
                shared.composition = null;
                self.resetBuffer();
            }
        }
        return S_OK;
    }

    // ---- Candidate window ----------------------------------------------

    fn syncWindow(self: *TextService) void {
        if (!cw.is_windows or !shared.use_window) return;
        if (shared.cand_count == 0) {
            // No dictionary match for the current reading: "asdf" is nobody's
            // pinyin, and mid-word prefixes such as "nih" match nothing on
            // their own. The composition is nevertheless still open — the
            // reading sits underlined in the document — so the window must
            // stay up: hiding it here is the "候选框不持续显示" bug, where the
            // box flashed once on the first letter and never came back.
            // Mainstream IMEs behave the same way: the window stays and shows
            // the raw reading as its only line, and Enter/Space then commit
            // those letters verbatim — which is exactly what `commit` already
            // does when the candidate list is empty.
            if (shared.buffer_len > 0 and self.ensureWindow()) {
                const w = shared.window.?;
                // pool[0] is dead while cand_count is 0, so it can hold the
                // display copy. Both the copy and the view live in the
                // thread-local `shared`, so the slice `set_candidates` keeps
                // stays valid until the next keystroke refreshes it.
                //
                // Show the *segmented* reading (`he'wo'z`), not the raw
                // letters: while the last syllable is still being typed there
                // is nothing to convert, and the split is the only feedback
                // that says "this is pinyin, keep going".
                const src = if (shared.display_len > 0) shared.display[0..shared.display_len] else shared.buffer[0..shared.buffer_len];
                const n = @min(src.len, MAX_TEXT);
                @memcpy(shared.pool[0][0..n], src[0..n]);
                const line = [_][]const u8{shared.pool[0][0..n]};
                w.set_candidates(&line, src);
                w.select(0);
                w.set_position(shared.caret_x, shared.caret_y);
                w.show();
                return;
            }
            self.hideWindow();
            return;
        }
        if (!self.ensureWindow()) return;
        const w = shared.window.?;
        // One vertical page of the list. `page` is the index of the first
        // visible row; the window numbers rows from there, so the second
        // page reads 11. 12. … and the digit keys keep matching what is on
        // screen.
        const start = @min(shared.page, shared.cand_count);
        const end = @min(start + cw.PAGE_ROWS, shared.cand_count);
        // Glosses for exactly the rows on screen, in page order. Candidates
        // past `MAX_TRANS` have none — the engine never sent one for them.
        for (start..end, 0..) |cand, k| {
            if (cand < MAX_TRANS) {
                shared.gloss_view[k] = .{
                    .en = shared.gloss_en[cand][0..shared.gloss_en_len[cand]],
                    .ja = shared.gloss_ja[cand][0..shared.gloss_ja_len[cand]],
                    .pos = shared.gloss_pos[cand][0..shared.gloss_pos_len[cand]],
                    .user = shared.cand_user[cand],
                };
            } else {
                shared.gloss_view[k] = .{ .user = shared.cand_user[cand] };
            }
        }
        const reading = if (shared.display_len > 0) shared.display[0..shared.display_len] else shared.buffer[0..shared.buffer_len];
        w.set_page(shared.cand_view[start..end], shared.gloss_view[0 .. end - start], start, reading);
        w.select(shared.selection - start);
        w.set_position(shared.caret_x, shared.caret_y);
        w.show();
    }

    /// ITfTextLayoutSink::OnLayoutChange. The document layout changed (caret
    /// moved, scrolled, reflowed) with no keystroke reaching us, so an open
    /// candidate window must follow the caret to its new spot. Runs on the
    /// thread that owns the context (the host UI thread), so both the thread
    /// caret and the window are reachable here.
    fn onLayoutChange(self: *TextService, lcode: i32, _: ?*ITfContextView) HRESULT {
        // TF_LC_CREATE=0, TF_LC_CHANGE=1, TF_LC_DESTROY=2. Only a real change
        // (or creation) can move the caret; DESTROY tears the view down.
        if (lcode != 1 and lcode != 0) return S_OK;
        // Our own composition SetText re-fires this re-entrantly; writeComposition
        // repositions accurately (GetTextExt) right after, so skip here to avoid
        // a competing, coarser GetCaretPos placement.
        if (shared.in_composition_update) return S_OK;
        // Nothing to follow when no reading is open: the window is hidden, so
        // repositioning it would only churn.
        if (shared.buffer_len == 0 and shared.composition == null) return S_OK;
        if (!cw.is_windows or !shared.use_window) return S_OK;
        // No edit cookie here, so GetTextExt is unavailable. While a
        // composition is open the Win32 thread caret is NOT synced to the
        // composition end, so calling GetCaretPos here would teleport the box
        // to a stale spot and fight writeComposition's GetTextExt — another
        // source of the "flashes to another spot while typing" bug. Keep the
        // last measured (GetTextExt) position and just repaint; the window
        // re-positions accurately on the next keystroke's edit session. Only
        // fall back to the thread caret when there is no composition (a bare
        // reading with no open composition), where GetTextExt was never the
        // source of truth.
        if (shared.composition == null) refreshCaretFromThread();
        self.syncWindow();
        return S_OK;
    }

    fn hideWindow(_: *TextService) void {
        if (shared.window) |w| w.hide();
    }

    /// Was the persistent English-mode badge. The floating 中/英 box is gone
    /// (2026-10-31: "不要悬浮的中/英那个提示框了") — the taskbar indicator and
    /// the tray icon carry the mode now — so the four restore paths that call
    /// this keep working and simply have nothing left to restore.
    fn showEnglishBadge(_: *TextService) void {}
};

// ---------------------------------------------------------------------------
// Engine tray-icon polling (one per thread)
// ---------------------------------------------------------------------------

/// How often the thread asks the engine whether its tray icon was clicked.
/// Short enough that a click feels immediate, long enough that the round trip
/// is invisible: four per second, on the host's own message loop.
const tray_poll_ms: u32 = 250;

/// `TIMERPROC` for that poll. `SetTimer(null, …)` creates a *thread* timer
/// whose callback is dispatched by the message loop of the thread that armed
/// it — the TSF UI thread, the only place the shared state may be touched.
/// No extra thread, no window, no marshalling.
fn trayTimerProc(_: ?win32.HWND, _: u32, _: usize, _: u32) callconv(.winapi) void {
    const svc = shared.tray_svc orelse return;
    _ = svc.pullEngineMode();
}

/// Arm the per-thread poll. Idempotent: a second call only resets the
/// interval. The engine hands back the timer id to kill it with (a thread
/// timer ignores the id passed in), so that is what is stored.
fn startTrayTimer() void {
    if (!is_windows or shared.tray_timer != 0) return;
    shared.tray_timer = win32.SetTimer(null, 1, tray_poll_ms, &trayTimerProc);
    if (shared.tray_timer == 0) {
        log.write("tray: SetTimer failed err={d}", .{win32.GetLastError()});
    } else {
        log.write("tray: poll timer armed id={d}", .{shared.tray_timer});
    }
}

/// Disarm it. Called when the last instance on the thread deactivates, so a
/// thread that no longer hosts the IME stops talking to the engine.
fn stopTrayTimer() void {
    if (shared.tray_timer == 0) return;
    _ = win32.KillTimer(null, shared.tray_timer);
    shared.tray_timer = 0;
}

/// True when a tray click announced by `click_seq` can be adopted: the thread
/// has not seen that sequence yet and nothing is being read. A click that
/// lands while a reading is open must be left unconsumed (so the reading
/// finishes and the next poll adopts it), not swallowed by recording the
/// sequence without following it.
fn clickAdoptable(click_seq: u32, click_seen: u32, busy: bool) bool {
    return click_seq > click_seen and !busy;
}

/// Adopt a tray click if this thread is free to: records the sequence and
/// reports whether it did. A busy thread leaves the sequence untouched so the
/// next poll still sees the same click.
fn adoptClick(click_seq: u32, click_seen: *u32, busy: bool) bool {
    if (!clickAdoptable(click_seq, click_seen.*, busy)) return false;
    click_seen.* = click_seq;
    return true;
}

/// Read one context compartment as an i32 flag. A missing compartment, a
/// value of another type or an unreadable compartment all mean "not set".
fn compartmentFlag(mgr: *ITfCompartmentMgr, guid: *const Guid) bool {
    var comp_out: ?*ITfCompartment = null;
    if (mgr.*.GetCompartment(mgr, guid, &comp_out) != S_OK) return false;
    const c = comp_out orelse return false;
    defer _ = c.*.Release(c);
    var v: Variant = std.mem.zeroes(Variant);
    if (c.*.GetValue(c, &v) != S_OK) return false;
    const l = v.long() orelse return false;
    return l != 0;
}

/// One *thread-level* compartment: the thread manager doubles as
/// ITfCompartmentMgr, and its compartments (conversion mode, keyboard
/// open/close) are the ones the system input-mode badge and the language bar
/// follow. The caller owns the returned reference.
fn threadCompartment(tim: *ITfThreadMgr, guid: *const Guid) ?*ITfCompartment {
    var out: LPVOID = null;
    if (tim.*.QueryInterface(tim, &IID_ITfCompartmentMgr, &out) != S_OK or out == null) return null;
    const mgr: *ITfCompartmentMgr = @ptrCast(@alignCast(out.?));
    defer _ = mgr.*.Release(mgr);
    var comp_out: ?*ITfCompartment = null;
    if (mgr.*.GetCompartment(mgr, guid, &comp_out) != S_OK) return null;
    return comp_out;
}

/// The thread's keyboard open/close flag, or null when it cannot be read.
/// 1 = open (中文), 0 = closed (英文) — the convention every Microsoft IME uses
/// and the one `writeOpenClose` writes.
fn readOpenClose(tim: *ITfThreadMgr) ?i32 {
    const c = threadCompartment(tim, &GUID_COMPARTMENT_KEYBOARD_OPENCLOSE) orelse return null;
    defer _ = c.*.Release(c);
    var v: Variant = std.mem.zeroes(Variant);
    if (c.*.GetValue(c, &v) != S_OK) return null;
    return v.long();
}

/// The thread's current conversion mode, or null when it cannot be read (no
/// compartment, empty value, value of another type).
fn readConversionMode(tim: *ITfThreadMgr) ?i32 {
    const c = threadCompartment(tim, &GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION) orelse return null;
    defer _ = c.*.Release(c);
    var v: Variant = std.mem.zeroes(Variant);
    if (c.*.GetValue(c, &v) != S_OK) return null;
    return v.long();
}

/// Mirror our 中/英 state into the thread's conversion-mode compartment so the
/// system input-mode badge (the little 拼/英 box near the caret), the language
/// bar and Ctrl+Space agree with what a Shift tap just did. Before this, a tap
/// only flipped a bool inside the DLL — invisible to the user, which is what
/// the "没有中英切换" report was about.
///
/// Read-modify-write: only the NATIVE bit is touched, so half/full-width and
/// any other bit a host set survives. Every failure path logs and returns: an
/// indicator that refuses to move must never stop the user from typing.
fn writeConversionMode(self: *TextService, english: bool) void {
    const tim = self.thread_mgr orelse return;
    const c = threadCompartment(tim, &GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION) orelse {
        log.write("mode: conversion compartment unavailable", .{});
        return;
    };
    defer _ = c.*.Release(c);
    // Never-set reads as VT_EMPTY; start from NATIVE (Chinese) then, so a
    // switch to English is still a real change and gets written.
    var current: i32 = TF_CONVERSIONMODE_NATIVE;
    var v: Variant = std.mem.zeroes(Variant);
    if (c.*.GetValue(c, &v) == S_OK) {
        if (v.long()) |cur| current = cur;
    }
    const next: i32 = if (english) current & ~TF_CONVERSIONMODE_NATIVE else current | TF_CONVERSIONMODE_NATIVE;
    if (next == current) return;
    const nv = Variant.fromI32(next);
    const hr = c.*.SetValue(c, self.client_id, &nv);
    log.write("mode: conversion english={} {d}->{d} hr=0x{x}", .{ english, current, next, @as(u32, @bitCast(hr)) });
}

/// Mirror the 中/英 state into the thread's keyboard **open/close**
/// compartment.
///
/// This is a different compartment from the conversion mode above, and it is
/// the one the taskbar input indicator reads when it decides whether to paint
/// 中 or 英. The conversion-mode NATIVE bit is what the classic language bar
/// and Ctrl+Space look at — writing only that left the indicator with no idea
/// which word to show, so it fell back to drawing the profile's IconFile tile
/// (Microsoft Pinyin's 拼) in both modes. That is the "只有拼" report.
///
/// Value convention, same as every Microsoft IME: 1 = keyboard open (中文),
/// 0 = closed (英文).
///
/// Re-enabled 2026-10-23 21:21: the heap corruption was the language-bar
/// item's thread-local lifetime, not this compartment write (which hands no
/// pointer to anyone). This is now the *only* mechanism that can put 中 / 英 on
/// the taskbar: Windows paints it from this compartment, next to the profile's
/// IconFile tile.
var openclose_enabled: bool = true;

fn writeOpenClose(self: *TextService, english: bool) void {
    const tim = self.thread_mgr orelse return;
    const c = threadCompartment(tim, &GUID_COMPARTMENT_KEYBOARD_OPENCLOSE) orelse {
        log.write("mode: openclose compartment unavailable", .{});
        return;
    };
    defer _ = c.*.Release(c);
    const want: i32 = if (english) 0 else 1;
    var v: Variant = std.mem.zeroes(Variant);
    if (c.*.GetValue(c, &v) == S_OK) {
        if (v.long()) |cur| {
            if (cur == want) return;
        }
    }
    const nv = Variant.fromI32(want);
    const hr = c.*.SetValue(c, self.client_id, &nv);
    log.write("mode: openclose english={} -> {d} hr=0x{x}", .{ english, want, @as(u32, @bitCast(hr)) });
}

/// Insert `text` at the selection — or, with `query_only`, just ask where the
/// insertion point is — and return the affected range. The caller owns the
/// returned reference.
///
/// This is the only reliable way to get a range: `GetSelection` returns zero
/// selections in contexts that have no explicit selection (plain edit
/// controls among them), and a composition started from nothing was silently
/// dropped — keystrokes produced no visible reaction at all.
fn insertAtSelection(ctx: *ITfContext, ec: TfEditCookie, text: []const u8, query_only: bool) ?*ITfRange {
    var out: LPVOID = null;
    if (ctx.*.QueryInterface(ctx, &IID_ITfInsertAtSelection, &out) != S_OK or out == null) {
        log.write("composition: QueryInterface(ITfInsertAtSelection) failed", .{});
        return null;
    }
    const ins: *ITfInsertAtSelection = @ptrCast(@alignCast(out.?));
    defer _ = ins.*.Release(ins);

    var wide: [MAX_TEXT * 2]u16 = undefined;
    const n = win32.toUtf16(&wide, text);
    const flags: DWORD = if (query_only) TF_IAS_QUERYONLY else 0;
    var range: ?*ITfRange = null;
    const hr = ins.*.InsertTextAtSelection(ins, ec, flags, wide[0..].ptr, @intCast(n), &range);
    if (hr != S_OK or range == null) {
        log.write("composition: InsertTextAtSelection hr=0x{x} query_only={}", .{ @as(u32, @bitCast(hr)), query_only });
        return null;
    }
    return range;
}

/// One-shot asynchronous edit session.
///
/// `DoEditSession` runs from the message loop *after* the keystroke that
/// requested it has returned, so the session carries everything it needs:
/// a snapshot of the text at request time, plus references to the service
/// and the context (so both outlive a `deactivate` that happens before the
/// callback runs).
///
/// Reference rules (plain COM):
///   * created with ref = 1 — the caller's vote;
///   * the framework AddRefs around the request and Releases after the
///     callback;
///   * `DoEditSession` returns the caller's vote before returning;
///   * at zero the session drops the context and service votes and frees
///     itself — the context vote travels with the session, so a failed
///     `RequestEditSession` (framework never took its reference) cannot leak
///     it.
const EditSession = struct {
    vtbl: ITfEditSession,
    ref: ULONG,
    alloc: std.mem.Allocator,
    svc: *TextService,
    context: *ITfContext,
    pending: Pending,
    text: [MAX_TEXT]u8,
    text_len: usize,

    fn refAdd(self: *EditSession) ULONG {
        self.ref += 1;
        return self.ref;
    }

    fn refRelease(self: *EditSession) ULONG {
        self.ref -= 1;
        const remaining = self.ref;
        if (remaining == 0) {
            _ = self.context.*.Release(self.context);
            _ = self.svc.refRelease();
            self.alloc.destroy(self);
        }
        // Return the LOCAL copy, never `self.ref`: this DLL allocates from the
        // page allocator, whose `destroy` unmaps the object's pages outright.
        // Reading any field afterwards is an access violation that takes the
        // host process down — this exact line crashed Notepad on every first
        // keystroke (WER 0xc0000005 in EditSession.refRelease, 2026-10-22).
        // `TextService.refRelease` and `ClassFactory.release` already do it
        // right; this one was missed.
        return remaining;
    }
};

// ---------------------------------------------------------------------------
// Our vtables
// ---------------------------------------------------------------------------

/// Recover the owning service from an interface field. Each helper declares
/// `*TextService` as its result type, which is what `@fieldParentPtr` needs.
fn svcUnk(i: *IUnknown) *TextService {
    return @fieldParentPtr("unk", i);
}
fn svcTip(i: *ITfTextInputProcessor) *TextService {
    return @fieldParentPtr("tip", i);
}
fn svcKes(i: *ITfKeyEventSink) *TextService {
    return @fieldParentPtr("kes", i);
}
fn svcTfs(i: *ITfThreadFocusSink) *TextService {
    return @fieldParentPtr("tfs", i);
}
fn svcTls(i: *ITfTextLayoutSink) *TextService {
    return @fieldParentPtr("tls", i);
}
fn svcCcs(i: *ITfCompartmentEventSink) *TextService {
    return @fieldParentPtr("ccs", i);
}
fn svcCs(i: *ITfCompositionSink) *TextService {
    return @fieldParentPtr("cs", i);
}
fn svcEdit(i: *ITfEditSession) *EditSession {
    return @fieldParentPtr("vtbl", i);
}

const text_service_iunknown_vt: IUnknownVtbl = .{
    .QueryInterface = wrap_unk.qi,
    .AddRef = wrap_unk.addref,
    .Release = wrap_unk.release,
};

const wrap_unk = struct {
    fn qi(i: *IUnknown, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT {
        return svcUnk(i).qiDispatch(riid, ppv);
    }
    fn addref(i: *IUnknown) callconv(.winapi) ULONG {
        return svcUnk(i).refAdd();
    }
    fn release(i: *IUnknown) callconv(.winapi) ULONG {
        return svcUnk(i).refRelease();
    }
};

const text_service_tip_vt: ITfTextInputProcessorVtbl = .{
    .QueryInterface = wrap_tip.qi,
    .AddRef = wrap_tip.addref,
    .Release = wrap_tip.release,
    .Activate = wrap_tip.activate,
    .Deactivate = wrap_tip.deactivate,
};

const wrap_tip = struct {
    fn qi(i: *ITfTextInputProcessor, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT {
        return svcTip(i).qiDispatch(riid, ppv);
    }
    fn addref(i: *ITfTextInputProcessor) callconv(.winapi) ULONG {
        return svcTip(i).refAdd();
    }
    fn release(i: *ITfTextInputProcessor) callconv(.winapi) ULONG {
        return svcTip(i).refRelease();
    }
    fn activate(i: *ITfTextInputProcessor, ptim: ?*ITfThreadMgr, tid: TfClientId) callconv(.winapi) HRESULT {
        return svcTip(i).activate(ptim, tid);
    }
    fn deactivate(i: *ITfTextInputProcessor) callconv(.winapi) HRESULT {
        return svcTip(i).deactivate();
    }
};

const text_service_kes_vt: ITfKeyEventSinkVtbl = .{
    .QueryInterface = wrap_kes.qi,
    .AddRef = wrap_kes.addref,
    .Release = wrap_kes.release,
    .OnSetFocus = wrap_kes.on_set_focus,
    .OnTestKeyDown = wrap_kes.on_test_down,
    .OnTestKeyUp = wrap_kes.on_test_up,
    .OnKeyDown = wrap_kes.on_down,
    .OnKeyUp = wrap_kes.on_up,
    .OnPreservedKey = wrap_kes.on_preserved,
};

const wrap_kes = struct {
    fn qi(i: *ITfKeyEventSink, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT {
        // Logged because CTF queries the sink before advising it: seeing this
        // line proves the sink pointer handed to AdviseKeyEventSink was
        // dereferenceable, and its absence means CTF rejected the tid first.
        log.write("kes.QI reached", .{});
        return svcKes(i).qiDispatch(riid, ppv);
    }
    fn addref(i: *ITfKeyEventSink) callconv(.winapi) ULONG {
        return svcKes(i).refAdd();
    }
    fn release(i: *ITfKeyEventSink) callconv(.winapi) ULONG {
        return svcKes(i).refRelease();
    }
    fn on_set_focus(i: *ITfKeyEventSink, fForeground: BOOL) callconv(.winapi) HRESULT {
        // Document-level focus change. Application switches do NOT arrive
        // here — they come through ITfThreadFocusSink (see `tfs` below).
        svcKes(i).setFocus(fForeground != FALSE);
        return S_OK;
    }
    fn on_test_down(i: *ITfKeyEventSink, pic: ?*ITfContext, wparam: usize, lparam: isize, eaten: *BOOL) callconv(.winapi) HRESULT {
        _ = lparam;
        log.write("kes.testdown WRAPPER vk=0x{x}", .{@as(u16, @truncate(wparam))});
        return svcKes(i).onTestKeyDown(pic, wparam, eaten);
    }
    fn on_test_up(i: *ITfKeyEventSink, pic: ?*ITfContext, wparam: usize, lparam: isize, eaten: *BOOL) callconv(.winapi) HRESULT {
        _ = lparam;
        _ = pic;
        log.write("kes.testup WRAPPER vk=0x{x}", .{@as(u16, @truncate(wparam))});
        return svcKes(i).onTestKeyUp(wparam, eaten);
    }
    fn on_down(i: *ITfKeyEventSink, pic: ?*ITfContext, wparam: usize, lparam: isize, eaten: *BOOL) callconv(.winapi) HRESULT {
        _ = lparam;
        return svcKes(i).onKeyDown(pic, wparam, eaten);
    }
    fn on_up(i: *ITfKeyEventSink, pic: ?*ITfContext, wparam: usize, lparam: isize, eaten: *BOOL) callconv(.winapi) HRESULT {
        _ = lparam;
        return svcKes(i).onKeyUp(pic, wparam, eaten);
    }
    fn on_preserved(i: *ITfKeyEventSink, pic: ?*ITfContext, rguid: REFIID, eaten: *BOOL) callconv(.winapi) HRESULT {
        _ = i;
        _ = pic;
        _ = rguid;
        eaten.* = FALSE;
        return S_OK;
    }
};

// ---------------------------------------------------------------------------
// The 中/英 language bar item — the taskbar-tray indicator.
//
// One item per thread, exactly like the candidate window: msctf creates
// duplicate TIP instances on the same thread, and one AddItem per instance
// would put several buttons in the tray. The item is added when the first
// instance on the thread activates and removed when the last one deactivates.
//
// It is a threadlocal static object (no allocation, lifetime = thread): COM
// only ever hands out pointers to its interface fields, and every field is a
// pointer to a static vtable, so the addresses are stable.
//
// `svc` is an owned reference to the instance that currently answers OnClick.
// It is refreshed on every activation, so a click always reaches a live
// TextService even after msctf replaced the instance that added the item.
// ---------------------------------------------------------------------------
/// Which of the two indicator tiles an instance fills.
///
/// The taskbar indicator shows 中/英 and the scheme word as two separate tiles
/// — that is what Qingjian shows and what a one-tile icon cannot reproduce.
/// `mode` owns the 中/英 tile (an icon), `scheme` owns the 拼 tile (text).
const LangBarSlot = enum { mode, scheme };

/// The GUID the scheme tile is filed under. `GUID_LBI_INPUTMODE` is reserved
/// for the mode tile, so this one is ours; Windows files it as an ordinary
/// language-bar item and shows it next to the mode tile.
pub const GUID_LBI_MARIN_SCHEME = Guid.make(0x5B2A7C41, 0x9E13, 0x4D6B, .{ 0x8A, 0x2F, 0x61, 0xC4, 0x37, 0x90, 0xBE, 0x52 });

const LangBarItem = struct {
    item: ITfLangBarItem,
    button: ITfLangBarItemButton,
    source: ITfSource,

    ref: ULONG,
    /// Mirrors Show(FALSE) — the language bar hid us (e.g. another IME's item
    /// took the GUID_LBI_INPUTMODE slot).
    hidden: bool,
    /// The live instance a tray click is forwarded to (owned reference).
    svc: ?*TextService,
    /// The label currently shown, as a null-terminated wide string. This is
    /// what GetText hands the language bar; GetInfo carries the same text.
    label: [8:0]u16 = std.mem.zeroes([8:0]u16),
    /// Which tile this instance is.
    slot: LangBarSlot = .mode,
    /// The GUID GetInfo reports — what the language bar files this item under.
    guid: Guid = Guid.make(0, 0, 0, .{ 0, 0, 0, 0, 0, 0, 0, 0 }),
    /// Sinks advised on *this* item. Per-instance, and the instances are
    /// thread-local, so two threads can never share or race on a sink list
    /// (a process-wide list here corrupted Explorer's heap on 2026-10-23).
    sinks: [4]LangBarSink = undefined,
    sink_count: usize = 0,
    cookie_seq: DWORD = 0,

    fn refAdd(self: *LangBarItem) ULONG {
        self.ref += 1;
        return self.ref;
    }

    fn refRelease(self: *LangBarItem) ULONG {
        if (self.ref > 0) self.ref -= 1;
        return self.ref;
    }

    fn qiDispatch(self: *LangBarItem, riid: REFIID, ppv: *LPVOID) HRESULT {
        const target: ?*anyopaque = if (riid.eql(&IID_IUnknown) or riid.eql(&IID_ITfLangBarItem))
            @ptrCast(&self.item)
        else if (riid.eql(&IID_ITfLangBarItemButton))
            @ptrCast(&self.button)
        else if (riid.eql(&IID_ITfSource))
            @ptrCast(&self.source)
        else blk: {
            ppv.* = null;
            break :blk null;
        };
        if (target) |t| {
            ppv.* = t;
            _ = self.refAdd();
            return S_OK;
        }
        return E_NOINTERFACE;
    }

    fn setLabel(self: *LangBarItem, text: []const u8) void {
        var buf = std.mem.zeroes([8:0]u16);
        const n = win32.toUtf16(&buf, text);
        buf[n] = 0;
        self.label = buf;
    }
};

/// Per-thread registration state for the indicator item.
///
/// The item *object* must be process-wide (msctf holds pointers to it and
/// queries it from threads that never created it), but `ITfLangBarItemMgr` is
/// QI'd off `ITfThreadMgr` and is therefore **per thread**: each thread has
/// its own item list, and the shell renders the indicator from the *focused*
/// thread's list. AddItem on thread A does not make the item visible on thread
/// B. Keeping `added`/`mgr` inside the singleton let the first activating
/// thread swallow the registration for every other thread in the process,
/// which looks exactly like "AddItem succeeded, nothing on screen".
///
/// Thread-local here is safe: nothing in this struct is ever handed to msctf.
const LangBarThread = struct {
    /// The thread's item manager, held between AddItem and RemoveItem (owned
    /// reference).
    mgr: ?*ITfLangBarItemMgr = null,
    /// True between AddItem and RemoveItem on this thread.
    added: bool = false,
};

threadlocal var langbar_thread: LangBarThread = .{};

/// The indicator tiles we register.
///
/// Only the mode tile is listed. A second tile (`slot = .scheme`, its own GUID)
/// was added on 2026-10-23 and every `AddItem` succeeded, but Windows never
/// drew it — the taskbar indicator only renders the `GUID_LBI_INPUTMODE` slot —
/// and hosts started dying with HEAP_CORRUPTION (0xc0000374) in conhost,
/// Notepad and SearchHost. One item is enough.
var langbar_all: [1]LangBarItem = .{
    .{
        .item = &langbar_item_vt,
        .button = &langbar_button_vt,
        .source = &langbar_source_vt,
        .ref = 1, // our own reference: the object is never heap-freed
        .hidden = false,
        .svc = null,
        .label = std.mem.zeroes([8:0]u16),
        .slot = .mode,
        .guid = GUID_LBI_INPUTMODE,
    },
};

const langbar_item_vt: ITfLangBarItemVtbl = .{
    .QueryInterface = wrap_langbar.item_qi,
    .AddRef = wrap_langbar.item_addref,
    .Release = wrap_langbar.item_release,
    .GetInfo = wrap_langbar.item_get_info,
    .GetStatus = wrap_langbar.item_get_status,
    .Show = wrap_langbar.item_show,
    .GetTooltipString = wrap_langbar.item_get_tooltip,
};

const langbar_button_vt: ITfLangBarItemButtonVtbl = .{
    .QueryInterface = wrap_langbar.btn_qi,
    .AddRef = wrap_langbar.btn_addref,
    .Release = wrap_langbar.btn_release,
    .GetInfo = wrap_langbar.btn_get_info,
    .GetStatus = wrap_langbar.btn_get_status,
    .Show = wrap_langbar.btn_show,
    .GetTooltipString = wrap_langbar.btn_get_tooltip,
    .OnClick = wrap_langbar.btn_on_click,
    .InitMenu = wrap_langbar.btn_init_menu,
    .OnMenuSelect = wrap_langbar.btn_on_menu_select,
    .GetIcon = wrap_langbar.btn_get_icon,
    .GetText = wrap_langbar.btn_get_text,
};

const langbar_source_vt: ITfSourceVtbl = .{
    .QueryInterface = wrap_langbar.src_qi,
    .AddRef = wrap_langbar.src_addref,
    .Release = wrap_langbar.src_release,
    .AdviseSink = wrap_langbar.src_advise_sink,
    .UnadviseSink = wrap_langbar.src_unadvise_sink,
};

/// Bounded diagnostic trace for the language-bar getters.
///
/// One question cannot be answered by reading this file: does the shell query
/// the item at all? On Win8+ the item is marshalled out of the host process,
/// so either the call arrives here — and the tile is drawable once GetText and
/// the style flags are right — or it never arrives, and no amount of GetText
/// work will put anything on screen. A dozen lines per process separates those
/// two cases without flooding the log from a getter the shell may call on
/// every repaint.
var langbar_query_log: u32 = 0;

fn logLangbarQuery(comptime what: []const u8) void {
    if (langbar_query_log >= 12) return;
    langbar_query_log += 1;
    log.write("langbar query: " ++ what ++ " tid={d}", .{win32.GetCurrentThreadId()});
}

fn svcLangBarItem(i: *ITfLangBarItem) *LangBarItem {
    return @fieldParentPtr("item", i);
}
fn svcLangBarButton(i: *ITfLangBarItemButton) *LangBarItem {
    return @fieldParentPtr("button", i);
}
fn svcLangBarSource(i: *ITfSource) *LangBarItem {
    return @fieldParentPtr("source", i);
}

const wrap_langbar = struct {
    // ---- ITfLangBarItem ------------------------------------------------- |
    fn item_qi(i: *ITfLangBarItem, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT {
        return svcLangBarItem(i).qiDispatch(riid, ppv);
    }
    fn item_addref(i: *ITfLangBarItem) callconv(.winapi) ULONG {
        return svcLangBarItem(i).refAdd();
    }
    fn item_release(i: *ITfLangBarItem) callconv(.winapi) ULONG {
        return svcLangBarItem(i).refRelease();
    }
    fn item_get_info(i: *ITfLangBarItem, pInfo: *TF_LANGBARITEMINFO) callconv(.winapi) HRESULT {
        const lb = svcLangBarItem(i);
        var info = std.mem.zeroes(TF_LANGBARITEMINFO);
        info.clsidService = CLSID_MarinTextService;
        // The mode tile must be GUID_LBI_INPUTMODE; the scheme tile carries its
        // own GUID so the two do not collide in the item list.
        info.guidItem = lb.guid;
        // A button shown in the taskbar tray: the bottom-right mark. No
        // TEXTCOLORICON — that flag means "draw text instead of an icon", and
        // this tile now carries a real 中/英 icon. Asking for both leaves the
        // indicator free to draw neither, which is where the 21:55 build ended
        // up: queried, answered with text, still nothing on screen.
        info.dwStyle = TF_LBI_STYLE_BTN_BUTTON | TF_LBI_STYLE_BTN_MENU | TF_LBI_STYLE_SHOWNINTRAY;
        info.ulSort = 0;
        setInfoLabelWide(&info, std.mem.sliceTo(&lb.label, 0));
        pInfo.* = info;
        logLangbarQuery("GetInfo");
        return S_OK;
    }
    fn item_get_status(i: *ITfLangBarItem, pdwStatus: *DWORD) callconv(.winapi) HRESULT {
        pdwStatus.* = if (svcLangBarItem(i).hidden) TF_LBI_STATUS_HIDDEN else 0;
        return S_OK;
    }
    fn item_show(i: *ITfLangBarItem, fShow: BOOL) callconv(.winapi) HRESULT {
        svcLangBarItem(i).hidden = (fShow == FALSE);
        return S_OK;
    }
    fn item_get_tooltip(i: *ITfLangBarItem, pbstrText: *win32.BSTR) callconv(.winapi) HRESULT {
        _ = i;
        pbstrText.* = allocBstr(langbar_tooltip_text);
        if (pbstrText.* == null) return E_OUTOFMEMORY;
        return S_OK;
    }

    // ---- ITfLangBarItemButton ------------------------------------------- |
    fn btn_qi(i: *ITfLangBarItemButton, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT {
        return svcLangBarButton(i).qiDispatch(riid, ppv);
    }
    fn btn_addref(i: *ITfLangBarItemButton) callconv(.winapi) ULONG {
        return svcLangBarButton(i).refAdd();
    }
    fn btn_release(i: *ITfLangBarItemButton) callconv(.winapi) ULONG {
        return svcLangBarButton(i).refRelease();
    }
    fn btn_get_info(i: *ITfLangBarItemButton, pInfo: *TF_LANGBARITEMINFO) callconv(.winapi) HRESULT {
        return item_get_info(@ptrCast(i), pInfo);
    }
    fn btn_get_status(i: *ITfLangBarItemButton, pdwStatus: *DWORD) callconv(.winapi) HRESULT {
        return item_get_status(@ptrCast(i), pdwStatus);
    }
    fn btn_show(i: *ITfLangBarItemButton, fShow: BOOL) callconv(.winapi) HRESULT {
        return item_show(@ptrCast(i), fShow);
    }
    fn btn_get_tooltip(i: *ITfLangBarItemButton, pbstrText: *win32.BSTR) callconv(.winapi) HRESULT {
        return item_get_tooltip(@ptrCast(i), pbstrText);
    }
    fn btn_on_click(i: *ITfLangBarItemButton, click: i32, pt: win32.POINT, prcArea: *const win32.RECT) callconv(.winapi) HRESULT {
        _ = i;
        _ = click;
        _ = pt;
        _ = prcArea;
        // Deliberately does nothing.
        //
        // Forwarding the click needs a TextService pointer, and the item is a
        // process-wide singleton that outlives every instance — a stale `svc`
        // here is the same class of bug that corrupted the heap on 2026-10-23.
        // Switching stays on the Shift tap, which needs no cross-thread object.
        return S_OK;
    }
    fn btn_init_menu(i: *ITfLangBarItemButton, pMenu: ?*const ITfMenu) callconv(.winapi) HRESULT {
        _ = i;
        const menu = pMenu orelse return E_INVALIDARG;
        // The two mode choices are all the indicator menu needs; the full
        // settings menu stays on the engine's notification-area icon.
        // cch counts WCHARs including the null, as in the shipped Weasel TSF.
        _ = menu.vtable.AddMenuItem(menu, 1, 0, null, null, win32.L("切到中文"), 5, null);
        _ = menu.vtable.AddMenuItem(menu, 2, 0, null, null, win32.L("切到英文"), 5, null);
        return S_OK;
    }
    fn btn_on_menu_select(i: *ITfLangBarItemButton, wID: DWORD) callconv(.winapi) HRESULT {
        _ = i;
        if (wID == 1 or wID == 2) {
            if (shared.tray_svc) |svc| {
                svc.setEnglish(wID == 2);
            } else {
                log.write("langbar menu: no live service on this thread", .{});
            }
        }
        return S_OK;
    }
    fn btn_get_icon(i: *ITfLangBarItemButton, phIcon: *win32.HICON) callconv(.winapi) HRESULT {
        _ = i;
        logLangbarQuery("GetIcon");
        phIcon.* = null;
        langbarIcons();
        // Read the process-wide mirror, never `shared` — this runs on msctf's
        // marshalling thread, where the thread-local mode is a fresh default.
        const icon = if (langbar_mode_english) langbar_icon_en else langbar_icon_zh;
        if (icon == null) return S_FALSE;
        phIcon.* = icon;
        // Handing back a real HICON is what crashed Explorer, Notepad, conhost
        // and SearchHost with HEAP_CORRUPTION (0xc0000374) on 2026-10-23 — but
        // the corruption came from the BSTR allocator, not from this handle
        // (see `allocBstrWide`). The handles above are process-wide and never
        // freed, so the shell may hold them indefinitely.
        return S_OK;
    }
    fn btn_get_text(i: *ITfLangBarItemButton, pbstrText: *win32.BSTR) callconv(.winapi) HRESULT {
        const label = &svcLangBarButton(i).label;
        logLangbarQuery("GetText");
        pbstrText.* = allocBstrWide(std.mem.sliceTo(@as([*:0]const u16, label), 0));
        if (pbstrText.* == null) return E_OUTOFMEMORY;
        return S_OK;
    }

    // ---- ITfSource: the language bar advises us to learn about updates --- |
    fn src_qi(i: *ITfSource, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT {
        return svcLangBarSource(i).qiDispatch(riid, ppv);
    }
    fn src_addref(i: *ITfSource) callconv(.winapi) ULONG {
        return svcLangBarSource(i).refAdd();
    }
    fn src_release(i: *ITfSource) callconv(.winapi) ULONG {
        return svcLangBarSource(i).refRelease();
    }
    fn src_advise_sink(i: *ITfSource, riid: REFIID, punk: ?*anyopaque, pdwCookie: *DWORD) callconv(.winapi) HRESULT {
        const lb = svcLangBarSource(i);
        if (punk == null or !riid.eql(&IID_ITfLangBarItemSink)) return E_FAIL;
        if (lb.sink_count >= lb.sinks.len) return E_FAIL;
        lb.cookie_seq += 1;
        const cookie = lb.cookie_seq;
        lb.sinks[lb.sink_count] = .{ .ptr = punk.?, .cookie = cookie };
        lb.sink_count += 1;
        pdwCookie.* = cookie;
        return S_OK;
    }
    fn src_unadvise_sink(i: *ITfSource, dwCookie: DWORD) callconv(.winapi) HRESULT {
        const lb = svcLangBarSource(i);
        var n: usize = 0;
        while (n < lb.sink_count) : (n += 1) {
            if (lb.sinks[n].cookie == dwCookie) {
                lb.sinks[n] = lb.sinks[lb.sink_count - 1];
                lb.sink_count -= 1;
                return S_OK;
            }
        }
        return S_OK; // unknown cookie: nothing to drop, not an error
    }
};

/// One advised language-bar sink. Kept inside the owning `LangBarItem` so the
/// list is per-item and per-thread. A process-wide list here was what corrupted
/// Explorer's heap on 2026-10-23 18:49 (0xc0000374): thread A's sink was called
/// from thread B, and two threads could race past the `>= len` check and write
/// `sinks[4]` on a `[4]` array.
const LangBarSink = struct { ptr: *anyopaque, cookie: DWORD };

/// The mode tile's label: one word, 中 or 英. The scheme tile has its own
/// label below — the two are separate indicator tiles, not one wide label.
const LABEL_ZH = "\u{4e2d}";
const LABEL_EN = "\u{82f1}";

/// The scheme tile's label: 拼 (pinyin). Fixed — MarinIME has one scheme.
const LABEL_SCHEME = "\u{62fc}";

/// The icon carries the mode word *only*: 中 / 英.
///
/// One character fills the tile at a legible size. Two characters in the same
/// 16×16 tile shrink to 8 px each and turn to mush at 100 % scaling, and the
/// input indicator gives this item exactly one tile — the scheme word 拼 is a
/// separate indicator slot, not something that can share this square.
const GLYPH_ZH = "\u{4e2d}";
const GLYPH_EN = "\u{82f1}";

/// The tray button's tooltip.
const langbar_tooltip_text = "MarinIME \u{4e2d}\u{82f1}";

/// Font for the two button icons. Same face the engine's tray icon uses, so
/// the taskbar mark and the notification-area icon look like one family.
const langbar_face: [*:0]const u16 = win32.L("Microsoft YaHei");

/// The language-bar button's own icons: 中 and 英.
///
/// Windows 11's input indicator draws `ITfLangBarItemButton::GetIcon` and only
/// falls back to the profile's `IconFile` when that fails. The profile points
/// at our `marin.ico`, whose glyph reads 拼, so a null icon left the indicator
/// showing 拼 in *both* modes — the "切到 MarinIME 只有拼" report. A text-only
/// button is not enough for this indicator: it is queried (`GetInfo`, `GetText`,
/// `GetIcon` in that order, see `logLangbarQuery`) and still draws nothing,
/// which is what a null HICON looks like — "the icon succeeded and it is empty".
///
/// **Process-wide, not thread-local.** `GetIcon` runs on msctf's marshalling
/// thread, which is not the thread that activated the TIP (measured: activate
/// on tid 142, GetIcon on tid 56128), and a GDI handle belongs to the process
/// anyway. Created once and never freed, so a handle handed to the shell stays
/// valid for the life of the process.
var langbar_icon_zh: win32.HICON = null;
var langbar_icon_en: win32.HICON = null;
var langbar_icons_drawn: bool = false;

/// The mode the *process* is in, mirrored from the thread-local `shared`.
///
/// `GetIcon` cannot read `shared.english_mode`: it is called from another
/// thread, whose copy of the thread-local is a fresh default — the icon would
/// then always be 中. This mirror is written on the thread that owns the state
/// (where the label is set) and read from wherever the shell asks.
var langbar_mode_english: bool = false;

fn langbarIcons() void {
    if (langbar_icons_drawn) return;
    // Same palette as the engine's notification-area icon: blue for 中文,
    // grey for 英文.
    const zh = drawModeIcon(GLYPH_ZH, win32.rgb(0x00, 0x78, 0xD4), win32.rgb(0x0B, 0x4F, 0x8A));
    const en = drawModeIcon(GLYPH_EN, win32.rgb(0x6B, 0x72, 0x80), win32.rgb(0x3F, 0x46, 0x51));
    langbar_icon_zh = zh;
    langbar_icon_en = en;
    // Benign race: two threads may both reach here on first use and one pair of
    // handles leaks. Taking `langbar_lock` instead would risk deadlocking —
    // `OnUpdate` is delivered while that lock is held and the shell may
    // re-enter `GetIcon` from inside it.
    langbar_icons_drawn = true;
    log.write("langbar: icons drawn zh={} en={}", .{ zh != null, en != null });
}

/// Draw a filled tile carrying one CJK glyph and turn it into an HICON.
///
/// Two details are invisible when wrong: GDI leaves the alpha byte of a 32bpp
/// DIB at zero (a renderer honouring alpha would draw nothing), so every pixel
/// is forced opaque; and the 1bpp mask's *set* bits are the transparent ones,
/// so an all-zero mask means "nothing transparent".
fn drawModeIcon(glyph: []const u8, bg: u32, border: u32) win32.HICON {
    const metric = win32.GetSystemMetrics(win32.SM_CXSMICON);
    const size: i32 = if (metric >= 16) (if (metric > 32) 32 else metric) else 16;

    var bmi = std.mem.zeroes(win32.BITMAPINFO);
    bmi.bmiHeader.biSize = @sizeOf(win32.BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = size;
    bmi.bmiHeader.biHeight = size;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = win32.BI_RGB;

    var bits: ?*anyopaque = null;
    const color = win32.CreateDIBSection(null, &bmi, win32.DIB_RGB_COLORS, &bits, null, 0) orelse return null;
    const mask = win32.CreateBitmap(size, size, 1, 1, null) orelse return null;
    const dc = win32.CreateCompatibleDC(null) orelse return null;
    // 中拼 / 英拼 have to share one square tile, so the face shrinks to half
    // the tile height and the 1 px margin goes; a single glyph keeps the
    // larger face and its margin. At 16 px this is 8 px per character — small
    // but legible, and the blue/grey background carries the mode even when the
    // strokes blur at 100 % scaling.
    const glyph_count = std.unicode.utf8CountCodepoints(glyph) catch 1;
    const multi = glyph_count > 1;
    const face_h: i32 = if (multi) @max(7, @divTrunc(size, 2)) else @max(11, @divTrunc(size * 3, 4));
    // CreateFontW reports failure as a null pointer, not as an error code.
    const font = win32.CreateFontW(-face_h, 0, 0, 0, win32.FW_NORMAL, 0, 0, 0, win32.DEFAULT_CHARSET, 0, 0, win32.CLEARTYPE_QUALITY, 0, langbar_face);
    if (@intFromPtr(font) == 0) {
        _ = win32.DeleteDC(dc);
        return null;
    }

    const old_bm = win32.SelectObject(dc, color);
    const old_font = win32.SelectObject(dc, font);
    defer _ = win32.SelectObject(dc, old_bm);
    defer _ = win32.SelectObject(dc, old_font);
    defer _ = win32.DeleteObject(font);

    const full = win32.RECT{ .left = 0, .top = 0, .right = size, .bottom = size };
    if (win32.CreateSolidBrush(bg)) |br| {
        _ = win32.FillRect(dc, &full, br);
        _ = win32.DeleteObject(br);
    }
    if (win32.CreateSolidBrush(border)) |br| {
        _ = win32.FrameRect(dc, &full, br);
        _ = win32.DeleteObject(br);
    }

    var inner = full;
    if (!multi) {
        inner.left += 1;
        inner.top += 1;
        inner.right -= 1;
        inner.bottom -= 1;
    }
    _ = win32.SetBkMode(dc, win32.TRANSPARENT);
    _ = win32.SetTextColor(dc, 0x00FF_FFFF);
    var wide: [4]u16 = undefined;
    const n = win32.toUtf16(&wide, glyph);
    if (n != 0) {
        _ = win32.DrawTextW(dc, &wide, @intCast(n), &inner, win32.DT_CENTER | win32.DT_VCENTER | win32.DT_SINGLELINE | win32.DT_NOPREFIX);
    }

    if (bits) |p| {
        const px: [*]u8 = @ptrCast(p);
        const stride: usize = @intCast(size * 4);
        const dim: usize = @intCast(size);
        var y: usize = 0;
        while (y < dim) : (y += 1) {
            const row = px + y * stride;
            var x: usize = 0;
            while (x < dim) : (x += 1) row[x * 4 + 3] = 255;
        }
    }

    _ = win32.DeleteDC(dc);

    const ii = win32.ICONINFO{ .fIcon = 1, .xHotspot = 0, .yHotspot = 0, .hbmMask = mask, .hbmColor = color };
    return win32.CreateIconIndirect(&ii);
}

/// Write `text` (UTF-8) into a TF_LANGBARITEMINFO description buffer.
fn setInfoLabel(info: *TF_LANGBARITEMINFO, text: []const u8) void {
    var buf = std.mem.zeroes([32]u16);
    const n = win32.toUtf16(&buf, text);
    buf[n] = 0;
    info.szDescription = buf;
}

/// The same, from an already-wide label (what `GetText` also returns), so the
/// two can never disagree.
fn setInfoLabelWide(info: *TF_LANGBARITEMINFO, chars: []const u16) void {
    var buf = std.mem.zeroes([32]u16);
    const n = @min(chars.len, buf.len - 1);
    @memcpy(buf[0..n], chars[0..n]);
    info.szDescription = buf;
}

/// `SysAllocString` from oleaut32 — the allocator that pairs with the
/// `SysFreeString` the language bar uses on every BSTR we return.
///
/// A hand-rolled BSTR (CoTaskMemAlloc + a 4-byte length prefix) looks correct
/// and is documented, but the pairing broke in practice: msctf calls GetText
/// and GetTooltipString from its own threads and the result was HEAP_CORRUPTION
/// (0xc0000374) in Explorer, Notepad, conhost and SearchHost on 2026-10-23.
/// Using the system's own pair removes the question.
extern "oleaut32" fn SysAllocString(psz: [*:0]const u16) callconv(.winapi) ?*anyopaque;

fn allocBstr(text: []const u8) win32.BSTR {
    var wide: [32]u16 = std.mem.zeroes([32]u16);
    const n = win32.toUtf16(&wide, text);
    return allocBstrWide(wide[0..n]);
}

/// The wide-character form of `allocBstr` — used for the label, which the
/// LangBarItem already stores as UTF-16.
fn allocBstrWide(chars: []const u16) win32.BSTR {
    var buf: [64]u16 = std.mem.zeroes([64]u16);
    const n = @min(chars.len, buf.len - 1);
    @memcpy(buf[0..n], chars[0..n]);
    // `buf[n]` is already zero, so this slice carries a valid sentinel.
    const p = SysAllocString(buf[0..n :0].ptr) orelse return null;
    return @ptrFromInt(@intFromPtr(p));
}

/// Whether to register the language-bar item at all.
///
/// The item is now a **process-wide singleton** (`langbar_all` is no longer
/// `threadlocal`) and is never freed, so the pointer we hand to msctf stays
/// valid for the life of the DLL.
///
/// That was the 2026-10-23 heap corruption: the object used to live in a
/// `threadlocal` array, so its address belonged to one thread's TLS block.
/// When that thread exited, TLS was released and msctf kept querying the
/// address — HEAP_CORRUPTION (0xc0000374) in whatever host was unlucky, with
/// the faulting frame always inside ntdll and nothing in our log.
var langbar_item_enabled: bool = true;

/// Guards AddItem/RemoveItem and label writes. Never held while calling out to
/// a sink or to msctf: `std.atomic.Mutex` is a spin lock, and a re-entrant
/// callback would deadlock.
var langbar_lock: std.atomic.Mutex = .unlocked;

fn lockLangbar() void {
    var spins: u32 = 0;
    while (!langbar_lock.tryLock()) {
        if (spins < 64) {
            spins += 1;
            std.atomic.spinLoopHint();
        } else {
            std.Thread.yield() catch {};
        }
    }
}

/// The label a tile should show right now. The mode tile follows the 中/英
/// state; the scheme tile is fixed.
fn langbarLabel(slot: LangBarSlot) []const u8 {
    return switch (slot) {
        .mode => if (shared.english_mode) LABEL_EN else LABEL_ZH,
        .scheme => LABEL_SCHEME,
    };
}

/// Add both tiles once per thread and point them at the activating instance.
/// Every failure is logged and swallowed: a missing indicator must never stop
/// the IME from working.
fn langbarEnsureItem(self: *TextService) void {
    // The thread manager doubles as the thread's ITfLangBarItemMgr.
    const tim = self.thread_mgr orelse return;
    lockLangbar();
    defer langbar_lock.unlock();
    for (&langbar_all) |*lb| langbarEnsureOne(self, lb, tim);
    langbarUpdateTextLocked();
}

fn langbarEnsureOne(self: *TextService, lb: *LangBarItem, tim: *ITfThreadMgr) void {
    // The label must be valid *before* AddItem: the language bar queries
    // GetInfo and GetText the moment the item appears. The process-wide mode
    // mirror goes with it, because GetIcon reads that from another thread.
    langbar_mode_english = shared.english_mode;
    lb.setLabel(langbarLabel(lb.slot));
    const th = &langbar_thread;
    if (th.added) {
        // A stale HIDDEN would keep the tile invisible for the rest of the
        // process; re-activation is the natural place to clear it.
        if (lb.hidden) {
            lb.hidden = false;
            log.write("langbar: clearing stale hidden flag slot={s}", .{@tagName(lb.slot)});
        }
        langbarSetSvcOne(lb, self);
        return;
    }
    if (th.mgr == null) {
        var out: LPVOID = null;
        if (tim.*.QueryInterface(tim, &IID_ITfLangBarItemMgr, &out) != S_OK or out == null) {
            log.write("langbar: QueryInterface(ITfLangBarItemMgr) FAILED - no indicator", .{});
            return;
        }
        th.mgr = @ptrCast(@alignCast(out.?));
    }
    const mgr = th.mgr.?;
    const hr = mgr.*.AddItem(mgr, @ptrCast(&lb.item));
    if (hr != S_OK) {
        log.write("langbar: AddItem({s}) hr=0x{x} - no indicator", .{ @tagName(lb.slot), @as(u32, @bitCast(hr)) });
        _ = mgr.*.Release(mgr);
        th.mgr = null;
        return;
    }
    th.added = true;
    lb.hidden = false;
    langbarSetSvcOne(lb, self);
    log.write("langbar: item added slot={s} tid={d}", .{ @tagName(lb.slot), win32.GetCurrentThreadId() });
}

/// Point one tile at a live instance for OnClick. Held as an owned COM
/// reference so the pointer can never dangle.
fn langbarSetSvcOne(lb: *LangBarItem, self: *TextService) void {
    _ = lb;
    _ = self;
    // Intentionally empty: the item is a process-wide singleton and must not
    // hold a pointer to any TextService — an instance can be destroyed at any
    // time and msctf would then call OnClick into freed memory.
}

/// Remove the tile from *this thread's* item list when the last instance on
/// the thread deactivates. Other threads keep their own registration.
fn langbarRemoveItem() void {
    lockLangbar();
    defer langbar_lock.unlock();
    const th = &langbar_thread;
    for (&langbar_all) |*lb| {
        if (lb.svc) |old| {
            _ = old.refRelease();
            lb.svc = null;
        }
        if (!th.added) {
            if (th.mgr) |m| {
                _ = m.*.Release(m);
                th.mgr = null;
            }
            continue;
        }
        if (th.mgr) |mgr| {
            const hr = mgr.*.RemoveItem(mgr, @ptrCast(&lb.item));
            if (hr == S_OK) th.added = false;
            log.write("langbar: item removed slot={s} hr=0x{x}", .{ @tagName(lb.slot), @as(u32, @bitCast(hr)) });
            _ = mgr.*.Release(mgr);
            th.mgr = null;
        }
    }
}

/// Refresh both labels, then tell the language bar to re-query the tiles.
/// Called on every mode change so the 中/英 tile follows a Shift tap at once.
fn langbarUpdateText() void {
    lockLangbar();
    defer langbar_lock.unlock();
    langbarUpdateTextLocked();
}

/// The body of `langbarUpdateText`, for callers that already hold the lock.
///
/// `TF_LBI_ICON` is the flag that matters: it makes the language bar re-query
/// the item, and GetText is what the input indicator renders for us. Only one
/// flag is sent — an `OnUpdate` that fires with both ICON and TEXT made hosts
/// re-enter the item while the mode was being written.
fn langbarUpdateTextLocked() void {
    // Only this thread's registration exists for this thread; other threads
    // have their own list and are refreshed by their own activate path.
    if (!langbar_thread.added) return;
    langbar_mode_english = shared.english_mode;
    for (&langbar_all) |*lb| {
        lb.setLabel(langbarLabel(lb.slot));
        var n: usize = 0;
        while (n < lb.sink_count) : (n += 1) {
            // The stored pointer is the COM interface pointer (address of the
            // sink's vtable pointer), matching the `*ITfXxx` convention used
            // throughout this file.
            const sink: *ITfLangBarItemSink = @ptrCast(@alignCast(lb.sinks[n].ptr));
            _ = sink.*.OnUpdate(sink, TF_LBI_ICON);
        }
    }
}

const text_edit_session_vt: ITfEditSessionVtbl = .{
    .QueryInterface = wrap_edit.qi,
    .AddRef = wrap_edit.addref,
    .Release = wrap_edit.release,
    .DoEditSession = wrap_edit.do_edit,
};

const wrap_edit = struct {
    fn qi(i: *ITfEditSession, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT {
        if (riid.eql(&IID_IUnknown) or riid.eql(&IID_ITfEditSession)) {
            ppv.* = @ptrCast(i);
            _ = svcEdit(i).refAdd();
            return S_OK;
        }
        ppv.* = null;
        return E_NOINTERFACE;
    }
    fn addref(i: *ITfEditSession) callconv(.winapi) ULONG {
        return svcEdit(i).refAdd();
    }
    fn release(i: *ITfEditSession) callconv(.winapi) ULONG {
        return svcEdit(i).refRelease();
    }
    fn do_edit(i: *ITfEditSession, ec: TfEditCookie) callconv(.winapi) HRESULT {
        const s = svcEdit(i);
        const svc = s.svc;
        const ctx = s.context;
        switch (s.pending) {
            .none => {},
            .update => svc.writeComposition(ctx, ec, s.text[0..s.text_len]),
            .commit => {
                if (shared.composition != null) {
                    // Replace the reading with the chosen text, then end the
                    // composition so the text stays in the document.
                    svc.writeComposition(ctx, ec, s.text[0..s.text_len]);
                    svc.endComposition(ec);
                } else if (insertAtSelection(ctx, ec, s.text[0..s.text_len], false)) |range| {
                    // No composition open (a raw reading committed with no
                    // candidates): insert the text straight at the caret.
                    defer _ = range.*.Release(range);
                    var end: ?*ITfRange = null;
                    if (range.*.Clone(range, &end) == S_OK and end != null) {
                        const e = end.?;
                        defer _ = e.*.Release(e);
                        _ = e.*.Collapse(e, ec, TF_ANCHOR_END);
                        var new_sel = [1]TF_SELECTION{.{ .range = e, .ase = TF_AE_END, .fInterimChar = 0 }};
                        _ = ctx.*.SetSelection(ctx, ec, 1, &new_sel[0]);
                    }
                }
            },
            .cancel => {
                svc.writeComposition(ctx, ec, "");
                svc.endComposition(ec);
            },
        }
        // Give back the caller's vote. The context reference is owned by the
        // session until its refcount reaches zero (see refRelease below), so
        // it is NOT released here — a failed RequestEditSession must not leak
        // it either.
        _ = i.*.Release(i);
        return S_OK;
    }
};

const text_service_tfs_vt: ITfThreadFocusSinkVtbl = .{
    .QueryInterface = wrap_tfs.qi,
    .AddRef = wrap_tfs.addref,
    .Release = wrap_tfs.release,
    .OnSetThreadFocus = wrap_tfs.set_thread_focus,
    .OnKillThreadFocus = wrap_tfs.kill_thread_focus,
};

const wrap_tfs = struct {
    fn qi(i: *ITfThreadFocusSink, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT {
        return svcTfs(i).qiDispatch(riid, ppv);
    }
    fn addref(i: *ITfThreadFocusSink) callconv(.winapi) ULONG {
        return svcTfs(i).refAdd();
    }
    fn release(i: *ITfThreadFocusSink) callconv(.winapi) ULONG {
        return svcTfs(i).refRelease();
    }
    fn set_thread_focus(i: *ITfThreadFocusSink) callconv(.winapi) HRESULT {
        _ = svcTfs(i).setFocus(true);
        return S_OK;
    }
    fn kill_thread_focus(i: *ITfThreadFocusSink) callconv(.winapi) HRESULT {
        _ = svcTfs(i).setFocus(false);
        return S_OK;
    }
};

const text_service_tls_vt: ITfTextLayoutSinkVtbl = .{
    .QueryInterface = wrap_tls.qi,
    .AddRef = wrap_tls.addref,
    .Release = wrap_tls.release,
    .OnLayoutChange = wrap_tls.on_layout_change,
};

const wrap_tls = struct {
    fn qi(i: *ITfTextLayoutSink, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT {
        return svcTls(i).qiDispatch(riid, ppv);
    }
    fn addref(i: *ITfTextLayoutSink) callconv(.winapi) ULONG {
        return svcTls(i).refAdd();
    }
    fn release(i: *ITfTextLayoutSink) callconv(.winapi) ULONG {
        return svcTls(i).refRelease();
    }
    fn on_layout_change(i: *ITfTextLayoutSink, _: ?*ITfContext, lcode: i32, view: ?*ITfContextView) callconv(.winapi) HRESULT {
        return svcTls(i).onLayoutChange(lcode, view);
    }
};

const text_service_ccs_vt: ITfCompartmentEventSinkVtbl = .{
    .QueryInterface = wrap_ccs.qi,
    .AddRef = wrap_ccs.addref,
    .Release = wrap_ccs.release,
    .OnChange = wrap_ccs.on_change,
};

const wrap_ccs = struct {
    fn qi(i: *ITfCompartmentEventSink, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT {
        return svcCcs(i).qiDispatch(riid, ppv);
    }
    fn addref(i: *ITfCompartmentEventSink) callconv(.winapi) ULONG {
        return svcCcs(i).refAdd();
    }
    fn release(i: *ITfCompartmentEventSink) callconv(.winapi) ULONG {
        return svcCcs(i).refRelease();
    }
    fn on_change(i: *ITfCompartmentEventSink, rguid: REFIID) callconv(.winapi) HRESULT {
        svcCcs(i).onCompartmentChange(rguid);
        return S_OK;
    }
};

const text_service_cs_vt: ITfCompositionSinkVtbl = .{
    .QueryInterface = wrap_cs.qi,
    .AddRef = wrap_cs.addref,
    .Release = wrap_cs.release,
    .OnCompositionTerminated = wrap_cs.terminated,
};

const wrap_cs = struct {
    fn qi(i: *ITfCompositionSink, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT {
        return svcCs(i).qiDispatch(riid, ppv);
    }
    fn addref(i: *ITfCompositionSink) callconv(.winapi) ULONG {
        return svcCs(i).refAdd();
    }
    fn release(i: *ITfCompositionSink) callconv(.winapi) ULONG {
        return svcCs(i).refRelease();
    }
    fn terminated(i: *ITfCompositionSink, ecWrite: TfEditCookie, comp: ?*ITfComposition) callconv(.winapi) HRESULT {
        _ = ecWrite;
        return svcCs(i).onCompositionTerminated(comp);
    }
};

// ---------------------------------------------------------------------------
// IClassFactory
// ---------------------------------------------------------------------------

pub const ClassFactory = struct {
    unk: IClassFactory,
    ref: ULONG,
    alloc: std.mem.Allocator,
    lock: ULONG,

    pub fn init(alloc: std.mem.Allocator) !*ClassFactory {
        const self = try alloc.create(ClassFactory);
        self.* = .{ .unk = &class_factory_vt, .ref = 1, .alloc = alloc, .lock = 0 };
        return self;
    }

    fn qi(self: *ClassFactory, riid: REFIID, ppv: *LPVOID) HRESULT {
        if (riid.eql(&IID_IUnknown) or riid.eql(&IID_IClassFactory)) {
            ppv.* = @ptrCast(&self.unk);
            self.ref += 1;
            return S_OK;
        }
        ppv.* = null;
        return E_NOINTERFACE;
    }

    fn release(self: *ClassFactory) ULONG {
        if (self.ref == 0) return 0;
        self.ref -= 1;
        const remaining = self.ref;
        if (remaining == 0) {
            const alloc = self.alloc;
            alloc.destroy(self);
        }
        return remaining;
    }

    fn createInstance(self: *ClassFactory, outer: ?*anyopaque, riid: REFIID, ppv: *LPVOID) HRESULT {
        if (outer != null) return E_NOINTERFACE;
        log.write("ClassFactory::CreateInstance", .{});
        const svc = TextService.init(self.alloc) catch return E_OUTOFMEMORY;
        defer _ = svc.refRelease(); // the QI below hands out its own reference
        const hr = svc.qiDispatch(riid, ppv);
        log.write("CreateInstance -> 0x{x}", .{@as(u32, @bitCast(hr))});
        return hr;
    }
};

const class_factory_vt: IClassFactoryVtbl = .{
    .QueryInterface = cf_wrap.qi,
    .AddRef = cf_wrap.addref,
    .Release = cf_wrap.release,
    .CreateInstance = cf_wrap.create,
    .LockServer = cf_wrap.lock_server,
};

fn factoryOf(i: *IClassFactory) *ClassFactory {
    return @fieldParentPtr("unk", i);
}

const cf_wrap = struct {
    fn qi(i: *IClassFactory, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT {
        return factoryOf(i).qi(riid, ppv);
    }
    fn addref(i: *IClassFactory) callconv(.winapi) ULONG {
        const self = factoryOf(i);
        self.ref += 1;
        return self.ref;
    }
    fn release(i: *IClassFactory) callconv(.winapi) ULONG {
        return factoryOf(i).release();
    }
    fn create(i: *IClassFactory, outer: ?*anyopaque, riid: REFIID, ppv: *LPVOID) callconv(.winapi) HRESULT {
        return factoryOf(i).createInstance(outer, riid, ppv);
    }
    fn lock_server(i: *IClassFactory, fLock: BOOL) callconv(.winapi) HRESULT {
        const self = factoryOf(i);
        if (fLock != 0) {
            self.lock += 1;
        } else if (self.lock > 0) {
            self.lock -= 1;
        }
        return S_OK;
    }
};

// ---------------------------------------------------------------------------
// Tests (pure key classification; no COM, no display, no pipe)
// ---------------------------------------------------------------------------

test "a Shift tap is recognized from all three virtual keys" {
    try std.testing.expect(isShiftVk(0x10));
    try std.testing.expect(isShiftVk(0xA0));
    try std.testing.expect(isShiftVk(0xA1));
    try std.testing.expect(!isShiftVk(0x41));
}

test "tray click is adopted only when the thread is free" {
    // The user clicked the tray icon: the sequence advanced past what this
    // thread last saw.
    var seen: u32 = 3;
    try std.testing.expect(adoptClick(4, &seen, false));
    try std.testing.expectEqual(@as(u32, 4), seen);
}

test "a busy thread defers the tray click instead of dropping it" {
    // A reading is open when the poll answers. The old code recorded the
    // sequence here and returned, so the click was consumed and the mode never
    // switched — the "切不动" report. It has to stay unconsumed for the poll
    // after the reading ends.
    var seen: u32 = 3;
    try std.testing.expect(!adoptClick(4, &seen, true));
    try std.testing.expectEqual(@as(u32, 3), seen);
    // Once the reading ends, the same click is adopted.
    try std.testing.expect(adoptClick(4, &seen, false));
    try std.testing.expectEqual(@as(u32, 4), seen);
}

test "a click already seen is not re-adopted" {
    var seen: u32 = 5;
    try std.testing.expect(!adoptClick(5, &seen, false));
    try std.testing.expect(!adoptClick(4, &seen, false)); // older, not newer
    try std.testing.expectEqual(@as(u32, 5), seen);
}

test "classify: letters start a reading unless Shift is held" {    try std.testing.expectEqual(Action.letter, classify('A', false, false, false, 0, 0, false));
    try std.testing.expectEqual(Action.letter, classify('Z', false, false, false, 5, 3, false));
    try std.testing.expectEqual(Action.pass, classify('A', true, false, false, 0, 0, false));
}

test "classify: editing keys only act while a reading is open" {
    try std.testing.expectEqual(Action.pass, classify(0x08, false, false, false, 0, 0, false));
    try std.testing.expectEqual(Action.backspace, classify(0x08, false, false, false, 3, 0, false));
    try std.testing.expectEqual(Action.escape, classify(0x1B, false, false, false, 3, 0, false));
    try std.testing.expectEqual(Action.commit, classify(0x20, false, false, false, 3, 2, false));
    try std.testing.expectEqual(Action.commit, classify(0x0D, false, false, false, 3, 2, false));
}

test "classify: digits pick a candidate only when one exists" {
    try std.testing.expectEqual(Action.digit, classify('1', false, false, false, 3, 5, false));
    try std.testing.expectEqual(Action.pass, classify('1', false, false, false, 3, 0, false));
    try std.testing.expectEqual(Action.pass, classify('0', false, false, false, 3, 5, false));
}

test "classify: arrows navigate only while a reading is open" {
    try std.testing.expectEqual(Action.up, classify(0x26, false, false, false, 2, 4, false));
    try std.testing.expectEqual(Action.down, classify(0x28, false, false, false, 2, 4, false));
    try std.testing.expectEqual(Action.pass, classify(0x26, false, false, false, 0, 0, false));
}

test "classify: English mode passes every key through (中英 off → direct typing)" {
    // A letter that would start a reading in Chinese mode passes in English.
    try std.testing.expectEqual(Action.pass, classify('A', false, false, false, 0, 0, true));
    // Even editing keys stop acting once the IME is in English mode.
    try std.testing.expectEqual(Action.pass, classify(0x20, false, false, false, 3, 2, true));
    try std.testing.expectEqual(Action.pass, classify(0x1B, false, false, false, 3, 0, true));
    try std.testing.expectEqual(Action.pass, classify('1', false, false, false, 3, 5, true));
}

test "classify: Ctrl+Space toggles 中英 in both modes" {
    // Chinese mode, composition open: a bare Space commits the candidate, so
    // Ctrl+Space must win here or the hotkey is unusable mid-reading.
    try std.testing.expectEqual(Action.toggle, classify(0x20, false, true, false, 3, 2, false));
    // English mode: the pass-all must not swallow the way back to Chinese.
    try std.testing.expectEqual(Action.toggle, classify(0x20, false, true, false, 0, 0, true));
    // Without Ctrl, Space behaves exactly as before.
    try std.testing.expectEqual(Action.commit, classify(0x20, false, false, false, 3, 2, false));
    try std.testing.expectEqual(Action.pass, classify(0x20, false, false, false, 3, 2, true));
    // Ctrl alone is not the hotkey; it keeps passing through as before.
    try std.testing.expectEqual(Action.pass, classify(0x11, false, true, false, 0, 0, false));
    // Ctrl+letter belongs to the application: Ctrl+C copies, it must not type
    // `c` into the document (reported 2026-10-31).
    try std.testing.expectEqual(Action.pass, classify('A', false, true, false, 0, 0, false));
    try std.testing.expectEqual(Action.pass, classify('C', false, true, false, 3, 2, false));
    try std.testing.expectEqual(Action.pass, classify('V', false, true, false, 3, 2, false));
}

test "classify: the apostrophe separates syllables and -/+ page" {
    // While composing in Chinese mode, `'` is part of the reading.
    try std.testing.expectEqual(Action.separator, classify(0xDE, false, false, false, 3, 2, false));
    try std.testing.expectEqual(Action.separator, classify(0xDE, false, false, false, 1, 0, false));
    // In English mode it must reach the host: that is how you type "don't".
    try std.testing.expectEqual(Action.pass, classify(0xDE, false, false, false, 3, 2, true));
    // No reading open: same, the character belongs to the document.
    try std.testing.expectEqual(Action.pass, classify(0xDE, false, false, false, 0, 0, false));
    // `-` and `=` page the vertical candidate list while composing.
    try std.testing.expectEqual(Action.page_up, classify(0xBD, false, false, false, 3, 2, false));
    try std.testing.expectEqual(Action.page_down, classify(0xBB, false, false, false, 3, 2, false));
    // Shift+= is '+', so the page keys ignore Shift.
    try std.testing.expectEqual(Action.page_down, classify(0xBB, true, false, false, 3, 2, false));
    try std.testing.expectEqual(Action.pass, classify(0xBD, false, false, false, 0, 0, false));
    try std.testing.expectEqual(Action.pass, classify(0xBB, false, false, false, 3, 2, true));
}

test "GUID constants match msctf.idl" {
    // ITfTextInputProcessor {AA80E7F7-2021-11D2-93E0-0060B067B86E}
    try std.testing.expectEqual(@as(u32, 0xAA80E7F7), IID_ITfTextInputProcessor.data1);
    try std.testing.expectEqual(@as(u16, 0x11D2), IID_ITfTextInputProcessor.data3);
    // GUID_TFCAT_TIP_KEYBOARD {34745C63-B2F0-4784-8B67-5E12C8701A31}
    try std.testing.expectEqual(@as(u32, 0x34745C63), GUID_TFCAT_TIP_KEYBOARD.data1);
}
