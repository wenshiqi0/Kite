import Foundation

@MainActor
final class DesktopClipboardPaste {
    struct Target: Equatable {
        let hostId: String
        let mediaHandle: UInt64
        let streamGeneration: UInt64
        let inputGeneration: UInt64
    }

    private(set) var pending: Task<Void, Never>?
    private(set) var revision: UInt64 = 0
    private var mirroring: Task<Void, Never>?

    func invalidate() { revision &+= 1 }

    func synchronize(_ operation: @escaping @MainActor () async -> Void) async {
        guard !Task.isCancelled, pending == nil, mirroring == nil else { return }
        let task = Task { await operation() }
        mirroring = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        mirroring = nil
    }

    func request(
        currentTarget: @escaping @MainActor () -> Target?,
        readText: @MainActor () -> String?,
        write: @escaping @MainActor (String, String) async throws -> ClipboardPlatformInfo,
        send: @escaping @MainActor (Target, ClipboardPlatformInfo) -> Void
    ) -> Bool {
        guard let target = currentTarget() else { return false }
        // Consume another paste while the first is pending, including its
        // physical key event. A second shortcut could paste old remote text.
        if pending != nil { return true }
        guard let text = readText(), text.utf8.count <= 256 * 1024 else { return false }
        invalidate()
        let requestedRevision = revision
        let precedingSync = mirroring
        pending = Task { [weak self] in
            defer { self?.pending = nil }
            await precedingSync?.value
            guard self?.revision == requestedRevision, currentTarget() == target else { return }
            guard let platform = try? await write(target.hostId, text),
                  self?.revision == requestedRevision, currentTarget() == target else { return }
            send(target, platform)
        }
        return true
    }
}
