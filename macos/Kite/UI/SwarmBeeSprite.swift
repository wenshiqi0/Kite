import AppKit
import SwiftUI

enum SwarmPalette {
    static let background = KitePalette.background
    static let surface = KitePalette.surface
    static let raised = KitePalette.field
    static let line = KitePalette.line
    static let outline = KitePalette.outline
    static let text = KitePalette.text
    static let muted = KitePalette.muted
    static let accent = KitePalette.link
    static let accentSurface = KitePalette.selected
    static let running = KitePalette.running
    static let runningSurface = KitePalette.runningSurface
    static let warning = KitePalette.warning
    static let warningSurface = KitePalette.warningCapsule
    static let success = KitePalette.success
    static let successSurface = KitePalette.successCapsule
    static let issue = KitePalette.error
    static let issueSurface = KitePalette.errorCapsule
    static let focus = KitePalette.focus
    static let honey = color(0xF7CE5B)

    static func color(_ rgb: UInt32) -> Color {
        Color(
            .sRGB,
            red: Double((rgb >> 16) & 255) / 255,
            green: Double((rgb >> 8) & 255) / 255,
            blue: Double(rgb & 255) / 255,
            opacity: 1
        )
    }
}

enum SwarmBeeState: Int {
    case working, waiting, parked, retired

    init(status: String, killed: Bool, parked: Bool) {
        if killed || status == "killed" {
            self = .retired
        } else if status == "working" {
            self = .working
        } else if parked && status == "waiting" {
            self = .parked
        } else {
            self = .waiting
        }
    }

    init(_ member: SwarmMemberInfo) {
        self.init(status: member.status, killed: member.killed, parked: member.parked)
    }

    func effectiveFrame(_ frame: Int) -> Int { self == .working ? frame & 1 : 0 }
}

struct SwarmBeePose: Equatable {
    let frame: Int
    let y: CGFloat

    static func sample(state: SwarmBeeState, time: TimeInterval) -> Self {
        guard state == .working else { return Self(frame: 0, y: 0) }
        let phase = time / 0.32 - floor(time / 0.32)
        let bob = (0.5 - abs(phase - 0.5)) * 2 - 0.5
        return Self(frame: phase < 0.5 ? 0 : 1, y: bob * 2.2)
    }
}

enum SwarmBeeArtwork {
    static let coordinator = "coordinator"
    static let width = 22
    static let height = 18

    private static let workerHues: [Float] = [12, 150, 262, 330, 196, 228, 96, 28, 290, 175, 350, 60]
    private static let queenIndex = workerHues.count
    private static let hues = workerHues + [46]

    // Android's hash walks UTF-16 code units and wraps as an unsigned 32-bit value.
    static func workerColorIndex(_ name: String) -> Int {
        let hash = name.utf16.reduce(UInt32(7)) { ($0 &* 31) &+ UInt32($1) }
        return Int(hash % UInt32(workerHues.count))
    }

    private static func colorIndex(_ name: String) -> Int {
        name == coordinator ? queenIndex : workerColorIndex(name)
    }

    static func accent(_ name: String) -> Color {
        SwarmPalette.color(hsl(hues[colorIndex(name)], 78, 64))
    }

    static func pixels(name: String, state: SwarmBeeState, frame: Int) -> [UInt32] {
        pixels(index: colorIndex(name), state: state, frame: state.effectiveFrame(frame))
    }

    static func image(name: String, state: SwarmBeeState, frame: Int, pixelScale: Int) -> CGImage? {
        let index = colorIndex(name)
        let frame = state.effectiveFrame(frame)
        let key = "\(index):\(state.rawValue):\(frame):\(pixelScale)" as NSString
        if let image = sprites.object(forKey: key) { return image }
        guard let image = image(pixels(index: index, state: state, frame: frame), pixelScale: pixelScale) else { return nil }
        sprites.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }

    private static let sprites: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private static func image(_ pixels: [UInt32], pixelScale: Int) -> CGImage? {
        let bitmapWidth = width * pixelScale
        let bitmapHeight = height * pixelScale
        let bytesPerRow = bitmapWidth * 4
        var rgba = [UInt8]()
        rgba.reserveCapacity(bytesPerRow * bitmapHeight)
        var row = [UInt8]()
        row.reserveCapacity(bytesPerRow)
        // Expand pixels before creating the image, so SwiftUI presents its native size.
        for start in stride(from: 0, to: pixels.count, by: width) {
            row.removeAll(keepingCapacity: true)
            for argb in pixels[start..<(start + width)] {
                let alpha = (argb >> 24) & 255
                let rgb = [16, 8, 0].map { shift in
                    UInt8((((argb >> shift) & 255) * alpha + 127) / 255)
                }
                for _ in 0..<pixelScale {
                    row.append(contentsOf: rgb)
                    row.append(UInt8(alpha))
                }
            }
            for _ in 0..<pixelScale {
                rgba.append(contentsOf: row)
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info: CGBitmapInfo = [.byteOrder32Big, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)]
        return CGImage(width: bitmapWidth, height: bitmapHeight, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: info, provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private static func pack(_ red: Float, _ green: Float, _ blue: Float, _ alpha: Float = 1) -> UInt32 {
        func quantize(_ value: Float) -> UInt32 { UInt32((min(1, max(0, value)) * 255).rounded()) }
        return (quantize(alpha) << 24) | (quantize(red) << 16) | (quantize(green) << 8) | quantize(blue)
    }

    private static func hsl(_ hue: Float, _ saturation: Float, _ lightness: Float) -> UInt32 {
        let h = (hue.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        let l = lightness / 100
        let a = saturation / 100 * min(l, 1 - l)
        func channel(_ n: Float) -> Float {
            let k = (n + h / 30).truncatingRemainder(dividingBy: 12)
            return l - a * max(-1, min(k - 3, 9 - k, 1))
        }
        return pack(channel(0), channel(8), channel(4))
    }

    private struct Ramp {
        let spec, high, middle, shade, outline, stripeHigh, stripe, stripeDark: UInt32

        init(hue: Float) {
            func shift(_ target: Float, _ amount: Float) -> Float {
                let distance = (target - hue + 540).truncatingRemainder(dividingBy: 360) - 180
                return hue + distance * amount
            }
            spec = hsl(shift(55, 0.28), 96, 90)
            high = hsl(shift(55, 0.18), 90, 74)
            middle = hsl(hue, 78, 60)
            shade = hsl(shift(265, 0.22), 58, 44)
            outline = hsl(shift(265, 0.35), 42, 19)
            stripeHigh = hsl(shift(265, 0.15), 20, 30)
            stripe = hsl(shift(265, 0.30), 24, 18)
            stripeDark = hsl(shift(265, 0.45), 32, 10)
        }
    }

    private struct PixelPoint: Hashable {
        let x, y: Int
    }

    // Matches the sprite geometry, lighting, and wing rows in Android's SwarmBee.kt.
    private static func pixels(index: Int, state: SwarmBeeState, frame: Int) -> [UInt32] {
        var result = [UInt32](repeating: 0, count: width * height)
        let ramp = Ramp(hue: hues[index])
        let white: UInt32 = 0xFFFFFFFF
        let neighbors = [(1, 0), (-1, 0), (0, 1), (0, -1)]
        let light: (x: Float, y: Float, z: Float) = (-0.42, -0.62, 0.66)
        let lightLength = sqrt(light.x * light.x + light.y * light.y + light.z * light.z)
        let lx = light.x / lightLength
        let ly = light.y / lightLength
        let lz = light.z / lightLength

        func put(_ x: Int, _ y: Int, _ color: UInt32) {
            guard (0..<width).contains(x), (0..<height).contains(y) else { return }
            result[y * width + x] = color
        }
        func normal(_ x: Int, _ y: Int) -> (Float, Float) {
            ((Float(x) + 0.5 - 11) / 7.3, (Float(y) + 0.5 - 10.5) / 4.8)
        }
        func inside(_ x: Int, _ y: Int) -> Bool {
            let (nx, ny) = normal(x, y)
            return nx * nx + ny * ny <= 1
        }
        func stripe(_ x: Int, _ y: Int) -> Bool {
            let (_, ny) = normal(x, y)
            let u = Float(x) + 0.5 + 1.15 * ny * ny
            return (u > 10.6 && u < 12.5) || (u > 14.3 && u < 16.1) || u > 17.9
        }
        func wing(_ rows: [(y: Int, start: Int, end: Int)], glint: Bool = false) {
            let points = rows.flatMap { row in (row.start...row.end).map { PixelPoint(x: $0, y: row.y) } }
            let filled = Set(points)
            let edge = pack(140 / 255, 160 / 255, 192 / 255, 0.90)
            let interior = pack(1, 1, 1, 0.72)
            var firstInterior: PixelPoint?
            for pixel in points {
                let isEdge = neighbors.contains { !filled.contains(PixelPoint(x: pixel.x + $0.0, y: pixel.y + $0.1)) }
                put(pixel.x, pixel.y, isEdge ? edge : interior)
                if !isEdge && firstInterior == nil { firstInterior = pixel }
            }
            if glint, let firstInterior { put(firstInterior.x, firstInterior.y, white) }
        }

        if state == .working {
            if frame == 0 {
                wing([(1, 16, 17), (2, 16, 18), (3, 15, 18), (4, 15, 17), (5, 15, 16)])
            } else {
                wing([(3, 16, 18), (4, 15, 19), (5, 16, 18)])
            }
        }

        for y in 0..<height {
            for x in 0..<width where inside(x, y) {
                let (nx, ny) = normal(x, y)
                let nz = sqrt(1 - min(1, nx * nx + ny * ny))
                let intensity = nx * lx + ny * ly + nz * lz
                let color: UInt32
                if stripe(x, y) {
                    color = intensity > 0.80 ? ramp.stripeHigh : intensity > 0.30 ? ramp.stripe : ramp.stripeDark
                } else {
                    color = intensity > 0.965 ? ramp.spec : intensity > 0.78 ? ramp.high : intensity > 0.26 ? ramp.middle : ramp.shade
                }
                put(x, y, color)
            }
        }
        for y in 0..<height {
            for x in 0..<width where !inside(x, y) {
                let adjacent = neighbors.filter { inside(x + $0.0, y + $0.1) }
                guard !adjacent.isEmpty else { continue }
                let (nx, ny) = normal(x, y)
                let length = max(Float(hypot(Double(nx), Double(ny))), 0.0001)
                let lit = (nx / length) * lx + (ny / length) * ly > 0.5
                let nextToStripe = adjacent.contains { stripe(x + $0.0, y + $0.1) }
                put(x, y, lit && !nextToStripe ? ramp.shade : ramp.outline)
            }
        }

        put(19, 10, ramp.outline)
        put(20, 10, ramp.outline)
        if state == .parked {
            put(6, 10, ramp.outline)
            put(7, 10, ramp.outline)
        } else {
            put(6, 9, white)
            put(7, 9, ramp.stripeDark)
            put(6, 10, ramp.stripeDark)
            put(7, 10, ramp.stripeDark)
        }
        put(5, 11, pack(1, 128 / 255, 150 / 255, 0.55))
        put(4, 11, pack(1, 128 / 255, 150 / 255, 0.35))

        if index == queenIndex {
            for x in 5...9 { put(x, 5, 0xFFF7CE5B) }
            for (x, y) in [(5, 4), (7, 4), (9, 4), (7, 3)] { put(x, y, 0xFFFFE9A6) }
            put(5, 5, 0xFFC98A2B)
            put(9, 5, 0xFFC98A2B)
            put(7, 5, 0xFFE4566A)
        } else {
            for (x, y) in [(7, 5), (6, 4), (5, 3), (9, 5), (9, 4), (9, 3)] { put(x, y, ramp.outline) }
            put(4, 3, ramp.stripe)
            put(8, 2, ramp.stripe)
        }

        switch (state, frame) {
        case (.working, 0): wing([(0, 13, 14), (1, 12, 15), (2, 11, 15), (3, 11, 14), (4, 11, 13), (5, 11, 12)], glint: true)
        case (.working, _): wing([(3, 13, 16), (4, 12, 17), (5, 12, 17), (6, 13, 15)], glint: true)
        default: wing([(5, 14, 17), (6, 13, 18)], glint: true)
        }

        if state == .parked {
            for (x, y) in [(0, 0), (1, 0), (2, 0), (3, 0), (2, 1), (1, 2), (0, 3), (1, 3), (2, 3), (3, 3)] {
                put(x, y, 0xFF8C90A6)
            }
        }
        return result
    }
}

private struct SwarmAnimationEnabledKey: EnvironmentKey { static let defaultValue = true }
private struct SwarmAnimationTimeKey: EnvironmentKey { static let defaultValue: TimeInterval? = nil }

extension EnvironmentValues {
    var swarmAnimationEnabled: Bool {
        get { self[SwarmAnimationEnabledKey.self] }
        set { self[SwarmAnimationEnabledKey.self] = newValue }
    }

    var swarmAnimationTime: TimeInterval? {
        get { self[SwarmAnimationTimeKey.self] }
        set { self[SwarmAnimationTimeKey.self] = newValue }
    }
}

struct SwarmMotionTimeline<Content: View>: View {
    let active: Bool
    @ViewBuilder let content: (TimeInterval?) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.swarmAnimationEnabled) private var allowed
    @Environment(\.swarmAnimationTime) private var fixtureTime
    @State private var visible = false

    var body: some View {
        if active && allowed, let fixtureTime {
            content(fixtureTime)
        } else if active && allowed && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !visible)) { context in
                content(visible ? context.date.timeIntervalSinceReferenceDate : nil)
            }
            .background(SwarmMotionVisibility(visible: $visible))
        } else {
            content(nil)
        }
    }
}

private struct SwarmMotionVisibility: NSViewRepresentable {
    @Binding var visible: Bool

    func makeNSView(context: Context) -> Probe { Probe(frame: .zero) }

    func updateNSView(_ view: Probe, context: Context) {
        view.changed = { visible = $0 }
        view.report()
    }

    final class Probe: NSView {
        var changed: ((Bool) -> Void)?
        private var previous: Bool?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notifications = NotificationCenter.default
            notifications.removeObserver(self)
            if let window {
                for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                             NSWindow.didDeminiaturizeNotification] {
                    notifications.addObserver(self, selector: #selector(visibilityChanged), name: name, object: window)
                }
                var ancestor = superview
                while let view = ancestor {
                    if let clipView = view as? NSClipView {
                        clipView.postsBoundsChangedNotifications = true
                        notifications.addObserver(self, selector: #selector(visibilityChanged),
                                                  name: NSView.boundsDidChangeNotification, object: clipView)
                    }
                    ancestor = view.superview
                }
            }
            report()
        }

        override func layout() {
            super.layout()
            report()
        }

        @objc private func visibilityChanged(_ notification: Notification) { report() }

        func report() {
            let visible = window.map {
                $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) && !visibleRect.isEmpty
            } ?? false
            guard previous != visible else { return }
            previous = visible
            DispatchQueue.main.async { [weak self] in
                guard let self, previous == visible else { return }
                changed?(visible)
            }
        }

        deinit { NotificationCenter.default.removeObserver(self) }
    }
}

struct SwarmBeeSprite: View {
    let name: String
    let state: SwarmBeeState
    var width: CGFloat = 33

    var body: some View {
        SwarmMotionTimeline(active: state == .working) { time in
            SwarmBeeFrame(name: name, state: state, width: width, time: time)
        }
    }
}

struct SwarmBeeFrame: View {
    let name: String
    let state: SwarmBeeState
    let width: CGFloat
    let time: TimeInterval?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let pixelWidth = CGFloat(SwarmBeeArtwork.width)
        let pixelHeight = CGFloat(SwarmBeeArtwork.height)
        let pixelStep = max(1, Int(width * displayScale / pixelWidth))
        let pose = time.map { SwarmBeePose.sample(state: state, time: $0) } ?? .init(frame: 0, y: 0)
        GeometryReader { proxy in
            if let image = SwarmBeeArtwork.image(name: name, state: state, frame: pose.frame, pixelScale: pixelStep) {
                let frame = proxy.frame(in: .global)
                let x = (frame.midX * displayScale).rounded() / displayScale - frame.minX
                let y = ((frame.midY + pose.y) * displayScale).rounded() / displayScale - frame.minY
                Image(decorative: image, scale: displayScale)
                    .interpolation(.none)
                    .antialiased(false)
                    .position(x: x, y: y)
            }
        }
        .frame(width: width, height: width * pixelHeight / pixelWidth)
        .opacity(state == .retired ? 0.42 : 1)
        .accessibilityHidden(true)
    }
}
