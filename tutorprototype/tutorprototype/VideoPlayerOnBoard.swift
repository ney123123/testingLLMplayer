import SwiftUI
import UIKit

// MARK: - Onboarding Overlay Views

struct OnboardingOverlayView: View {
    @Binding var isPresented: Bool
    @ObservedObject var manager: OnboardingPositionManager

    enum ArrowDirection { case up, down, left, right, upRight, upLeft, downRight, downLeft }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.opacity(0.7)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { isPresented = false }

                ForEach(manager.configsArray(), id: \.targetId) { cfg in
                    ArrowView(
                        text: cfg.text,
                        direction: cfg.arrowIconDirection,
                        arrowOnTop: cfg.arrowOnTop,
                        arrowOnRight: cfg.arrowOnRight,
                        fontSize: cfg.fontSize
                    )
                    .position(cfg.calculatedPosition)
                }
            }
            .onAppear {
                manager.updateContainerSize(proxy.size)
            }
        }
    }
}

struct ArrowView: View {
    var text: String
    var direction: OnboardingOverlayView.ArrowDirection = .down
    var arrowOnTop: Bool = false
    var arrowOnRight: Bool = false
    var fontSize: CGFloat = 18

    private var rotationAngle: Double {
        switch direction {
        case .up: 180
        case .down: 0
        case .left: 90
        case .right: -90
        case .upRight: 45
        case .upLeft: 135
        case .downRight: 225
        case .downLeft: 315
        }
    }

    var body: some View {
        Group {
            if arrowOnRight {
                HStack(spacing: 6) {
                    Text(text)
                        .foregroundColor(.white)
                        .font(.custom("Roboto-Light", size: fontSize))
                    Image(systemName: "arrow.down")
                        .font(.system(size: 28, weight: .regular))
                        .foregroundColor(.white)
                        .rotationEffect(.degrees(rotationAngle))
                }
            } else {
                VStack(spacing: 6) {
                    if arrowOnTop {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 28, weight: .regular))
                            .foregroundColor(.white)
                            .rotationEffect(.degrees(rotationAngle))
                        Text(text)
                            .foregroundColor(.white)
                            .font(.custom("Roboto-Light", size: fontSize))
                    } else {
                        Text(text)
                            .foregroundColor(.white)
                            .font(.custom("Roboto-Light", size: fontSize))
                        Image(systemName: "arrow.down")
                            .font(.system(size: 28, weight: .regular))
                            .foregroundColor(.white)
                            .rotationEffect(.degrees(rotationAngle))
                    }
                }
            }
        }
    }
}

// MARK: - Relative Positioning System (Data, PrefKeys, Utilities, Manager, Engine)

struct TargetElementPosition: Equatable {
    let id: String
    let frame: CGRect
    let isVisible: Bool

    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
}

struct ArrowConfig: Equatable {
    let targetId: String
    let text: String
    let preferredDirection: OnboardingOverlayView.ArrowDirection
    let calculatedPosition: CGPoint
    let placementDirection: OnboardingOverlayView.ArrowDirection
    let arrowIconDirection: OnboardingOverlayView.ArrowDirection
    let arrowOnTop: Bool
    let arrowOnRight: Bool
    let fontSize: CGFloat
    let textBounds: CGRect
    let arrowOffset: CGSize
}

struct TargetElementPreferenceKey: PreferenceKey {
    static var defaultValue: [String: TargetElementPosition] = [:]
    static func reduce(value: inout [String: TargetElementPosition], nextValue: () -> [String: TargetElementPosition]) {
        value.merge(nextValue()) { _, new in new }
    }
}

final class PositionCache {
    private var cache: [String: TargetElementPosition] = [:]
    private var lastUpdate: [String: Date] = [:]
    private let timeout: TimeInterval = 1.0

    func get(_ id: String) -> TargetElementPosition? {
        guard let t = lastUpdate[id], Date().timeIntervalSince(t) < timeout else { return nil }
        return cache[id]
    }

    func set(_ position: TargetElementPosition) {
        cache[position.id] = position
        lastUpdate[position.id] = Date()
    }

    func clear() { cache.removeAll()
        lastUpdate.removeAll()
    }
}

final class LayoutUpdateDebouncer {
    private var workItem: DispatchWorkItem?
    private let delay: TimeInterval = 0.08
    func debounce(_ op: @escaping () -> Void) {
        workItem?.cancel()
        let item = DispatchWorkItem(block: op)
        workItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

extension CGRect {
    func centerPoint() -> CGPoint { CGPoint(x: midX, y: midY) }
    func clampedPoint(_ p: CGPoint, padding: CGFloat = 8) -> CGPoint {
        let x = min(max(minX + padding, p.x), maxX - padding)
        let y = min(max(minY + padding, p.y), maxY - padding)
        return CGPoint(x: x, y: y)
    }
}

extension CGPoint {
    func offset(dx: CGFloat, dy: CGFloat) -> CGPoint { CGPoint(x: x + dx, y: y + dy) }
}

extension ContentSizeCategory {
    func scaleFactor() -> CGFloat {
        switch self {
        case .extraSmall: return 0.85
        case .small: return 0.9
        case .medium: return 0.95
        case .large: return 1.0
        case .extraLarge: return 1.05
        case .extraExtraLarge: return 1.1
        case .extraExtraExtraLarge: return 1.15
        case .accessibilityMedium: return 1.25
        case .accessibilityLarge: return 1.35
        case .accessibilityExtraLarge: return 1.5
        case .accessibilityExtraExtraLarge: return 1.65
        case .accessibilityExtraExtraExtraLarge: return 1.8
        @unknown default: return 1.0
        }
    }
}

final class OnboardingPositionManager: ObservableObject {
    @Published private(set) var targetPositions: [String: TargetElementPosition] = [:]
    @Published private(set) var arrowConfigurations: [String: ArrowConfig] = [:]

    private let engine = ArrowPositioningEngine()
    private let cache = PositionCache()
    private var containerBounds: CGRect = .zero

    func updateContainerSize(_ size: CGSize) {
        containerBounds = CGRect(origin: .zero, size: size)
        recalc()
    }

    func updateTargetPositions(_ dict: [String: TargetElementPosition]) {
        targetPositions.merge(dict) { _, new in new }
        for (_, pos) in dict {
            cache.set(pos)
        }
        recalc()
    }

    func configsArray() -> [ArrowConfig] { Array(arrowConfigurations.values) }

    private func recalc() {
        guard containerBounds.width > 0, containerBounds.height > 0 else { return }

        // Mapping of known targets to instructional text and preferred direction
        let mapping: [String: (
            String,
            OnboardingOverlayView.ArrowDirection,
            OnboardingOverlayView.ArrowDirection,
            Bool,
            Bool
        )] = [
            // id: (text, preferredPlacement, arrowIconDirection, arrowOnTop, arrowOnRight)
            // 1) timeline: text above the timeline, arrow points down below the text
            "timeline-area": ("drag up/down  \nto zoom timeline", .up, .down, false, false),
            // 2) ab loop: text above the AB button, arrow points down below the text
            "ab-loop-button": ("Select and repeat section of video", .up, .down, false, false),
            // 3) add tag: text to the left of button, arrow points right and appears above the text
            "add-tag-button": ("Add a tag \n for notes/shortcuts", .left, .right, true, false),
            // 4) settings: text below the settings button, arrow points up and sits to the right of text
            "settings-button": ("Adjust settings \nlike mirroring", .down, .up, false, true),
        ]

        var next: [String: ArrowConfig] = [:]
        for (id, pos) in targetPositions {
            guard let spec = mapping[id] else { continue }
            let cfg = engine.calculateOptimalPosition(
                target: pos,
                text: spec.0,
                preferredDirection: spec.1,
                containerBounds: containerBounds,
                forcedPlacement: spec.1,
                arrowOnTop: spec.3,
                arrowOnRight: spec.4,
                forcedArrowIconDirection: spec.2
            )
            next[id] = cfg
        }
        DispatchQueue.main.async { self.arrowConfigurations = next }
    }
}

final class ArrowPositioningEngine {
    func calculateOptimalPosition(
        target: TargetElementPosition,
        text: String,
        preferredDirection: OnboardingOverlayView.ArrowDirection,
        containerBounds: CGRect,
        sizeCategory: ContentSizeCategory = .large,
        forcedPlacement: OnboardingOverlayView.ArrowDirection? = nil,
        arrowOnTop: Bool = false,
        arrowOnRight: Bool = false,
        forcedArrowIconDirection: OnboardingOverlayView.ArrowDirection? = nil
    ) -> ArrowConfig {
        let baseFont: CGFloat = 13
        let fontSize = baseFont * sizeCategory.scaleFactor()
        let textBounds = self.calculateTextBounds(text: text, fontSize: fontSize)
        let placement = forcedPlacement ?? chooseBestDirection(
            target: target.frame,
            textBounds: textBounds,
            container: containerBounds,
            preferred: preferredDirection
        )
        let basePosition = position(
            for: placement,
            target: target.frame,
            textBounds: textBounds,
            container: containerBounds
        )
        let iconDirection = forcedArrowIconDirection ?? placement
        let manualOffset = manualOffsetFor(targetId: target.id)
        let adjustedPosition = CGPoint(x: basePosition.x + manualOffset.width, y: basePosition.y + manualOffset.height)
        return ArrowConfig(
            targetId: target.id,
            text: text,
            preferredDirection: preferredDirection,
            calculatedPosition: adjustedPosition,
            placementDirection: placement,
            arrowIconDirection: iconDirection,
            arrowOnTop: arrowOnTop,
            arrowOnRight: arrowOnRight,
            fontSize: fontSize,
            textBounds: textBounds,
            arrowOffset: manualOffset
        )
    }

    private func manualOffsetFor(targetId: String) -> CGSize {
        // Scale the settings-button offset by the system text size to avoid overlap across sizes
        let size = UIApplication.shared.preferredContentSizeCategory
        func scale() -> CGFloat {
            switch size {
            case .extraSmall: 0.65
            case .small: 0.69
            case .medium: 0.74
            case .large: 0.78
            case .extraLarge: 0.83
            case .extraExtraLarge: 0.88
            case .extraExtraExtraLarge: 0.93
            case .accessibilityMedium: 0.86
            case .accessibilityLarge: 0.89
            case .accessibilityExtraLarge: 0.92
            case .accessibilityExtraExtraLarge: 0.95
            case .accessibilityExtraExtraExtraLarge: 1.0
            default: 1.0
            }
        }
        let s = scale()
        switch targetId {
        case "ab-loop-button":
            return CGSize(width: 0, height: -58)
        case "timeline-area":
            return CGSize(width: 0, height: -60)
        case "add-tag-button":
            return CGSize(width: 50, height: -40)
        case "settings-button":
            // User-tuned base (-70, -20), scaled with text size to keep visual gap consistent
            return CGSize(width: -75 * s, height: -20 * s)
        default:
            return .zero
        }
    }

    func calculateTextBounds(text: String, fontSize: CGFloat) -> CGRect {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .regular),
        ]
        let rect = (text as NSString).boundingRect(
            with: CGSize(width: 240, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attributes,
            context: nil
        )
        let size = CGSize(width: ceil(rect.width), height: ceil(rect.height))
        return CGRect(origin: .zero, size: size)
    }

    private func chooseBestDirection(
        target: CGRect,
        textBounds: CGRect,
        container: CGRect,
        preferred: OnboardingOverlayView.ArrowDirection
    ) -> OnboardingOverlayView.ArrowDirection {
        // Available space around target
        let topSpace = target.minY - container.minY
        let bottomSpace = container.maxY - target.maxY
        let leftSpace = target.minX - container.minX
        let rightSpace = container.maxX - target.maxX

        func fitsUp() -> Bool { topSpace >= textBounds.height + 24 }
        func fitsDown() -> Bool { bottomSpace >= textBounds.height + 24 }
        func fitsLeft() -> Bool { leftSpace >= textBounds.width + 24 }
        func fitsRight() -> Bool { rightSpace >= textBounds.width + 24 }

        // Try preferred direction first
        let order: [OnboardingOverlayView.ArrowDirection] = [
            preferred,
            .up,
            .down,
            .left,
            .right,
            .upRight,
            .upLeft,
            .downRight,
            .downLeft,
        ]
        for dir in order {
            switch dir {
            case .up: if fitsUp() { return .up }
            case .down: if fitsDown() { return .down }
            case .left: if fitsLeft() { return .left }
            case .right: if fitsRight() { return .right }
            case .upRight: if fitsUp() || fitsRight() { return .upRight }
            case .upLeft: if fitsUp() || fitsLeft() { return .upLeft }
            case .downRight: if fitsDown() || fitsRight() { return .downRight }
            case .downLeft: if fitsDown() || fitsLeft() { return .downLeft }
            }
        }
        return .down
    }

    private func position(
        for direction: OnboardingOverlayView.ArrowDirection,
        target: CGRect,
        textBounds: CGRect,
        container: CGRect
    ) -> CGPoint {
        let padding: CGFloat = 14
        var p = switch direction {
        case .up:
            CGPoint(x: target.midX, y: target.minY - textBounds.height / 2 - padding)
        case .down:
            CGPoint(x: target.midX, y: target.maxY + textBounds.height / 2 + padding)
        case .left:
            CGPoint(x: target.minX - textBounds.width / 2 - padding, y: target.midY)
        case .right:
            CGPoint(x: target.maxX + textBounds.width / 2 + padding, y: target.midY)
        case .upRight:
            CGPoint(
                x: target.maxX + textBounds.width * 0.25 + padding,
                y: target.minY - textBounds.height * 0.25 - padding
            )
        case .upLeft:
            CGPoint(
                x: target.minX - textBounds.width * 0.25 - padding,
                y: target.minY - textBounds.height * 0.25 - padding
            )
        case .downRight:
            CGPoint(
                x: target.maxX + textBounds.width * 0.25 + padding,
                y: target.maxY + textBounds.height * 0.25 + padding
            )
        case .downLeft:
            CGPoint(
                x: target.minX - textBounds.width * 0.25 - padding,
                y: target.maxY + textBounds.height * 0.25 + padding
            )
        }
        // Clamp inside container
        return container.clampedPoint(p, padding: 8)
    }
}

struct PositionTrackingView<Content: View>: View {
    let id: String
    let content: Content
    init(id: String, @ViewBuilder content: () -> Content) {
        self.id = id
        self.content = content()
    }

    var body: some View {
        content
            .background(
                GeometryReader { geo in
                    Color.clear
                        .preference(
                            key: TargetElementPreferenceKey.self,
                            value: [id: TargetElementPosition(
                                id: id,
                                frame: geo.frame(in: .named("VideoPlayerRoot")),
                                isVisible: true
                            )]
                        )
                }
            )
    }
}
