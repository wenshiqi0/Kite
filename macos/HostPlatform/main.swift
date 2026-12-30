// Display metadata only. Does not capture the screen or request privacy access.
import Foundation
import CoreGraphics
import IOKit.pwr_mgt

private let wakeTimeoutSeconds: TimeInterval = 3.0
private let wakePollIntervalSeconds: TimeInterval = 0.1

private func resolveDisplayID(_ raw: String) throws -> CGDirectDisplayID {
    if raw.isEmpty { return CGMainDisplayID() }
    guard let value = UInt32(raw) else { throw Failure.invalidDisplay }
    return value
}

private func activeDisplayGeometry(_ raw: String) throws -> (CGDirectDisplayID, Int, Int)? {
    let id = try resolveDisplayID(raw)
    guard CGDisplayIsActive(id) != 0,
          let mode = CGDisplayCopyDisplayMode(id),
          mode.pixelWidth >= 320,
          mode.pixelHeight >= 240 else {
        return nil
    }
    // Match Sunshine av_video.m: CGDisplayModeGetPixelWidth/Height, not points.
    return (id, mode.pixelWidth, mode.pixelHeight)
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
    // Validate an explicit display ID before issuing any power-management wake call.
    _ = try resolveDisplayID(target)

    var geometry = try activeDisplayGeometry(target)
    if geometry == nil {
        wakeDisplay()
        let deadline = Date().addingTimeInterval(wakeTimeoutSeconds)
        while geometry == nil && Date() < deadline {
            Thread.sleep(forTimeInterval: wakePollIntervalSeconds)
            geometry = try activeDisplayGeometry(target)
        }
    }
    guard let (id, width, height) = geometry else { throw Failure.invalidDisplay }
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
