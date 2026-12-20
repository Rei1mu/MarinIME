//! `marin_settings.exe` — the settings window, built with dvui.
//!
//! Double-clicking the executable opens it; there is no command line, no
//! console and no installer step. It writes
//! `%LOCALAPPDATA%\MarinIME\settings.txt`, which the TSF adapter re-reads
//! within half a second, so a change takes effect on the next keystroke — no
//! restart of the IME, the host application or explorer.
//!
//! Backend: dvui's Direct3D 11 backend. Chosen because it needs no SDL, no
//! GLFW and no extra runtime DLL — D3D11 ships with every Windows 10/11
//! machine, so the executable is still a single file the user can double-click.
//!
//! Text is drawn with a system font picked at start-up (see `sysfonts.zig`):
//! dvui's built-in face has no CJK glyphs, so without one every Chinese
//! character renders as an empty box.

const std = @import("std");
const dvui = @import("dvui");
const Backend = @import("dx11-backend");
const win32 = Backend.win32;
const settings = @import("settings.zig");
const sysfonts = @import("sysfonts.zig");

/// UI state. Loaded from disk once at start-up and written back on 保存.
var ui_translate: bool = true;
var ui_first_ja: bool = false;
/// Result line next to the buttons: what happened on the last save.
var status: []const u8 = "";
/// Set by `main`, used by `save`.
var gpa_alloc: std.mem.Allocator = undefined;

/// Installed faces, in the order the dropdown shows them.
var font_list: sysfonts.List = .{};
/// Display names, kept as a parallel array because dvui wants `[]const []const u8`.
var font_names: [sysfonts.max_fonts][]const u8 = undefined;
/// Index into `font_list` of the face currently loaded.
var font_index: usize = 0;
/// Where the loaded face sits in dvui's font database, so a switch can drop it.
var font_slot: ?usize = null;
/// Set when the user picks a different font. Applied after `win.end`, never in
/// the middle of a frame: rebuilding the glyph cache mid-frame invalidates
/// textures the current frame has already queued.
var font_dirty: bool = false;

const window_class = win32.L("MarinSettingsW");
const window_title = "MarinIME 设置";

pub fn main(init: std.process.Init) !void {
    dvui.io = init.io;
    gpa_alloc = init.gpa;

    // The dialog opens on whatever is currently in effect, so it never lies
    // about the state of the IME.
    const current = settings.load(init.gpa);
    ui_translate = current.translate;
    ui_first_ja = current.first == settings.first_ja;

    // dvui's fallback face has no CJK glyphs, so a Chinese UI renders as boxes
    // until a real font is registered under our family name.
    sysfonts.enumerate(&font_list);
    if (sysfonts.resolve(&font_list, current.fontName())) |i| font_index = i;
    for (font_list.slice(), 0..) |*e, i| font_names[i] = e.nameSlice();

    Backend.RegisterClass(window_class, .{}) catch win32.panicWin32(
        "RegisterClass",
        win32.GetLastError(),
    );

    var window_state: Backend.WindowState = undefined;
    const backend = try Backend.initWindow(&window_state, .{
        .registered_class = window_class,
        .dvui_gpa = init.gpa,
        .allocator = init.gpa,
        .size = .{ .w = 620.0, .h = 520.0 },
        .min_size = .{ .w = 520.0, .h = 460.0 },
        .vsync = true,
        .title = window_title,
        .dvui_window_init_options = .{
            // Follow the OS light/dark preference instead of forcing one, so
            // the window does not glare next to the rest of the desktop.
            .theme = switch (Backend.preferredColorScheme(undefined) orelse .light) {
                .light => dvui.Theme.builtin.adwaita_light,
                .dark => dvui.Theme.builtin.adwaita_dark,
            },
        },
    });
    defer backend.deinit();

    const win = backend.getWindow();
    applyFont(win);

    main_loop: while (true) switch (Backend.serviceMessageQueue()) {
        .queue_empty => {
            // Frames run only when something happened (input, animation), so
            // an idle settings window costs nothing.
            const nstime = win.beginWait(backend.hasEvent());
            try win.begin(nstime);
            try guiFrame();
            for (dvui.events()) |*e| {
                if (!dvui.eventMatchSimple(e, win.data())) continue;
                if ((e.evt == .window and e.evt.window.action == .close) or
                    (e.evt == .app and e.evt.app.action == .quit))
                {
                    e.handle(@src(), win.data());
                    break :main_loop;
                }
            }
            _ = try win.end(.{});
            backend.setCursor(win.cursorRequested());
            // Safe point for a font swap: the frame is done and nothing it
            // queued still refers to the old glyph atlas.
            if (font_dirty) {
                font_dirty = false;
                applyFont(win);
                backend.setCursor(win.cursorRequested());
            }
        },
        .quit => break,
    };
}

/// Load the selected face into dvui and point every theme font at it.
///
/// Order matters. `Font.Cache.findSource` returns the *first* family match, so
/// the previous face has to leave the database before the new one arrives;
/// and its glyph cache has to be dropped before its bytes are freed, because
/// the cached entries hold FreeType faces that point into those bytes.
fn applyFont(win: *dvui.Window) void {
    win.fonts.reset(win.gpa, win.backend);
    if (font_slot) |i| {
        if (i < win.fonts.database.items.len) {
            var old = win.fonts.database.orderedRemove(i);
            old.deinit();
        }
        font_slot = null;
    }

    if (font_list.len > 0) {
        const file = font_list.items[font_index].fileSlice();
        if (sysfonts.readFile(gpa_alloc, file)) |bytes| {
            // The database already holds whatever the theme embedded, so the
            // new face is only ours when the length actually grew.
            const before = win.fonts.database.items.len;
            win.addFont(sysfonts.family, bytes, gpa_alloc) catch gpa_alloc.free(bytes);
            if (win.fonts.database.items.len > before) font_slot = win.fonts.database.items.len - 1;
        }
    }

    // No font means dvui keeps its built-in face. The dialog is then still
    // usable for ASCII, which is a better failure mode than refusing to open.
    if (font_slot == null) return;

    var theme = win.theme;
    theme.font_body = theme.font_body.withFamily(sysfonts.family);
    theme.font_heading = theme.font_heading.withFamily(sysfonts.family);
    theme.font_title = theme.font_title.withFamily(sysfonts.family);
    theme.font_mono = theme.font_mono.withFamily(sysfonts.family);
    win.themeSet(theme);
}

fn guiFrame() !void {
    var outer = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .style = .window,
        .background = true,
        .margin = .{ .x = 18, .y = 16, .w = 18, .h = 16 },
    });
    defer outer.deinit();

    {
        var tl = dvui.textLayout(@src(), .{}, .{ .expand = .horizontal, .font = .theme(.title) });
        tl.addText("输入法设置", .{});
        tl.deinit();
    }

    _ = dvui.checkbox(@src(), &ui_translate, "在候选右侧显示英/日释义", .{ .id_extra = 1, .margin = .{ .y = 6 } });

    {
        var tl = dvui.textLayout(@src(), .{}, .{ .expand = .horizontal, .margin = .{ .y = 6 } });
        tl.addText("释义顺序 —— 同时决定 Ctrl+数字 与 Alt+数字 选哪个语言：", .{});
        tl.deinit();
    }

    // The two radio buttons are one group: picking one clears the other. The
    // order is not cosmetic — it swaps the Ctrl/Alt mapping with it, which is
    // exactly what the IME reads from the same setting.
    if (dvui.radio(@src(), !ui_first_ja, "英语在前：Ctrl+1 = 英语，Alt+1 = 日语", .{ .id_extra = 2, .margin = .{ .x = 12, .y = 2 } })) {
        ui_first_ja = false;
    }
    if (dvui.radio(@src(), ui_first_ja, "日语在前：Ctrl+1 = 日语，Alt+1 = 英语", .{ .id_extra = 3, .margin = .{ .x = 12, .y = 2 } })) {
        ui_first_ja = true;
    }

    _ = dvui.separator(@src(), .{ .expand = .horizontal, .margin = .{ .y = 8 } });

    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .y = 4 } });
        defer row.deinit();

        dvui.labelNoFmt(@src(), "界面字体：", .{}, .{ .gravity_y = 0.5 });
        if (font_list.len > 0) {
            if (dvui.dropdown(@src(), font_names[0..font_list.len], .{ .choice = &font_index }, .{}, .{
                .id_extra = 6,
                .gravity_y = 0.5,
                .min_size_content = .{ .w = 300, .h = 0 },
            })) {
                font_dirty = true;
            }
        } else {
            dvui.labelNoFmt(@src(), "（未读到系统字体列表）", .{}, .{ .gravity_y = 0.5 });
        }
    }

    {
        var tl = dvui.textLayout(@src(), .{}, .{ .expand = .horizontal });
        tl.addText(
            \\其它快捷键（输入中文时）
            \\  1–9        选择候选          Shift+1–9  删除该记忆候选
            \\  PgUp/PgDn  翻页              +          逐音节选字
            \\  拼音打错（kia、abn）会自动纠正为 kai、ban
            \\
        , .{});
        tl.deinit();
    }

    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .y = 10 } });
        defer row.deinit();

        if (dvui.button(@src(), "保存", .{}, .{ .id_extra = 4 })) {
            save();
        }
        if (status.len > 0) {
            dvui.labelNoFmt(@src(), status, .{}, .{ .margin = .{ .x = 12 }, .gravity_y = 0.5 });
        }
    }
}

fn save() void {
    var s = settings.Settings{
        .translate = ui_translate,
        .first = if (ui_first_ja) settings.first_ja else settings.first_en,
    };
    if (font_list.len > 0) {
        const file = font_list.items[font_index].fileSlice();
        const n = @min(file.len, s.font.len - 1);
        @memcpy(s.font[0..n], file[0..n]);
    }
    // Every other IME needs a restart for a settings change; this one does
    // not, and the message says so because nobody would believe it otherwise.
    status = if (settings.save(gpa_alloc, s))
        "已保存，输入法半秒内自动生效（无需重启）"
    else
        "保存失败：%LOCALAPPDATA%\\MarinIME 不可写";
}
