using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Kite;

internal sealed class NativeClient : IDisposable
{
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate void Release(IntPtr context);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate void Changed(IntPtr context, ulong revision);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int Read(IntPtr context, IntPtr name, uint length, IntPtr output, uint capacity);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int Write(IntPtr context, IntPtr name, uint length, IntPtr bytes, uint size);
    [StructLayout(LayoutKind.Sequential)] private struct Callbacks { public Release Release; public Changed Changed; public Read Read; public Write Write; }
    [StructLayout(LayoutKind.Sequential)] private struct Buffer { public IntPtr Data; public nuint Length; }
    [DllImport("kite_ffi", CallingConvention = CallingConvention.Cdecl)] private static extern ulong kite_windows_create(IntPtr context, ref Callbacks callbacks);
    [DllImport("kite_ffi", CallingConvention = CallingConvention.Cdecl)] private static extern void kite_windows_destroy(ulong id);
    [DllImport("kite_ffi", CallingConvention = CallingConvention.Cdecl)] private static extern Buffer kite_windows_request(ulong id, byte[] bytes, nuint length);
    [DllImport("kite_ffi", CallingConvention = CallingConvention.Cdecl)] private static extern Buffer kite_windows_render_attachment_svg(byte[] bytes, nuint length);
    [DllImport("kite_ffi", CallingConvention = CallingConvention.Cdecl)] private static extern void kite_windows_buffer_free(Buffer buffer);
    private long handle;
    private readonly Callbacks callbacks;
    private readonly SecretVault vault;
    private long dirty = 1;
    public bool TakeDirty() => Interlocked.Exchange(ref dirty, 0) != 0;
    public void MarkDirty() => Interlocked.Exchange(ref dirty, 1);
    public string DirectoryPath { get; }

    public NativeClient(string directory)
    {
        DirectoryPath = directory;
        vault = new SecretVault(Path.Combine(directory, "secrets"));
        callbacks = new Callbacks
        {
            Release = context => GCHandle.FromIntPtr(context).Free(),
            Changed = (_, _) => MarkDirty(),
            Read = (_, name, length, output, capacity) =>
            {
                byte[]? bytes = null;
                try
                {
                    bytes = vault.Read(Marshal.PtrToStringUTF8(name, checked((int)length))!);
                    if (bytes is null) return -1;
                    if (bytes.Length > capacity) return -2;
                    Marshal.Copy(bytes, 0, output, bytes.Length); return bytes.Length;
                }
                catch { return -2; }
                finally { if (bytes is not null) CryptographicOperations.ZeroMemory(bytes); }
            },
            Write = (_, name, length, data, size) =>
            {
                byte[] bytes = new byte[checked((int)size)];
                try { Marshal.Copy(data, bytes, 0, bytes.Length); vault.Write(Marshal.PtrToStringUTF8(name, checked((int)length))!, bytes); return 0; }
                catch { return -1; }
                finally { CryptographicOperations.ZeroMemory(bytes); }
            }
        };
        var retain = GCHandle.Alloc(this);
        var cb = callbacks;
        handle = checked((long)kite_windows_create(GCHandle.ToIntPtr(retain), ref cb));
        if (handle == 0) { retain.Free(); throw new InvalidOperationException(Strings.ClientCoreCreateFailed); }
    }
    public Task<JsonElement> Call(object command)
    {
        var id = (ulong)Interlocked.Read(ref handle);
        if (id == 0) throw new ObjectDisposedException(nameof(NativeClient));
        var bytes = JsonSerializer.SerializeToUtf8Bytes(command);
        return Task.Run(() =>
        {
            var buffer = kite_windows_request(id, bytes, (nuint)bytes.Length);
            try
            {
                if (buffer.Data == IntPtr.Zero || buffer.Length > 256 * 1024 * 1024) throw new InvalidDataException(Strings.InvalidCoreResponse);
                unsafe
                {
                    using var doc = JsonDocument.Parse(new ReadOnlySpan<byte>((void*)buffer.Data, checked((int)buffer.Length)).ToArray());
                    if (!doc.RootElement.Flag("ok")) throw new InvalidOperationException(doc.RootElement.Text("error"));
                    return doc.RootElement.Field("value").Clone();
                }
            }
            finally { kite_windows_buffer_free(buffer); }
        });
    }

    internal static byte[]? RenderAttachmentSvg(byte[] source)
    {
        var buffer = kite_windows_render_attachment_svg(source, (nuint)source.Length);
        try
        {
            if (buffer.Data == IntPtr.Zero || buffer.Length == 0 || buffer.Length > 25 * 1024 * 1024) return null;
            var png = new byte[checked((int)buffer.Length)];
            Marshal.Copy(buffer.Data, png, 0, png.Length);
            return png;
        }
        finally { kite_windows_buffer_free(buffer); }
    }

    public async Task<IReadOnlyList<InboxNotice>> GetNotificationsAsync()
    {
        var result = await Call(new { op = "notifications" });
        return result.Array().Select(InboxNotice.From).ToArray();
    }

    public Task<JsonElement> LoadNotificationAsync(string id) =>
        Call(new { op = "load_notification", id });

    public Task AcknowledgeNotificationAsync(string id, bool read, bool alerted) =>
        Call(new { op = "acknowledge_notification", id, read, alerted });

    public Task MarkAllNotificationsReadAsync() =>
        Call(new { op = "mark_all_notifications_read" });

    public Task MarkSessionNotificationsReadAsync(string hostId, string sessionId) =>
        Call(new { op = "mark_session_notifications_read", host_id = hostId, session_id = sessionId });

    public Task SetViewingAsync(string hostId, string sessionId, bool visible) =>
        Call(new { op = "set_viewing", host_id = hostId, session_id = sessionId, visible });

    public Task RenameSessionAsync(string hostId, string sessionId, string title) =>
        Call(new { op = "rename_session", host_id = hostId, session_id = sessionId, title });

    public async Task<DesktopHandoffResult> CaptureDesktopHandoffAsync(string hostId)
    {
        var result = await Call(new { op = "capture_desktop_handoff", host_id = hostId });
        return DesktopHandoffResult.From(result);
    }

    public async Task<ControlRoomSummary> GetControlRoomAsync()
    {
        var result = await Call(new { op = "control_room" });
        return ControlRoomSummary.From(result);
    }

    public async Task<ControlRoomSummary> RefreshControlRoomAsync()
    {
        var result = await Call(new { op = "refresh_control_room" });
        return ControlRoomSummary.From(result);
    }

    public async Task<WorktreeInventory> ListWorktreesAsync(string hostId)
    {
        var result = await Call(new { op = "list_worktrees", host_id = hostId });
        return WorktreeInventory.From(result);
    }

    public async Task<WorktreeItem> CreateWorktreeAsync(
        string hostId,
        string repoRoot,
        string branch,
        string? baseRef,
        string? path,
        bool createBranch)
    {
        var result = await Call(new
        {
            op = "create_worktree",
            host_id = hostId,
            request = new
            {
                repo_root = repoRoot,
                branch,
                base_ref = baseRef,
                path,
                create_branch = createBranch,
            }
        });
        return WorktreeItem.From(result);
    }

    public Task RemoveWorktreeAsync(string hostId, string path, bool force) =>
        Call(new { op = "remove_worktree", host_id = hostId, path, force });

    public async Task<SessionHandoffBrief> PrepareSessionHandoffAsync(string hostId, string sessionId)
    {
        var result = await Call(new { op = "prepare_session_handoff", host_id = hostId, session_id = sessionId });
        return SessionHandoffBrief.From(result);
    }

    public async Task<SessionHandoffResult> ExecuteSessionHandoffAsync(
        string sourceHostId,
        string sourceSessionId,
        string targetHostId,
        string targetProvider,
        string? targetCwd,
        string? title,
        string prompt,
        bool sendImmediately)
    {
        var result = await Call(new
        {
            op = "execute_session_handoff",
            request = new
            {
                source_host_id = sourceHostId,
                source_session_id = sourceSessionId,
                target_host_id = targetHostId,
                target_provider = targetProvider,
                target_cwd = targetCwd,
                title,
                prompt,
                send_immediately = sendImmediately,
            }
        });
        return SessionHandoffResult.From(result);
    }

    public Task<JsonElement> RegisterPushChannelAsync(
        string deviceId,
        string channel,
        string? token,
        string projectId,
        string? endpoint,
        string privacyMode) =>
        Call(new
        {
            op = "register_push_channel",
            request = new
            {
                device_id = deviceId,
                channel,
                token,
                project_id = projectId,
                endpoint,
                privacy_mode = privacyMode,
            }
        });

    public void Dispose() { var id = Interlocked.Exchange(ref handle, 0); if (id != 0) kite_windows_destroy((ulong)id); }
}
