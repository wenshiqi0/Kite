// Display metadata only. Does not capture the screen or request privacy access.
import Foundation
import CoreGraphics
import IOKit.pwr_mgt

private let wakeTimeoutSeconds: TimeInterval = 3.0
private let wakePollIntervalSeconds: TimeInterval = 0.1

private enum ProbeResult {
    case active(CGDirectDisplayID, Int, Int)
    case asleep
    case invalid
}

private func resolveDisplayID(_ raw: String) throws -> CGDirectDisplayID {
    if raw.isEmpty { return CGMainDisplayID() }
    guard let value = UInt32(raw) else { throw Failure.invalidDisplay }
    return value
}

private func probeDisplay(_ raw: String) throws -> ProbeResult {
    let id = try resolveDisplayID(raw)
    if CGDisplayIsOnline(id) == 1 {
        if CGDisplayIsActive(id) == 1 {
            guard let mode = CGDisplayCopyDisplayMode(id),
                  mode.pixelWidth >= 320,
                  mode.pixelHeight >= 240 else {
                // Already active with an unusable mode; waking cannot resolve this.
                return .invalid
            }
            // Match Sunshine av_video.m: CGDisplayModeGetPixelWidth/Height, not points.
            return .active(id, mode.pixelWidth, mode.pixelHeight)
        }
        if CGDisplayIsAsleep(id) == 1 {
            return .asleep
        }
        return .invalid
    }
    // For the implicit main display, allow one wake attempt if no display is
    // currently online (for example, an external DisplayPort monitor in deep sleep).
    if raw.isEmpty {
        var onlineCount: UInt32 = 0
        if CGGetOnlineDisplayList(0, nil, &onlineCount) == .success && onlineCount == 0 {
            return .asleep
        }
    }
    return .invalid
}

private func wakeDisplay() {
    var assertionID: IOPMAssertionID = 0
    _ = IOPMAssertionDeclareUserActivity(
        "Kite remote desktop display wake" as CFString,
        kIOPMUserActiveLocal,
        &assertionID
    )
}

do {
    let args = Array(CommandLine.arguments.dropFirst())
    guard args.count == 3, args[0] == "display", args[1] == "--output" else { throw Failure.invalidArguments }
    let target = args[2]
    _ = try resolveDisplayID(target)

    var result = try probeDisplay(target)
    if case .asleep = result {
        wakeDisplay()
        let deadline = Date().addingTimeInterval(wakeTimeoutSeconds)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: wakePollIntervalSeconds)
            result = try probeDisplay(target)
            if case .active = result { break }
            if case .invalid = result { break }
        }
    }
    guard case let .active(id, width, height) = result else { throw Failure.invalidDisplay }
    let data = try JSONSerialization.data(
        withJSONObject: ["displayId": id, "width": width, "height": height],
        options: .sortedKeys
    )
    FileHandle.standardOutput.write(data + Data([10]))
} catch {
    FileHandle.standardError.write(Data("Mac capture display metadata unavailable\n".utf8))
    exit(1)
}
enum Failure: Error { case invalidArguments, invalidDisplay }
