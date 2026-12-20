const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Win32/GDI/registry import libraries. The candidate window draws with
    // GDI (no Direct2D), so d2d1/dwrite are no longer needed.
    // oleaut32 supplies SysAllocString/SysFreeString. The language bar frees
    // every BSTR we hand it with SysFreeString, and a hand-rolled BSTR allocated
    // with CoTaskMemAlloc does not always survive that pairing — the 2026-10-23
    // heap corruption in Explorer/Notepad/conhost/SearchHost came from exactly
    // that (GetText / GetTooltipString are called on msctf's own threads).
    //
    // shell32 is for `ShellExecuteW`: the engine's manifest says
    // `requireAdministrator`, so `CreateProcessW` from a Medium-integrity host
    // fails with ERROR_ELEVATION_REQUIRED and the adapter has to re-launch
    // through the shell's "runas" verb to get the consent dialog.
    const win_libs = [_][]const u8{ "user32", "gdi32", "ole32", "oleaut32", "advapi32", "shell32", "kernel32" };

    const exe_mod = b.createModule(.{
        .root_source_file = .{ .src_path = .{ .owner = b, .sub_path = "src/root.zig" } },
        .target = target,
        .optimize = optimize,
    });
    for (win_libs) |lib| exe_mod.linkSystemLibrary(lib, .{});

    // The exe is a GUI-subsystem process: the candidate window needs a window
    // station. The TUI/demo modes call AllocConsole() to keep a terminal.
    // (0.17 moved `subsystem` from ExecutableOptions to the Compile step.)
    const exe = b.addExecutable(.{ .name = "marin", .root_module = exe_mod });
    exe.subsystem = .windows;
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    // Forward args after `--` (e.g. `zig build run -- --demo`).
    std.Build.Step.Run.addPassthruArgs(run);
    std.Build.Step.dependOn(b.step("run", "Run the TUI tester"), &run.step);

    // Unit tests over the same module: the import graph (root -> converter ->
    // languages -> tsf -> candidate_window) collects every test.
    const test_compile = b.addTest(.{ .root_module = exe_mod });
    const test_run = b.addRunArtifact(test_compile);
    std.Build.Step.dependOn(b.step("test", "Run tests"), &test_run.step);

    // The TSF text service as a loadable COM DLL (`marin_tsf.dll`).
    const dll_mod = b.createModule(.{
        .root_source_file = .{ .src_path = .{ .owner = b, .sub_path = "src/tsf_dll.zig" } },
        .target = target,
        .optimize = optimize,
    });
    // The DLL allocates with `std.heap.page_allocator`, so it needs no C
    // runtime (linking libc would sub-compile mingw-w64's CRT, which fails in
    // this environment). It does need the Win32 import libraries.
    for (win_libs) |lib| dll_mod.linkSystemLibrary(lib, .{});

    const dll = b.addLibrary(.{
        .name = "marin_tsf",
        .root_module = dll_mod,
        .linkage = .dynamic,
    });
    b.installArtifact(dll);

    // The x86 adapter (`marin_tsf_x86.dll`), same source, different target.
    //
    // A 64-bit TIP never loads into a 32-bit host. 32-bit apps only look for
    // our CLSID in the Wow6432Node registry view and only load an x86 DLL, so
    // without this build they can list the IME but never create it ("switch
    // fails, letters pass through, no candidates"). This is the whole reason
    // the dictionaries live in marin_engine.exe: the x86 adapter talks to the
    // same x64 engine over the pipe — no second language stack exists.
    const dll86_mod = b.createModule(.{
        .root_source_file = .{ .src_path = .{ .owner = b, .sub_path = "src/tsf_dll.zig" } },
        .target = b.resolveTargetQuery(.{ .cpu_arch = .x86 }),
        .optimize = optimize,
    });
    for (win_libs) |lib| dll86_mod.linkSystemLibrary(lib, .{});

    const dll86 = b.addLibrary(.{
        .name = "marin_tsf_x86",
        .root_module = dll86_mod,
        .linkage = .dynamic,
    });
    b.installArtifact(dll86);

    // The x64 conversion engine (`marin_engine.exe`).
    //
    // It exists so the DLL above carries no dictionaries: a TIP is an in-proc
    // COM server, so a 64-bit DLL never loads into a 32-bit host. Keeping the
    // language stack in one x64 process lets the DLL be compiled for either
    // bitness from the same source. See src/protocol.zig.
    //
    // GUI subsystem: the engine has no window of its own and must never flash
    // a console. The adapter launches it with CREATE_NO_WINDOW.
    //
    // user32/gdi32/shell32 are for the tray icon (the bottom-right 中/英
    // indicator): it owns a hidden window with a message loop and draws the
    // icon at run time with GDI. Without them the engine still converts, it
    // just shows nothing in the notification area.
    const engine_mod = b.createModule(.{
        .root_source_file = .{ .src_path = .{ .owner = b, .sub_path = "src/engine.zig" } },
        .target = target,
        .optimize = optimize,
    });
    for ([_][]const u8{ "kernel32", "user32", "gdi32", "shell32", "advapi32" }) |lib| {
        engine_mod.linkSystemLibrary(lib, .{});
    }

    // The application manifest is the whole point of src/engine.rc: it declares
    // `requireAdministrator`, so the OS creates the engine elevated and a
    // non-elevated caller gets ERROR_ELEVATION_REQUIRED instead of a silently
    // working engine. `zig rc` (resinator) compiles the .rc and resolves
    // "engine.manifest" relative to it.
    engine_mod.addWin32ResourceFile(.{ .file = b.path("src/engine.rc") });

    const engine = b.addExecutable(.{ .name = "marin_engine", .root_module = engine_mod });
    engine.subsystem = .windows;
    b.installArtifact(engine);

    // The settings window (`marin_settings.exe`).
    //
    // A separate executable so double-clicking it is all a user has to do: no
    // command line, no console flash, no service to stop. It shares
    // `settings.zig` with the DLL, which is what guarantees the file it writes
    // is the file the IME reads.
    //
    // The UI is dvui on its DX11 backend — no SDL, no GLFW, no extra runtime
    // DLL to ship, and Direct3D 11 is present on every Windows 10/11 machine.
    const dvui_dep = b.dependency("dvui", .{
        .target = target,
        .optimize = optimize,
        .backend = .dx11,
        // The two optional subsystems we do not need for a two-checkbox
        // dialog. Both would pull in extra vendored trees (tree-sitter for the
        // code editor widget, svg2tvg for vector icons).
        .@"tree-sitter" = false,
        .tvg = false,
    });

    const settings_mod = b.createModule(.{
        .root_source_file = .{ .src_path = .{ .owner = b, .sub_path = "src/settings_main.zig" } },
        .target = target,
        .optimize = optimize,
        // dvui's DX11 backend needs the C runtime (freetype/stb are compiled
        // from source); the rest of this project deliberately avoids libc.
        .link_libc = true,
    });
    settings_mod.addImport("dvui", dvui_dep.module("dvui_dx11"));
    settings_mod.addImport("dx11-backend", dvui_dep.module("dx11"));
    for (win_libs) |lib| settings_mod.linkSystemLibrary(lib, .{});

    const settings_exe = b.addExecutable(.{ .name = "marin_settings", .root_module = settings_mod });
    settings_exe.subsystem = .windows;
    b.installArtifact(settings_exe);
}
