//! P0 entry point: an interactive TUI tester that drives the unified
//! Converter interface, plus a non-interactive `--demo` mode that shows the
//! runnable English prefix-completion demo.
const std = @import("std");
const conv = @import("converter.zig");
const Converter = conv.Converter;
const Candidate = conv.Candidate;
const english = @import("language/english.zig");
const chinese = @import("language/chinese.zig");
const japanese = @import("language/japanese.zig");
const candidate_window = @import("candidate_window.zig");
const tsf = @import("tsf.zig");
const ime = @import("ime.zig");
const win32 = @import("win32.zig");
const log = @import("log.zig");

// The exe is built as a GUI-subsystem process: the candidate window and the
// low-level keyboard hook need a window station and a message pump, and a
// console-subsystem exe would flash a console window every time the IME is
// launched. The TUI and demo modes still want a terminal, so they allocate one
// on demand.
extern "kernel32" fn AllocConsole() callconv(.winapi)  void;
extern "user32" fn GetConsoleWindow() callconv(.winapi)  ?*anyopaque;

/// Attach a console if this GUI-subsystem process doesn't have one yet.
fn ensureConsole() void {
    if (GetConsoleWindow() == null) AllocConsole();
}

/// Carries the TUI's allocator and stdout writer into the (stateless) commit
/// callback fired by the native candidate window on Enter.
const CommitCtx = struct {
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
};

fn onCommit(ctx: *anyopaque, text: []const u8) void {
    const c = @as(*CommitCtx, @ptrCast(@alignCast(ctx)));
    _ = c.writer.print("  committed: {s}\n", .{ text }) catch {};
}

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args;
    var it = try args.iterateAllocator(init.gpa);
    defer it.deinit();
    _ = it.next(); // skip the executable name
    var demo = false;
    var window = false;
    var use_ime = false;
    var probe_window = false;
    var probe_input: []const u8 = "nihao";
    var lang: ime.Lang = .zh;
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg[0..], "--demo")) demo = true;
        if (std.mem.eql(u8, arg[0..], "--window")) window = true;
        if (std.mem.eql(u8, arg[0..], "--ime")) use_ime = true;
        if (std.mem.eql(u8, arg[0..], "--probe-window")) probe_window = true;
        if (std.mem.startsWith(u8, arg[0..], "--probe-input=")) probe_input = arg[14..];
        if (std.mem.startsWith(u8, arg[0..], "--lang=")) {
            const v = arg[7..];
            if (std.mem.eql(u8, v, "en")) lang = .en
            else if (std.mem.eql(u8, v, "zh")) lang = .zh
            else if (std.mem.eql(u8, v, "ja")) lang = .ja;
        }
    }
    if (probe_window) return runProbeWindow(init, probe_input);
    if (demo) return runDemo(init);
    if (use_ime) return runIms(init, lang);
    return runTui(init, window);
}

/// Headless visual self-check for the candidate window.
///
/// Neither the TSF service nor the `--ime` hook can be driven without real
/// keystrokes, and the hook is not even reachable from another process in a
/// sandboxed shell. This mode isolates the one part that both of them share:
/// convert "nihao" in-process, open the GDI candidate window with the result,
/// park it at a fixed screen position, and keep pumping messages for a few
/// seconds so an outside screen capture can prove it actually rendered.
fn runProbeWindow(init: std.process.Init, input: []const u8) !void {
    const a = init.gpa;
    const zh = try chinese.make(a);
    defer zh.destroy();

    // Does the pinyin converter produce anything for each intermediate
    // prefix? If "n".."niha" are empty the window legitimately stays hidden
    // until the last key, which changes how "nothing appears" should be read.
    const prefixes = [_][]const u8{ "n", "ni", "nih", "niha", "nihao" };
    for (prefixes) |p| {
        var l = try zh.convert(a, p);
        defer l.deinit(a);
        const first = if (l.items.len > 0) l.items[0].text else "-";
        log.write("probe '{s}' -> {d} candidates, top='{s}'", .{ p, l.items.len, first });
    }

    var list = try zh.convert(a, input);
    defer list.deinit(a);
    const texts = try a.alloc([]const u8, list.items.len);
    defer a.free(texts);
    for (list.items, 0..) |c, i| texts[i] = c.text;

    const app = try candidate_window.open(a);
    app.set_candidates(texts, "");
    app.set_position(300, 200);
    app.show();
    log.write("probe window shown at (300,200) with {d} candidates", .{texts.len});

    var msg: win32.MSG = undefined;
    const deadline = win32.GetTickCount() + 8000;
    while (win32.GetTickCount() < deadline) {
        while (win32.PeekMessageW(&msg, null, 0, 0, win32.PM_REMOVE) != 0) {
            _ = win32.TranslateMessage(&msg);
            _ = win32.DispatchMessageW(&msg);
        }
        win32.Sleep(20);
    }

    app.close();
    app.destroy();
    log.write("probe window closed", .{});
}

/// Standalone global IME: install the keyboard hook, pump messages until
/// Ctrl+Shift+Esc, then shut down. The candidate window appears whenever the
/// active converter produces candidates for the typed buffer.
fn runIms(init: std.process.Init, lang: ime.Lang) !void {
    const a = init.gpa;
    try ime.install(lang, a);
    defer ime.shutdown();
    try ime.run();
}

/// Non-interactive demo: run the English prefix-completion converter over a
/// handful of inputs and print the top candidates.
fn runDemo(init: std.process.Init) !void {
    const a = init.gpa;
    const en = try english.make(a);
    defer en.destroy();

    const inputs = [_][]const u8{ "hel", "w", "z", "t", "" };
    for (inputs) |inp| {
        var list = try en.convert(a, inp);
        defer list.deinit(a);
        const label = if (inp.len == 0) "(empty)" else inp;
        std.debug.print("[demo] input {s} -> {d} candidates\n", .{ label, list.items.len });
        const top = @min(5, list.items.len);
        for (0..top) |k| {
            const c = list.items[k];
            std.debug.print("    {d}. {s}  (score={d:.2})\n", .{ k + 1, c.text, c.score });
        }
    }
}

/// Interactive TUI tester. Type an input buffer to see candidates; use
/// `/lang en|zh|ja` to switch the active converter; `/quit` to exit.
/// With `use_window`, non-empty results open the GDI candidate window instead
/// of printing (Enter commits the marked candidate, Esc dismisses).
fn runTui(init: std.process.Init, use_window: bool) !void {
    const a = init.gpa;
    const io = init.io;

    const en = try english.make(a);
    defer en.destroy();
    const zh = try chinese.make(a);
    defer zh.destroy();
    const ja = try japanese.make(a);
    defer ja.destroy();

    var active: *Converter = en;

    const stdin = std.Io.File.stdin();
    const stdout = std.Io.File.stdout();

    var line_buf: [4096]u8 = undefined;
    var stdin_reader = stdin.reader(io, &line_buf);
    var out_buf: [8192]u8 = undefined;
    var stdout_writer = stdout.writer(io, &out_buf);

    try (&stdout_writer.interface).writeAll("MarinIME TUI tester (P0)\nType an input buffer; '/lang en|zh|ja' switches; '/quit' exits.\n");
    try stdout_writer.flush();

    while (true) {
        try printPrompt(&stdout_writer.interface, active);
        try stdout_writer.flush();
        const line = readLine(&stdin_reader.interface, a) catch |err| switch (err) {
            // End of stream: the input closed.
            error.EndOfStream => break,
            else => return err,
        };
        defer a.free(line);

        if (std.mem.eql(u8, line, "quit") or std.mem.eql(u8, line, "/quit")) break;

        if (std.mem.startsWith(u8, line, "/lang ")) {
            const want = line[6..];
            if (std.mem.eql(u8, want, "en")) active = en
            else if (std.mem.eql(u8, want, "zh")) active = zh
            else if (std.mem.eql(u8, want, "ja")) active = ja
            else {
                try (&stdout_writer.interface).writeAll("unknown language\n");
                continue;
            }
        } else {
            var list = try active.convert(a, line);
            if (list.items.len == 0) {
                try (&stdout_writer.interface).writeAll("  (no candidates)\n");
            } else if (use_window) {
                // P4: pop up the native GDI candidate window. It blocks
                // until the user commits a candidate (Enter) or dismisses it
                // (Esc); the commit callback prints the chosen text. The
                // window takes plain UTF-8 text slices, so project the
                // candidate list's `text` fields into an owned slice (the
                // list stays alive until `deinit` below).
                const texts = try a.alloc([]const u8, list.items.len);
                for (list.items, 0..) |c, i| texts[i] = c.text;
                var ctx = CommitCtx{ .alloc = a, .writer = &stdout_writer.interface };
                _ = candidate_window.run(texts, a, onCommit, &ctx) catch |err| {
                    std.debug.print("candidate window failed: {}\n", .{ err });
                };
                a.free(texts);
            } else {
                const top = @min(8, list.items.len);
                for (0..top) |k| {
                    const c = list.items[k];
                    try (&stdout_writer.interface).print("  {d}. {s}  [score={d:.2} kind={any}]\n", .{ k + 1, c.text, c.score, c.kind });
                }
            }
            list.deinit(a);
        }
        try stdout_writer.flush();
    }
    try (&stdout_writer.interface).writeAll("bye\n");
    try stdout_writer.flush();
}

/// Print the "<name> > " prompt.
fn printPrompt(writer: *std.Io.Writer, active: *Converter) !void {
    try writer.writeAll(active.name);
    try writer.writeAll(" > ");
}

/// Read one line of input, returning an owned copy (the reader's internal
/// buffer is reused on the next read). A trailing '\n' and optional '\r' are
/// stripped. Returns error.EndOfStream when the input stream closes.
fn readLine(reader: *std.Io.Reader, a: std.mem.Allocator) ![]u8 {
    const slice = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
        error.EndOfStream => return error.EndOfStream,
        // A line longer than the 4096-byte internal buffer. For a TUI tester
        // this is not a realistic input; surface it so the caller can stop.
        error.StreamTooLong => return error.StreamTooLong,
        else => return err,
    };
    var end = slice.len;
    while (end > 0 and (slice[end - 1] == '\n' or slice[end - 1] == '\r')) end -= 1;
    return a.dupe(u8, slice[0..end]);
}

// ---------------------------------------------------------------------------
// Tests.
//
// NOTE (Zig 0.17): a test binary only collects the test declarations of
// transitively @import'ed files when the root file itself declares at least
// one test. root.zig previously had no test block, so `zig build test`
// silently compiled and ran ZERO tests. These interface-level tests both
// verify the vtable dispatch and act as the collection hook that drags in
// the english / chinese / japanese suites.

test "candidate window module is compiled in (collection hook)" {
    // candidate_window carries 8 pure-core tests (hit-test, selection
    // navigation, wrapping, commit, reset) plus a Windows-only shell. None of
    // them is reached by `zig build test` unless the root file imports the
    // module; this hook (which needs no native runtime) guarantees they are.
    _ = candidate_window;
}

test "tsf COM text-service module is compiled in (collection hook)" {
    // tsf.zig carries the Windows TSF COM text service (IUnknown, the four
    // TSF interfaces, the class factory) plus ABI/vtable tests that assert the
    // first qword of every interface pointer is its static vtable and that the
    // slot counts match textserv.h. None of them is reached by `zig build test`
    // unless the root file references the module; this hook (which needs no
    // native COM runtime) guarantees they are collected.
    _ = tsf;
}

test "engine and IPC modules are compiled in (collection hook)" {
    // protocol.zig carries the wire-format tests (truncation, hostile length
    // clamping, POD sizing). engine.zig is a separate executable target, so
    // nothing in this import graph would otherwise pull it in — referencing it
    // here is what makes `zig build test` cover the engine's dependencies.
    _ = @import("protocol.zig");
    _ = @import("pipe.zig");
    _ = @import("engine.zig");
    // The settings file format and the embedded 英/日 gloss table. Neither is
    // reachable from the TUI path, and both parse text that must not regress.
    _ = @import("settings.zig");
    _ = @import("language/translate.zig");
}

test "vtable dispatch: english converter returns completion candidates" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa.deinit() == .ok);
    const a = gpa.allocator();
    const conv_ptr = try english.make(a);
    // Drive it exclusively through the *Converter interface, exactly like
    // the TUI does.
    try std.testing.expectEqualStrings("English", conv_ptr.name);
    var list = try conv_ptr.convert(a, "hel");
    defer list.deinit(a);
    try std.testing.expect(list.items.len > 0);
    try std.testing.expectEqual(Candidate.Kind.completion, list.items[0].kind);
    conv_ptr.destroy();
}

test "vtable dispatch: chinese converter returns a word candidate" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa.deinit() == .ok);
    const a = gpa.allocator();
    const conv_ptr = try chinese.make(a);
    try std.testing.expectEqualStrings("Chinese", conv_ptr.name);
    var list = try conv_ptr.convert(a, "nihao");
    defer list.deinit(a);
    try std.testing.expect(list.items.len > 0);
    conv_ptr.destroy();
}

test "vtable dispatch: japanese converter converts romaji" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa.deinit() == .ok);
    const a = gpa.allocator();
    const conv_ptr = try japanese.make(a);
    try std.testing.expectEqualStrings("Japanese", conv_ptr.name);
    var list = try conv_ptr.convert(a, "nihongo");
    defer list.deinit(a);
    try std.testing.expect(list.items.len > 0);
    conv_ptr.destroy();
}
