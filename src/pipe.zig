//! Named-pipe transport for the adapter/engine split.
//!
//! One pipe, message mode, fixed-size structs: a `WriteFile` of a
//! `protocol.Request` arrives at the peer as exactly one `ReadFile`, so there
//! is no framing layer and no partial-message state to get wrong.
//!
//! Windows-only, and intentionally tiny — this is the one piece of the adapter
//! that has to behave identically in the 32-bit and 64-bit builds.

const std = @import("std");
const win32 = @import("win32.zig");
const proto = @import("protocol.zig");

pub const Error = error{
    /// No engine is listening (it is not running, or all instances are busy).
    ConnectFailed,
    /// The connection broke mid-call; the caller should drop it and retry.
    IoFailed,
};

/// Bytes reserved on each side. In message mode this is the *message* size:
/// a `Reply` with 512 candidates is ~34 KB, so 65536 is the floor. `Request`
/// stays at 184 bytes.
const buffer_size: u32 = 65536;

fn isValid(h: ?*anyopaque) bool {
    const hh = h orelse return false;
    return hh != win32.INVALID_HANDLE_VALUE;
}

// ---------------------------------------------------------------------------
// Client — lives in the app process, owned by one TextService
// ---------------------------------------------------------------------------

pub const Client = struct {
    handle: ?*anyopaque = null,

    /// Open a connection to a running engine. Retries briefly: the adapter may
    /// have just spawned the engine and lost the race to its first
    /// `CreateNamedPipeW`.
    pub fn connect() Error!Client {
        var attempt: usize = 0;
        // ~2s total. Long enough for a just-spawned engine to create its first
        // instance, short enough that a dead engine never stalls a keystroke.
        while (attempt < 40) : (attempt += 1) {
            const h = win32.CreateFileW(
                proto.pipe_name,
                win32.GENERIC_READ | win32.GENERIC_WRITE,
                0,
                null,
                win32.OPEN_EXISTING,
                0,
                null,
            );
            if (isValid(h)) {
                // The server created a message-type pipe; the client must
                // still opt into message reads or reads come back as a byte
                // stream and a short read silently desynchronises framing.
                var mode: u32 = win32.PIPE_READMODE_MESSAGE;
                _ = win32.SetNamedPipeHandleState(h.?, &mode, null, null);
                return .{ .handle = h };
            }
            // All instances busy (or not created yet): wait for one to free up.
            _ = win32.WaitNamedPipeW(proto.pipe_name, 100);
            // WaitNamedPipe returns immediately when no instance exists *at
            // all* - which is exactly the case right after spawning the
            // engine - so without this sleep the whole retry loop burns through
            // in a few milliseconds and loses the race.
            win32.Sleep(50);
        }
        return error.ConnectFailed;
    }

    pub fn alive(self: *const Client) bool {
        return isValid(self.handle);
    }

    /// Send one request and read the matching reply. Both sides are strictly
    /// synchronous, so a request that fails leaves the pipe unusable — the
    /// caller must `close` and reconnect.
    pub fn call(self: *Client, req: *const proto.Request, rep: *proto.Reply) Error!void {
        const h = self.handle orelse return error.IoFailed;

        var wrote: u32 = 0;
        const req_bytes: [*]const u8 = @ptrCast(req);
        if (win32.WriteFile(h, req_bytes, @sizeOf(proto.Request), &wrote, null) == 0) return error.IoFailed;
        if (wrote != @sizeOf(proto.Request)) return error.IoFailed;

        var got: u32 = 0;
        const rep_bytes: [*]u8 = @ptrCast(rep);
        if (win32.ReadFile(h, rep_bytes, @sizeOf(proto.Reply), &got, null) == 0) return error.IoFailed;
        // Message mode guarantees all-or-nothing, so a short read means the
        // peer is a different (incompatible) build. Treat it as a break.
        if (got != @sizeOf(proto.Reply)) return error.IoFailed;
    }

    pub fn close(self: *Client) void {
        if (isValid(self.handle)) _ = win32.CloseHandle(self.handle);
        self.handle = null;
    }
};

// ---------------------------------------------------------------------------
// Server — lives in the engine process
// ---------------------------------------------------------------------------

pub const Server = struct {
    handle: ?*anyopaque = null,

    /// Security descriptor for every pipe instance, built once.
    ///
    /// The engine's manifest says `requireAdministrator` (src/engine.manifest),
    /// so this process is High integrity while every host that loads
    /// marin_tsf.dll — Explorer, VS Code, a browser — is Medium. The descriptor
    /// a High process applies to a new named pipe by default does not admit a
    /// Medium caller: measured, `CreateFileW` from a Medium process comes back
    /// with ERROR_ACCESS_DENIED (5), and the symptom is the worst kind — letters
    /// type through with no candidates, indistinguishable from a dead engine.
    ///
    ///   D:(A;;GA;;;AU)     authenticated users may read and write the pipe
    ///   S:(ML;;NW;;;LW)    label the object Low with no-write-up, so a caller
    ///                      at Low integrity or above may write to it. Without
    ///                      an explicit label the object is treated as Medium
    ///                      and a *Low* host would be the one locked out.
    ///
    /// Built once and never freed: the descriptor lives as long as the process,
    /// and `Server.create` runs again for every new pipe instance.
    const pipe_sddl: [*:0]const u16 = win32.L("D:(A;;GA;;;AU)S:(ML;;NW;;;LW)");
    var g_sa: ?win32.SECURITY_ATTRIBUTES = null;

    fn securityAttributes() ?*win32.SECURITY_ATTRIBUTES {
        if (g_sa) |*sa| return sa;
        var sd: ?*anyopaque = null;
        if (win32.ConvertStringSecurityDescriptorToSecurityDescriptorW(pipe_sddl, win32.SDDL_REVISION_1, &sd, null) == 0) return null;
        if (sd == null) return null;
        g_sa = .{
            .nLength = @sizeOf(win32.SECURITY_ATTRIBUTES),
            .lpSecurityDescriptor = sd,
            .bInheritHandle = 0,
        };
        if (g_sa) |*sa| return sa;
        return null;
    }

    /// Create one pipe instance. `first` adds `FILE_FLAG_FIRST_PIPE_INSTANCE`,
    /// which makes a second engine fail here instead of quietly starting a
    /// duplicate that would compete for clients.
    pub fn create(first: bool) ?Server {
        const open_mode = win32.PIPE_ACCESS_DUPLEX |
            (if (first) win32.FILE_FLAG_FIRST_PIPE_INSTANCE else 0);
        const pipe_mode = win32.PIPE_TYPE_MESSAGE | win32.PIPE_READMODE_MESSAGE | win32.PIPE_WAIT;
        const sa: ?*anyopaque = if (securityAttributes()) |s| @ptrCast(s) else null;
        const h = win32.CreateNamedPipeW(
            proto.pipe_name,
            open_mode,
            pipe_mode,
            win32.PIPE_UNLIMITED_INSTANCES,
            buffer_size,
            buffer_size,
            0,
            sa,
        );
        if (!isValid(h)) return null;
        return .{ .handle = h };
    }

    /// Block until a client connects. Returns false when the instance is dead
    /// and should be recreated.
    pub fn accept(self: *Server) bool {
        const h = self.handle orelse return false;
        if (win32.ConnectNamedPipe(h, null) != 0) return true;
        // A client that connected between create() and accept() reports as an
        // error even though the connection succeeded.
        return win32.GetLastError() == win32.ERROR_PIPE_CONNECTED;
    }

    pub fn readRequest(self: *Server, out: *proto.Request) bool {
        const h = self.handle orelse return false;
        var got: u32 = 0;
        const bytes: [*]u8 = @ptrCast(out);
        if (win32.ReadFile(h, bytes, @sizeOf(proto.Request), &got, null) == 0) return false;
        return got == @sizeOf(proto.Request);
    }

    pub fn writeReply(self: *Server, rep: *const proto.Reply) bool {
        return self.writeReplySized(rep, @sizeOf(proto.Reply));
    }

    /// Write only `size` bytes of `rep`.
    ///
    /// A message-mode pipe fails the peer's read when the message is larger
    /// than its buffer, so an adapter built against an older (smaller) `Reply`
    /// must not be sent the current one. Every layout after v8 is a prefix of
    /// the current struct, which is what makes the truncation safe.
    pub fn writeReplySized(self: *Server, rep: *const proto.Reply, size: usize) bool {
        const h = self.handle orelse return false;
        const n: u32 = @intCast(@min(size, @sizeOf(proto.Reply)));
        var wrote: u32 = 0;
        const bytes: [*]const u8 = @ptrCast(rep);
        if (win32.WriteFile(h, bytes, n, &wrote, null) == 0) return false;
        return wrote == n;
    }

    pub fn disconnect(self: *Server) void {
        const h = self.handle orelse return;
        _ = win32.DisconnectNamedPipe(h);
    }

    pub fn close(self: *Server) void {
        if (isValid(self.handle)) _ = win32.CloseHandle(self.handle);
        self.handle = null;
    }
};
