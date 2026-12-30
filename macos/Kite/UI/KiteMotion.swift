import QuartzCore
import SwiftUI

enum KiteMotion {
    static let pageDuration: Double = 0.20
    static let windowDuration: Double = 0.22
    static let microDuration: Double = 0.15

    static let page = Animation.timingCurve(0.2, 0.8, 0.2, 1, duration: pageDuration)
    static let micro = Animation.timingCurve(0.2, 0.8, 0.2, 1, duration: microDuration)
    static let fade = Animation.easeOut(duration: 0.12)
    static let windowCurve = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)

    static let pushOffset: CGFloat = 20
    static let coverOffset: CGFloat = -10
}

struct KiteMotionContext: Equatable, Sendable {
    var enabled: Bool
    var reduceMotion: Bool

    var page: Animation? {
        !enabled ? nil : (reduceMotion ? KiteMotion.fade : KiteMotion.page)
    }

    var micro: Animation? {
        !enabled ? nil : (reduceMotion ? nil : KiteMotion.micro)
    }

    var offsets: Bool {
        enabled && !reduceMotion
    }
}

private struct KiteMotionContextKey: EnvironmentKey {
    static let defaultValue = KiteMotionContext(enabled: false, reduceMotion: false)
}

extension EnvironmentValues {
    var kiteMotion: KiteMotionContext {
        get { self[KiteMotionContextKey.self] }
        set { self[KiteMotionContextKey.self] = newValue }
    }
}

struct PageTransitionModifier: ViewModifier {
    let progress: CGFloat
    let offsets: Bool

    func body(content: Content) -> some View {
        content
            .offset(x: offsets ? KiteMotion.pushOffset * progress : 0)
            .opacity(1 - progress)
            .allowsHitTesting(progress == 0)
            .disabled(progress != 0)
            .accessibilityHidden(progress != 0)
    }
}

extension AnyTransition {
    static func kitePage(offsets: Bool) -> AnyTransition {
        .modifier(
            active: PageTransitionModifier(progress: 1, offsets: offsets),
            identity: PageTransitionModifier(progress: 0, offsets: offsets)
        )
    }
}
