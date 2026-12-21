// 面板的 AppKit 自绘视图。
// 数据由 AppDelegate 写入模块内可见属性；属性的 didSet 会触发重绘或同步任务动画层。

import AppKit
import Foundation
import QuartzCore

enum PanelInteractionTarget: Equatable {
    case collapse
    case quota
    case task(Int)
    case ball(TaskProgressKind)
}

struct TaskListScrollState {
    private(set) var offset: CGFloat = 0
    private(set) var target: CGFloat = 0
    private var startOffset: CGFloat = 0
    private var startTime: TimeInterval = 0
    var isAnimating: Bool { offset != target }

    mutating func stop(maximum: CGFloat) {
        offset = min(maximum, max(0, offset))
        target = offset
    }

    mutating func advance(to time: TimeInterval) {
        guard isAnimating else { return }
        let progress = min(1, max(0, (time - startTime) / 0.09))
        offset = progress == 1 ? target
            : startOffset + (target - startOffset) * CGFloat(1 - pow(1 - progress, 3))
    }

    mutating func scroll(by delta: CGFloat, maximum: CGFloat,
                         animated: Bool, at time: TimeInterval) {
        guard delta.isFinite else { return }
        advance(to: time)
        // Reverse from the displayed position, not the old wheel destination.
        if delta * (target - offset) < 0 { target = offset }
        target = min(maximum, max(0, target + delta))
        startOffset = offset
        startTime = time
        if !animated { offset = target }
    }
}

func shouldInterpolateTaskScroll(
    hasPreciseScrollingDeltas: Bool,
    phase: NSEvent.Phase,
    momentumPhase: NSEvent.Phase,
    canAnimateEffects: Bool
) -> Bool {
    !hasPreciseScrollingDeltas && phase.isEmpty && momentumPhase.isEmpty
        && canAnimateEffects
}

private final class TaskListClipView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

func taskProgressRowRect(index: Int, in bodyRect: NSRect) -> NSRect {
    NSRect(
        x: bodyRect.minX + 14,
        y: bodyRect.minY + 93 + CGFloat(index) * taskProgressRowHeight,
        width: bodyRect.width - 28,
        height: taskProgressRowHeight
    )
}

func taskProgressItemIndex(
    at point: NSPoint,
    taskCount: Int,
    in bodyRect: NSRect
) -> Int? {
    guard taskCount > 0 else { return nil }
    return (0..<taskCount).first {
        taskProgressRowRect(index: $0, in: bodyRect).contains(point)
    }
}

private func taskAttentionColor(for kind: TaskProgressKind) -> NSColor {
    switch kind {
    case .reading, .running:
        return NSColor(
            calibratedRed: 0.10,
            green: 0.78,
            blue: 1.0,
            alpha: 1
        )
    case .waitingForInput:
        return NSColor(
            calibratedRed: 1.0,
            green: 0.79,
            blue: 0.18,
            alpha: 1
        )
    case .completed:
        return NSColor(
            calibratedRed: 0.24,
            green: 0.86,
            blue: 0.58,
            alpha: 1
        )
    case .failed:
        return NSColor(
            calibratedRed: 1.0,
            green: 0.39,
            blue: 0.43,
            alpha: 1
        )
    case .idle:
        return NSColor.white.withAlphaComponent(0.54)
    }
}

struct TaskStatusTextEffectProfile: Equatable {
    let ambientScanDuration: CFTimeInterval?
    let ambientActiveFraction: Double
    let entranceScanCount: Float
    let entranceScanDuration: CFTimeInterval
    let usesGlitchEntrance: Bool
    let glowOpacity: Float
}

let taskStatusAmbientScanRepeatCount = Float.infinity
let taskWaitingRadarLineWidth: CGFloat = 1.5

func taskStatusTextEffectProfile(
    for kind: TaskProgressKind
) -> TaskStatusTextEffectProfile {
    switch kind {
    case .reading:
        return TaskStatusTextEffectProfile(
            ambientScanDuration: 3.6,
            ambientActiveFraction: 0.46,
            entranceScanCount: 0,
            entranceScanDuration: 0,
            usesGlitchEntrance: false,
            glowOpacity: 0.18
        )
    case .running:
        return TaskStatusTextEffectProfile(
            ambientScanDuration: 2.4,
            ambientActiveFraction: 0.66,
            entranceScanCount: 0,
            entranceScanDuration: 0,
            usesGlitchEntrance: false,
            glowOpacity: 0.34
        )
    case .waitingForInput:
        return TaskStatusTextEffectProfile(
            ambientScanDuration: 5.6,
            ambientActiveFraction: 0.18,
            entranceScanCount: 3,
            entranceScanDuration: 0.52,
            usesGlitchEntrance: false,
            glowOpacity: 0.62
        )
    case .completed:
        return TaskStatusTextEffectProfile(
            ambientScanDuration: 3.2,
            ambientActiveFraction: 0.52,
            entranceScanCount: 1,
            entranceScanDuration: 0.72,
            usesGlitchEntrance: false,
            glowOpacity: 0.42
        )
    case .failed:
        return TaskStatusTextEffectProfile(
            ambientScanDuration: 6.2,
            ambientActiveFraction: 0.16,
            entranceScanCount: 1,
            entranceScanDuration: 0.46,
            usesGlitchEntrance: true,
            glowOpacity: 0.68
        )
    case .idle:
        return TaskStatusTextEffectProfile(
            ambientScanDuration: nil,
            ambientActiveFraction: 0,
            entranceScanCount: 0,
            entranceScanDuration: 0,
            usesGlitchEntrance: false,
            glowOpacity: 0
        )
    }
}

struct TaskCompletionCelebrationProfile: Equatable {
    let ringCount: Int
    let particleCount: Int
    let totalDuration: CFTimeInterval
    let cycleDuration: CFTimeInterval
    let cycleCount: Int
    let waveStagger: CFTimeInterval
    let waveTravelsFromCompletedBall: Bool
    let repeats: Bool
    let clipsToBallBand: Bool
}

let taskCompletionCelebrationProfile = TaskCompletionCelebrationProfile(
    ringCount: 2,
    particleCount: 14,
    totalDuration: 10,
    cycleDuration: 2,
    cycleCount: 5,
    waveStagger: 0.065,
    waveTravelsFromCompletedBall: true,
    repeats: true,
    clipsToBallBand: false
)

let taskCompletionWaveOrder: [TaskProgressKind] = [
    .waitingForInput,
    .reading,
    .running,
    .failed,
]

let taskCompletionRingDiameters: [CGFloat] = [34, 40]
let taskCompletedBallScaleValues: [CGFloat] = [1, 1.20, 1]
let taskCompletedBallScaleKeyTimes: [NSNumber] = [0, 0.45, 1]
let taskCompletedBallScaleDuration: CFTimeInterval = 0.42
let taskCompletedBallAssetPixelSize = CGSize(width: 160, height: 160)
// Alpha 边界中心，坐标原点与当前翻转视图一致，位于素材左上角。
let taskCompletedBallVisibleCenterInPixels = CGPoint(x: 84.5, y: 89.5)
let taskCompletionParticleVectors: [CGPoint] = [
    CGPoint(x: 20, y: 0),
    CGPoint(x: 18, y: 6),
    CGPoint(x: 12, y: 11),
    CGPoint(x: 4, y: 14),
    CGPoint(x: -5, y: 14),
    CGPoint(x: -13, y: 11),
    CGPoint(x: -18, y: 6),
    CGPoint(x: -20, y: 0),
    CGPoint(x: -18, y: -6),
    CGPoint(x: -12, y: -11),
    CGPoint(x: -4, y: -14),
    CGPoint(x: 5, y: -14),
    CGPoint(x: 13, y: -11),
    CGPoint(x: 18, y: -6),
]

func taskCompletedBallVisualCenter(in imageFrame: CGRect) -> CGPoint {
    let imageScale = min(
        imageFrame.width / taskCompletedBallAssetPixelSize.width,
        imageFrame.height / taskCompletedBallAssetPixelSize.height
    )
    return CGPoint(
        x: imageFrame.midX
            + (taskCompletedBallVisibleCenterInPixels.x
                - taskCompletedBallAssetPixelSize.width / 2) * imageScale,
        y: imageFrame.midY
            + (taskCompletedBallVisibleCenterInPixels.y
                - taskCompletedBallAssetPixelSize.height / 2) * imageScale
    )
}

func taskCompletedBallVisualCenterUnitPoint(
    isGeometryFlipped: Bool
) -> CGPoint {
    let normalizedX = taskCompletedBallVisibleCenterInPixels.x
        / taskCompletedBallAssetPixelSize.width
    let normalizedYFromTop = taskCompletedBallVisibleCenterInPixels.y
        / taskCompletedBallAssetPixelSize.height
    return CGPoint(
        x: normalizedX,
        y: isGeometryFlipped ? normalizedYFromTop : 1 - normalizedYFromTop
    )
}

func taskCompletedBallPinnedTransform(
    visualCenterOffset: CGPoint,
    scale: CGFloat
) -> CATransform3D {
    var transform = CATransform3DMakeScale(scale, scale, 1)
    transform.m41 = (1 - scale) * visualCenterOffset.x
    transform.m42 = (1 - scale) * visualCenterOffset.y
    return transform
}

func taskCompletedBallScaledFrame(
    _ imageFrame: CGRect,
    scale: CGFloat
) -> CGRect {
    let visualCenter = taskCompletedBallVisualCenter(in: imageFrame)
    return CGRect(
        x: visualCenter.x + (imageFrame.minX - visualCenter.x) * scale,
        y: visualCenter.y + (imageFrame.minY - visualCenter.y) * scale,
        width: imageFrame.width * scale,
        height: imageFrame.height * scale
    )
}

final class TaskAttentionRowView: NSView {
    private let statusTextLayer = CATextLayer()
    private let ambientScanLayer = CAGradientLayer()
    private let eventScanLayer = CAGradientLayer()
    private let ambientScanMaskLayer = CATextLayer()
    private let eventScanMaskLayer = CATextLayer()
    private let cyanGlitchLayer = CATextLayer()
    private let magentaGlitchLayer = CATextLayer()
    private var displayedKind: TaskProgressKind?
    private var displayedText: String?
    private var previewContentsScale: CGFloat?
    private(set) var animationsEnabled = false

    private static let statusFont = NSFont.systemFont(ofSize: 9.2, weight: .semibold)

    private var textContentsScale: CGFloat {
        window?.backingScaleFactor ?? previewContentsScale
            ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayers()
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        let statusFrame = CGRect(
            x: max(0, bounds.width - 66),
            y: 7,
            width: min(66, bounds.width),
            height: 15
        )
        let scale = textContentsScale

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for textLayer in [
            cyanGlitchLayer,
            magentaGlitchLayer,
            statusTextLayer,
            ambientScanLayer,
            eventScanLayer,
        ] {
            textLayer.frame = statusFrame
            textLayer.contentsScale = scale
        }
        ambientScanMaskLayer.frame = ambientScanLayer.bounds
        eventScanMaskLayer.frame = eventScanLayer.bounds
        ambientScanMaskLayer.contentsScale = scale
        eventScanMaskLayer.contentsScale = scale
        CATransaction.commit()
    }

    func update(
        kind: TaskProgressKind,
        text: String,
        animationsEnabled: Bool
    ) {
        guard displayedKind != kind
                || displayedText != text
                || self.animationsEnabled != animationsEnabled
        else {
            return
        }
        displayedKind = kind
        displayedText = text
        self.animationsEnabled = animationsEnabled

        let color = taskAttentionColor(for: kind)
        let profile = taskStatusTextEffectProfile(for: kind)
        updateText(text, color: color)
        updateScanColors(for: kind, color: color)
        stopAnimations()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        statusTextLayer.shadowColor = color.cgColor
        statusTextLayer.shadowOpacity = profile.glowOpacity
        statusTextLayer.shadowRadius = kind == .waitingForInput || kind == .failed
            ? 3.6 : 2.4
        statusTextLayer.shadowOffset = .zero
        Self.parkScan(ambientScanLayer)
        Self.parkScan(eventScanLayer)
        CATransaction.commit()

        guard animationsEnabled,
              let duration = profile.ambientScanDuration
        else { return }

        ambientScanLayer.add(Self.scanAnimation(
            duration: duration,
            activeFraction: profile.ambientActiveFraction,
            repeatCount: taskStatusAmbientScanRepeatCount
        ), forKey: "ambientScan")

        if kind == .waitingForInput || kind == .failed {
            statusTextLayer.add(Self.glowAnimation(
                baseOpacity: profile.glowOpacity,
                duration: duration
            ), forKey: "ambientGlow")
        }
    }

    func playEntrance(for kind: TaskProgressKind) {
        guard animationsEnabled,
              kind == .waitingForInput || kind == .completed || kind == .failed
        else { return }

        let profile = taskStatusTextEffectProfile(for: kind)
        eventScanLayer.add(Self.scanAnimation(
            duration: profile.entranceScanDuration,
            activeFraction: 1,
            repeatCount: profile.entranceScanCount
        ), forKey: "entranceScan")
        statusTextLayer.add(Self.entranceGlowAnimation(
            baseOpacity: profile.glowOpacity,
            duration: profile.entranceScanDuration
                * Double(profile.entranceScanCount)
        ), forKey: "entranceGlow")

        if profile.usesGlitchEntrance {
            playGlitchEntrance()
        }
    }

    func stopAnimations() {
        statusTextLayer.removeAllAnimations()
        ambientScanLayer.removeAllAnimations()
        eventScanLayer.removeAllAnimations()
        cyanGlitchLayer.removeAllAnimations()
        magentaGlitchLayer.removeAllAnimations()
        cyanGlitchLayer.opacity = 0
        magentaGlitchLayer.opacity = 0
    }

    func preparePreviewFrame(contentsScale: CGFloat? = nil) {
        previewContentsScale = contentsScale
        needsLayout = true
        layoutSubtreeIfNeeded()
        guard displayedKind != .idle,
              displayedKind != .reading
        else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        eventScanLayer.startPoint = CGPoint(x: 0.18, y: 0.5)
        eventScanLayer.endPoint = CGPoint(x: 0.72, y: 0.5)
        CATransaction.commit()
    }

    private func configureLayers() {
        wantsLayer = true
        layer?.masksToBounds = false
        configureTextLayer(cyanGlitchLayer)
        configureTextLayer(magentaGlitchLayer)
        configureTextLayer(statusTextLayer)
        configureTextLayer(ambientScanMaskLayer)
        configureTextLayer(eventScanMaskLayer)
        configureScanLayer(ambientScanLayer, mask: ambientScanMaskLayer)
        configureScanLayer(eventScanLayer, mask: eventScanMaskLayer)

        layer?.addSublayer(cyanGlitchLayer)
        layer?.addSublayer(magentaGlitchLayer)
        layer?.addSublayer(statusTextLayer)
        layer?.addSublayer(ambientScanLayer)
        layer?.addSublayer(eventScanLayer)
    }

    private func configureTextLayer(_ textLayer: CATextLayer) {
        textLayer.alignmentMode = .right
        textLayer.truncationMode = .end
        textLayer.isWrapped = false
        textLayer.contentsScale = textContentsScale
        textLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "string": NSNull(),
            "opacity": NSNull(),
        ]
    }

    private func configureScanLayer(
        _ scanLayer: CAGradientLayer,
        mask: CATextLayer
    ) {
        scanLayer.locations = [0, 0.36, 0.5, 0.64, 1]
        scanLayer.mask = mask
        scanLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "startPoint": NSNull(),
            "endPoint": NSNull(),
        ]
        Self.parkScan(scanLayer)
    }

    private func updateText(_ text: String, color: NSColor) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right
        paragraph.lineBreakMode = .byTruncatingTail
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: Self.statusFont,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
        let maskAttributes: [NSAttributedString.Key: Any] = [
            .font: Self.statusFont,
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph,
        ]
        statusTextLayer.string = NSAttributedString(
            string: text,
            attributes: baseAttributes
        )
        ambientScanMaskLayer.string = NSAttributedString(
            string: text,
            attributes: maskAttributes
        )
        eventScanMaskLayer.string = NSAttributedString(
            string: text,
            attributes: maskAttributes
        )

        var cyanAttributes = baseAttributes
        cyanAttributes[.foregroundColor] = NSColor(
            calibratedRed: 0.1,
            green: 0.9,
            blue: 1,
            alpha: 0.9
        )
        var magentaAttributes = baseAttributes
        magentaAttributes[.foregroundColor] = NSColor(
            calibratedRed: 1,
            green: 0.14,
            blue: 0.72,
            alpha: 0.9
        )
        cyanGlitchLayer.string = NSAttributedString(
            string: text,
            attributes: cyanAttributes
        )
        magentaGlitchLayer.string = NSAttributedString(
            string: text,
            attributes: magentaAttributes
        )
    }

    private func updateScanColors(for kind: TaskProgressKind, color: NSColor) {
        let secondary = kind == .failed
            ? NSColor(calibratedRed: 1, green: 0.14, blue: 0.72, alpha: 1)
            : color
        let colors = [
            color.withAlphaComponent(0).cgColor,
            secondary.withAlphaComponent(0.34).cgColor,
            NSColor.white.withAlphaComponent(0.98).cgColor,
            color.withAlphaComponent(0.58).cgColor,
            color.withAlphaComponent(0).cgColor,
        ]
        ambientScanLayer.colors = colors
        eventScanLayer.colors = colors
    }

    private func playGlitchEntrance() {
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [0, 0.82, 0, 0.58, 0]
        opacity.keyTimes = [0, 0.16, 0.34, 0.54, 1]

        let cyanShift = CAKeyframeAnimation(keyPath: "transform.translation.x")
        cyanShift.values = [0, -1.4, 0.8, -0.5, 0]
        cyanShift.keyTimes = opacity.keyTimes
        let magentaShift = CAKeyframeAnimation(keyPath: "transform.translation.x")
        magentaShift.values = [0, 1.3, -0.9, 0.6, 0]
        magentaShift.keyTimes = opacity.keyTimes

        for (textLayer, shift) in [
            (cyanGlitchLayer, cyanShift),
            (magentaGlitchLayer, magentaShift),
        ] {
            let group = CAAnimationGroup()
            group.animations = [opacity, shift]
            group.duration = 0.42
            group.timingFunction = CAMediaTimingFunction(name: .linear)
            textLayer.add(group, forKey: "glitch")
        }

        let baseShift = CAKeyframeAnimation(keyPath: "transform.translation.x")
        baseShift.values = [0, -0.7, 0.8, 0]
        baseShift.keyTimes = [0, 0.26, 0.58, 1]
        baseShift.duration = 0.36
        baseShift.timingFunction = CAMediaTimingFunction(name: .linear)
        statusTextLayer.add(baseShift, forKey: "glitch")
    }

    private static func parkScan(_ scanLayer: CAGradientLayer) {
        scanLayer.startPoint = CGPoint(x: 1.12, y: 0.5)
        scanLayer.endPoint = CGPoint(x: 1.48, y: 0.5)
    }

    private static func scanAnimation(
        duration: CFTimeInterval,
        activeFraction: Double,
        repeatCount: Float
    ) -> CAAnimationGroup {
        let normalizedActiveFraction = min(1, max(0.01, activeFraction))
        let keyTimes: [NSNumber]
        let startValues: [NSValue]
        let endValues: [NSValue]
        if normalizedActiveFraction == 1 {
            keyTimes = [0, 1]
            startValues = [
                NSValue(point: NSPoint(x: -0.48, y: 0.5)),
                NSValue(point: NSPoint(x: 1.12, y: 0.5)),
            ]
            endValues = [
                NSValue(point: NSPoint(x: -0.12, y: 0.5)),
                NSValue(point: NSPoint(x: 1.48, y: 0.5)),
            ]
        } else {
            keyTimes = [0, NSNumber(value: normalizedActiveFraction), 1]
            startValues = [
                NSValue(point: NSPoint(x: -0.48, y: 0.5)),
                NSValue(point: NSPoint(x: 1.12, y: 0.5)),
                NSValue(point: NSPoint(x: 1.12, y: 0.5)),
            ]
            endValues = [
                NSValue(point: NSPoint(x: -0.12, y: 0.5)),
                NSValue(point: NSPoint(x: 1.48, y: 0.5)),
                NSValue(point: NSPoint(x: 1.48, y: 0.5)),
            ]
        }

        let startPoint = CAKeyframeAnimation(keyPath: "startPoint")
        startPoint.values = startValues
        startPoint.keyTimes = keyTimes

        let endPoint = CAKeyframeAnimation(keyPath: "endPoint")
        endPoint.values = endValues
        endPoint.keyTimes = keyTimes

        let group = CAAnimationGroup()
        group.animations = [startPoint, endPoint]
        group.duration = duration
        group.repeatCount = repeatCount
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        return group
    }

    private static func glowAnimation(
        baseOpacity: Float,
        duration: CFTimeInterval
    ) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "shadowOpacity")
        animation.values = [baseOpacity, min(1, baseOpacity + 0.22), baseOpacity, baseOpacity]
        animation.keyTimes = [0, 0.08, 0.18, 1]
        animation.duration = duration
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        return animation
    }

    private static func entranceGlowAnimation(
        baseOpacity: Float,
        duration: CFTimeInterval
    ) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "shadowOpacity")
        animation.values = [baseOpacity, 1, baseOpacity]
        animation.keyTimes = [0, 0.46, 1]
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        return animation
    }
}

private final class CollapsedTaskAttentionView: NSView {
    private var displayedKind: TaskProgressKind?
    private var animationsEnabled = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.masksToBounds = false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func update(kind: TaskProgressKind, animationsEnabled: Bool) {
        guard displayedKind != kind || self.animationsEnabled != animationsEnabled else {
            return
        }
        displayedKind = kind
        self.animationsEnabled = animationsEnabled
        layer?.removeAllAnimations()

        guard kind != .idle else {
            isHidden = true
            return
        }
        isHidden = false
        let color = taskAttentionColor(for: kind)
        layer?.borderColor = color.withAlphaComponent(0.82).cgColor
        layer?.borderWidth = kind == .running || kind == .reading ? 0.75 : 1.25
        layer?.cornerRadius = 15
        layer?.opacity = 1

        guard animationsEnabled,
              kind == .waitingForInput || kind == .failed
        else { return }

        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = [0.42, 1, 0.42, 0.42]
        animation.keyTimes = [0, 0.08, 0.18, 1]
        animation.duration = kind == .failed ? 5 : 8
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer?.add(animation, forKey: "ambient")
    }

    func stopAnimations() {
        layer?.removeAllAnimations()
    }
}

private final class TaskBallImageView: NSImageView {
    var onPress: (() -> Bool)?
    var motionLayer: CALayer? { superview?.layer }
    private let radarSweepLayer = CAGradientLayer()
    private let radarRingMaskLayer = CAShapeLayer()
    private let energy = TaskBallEnergyLayers()
    private var visibleUnitRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var radarVisible = false
    private var radarAnimated = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureRadarLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureRadarLayer()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?() ?? false
    }

    override func layout() {
        super.layout()
        let center = convertToLayer(visualCenterInView)
        energy.layout(center: center)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.shadowPath = CGPath(ellipseIn: convertToLayer(visualBoundsInView), transform: nil)
        radarSweepLayer.bounds = CGRect(x: 0, y: 0, width: 34, height: 34)
        radarSweepLayer.position = center
        radarRingMaskLayer.bounds = radarSweepLayer.bounds
        radarRingMaskLayer.position = CGPoint(x: 17, y: 17)
        radarRingMaskLayer.path = CGPath(
            ellipseIn: radarSweepLayer.bounds.insetBy(dx: 1.5, dy: 1.5),
            transform: nil
        )
        CATransaction.commit()
    }

    func measureVisualCenter() {
        guard let image, let rect = taskBallVisibleUnitRect(in: image) else {
            fputs("无法测量状态球 Alpha 边界\n", stderr)
            return
        }
        visibleUnitRect = rect
        needsLayout = true
    }

    func updateEnergy(kind: TaskProgressKind, count: Int, emphasized: Bool, animated: Bool) {
        energy.update(kind: kind, count: count, emphasized: emphasized, animated: animated)
    }

    func prepareEnergyPreviewFrame() {
        energy.preparePreviewFrame()
    }

    var energyAnimationCount: Int { energy.animationCount }
    var energyPresentationRotation: CGFloat? { energy.presentationRotation }
    var energyParticlePositions: [CGPoint] { energy.particlePositions }

    func updateRadar(
        color: NSColor,
        visible: Bool,
        animated: Bool
    ) {
        guard radarVisible != visible || radarAnimated != animated else { return }
        radarVisible = visible
        radarAnimated = animated
        radarSweepLayer.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        radarSweepLayer.colors = [
            color.withAlphaComponent(0.04).cgColor,
            color.withAlphaComponent(0.16).cgColor,
            NSColor.white.withAlphaComponent(0.92).cgColor,
            color.withAlphaComponent(0.08).cgColor,
        ]
        radarSweepLayer.locations = [0, 0.54, 0.82, 1]
        radarSweepLayer.opacity = visible ? 0.78 : 0
        CATransaction.commit()

        guard visible, animated else { return }
        let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
        rotation.fromValue = 0
        rotation.toValue = Double.pi * 2
        rotation.duration = 3.4
        rotation.repeatCount = .infinity
        rotation.timingFunction = CAMediaTimingFunction(name: .linear)
        radarSweepLayer.add(rotation, forKey: "radarRotation")
    }

    func playRadarPing() {
        let ping = CAKeyframeAnimation(keyPath: "opacity")
        ping.values = [0.34, 1, 0.46, 1, 0.52, 1, 0.78]
        ping.keyTimes = [0, 0.12, 0.25, 0.38, 0.52, 0.68, 1]
        ping.duration = 1.45
        ping.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        radarSweepLayer.add(ping, forKey: "radarPing")
    }

    func stopAnimations() {
        layer?.removeAllAnimations()
        motionLayer?.removeAllAnimations()
        radarSweepLayer.removeAllAnimations()
        radarAnimated = false
        energy.stopAnimations()
    }

    func visualCenter(
        convertedTo targetView: NSView
    ) -> CGPoint? {
        guard superview != nil else { return nil }
        return convert(visualCenterInView, to: targetView)
    }

    func presentationCenter(in root: CALayer) -> CGPoint? {
        guard let presentation = layer?.presentation() else { return nil }
        return presentation.convert(convertToLayer(visualCenterInView), to: root)
    }

    func completedBallPinnedTransforms(
        scales: [CGFloat]
    ) -> [CATransform3D]? {
        guard let host = superview, let layer = motionLayer else { return nil }
        let bounds = layer.bounds
        let visualCenter = host.convertToLayer(convert(visualCenterInView, to: host))
        let layerAnchor = CGPoint(
            x: bounds.minX + bounds.width * layer.anchorPoint.x,
            y: bounds.minY + bounds.height * layer.anchorPoint.y
        )
        let visualCenterOffset = CGPoint(
            x: visualCenter.x - layerAnchor.x,
            y: visualCenter.y - layerAnchor.y
        )
        return scales.map {
            taskCompletedBallPinnedTransform(
                visualCenterOffset: visualCenterOffset,
                scale: $0
            )
        }
    }

    private var visualCenterInView: CGPoint {
        CGPoint(x: visualBoundsInView.midX, y: visualBoundsInView.midY)
    }

    private var visualBoundsInView: CGRect {
        let imageSize = image?.size ?? bounds.size
        let scale = min(bounds.width / max(1, imageSize.width),
                        bounds.height / max(1, imageSize.height))
        let unitY = isFlipped ? visibleUnitRect.minY : 1 - visibleUnitRect.maxY
        return CGRect(
            x: bounds.midX + (visibleUnitRect.minX - 0.5) * imageSize.width * scale,
            y: bounds.midY + (unitY - 0.5) * imageSize.height * scale,
            width: visibleUnitRect.width * imageSize.width * scale,
            height: visibleUnitRect.height * imageSize.height * scale
        )
    }

    private func configureRadarLayer() {
        wantsLayer = true
        layer?.masksToBounds = false
        radarSweepLayer.type = .conic
        radarSweepLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        radarSweepLayer.endPoint = CGPoint(x: 0.5, y: 0)
        radarSweepLayer.opacity = 0
        radarSweepLayer.mask = radarRingMaskLayer
        radarRingMaskLayer.fillColor = NSColor.clear.cgColor
        radarRingMaskLayer.strokeColor = NSColor.white.cgColor
        radarRingMaskLayer.lineWidth = taskWaitingRadarLineWidth
        radarRingMaskLayer.lineCap = .round
        radarRingMaskLayer.lineDashPattern = [2.2, 2.8]
        radarSweepLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "opacity": NSNull(),
            "colors": NSNull(),
        ]
        layer?.addSublayer(radarSweepLayer)
        layer?.addSublayer(energy.root)
    }
}

private final class TaskCompletionCelebrationView: NSView {
    private let innerRingLayer = CAShapeLayer()
    private let outerRingLayer = CAShapeLayer()
    private var particleLayers: [CALayer] = []
    private var celebrationCenter = CGPoint.zero
    private var reducedMotionHaloVisible = false
    private var cycleDuration = taskCompletionCelebrationProfile.cycleDuration
    private var cycleCount = taskCompletionCelebrationProfile.cycleCount
    private var clickDetailLayers: [CAShapeLayer] = []

    var animationCount: Int {
        ([innerRingLayer, outerRingLayer] + particleLayers + clickDetailLayers).reduce(0) {
            $0 + ($1.animationKeys()?.count ?? 0)
        }
    }

    var visibleOpacity: Float {
        ([innerRingLayer, outerRingLayer] + particleLayers + clickDetailLayers).map {
            $0.presentation()?.opacity ?? $0.opacity
        }.max() ?? 0
    }

    var finiteClickAnimations: Bool {
        let animations = ([innerRingLayer, outerRingLayer] + particleLayers + clickDetailLayers).flatMap { target in
            (target.animationKeys() ?? []).compactMap { target.animation(forKey: $0) }
        }
        return animations.count == 13 && animations.allSatisfy {
            guard $0.duration == 1.1, $0.repeatCount == 0, !$0.autoreverses,
                  $0.isRemovedOnCompletion, let group = $0 as? CAAnimationGroup,
                  let fade = group.animations?.compactMap({ $0 as? CAKeyframeAnimation })
                    .first(where: { $0.keyPath == "opacity" }),
                  let values = fade.values as? [NSNumber] else { return false }
            return values.first?.doubleValue == 0 && values.last?.doubleValue == 0
                && values.allSatisfy { (0...1).contains($0.doubleValue) }
        }
    }

    func presentationCenters(in root: CALayer) -> (rings: [CGPoint], origins: [CGPoint], circleDeltas: [CGFloat])? {
        guard let presentation = layer?.presentation() else { return nil }
        let rings = ([innerRingLayer, outerRingLayer] + clickDetailLayers).compactMap { ring -> CGPoint? in
            guard let actual = ring.presentation() else { return nil }
            return actual.convert(CGPoint(x: actual.bounds.midX, y: actual.bounds.midY), to: root)
        }
        let origins = particleLayers.compactMap { particle -> CGPoint? in
            guard let group = particle.animation(forKey: "celebration") as? CAAnimationGroup,
                  let position = group.animations?.compactMap({ $0 as? CAKeyframeAnimation })
                    .first(where: { $0.keyPath == "position" }),
                  let origin = (position.values?.first as? NSValue)?.pointValue else { return nil }
            return presentation.convert(origin, to: root)
        }
        let circleDeltas = [innerRingLayer, outerRingLayer].compactMap { ring -> CGFloat? in
            guard let actual = ring.presentation() else { return nil }
            let bounds = actual.bounds
            let left = actual.convert(CGPoint(x: bounds.minX, y: bounds.midY), to: root)
            let right = actual.convert(CGPoint(x: bounds.maxX, y: bounds.midY), to: root)
            let top = actual.convert(CGPoint(x: bounds.midX, y: bounds.minY), to: root)
            let bottom = actual.convert(CGPoint(x: bounds.midX, y: bounds.maxY), to: root)
            return abs(hypot(right.x - left.x, right.y - left.y) - hypot(bottom.x - top.x, bottom.y - top.y))
        }
        return (rings, origins, circleDeltas)
    }

    func setTint(_ color: NSColor) {
        // Only click hosts opt in; the independent ten-second celebration stays unchanged.
        if clickDetailLayers.isEmpty {
            for _ in 0..<3 {
                let detail = CAShapeLayer()
                configureRingLayer(detail, color: color, lineWidth: 1)
                detail.lineCap = .round
                detail.shadowRadius = 1.2
                layer?.addSublayer(detail)
                clickDetailLayers.append(detail)
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for ring in [innerRingLayer, outerRingLayer] + clickDetailLayers {
            ring.strokeColor = color.cgColor
            ring.shadowColor = color.cgColor
        }
        for (index, particle) in particleLayers.enumerated() {
            particle.backgroundColor = color.cgColor
            particle.shadowColor = color.cgColor
            particle.bounds.size = CGSize(width: 3.8, height: 1.3)
            particle.cornerRadius = 0.65
            particle.shadowRadius = 1
            particle.transform = CATransform3DMakeRotation(CGFloat(index) * .pi / 4, 0, 0, 1)
        }
        innerRingLayer.lineWidth = 0.9
        outerRingLayer.lineWidth = 0.7
        innerRingLayer.shadowRadius = 1.2
        outerRingLayer.shadowRadius = 1.2
        CATransaction.commit()
    }

    private static let particleColors: [NSColor] = [
        NSColor(calibratedRed: 0.22, green: 1, blue: 0.70, alpha: 1),
        NSColor(calibratedRed: 0.13, green: 0.86, blue: 1, alpha: 1),
        NSColor(calibratedRed: 1, green: 0.76, blue: 0.16, alpha: 1),
        NSColor(calibratedRed: 1, green: 0.25, blue: 0.68, alpha: 1),
        NSColor.white,
    ]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayers()
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func updateCenter(_ center: CGPoint) {
        celebrationCenter = center
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        configureRingGeometry(
            innerRingLayer,
            diameter: taskCompletionRingDiameters[0]
        )
        configureRingGeometry(
            outerRingLayer,
            diameter: taskCompletionRingDiameters[1]
        )
        for (index, detail) in clickDetailLayers.enumerated() {
            configureRingGeometry(detail, diameter: 46)
            let path = CGMutablePath()
            let center = CGPoint(x: 23, y: 23)
            if index == 0 {
                for tick in 0..<12 {
                    let angle = CGFloat(tick) * .pi / 6
                    let inner: CGFloat = tick.isMultiple(of: 3) ? 20 : 21
                    path.move(to: CGPoint(x: center.x + cos(angle) * inner,
                                          y: center.y + sin(angle) * inner))
                    path.addLine(to: CGPoint(x: center.x + cos(angle) * 22,
                                             y: center.y + sin(angle) * 22))
                }
            } else {
                let radius: CGFloat = index == 1 ? 18.5 : 16.5
                for segment in 0..<4 {
                    let angle = CGFloat(segment) * .pi / 2 + (index == 1 ? 0 : .pi / 4)
                    path.move(to: CGPoint(x: center.x + cos(angle) * radius,
                                          y: center.y + sin(angle) * radius))
                    path.addArc(center: center, radius: radius, startAngle: angle,
                                endAngle: angle + .pi * 0.28, clockwise: false)
                }
            }
            detail.path = path
        }
        for (index, particleLayer) in particleLayers.enumerated() {
            let vector = taskCompletionParticleVectors[index]
            particleLayer.position = CGPoint(
                x: center.x + vector.x,
                y: center.y + vector.y
            )
        }
        CATransaction.commit()
    }

    func play(startTime: CFTimeInterval, singleCycle: Bool = false) {
        guard celebrationCenter != .zero else { return }
        stopAnimations()
        cycleDuration = singleCycle ? 1.1 : taskCompletionCelebrationProfile.cycleDuration
        cycleCount = singleCycle ? 1 : taskCompletionCelebrationProfile.cycleCount

        if singleCycle {
            animateClick(startTime: startTime)
            return
        }

        animateRing(
            innerRingLayer,
            delay: 0.06,
            activeDuration: 0.74,
            startScale: 0.62,
            endScale: 1.52,
            peakOpacity: 0.92,
            startTime: startTime
        )
        animateRing(
            outerRingLayer,
            delay: 0.14,
            activeDuration: 0.86,
            startScale: 0.66,
            endScale: 1.30,
            peakOpacity: 0.56,
            startTime: startTime
        )

        for (index, particleLayer) in particleLayers.enumerated() {
            animateParticle(
                particleLayer,
                vector: taskCompletionParticleVectors[index],
                index: index,
                startTime: startTime
            )
        }
    }

    func setReducedMotionHaloVisible(_ visible: Bool) {
        guard reducedMotionHaloVisible != visible else { return }
        stopAnimations()
        reducedMotionHaloVisible = visible
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        innerRingLayer.opacity = visible ? 0.44 : 0
        innerRingLayer.transform = CATransform3DMakeScale(1.08, 1.08, 1)
        outerRingLayer.opacity = visible ? 0.22 : 0
        outerRingLayer.transform = CATransform3DMakeScale(1.22, 1.22, 1)
        CATransaction.commit()
    }

    func preparePreviewFrame(visible: Bool, clickTime: Double = 0.38) {
        stopAnimations()
        guard visible else { return }

        if !clickDetailLayers.isEmpty {
            animateClick(startTime: 0, previewTime: clickTime)
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        innerRingLayer.opacity = 0.76
        innerRingLayer.transform = CATransform3DMakeScale(1.32, 1.32, 1)
        outerRingLayer.opacity = 0.42
        outerRingLayer.transform = CATransform3DMakeScale(1.30, 1.30, 1)
        for (index, particleLayer) in particleLayers.enumerated() {
            let vector = taskCompletionParticleVectors[index]
            particleLayer.position = CGPoint(
                x: celebrationCenter.x + vector.x * 0.68,
                y: celebrationCenter.y + vector.y * 0.68
            )
            particleLayer.opacity = index.isMultiple(of: 4) ? 0.58 : 0.92
            particleLayer.transform = CATransform3DIdentity
        }
        CATransaction.commit()
    }

    func stopAnimations() {
        reducedMotionHaloVisible = false
        innerRingLayer.removeAllAnimations()
        outerRingLayer.removeAllAnimations()
        clickDetailLayers.forEach { $0.removeAllAnimations() }
        particleLayers.forEach { $0.removeAllAnimations() }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        innerRingLayer.opacity = 0
        outerRingLayer.opacity = 0
        innerRingLayer.transform = CATransform3DIdentity
        outerRingLayer.transform = CATransform3DIdentity
        for detail in clickDetailLayers {
            detail.opacity = 0
            detail.transform = CATransform3DIdentity
        }
        for (index, particleLayer) in particleLayers.enumerated() {
            let vector = taskCompletionParticleVectors[index]
            particleLayer.opacity = 0
            particleLayer.position = CGPoint(
                x: celebrationCenter.x + vector.x,
                y: celebrationCenter.y + vector.y
            )
            particleLayer.transform = CATransform3DIdentity
        }
        CATransaction.commit()
    }

    private func animateClick(startTime: CFTimeInterval, previewTime: Double? = nil) {
        // Preview samples the same linear keyframes as Core Animation, not a separate illustration.
        func sample(_ values: [CGFloat], _ times: [Double]) -> CGFloat {
            let time = min(1, max(0, (previewTime ?? 0) / 1.1))
            guard let end = times.indices.dropFirst().first(where: { time <= times[$0] }) else {
                return values.last!
            }
            let progress = CGFloat((time - times[end - 1]) / (times[end] - times[end - 1]))
            return values[end - 1] + (values[end] - values[end - 1]) * progress
        }
        func keyframe(_ key: String, _ values: [CGFloat], _ times: [Double]) -> CAKeyframeAnimation {
            let animation = CAKeyframeAnimation(keyPath: key)
            animation.values = values.map { NSNumber(value: Double($0)) }
            animation.keyTimes = times.map { NSNumber(value: $0) }
            animation.duration = 1.1
            animation.calculationMode = .linear
            return animation
        }
        func apply(_ target: CALayer, _ frames: [CAKeyframeAnimation]) {
            if previewTime != nil {
                for frame in frames {
                    let values = frame.values!.map { CGFloat(truncating: $0 as! NSNumber) }
                    target.setValue(sample(values, frame.keyTimes!.map(\.doubleValue)), forKeyPath: frame.keyPath!)
                }
            } else {
                let group = CAAnimationGroup()
                group.animations = frames
                group.beginTime = startTime
                group.duration = 1.1
                target.add(group, forKey: "clickPulse")
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, ring) in [innerRingLayer, outerRingLayer].enumerated() {
            let release = index == 0 ? 0.15 : 0.31
            let peak = release + 0.09
            apply(ring, [
                keyframe("transform.scale", [0.96, 0.84, 1.02, index == 0 ? 1.43 : 1.23, index == 0 ? 1.43 : 1.23],
                         [0, release, peak, 0.84, 1]),
                keyframe("opacity", [0, 0.2, index == 0 ? 0.78 : 0.56, 0.28, 0, 0],
                         [0, release, peak, 0.62, 0.88, 1]),
            ])
        }
        for (index, detail) in clickDetailLayers.enumerated() {
            let direction: CGFloat = index == 2 ? -1 : 1
            apply(detail, [
                keyframe("transform.rotation.z", [0, direction * 0.12, direction * 0.78, direction * 1.12],
                         [0, 0.15, 0.6, 1]),
                keyframe("transform.scale", [1.04, 0.88, 1, 1], [0, 0.15, 0.32, 1]),
                keyframe("opacity", [0, 0.9, 0.82, 0.36, 0, 0], [0, 0.14, 0.32, 0.64, 0.94, 1]),
            ])
        }
        for (index, particle) in particleLayers.prefix(8).enumerated() {
            let angle = CGFloat(index) * .pi / 4 + .pi / 8
            let middleAngle = angle - 0.10
            let delay = 0.20 + Double(index % 2) * 0.08
            particle.transform = CATransform3DMakeRotation(angle, 0, 0, 1)
            let x = [celebrationCenter.x, celebrationCenter.x,
                     celebrationCenter.x + cos(middleAngle) * 17.5,
                     celebrationCenter.x + cos(angle) * 23, celebrationCenter.x + cos(angle) * 23]
            let y = [celebrationCenter.y, celebrationCenter.y,
                     celebrationCenter.y + sin(middleAngle) * 17.5,
                     celebrationCenter.y + sin(angle) * 23, celebrationCenter.y + sin(angle) * 23]
            let times = [0, delay, delay + 0.18, 0.84, 1]
            let position = CAKeyframeAnimation(keyPath: "position")
            position.values = zip(x, y).map { NSValue(point: CGPoint(x: $0.0, y: $0.1)) }
            position.keyTimes = times.map { NSNumber(value: $0) }
            position.duration = 1.1
            let opacity = keyframe("opacity", [0, 0, 0.9, 0.46, 0, 0],
                                   [0, delay, delay + 0.15, 0.65, 0.88, 1])
            if previewTime != nil {
                particle.position = CGPoint(x: sample(x, times), y: sample(y, times))
                particle.opacity = Float(sample([0, 0, 0.9, 0.46, 0, 0], [0, delay, delay + 0.15, 0.65, 0.88, 1]))
            } else {
                let group = CAAnimationGroup()
                group.animations = [position, opacity]
                group.beginTime = startTime
                group.duration = 1.1
                particle.add(group, forKey: "celebration")
            }
        }
        CATransaction.commit()
    }

    private func configureLayers() {
        wantsLayer = true
        layer?.masksToBounds = taskCompletionCelebrationProfile.clipsToBallBand
        configureRingLayer(
            innerRingLayer,
            color: NSColor(
                calibratedRed: 0.26,
                green: 1,
                blue: 0.72,
                alpha: 1
            ),
            lineWidth: 1.35
        )
        configureRingLayer(
            outerRingLayer,
            color: NSColor(
                calibratedRed: 0.18,
                green: 0.82,
                blue: 1,
                alpha: 1
            ),
            lineWidth: 0.9
        )
        layer?.addSublayer(outerRingLayer)
        layer?.addSublayer(innerRingLayer)

        for index in 0..<taskCompletionCelebrationProfile.particleCount {
            let particleLayer = CALayer()
            let diameter: CGFloat = index.isMultiple(of: 4) ? 3.2 : 2.4
            let size = CGSize(width: diameter, height: diameter)
            particleLayer.bounds = CGRect(origin: .zero, size: size)
            particleLayer.cornerRadius = diameter / 2
            particleLayer.backgroundColor = Self.particleColors[
                index % Self.particleColors.count
            ].cgColor
            particleLayer.shadowColor = particleLayer.backgroundColor
            particleLayer.shadowOpacity = 0.72
            particleLayer.shadowRadius = 2.2
            particleLayer.shadowOffset = .zero
            particleLayer.opacity = 0
            particleLayer.actions = [
                "opacity": NSNull(),
                "position": NSNull(),
                "transform": NSNull(),
            ]
            layer?.addSublayer(particleLayer)
            particleLayers.append(particleLayer)
        }
    }

    private func configureRingLayer(
        _ ringLayer: CAShapeLayer,
        color: NSColor,
        lineWidth: CGFloat
    ) {
        ringLayer.fillColor = NSColor.clear.cgColor
        ringLayer.strokeColor = color.cgColor
        ringLayer.lineWidth = lineWidth
        ringLayer.shadowColor = color.cgColor
        ringLayer.shadowOpacity = 0.68
        ringLayer.shadowRadius = 2.4
        ringLayer.shadowOffset = .zero
        ringLayer.opacity = 0
        ringLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "opacity": NSNull(),
            "path": NSNull(),
            "transform": NSNull(),
        ]
    }

    private func configureRingGeometry(
        _ ringLayer: CAShapeLayer,
        diameter: CGFloat
    ) {
        ringLayer.bounds = CGRect(
            x: 0,
            y: 0,
            width: diameter,
            height: diameter
        )
        ringLayer.position = celebrationCenter
        ringLayer.path = CGPath(
            ellipseIn: ringLayer.bounds.insetBy(dx: 1.5, dy: 1.5),
            transform: nil
        )
    }

    private func animateRing(
        _ ringLayer: CAShapeLayer,
        delay: CFTimeInterval,
        activeDuration: CFTimeInterval,
        startScale: CGFloat,
        endScale: CGFloat,
        peakOpacity: Float,
        startTime: CFTimeInterval
    ) {
        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [startScale, 1.08, endScale]
        scale.keyTimes = [0, 0.38, 1]
        scale.beginTime = delay
        scale.duration = activeDuration
        scale.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [0, peakOpacity, peakOpacity * 0.56, 0]
        opacity.keyTimes = [0, 0.16, 0.58, 1]
        opacity.beginTime = delay
        opacity.duration = activeDuration
        opacity.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let group = CAAnimationGroup()
        group.animations = [scale, opacity]
        group.beginTime = startTime
        group.duration = cycleDuration
        group.repeatCount = Float(cycleCount)
        ringLayer.add(group, forKey: "celebration")
    }

    private func animateParticle(
        _ particleLayer: CALayer,
        vector: CGPoint,
        index: Int,
        startTime: CFTimeInterval
    ) {
        let duration = 0.70 + Double(index % 3) * 0.06
        let delay = 0.12 + Double(index) * 0.006
        let middle = CGPoint(
            x: celebrationCenter.x + vector.x * 0.48,
            y: celebrationCenter.y + vector.y * 0.42 - 2.5
        )
        let end = CGPoint(
            x: celebrationCenter.x + vector.x,
            y: celebrationCenter.y + vector.y + 2
        )

        let position = CAKeyframeAnimation(keyPath: "position")
        position.values = [
            NSValue(point: celebrationCenter),
            NSValue(point: middle),
            NSValue(point: end),
        ]
        position.keyTimes = [0, 0.48, 1]
        position.beginTime = delay
        position.duration = duration
        position.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [0, 1, 0.92, 0]
        opacity.keyTimes = [0, 0.14, 0.68, 1]
        opacity.beginTime = delay
        opacity.duration = duration
        opacity.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [0.3, 1.12, 0.72]
        scale.keyTimes = [0, 0.34, 1]
        scale.beginTime = delay
        scale.duration = duration
        scale.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let group = CAAnimationGroup()
        group.animations = [position, opacity, scale]
        group.beginTime = startTime
        group.duration = cycleDuration
        group.repeatCount = Float(cycleCount)
        particleLayer.add(group, forKey: "celebration")
    }
}

final class QuotaPanelView: NSView {
    override convenience init(frame frameRect: NSRect) {
        self.init(frame: frameRect, marketPricesEnabled: initialMarketPricesEnabled,
                  stockPricesEnabled: initialStockPricesEnabled)
    }

    init(frame frameRect: NSRect, marketPricesEnabled: Bool, stockPricesEnabled: Bool) {
        super.init(frame: frameRect)
        showsMarketPrices = marketPricesEnabled
        showsStockPrices = stockPricesEnabled
        configureLayerBacking()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        showsMarketPrices = initialMarketPricesEnabled
        showsStockPrices = initialStockPricesEnabled
        configureLayerBacking()
    }

    private func configureLayerBacking() {
        // 动效使用独立图层，避免每一帧向上触发整个面板重绘。
        wantsLayer = true
        canDrawSubviewsIntoLayer = false
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        interactionHoverLayer.opacity = 0
        interactionHoverLayer.lineWidth = 0.6
        layer?.addSublayer(interactionHoverLayer)
        configureTaskAttentionViews()
    }

    // didSet 是属性观察器：属性被赋新值后自动执行，用于通知 AppKit 重新绘制。
    var quotaPresentation: QuotaPresentation? {
        didSet {
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }
    var quotaSourceName = "Codex" { didSet { needsDisplay = true } }
    var statusText = "正在读取额度…" { didSet { needsDisplay = true } }
    var connectionText = "连接中" { didSet { needsDisplay = true } }
    // 仅供状态菜单读取，不参与面板绘制；高频跟随更新不能触发重绘。
    var followStatusText = "定位中"
    var hasUsageProviderConfiguration = panelConfig.usageProvider != nil {
        didSet { needsDisplay = true }
    }
    var errorText: String? { didSet { needsDisplay = true } }
    private(set) var taskProgress = TaskProgressSnapshot.reading
    var showsMarketPrices = false {
        didSet { needsDisplay = true }
    }
    var showsStockPrices = false {
        didSet { needsDisplay = true }
    }
    var stockQuotePresentations: [StockQuotePresentation] = [] {
        didSet { needsDisplay = true }
    }
    var stockMarketState: StockMarketDisplayState = .loading {
        didSet { needsDisplay = true }
    }
    var stockUpdatedText = "--" { didSet { needsDisplay = true } }
    var btcPrice: Double? { didSet { needsDisplay = true } }
    var btcPriceDirection = 0 { didSet { needsDisplay = true } }
    var btcStatusText = "读取中…" { didSet { needsDisplay = true } }
    var ethPrice: Double? { didSet { needsDisplay = true } }
    var ethPriceDirection = 0 { didSet { needsDisplay = true } }
    var ethStatusText = "读取中…" { didSet { needsDisplay = true } }
    var pointerSide: PointerSide = .left {
        didSet {
            guard pointerSide != oldValue else { return }
            needsDisplay = true
            needsLayout = true
            window?.invalidateCursorRects(for: self)
            window?.invalidateShadow()
        }
    }
    var pointerCenterX: CGFloat? {
        didSet {
            guard pointerCenterX != oldValue else { return }
            needsDisplay = true
            window?.invalidateShadow()
        }
    }
    var isCollapsed = false {
        didSet {
            needsDisplay = true
            needsLayout = true
            updateTaskAnimationState()
            window?.invalidateCursorRects(for: self)
            window?.invalidateShadow()
        }
    }
    var allowsWindowDragging = false {
        didSet {
            guard allowsWindowDragging != oldValue else { return }
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
            window?.invalidateShadow()
        }
    }
    var onToggleCollapsed: (() -> Void)?
    var onCycleRateLimit: (() -> Void)?
    var onOpenTask: ((TaskProgressItem) -> Void)?
    var onWindowDragCompleted: (() -> Void)?
    private var interactionTrackingArea: NSTrackingArea?
    private let interactionHoverLayer = CAShapeLayer()
    private(set) var hoveredInteraction: PanelInteractionTarget?
    private var interactionHoverPoint: NSPoint?
    private var interactionHoverRect = CGRect.zero
    private var interactionHoverKind: TaskProgressKind?
    private var isHideButtonHovered: Bool { hoveredInteraction == .collapse }
    private var taskBallViews: [TaskProgressKind: TaskBallImageView] = [:]
    private var taskBallClickViews: [TaskProgressKind: TaskCompletionCelebrationView] = [:]
    private var taskBallClickStops: [TaskProgressKind: DispatchWorkItem] = [:]
    private let taskCompletionCelebrationView = TaskCompletionCelebrationView(
        frame: .zero
    )
    private var taskRowAttentionViews: [String: TaskAttentionRowView] = [:]
    private let collapsedTaskAttentionView = CollapsedTaskAttentionView(frame: .zero)
    private var lastTaskResult: TaskProgressReadResult?
    private var taskListItems = TaskProgressSnapshot.reading.items
    private var taskScroll = TaskListScrollState()
    private var taskScrollTimer: Timer?
    var isTaskListScrolling: Bool { taskScrollTimer != nil }
    private let taskListClipView = TaskListClipView(frame: .zero)
    var taskListScrollOffset: CGFloat { taskScroll.offset }
    private var taskRowOffset: Int { Int(taskScroll.offset / taskProgressRowHeight) }
    private var renderedTaskItems: [TaskProgressItem] {
        let partialRow = taskScroll.offset > CGFloat(taskRowOffset) * taskProgressRowHeight
        return Array(taskListItems.dropFirst(taskRowOffset)
            .prefix(maximumVisibleTaskRows + (partialRow ? 1 : 0)))
    }
    private var maximumTaskScrollOffset: CGFloat {
        CGFloat(max(0, taskListItems.count - maximumVisibleTaskRows)) * taskProgressRowHeight
    }

    private var taskScrollTrack: CGRect {
        let viewport = taskListViewport(in: panelBodyRect())
        return CGRect(x: viewport.maxX - 2.5, y: viewport.minY + 4,
                      width: 2, height: viewport.height - 8)
    }

    var taskScrollThumb: CGRect? {
        guard !isCollapsed, maximumTaskScrollOffset > 0 else { return nil }
        let track = taskScrollTrack
        let height = max(12, track.height * CGFloat(maximumVisibleTaskRows) / CGFloat(taskListItems.count))
        let travel = (track.height - height) * taskScroll.offset / maximumTaskScrollOffset
        return CGRect(x: track.minX, y: track.minY + travel, width: track.width, height: height)
    }

    var collapsedTaskCount: String? {
        let count = ballActivity.counts.values.reduce(0, +)
        return count == 0 ? nil : count > 99 ? "99+" : String(count)
    }

    private func taskListViewport(in body: NSRect) -> NSRect {
        let row = taskProgressRowRect(index: 0, in: body)
        return NSRect(x: row.minX - 4, y: row.minY, width: row.width + 8,
                      height: CGFloat(max(1, taskProgress.items.count)) * taskProgressRowHeight)
    }

    func presentedTaskRowRect(index: Int, in body: NSRect) -> NSRect {
        taskProgressRowRect(index: index, in: body).offsetBy(
            dx: 0, dy: -(taskScroll.offset - CGFloat(taskRowOffset) * taskProgressRowHeight))
    }
    private var pendingAttentionEvents: [TaskAttentionEvent] = []
    private var taskAnimationsEnabled = false
    private var lastBallActivity: TaskBallActivity?
    private var lastBallAnimationsEnabled = false
    private var windowVisibilityObservers: [NSObjectProtocol] = []
    private var accessibilityObserver: NSObjectProtocol?
    private var celebrationLifetime = TaskCelebrationLifetime()
    private var celebrationStopWorkItem: DispatchWorkItem?

    private var ballActivity = TaskBallActivity(items: TaskProgressSnapshot.reading.items, visibleCount: 1)

    private static let taskBallSpecifications: [(
        kind: TaskProgressKind,
        assetName: String,
        horizontalFraction: CGFloat,
        label: String
    )] = [
        (.failed, "01-red.png", 0.15, "执行失败"),
        (.running, "02-blue.png", 0.33, "正在执行"),
        (.reading, "03-pink.png", 0.51, "读取中"),
        (.waitingForInput, "04-orange.png", 0.69, "等你确认"),
        (.completed, "05-green.png", 0.86, "已完成"),
    ]

    // lazy 属性第一次使用时才加载资源；重新加载配置时会主动替换该缓存。
    private lazy var backgroundImage: NSImage? = loadBackgroundImage()

    private func loadBackgroundImage() -> NSImage? {
        guard let resourceURL = Bundle.main.resourceURL?
            .appendingPathComponent(panelConfig.theme.backgroundImage)
        else { return nil }
        return NSImage(contentsOf: resourceURL)
    }

    func reloadPanelConfiguration() {
        stopTaskBallClicks()
        hasUsageProviderConfiguration = panelConfig.usageProvider != nil
        backgroundImage = loadBackgroundImage()
        needsDisplay = true
        needsLayout = true
        updateTaskAnimationState()
        window?.invalidateCursorRects(for: self)
    }

    private lazy var completedTaskIcon: NSImage? = taskIcon(
        named: "task-completed-icon.png"
    )
    private lazy var runningTaskIcon: NSImage? = taskIcon(
        named: "task-running-icon.png"
    )
    private lazy var waitingTaskIcon: NSImage? = taskIcon(
        named: "task-waiting-icon.png"
    )
    private lazy var failedTaskIcon: NSImage? = taskIcon(
        named: "task-failed-icon.png"
    )

    private func taskIcon(named name: String) -> NSImage? {
        guard let resourceURL = Bundle.main.resourceURL?
            .appendingPathComponent(name)
        else { return nil }
        return NSImage(contentsOf: resourceURL)
    }

    // AppKit 默认原点在左下；翻转后原点位于左上，更符合从上到下排列内容的习惯。
    override var isFlipped: Bool { true }

    deinit {
        stopAllTaskAnimations()
        windowVisibilityObservers.forEach {
            NotificationCenter.default.removeObserver($0)
        }
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 视图可能换到另一个窗口，先移除旧观察者，避免重复回调或持有旧窗口。
        windowVisibilityObservers.forEach {
            NotificationCenter.default.removeObserver($0)
        }
        windowVisibilityObservers.removeAll()
        if let window {
            window.acceptsMouseMovedEvents = true
            let center = NotificationCenter.default
            windowVisibilityObservers.append(center.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                // weak 防止 NotificationCenter 的闭包与视图互相强引用。
                self?.updateTaskAnimationState()
            })
        }
        needsLayout = true
        syncTaskAttentionRowViews()
        updateTaskAnimationState()
    }

    override func viewDidHide() {
        super.viewDidHide()
        // Synchronize cached enabled flags before removing their animations.
        updateTaskAnimationState()
        stopAllTaskAnimations()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateTaskAnimationState()
    }

    func setTaskAnimationsEnabled(_ enabled: Bool) {
        guard taskAnimationsEnabled != enabled else { return }
        taskAnimationsEnabled = enabled
        updateTaskAnimationState()
    }

    func applyTaskProgress(
        _ result: TaskProgressReadResult,
        events: [TaskAttentionEvent] = []
    ) {
        guard lastTaskResult != result || !events.isEmpty else { return }
        lastTaskResult = result
        let items = TaskProgressSnapshot.uniqueItems(
            result.allItems.isEmpty ? result.snapshot.items : result.allItems
        )
        let previousRenderedItems = renderedTaskItems
        let previousOffset = taskScroll.offset
        let previousActivity = ballActivity
        let changed = items != taskListItems
        taskListItems = items
        if changed {
            stopTaskScrolling()
            stopTaskBallClicks()
        }
        updateTaskWindow()
        ballActivity = TaskBallActivity(uniqueItems: result.allItems.isEmpty ? [] : items,
                                        visibleCount: taskProgress.items.count)
        if previousRenderedItems != renderedTaskItems || previousOffset != taskScroll.offset {
            needsDisplay = true
            needsLayout = true
            window?.invalidateCursorRects(for: self)
        } else if isCollapsed && previousActivity != ballActivity {
            needsDisplay = true
        } else if previousActivity.overflowCount != ballActivity.overflowCount {
            setNeedsDisplay(taskScrollTrack)
        }
        enqueueAttentionEvents(events)
        updateTaskAnimationState()
    }

    override func scrollWheel(with event: NSEvent) {
        let deltaY = event.scrollingDeltaY
            * (event.hasPreciseScrollingDeltas ? 1 : taskProgressRowHeight)
        scrollTaskList(by: deltaY, at: convert(event.locationInWindow, from: nil),
                       animated: shouldInterpolateTaskScroll(
                           hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas,
                           phase: event.phase, momentumPhase: event.momentumPhase,
                           canAnimateEffects: canAnimateTaskEffects))
    }

    func scrollTaskList(by deltaY: CGFloat, at point: NSPoint, animated: Bool = false) {
        guard !isCollapsed, maximumTaskScrollOffset > 0, deltaY.isFinite, deltaY != 0,
              taskListViewport(in: panelBodyRect()).contains(point) else { return }
        interactionHoverPoint = point
        if !animated { stopTaskScrolling() }
        let oldOffset = taskScroll.offset
        taskScroll.scroll(by: -deltaY, maximum: maximumTaskScrollOffset,
                          animated: animated, at: CACurrentMediaTime())
        if oldOffset != taskScroll.offset { presentTaskScrollPosition() }
        if taskScroll.isAnimating && taskScrollTimer == nil {
            let timer = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.taskScroll.advance(to: CACurrentMediaTime())
                self.presentTaskScrollPosition()
                if !self.taskScroll.isAnimating { self.stopTaskScrolling() }
            }
            taskScrollTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func stopTaskScrolling() {
        taskScrollTimer?.invalidate()
        taskScrollTimer = nil
        taskScroll.stop(maximum: maximumTaskScrollOffset)
    }

    private func updateTaskWindow() {
        let rows = taskListItems.dropFirst(taskRowOffset).prefix(maximumVisibleTaskRows)
        taskProgress = rows.isEmpty ? .idle : TaskProgressSnapshot(items: Array(rows))
    }

    private func presentTaskScrollPosition() {
        updateTaskWindow()
        let viewport = taskListViewport(in: panelBodyRect())
        setNeedsDisplay(viewport)
        syncTaskAttentionRowViews()
        layoutTaskRows(in: panelBodyRect())
        updateInteractionHover(at: interactionHoverPoint, animated: false)
        window?.invalidateCursorRects(for: self)
    }

    var taskBallAnimationCounts: [TaskProgressKind: Int] {
        taskBallViews.mapValues(\.energyAnimationCount)
    }

    var taskBallPresentationRotations: [TaskProgressKind: CGFloat] {
        taskBallViews.compactMapValues(\.energyPresentationRotation)
    }

    var taskBallParticlePositions: [TaskProgressKind: [CGPoint]] {
        taskBallViews.mapValues(\.energyParticlePositions)
    }

    var isTaskCelebrationActive: Bool {
        celebrationLifetime.isActive(at: CACurrentMediaTime())
    }

    var activeTaskBallClicks: Set<TaskProgressKind> { Set(taskBallClickStops.keys) }
    var taskBallClickAnimationCounts: [TaskProgressKind: Int] {
        taskBallClickViews.mapValues(\.animationCount)
    }
    var taskBallClickOpacities: [TaskProgressKind: Float] {
        taskBallClickViews.mapValues(\.visibleOpacity)
    }
    var taskBallClicksAreFinite: Bool { taskBallClickViews.values.allSatisfy(\.finiteClickAnimations) }

    var taskBallMotionLayers: [CALayer] {
        taskBallViews.values.flatMap { [$0.layer, $0.motionLayer].compactMap { $0 } }
    }

    var taskBallClickPresentationCenters: [TaskProgressKind: (ball: CGPoint, rings: [CGPoint], origins: [CGPoint], circleDeltas: [CGFloat])] {
        guard let root = layer?.presentation() else { return [:] }
        var centers: [TaskProgressKind: (ball: CGPoint, rings: [CGPoint], origins: [CGPoint], circleDeltas: [CGFloat])] = [:]
        for (kind, ball) in taskBallViews {
            guard let center = ball.presentationCenter(in: root),
                  let effect = taskBallClickViews[kind]?.presentationCenters(in: root) else { continue }
            centers[kind] = (center, effect.rings, effect.origins, effect.circleDeltas)
        }
        return centers
    }

    func taskBallCenter(for kind: TaskProgressKind) -> CGPoint? {
        taskBallViews[kind]?.visualCenter(convertedTo: self)
    }

    func prepareTaskBallClickPreview(for kind: TaskProgressKind, reduceMotion: Bool, time: Double = 0.38) {
        guard !isCollapsed, usesLayeredTaskBalls, let effect = taskBallClickViews[kind] else { return }
        if reduceMotion { effect.setReducedMotionHaloVisible(true) }
        else { effect.preparePreviewFrame(visible: true, clickTime: time) }
    }

    private var canInteractWithTaskBalls: Bool {
        taskAnimationsEnabled && !isCollapsed && usesLayeredTaskBalls
            && window?.isVisible == true && window?.occlusionState.contains(.visible) == true
            && !isHiddenOrHasHiddenAncestor
    }

    @discardableResult
    func playTaskBallClick(for kind: TaskProgressKind, reduceMotion: Bool) -> Bool {
        guard canInteractWithTaskBalls, let effect = taskBallClickViews[kind] else { return false }
        taskBallClickStops[kind]?.cancel()
        effect.stopAnimations()
        if reduceMotion { effect.setReducedMotionHaloVisible(true) }
        else { effect.play(startTime: CACurrentMediaTime(), singleCycle: true) }
        let stop = DispatchWorkItem { [weak self] in
            self?.taskBallClickViews[kind]?.stopAnimations()
            self?.taskBallClickStops.removeValue(forKey: kind)
        }
        taskBallClickStops[kind] = stop
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0.3 : 1.1), execute: stop)
        return true
    }

    private func stopTaskBallClicks() {
        taskBallClickStops.values.forEach { $0.cancel() }
        taskBallClickStops.removeAll()
        taskBallClickViews.values.forEach { $0.stopAnimations() }
    }

    func prepareTaskEffectPreviewFrame(reduceMotion: Bool = false, contentsScale: CGFloat? = nil) {
        taskRowAttentionViews.values.forEach { $0.preparePreviewFrame(contentsScale: contentsScale) }
        if reduceMotion {
            taskCompletionCelebrationView.setReducedMotionHaloVisible(
                !isCollapsed && usesLayeredTaskBalls
                    && ballActivity.counts[.completed, default: 0] > 0
            )
            return
        }
        if !isCollapsed {
            taskBallViews.values.forEach { $0.prepareEnergyPreviewFrame() }
        }
        let showsCompletionCelebration = ballActivity.dominantKind == .completed
            && usesLayeredTaskBalls && !isCollapsed
        taskCompletionCelebrationView.preparePreviewFrame(
            visible: showsCompletionCelebration
        )
        guard showsCompletionCelebration else { return }

        let waveOffsets: [TaskProgressKind: CGFloat] = [
            .waitingForInput: -2.5,
            .reading: -1.2,
            .running: -0.4,
            .failed: 0,
        ]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (kind, offset) in waveOffsets {
            taskBallViews[kind]?.motionLayer?.setAffineTransform(
                CGAffineTransform(translationX: 0, y: offset)
            )
        }
        if let completedBall = taskBallViews[.completed] {
            completedBall.frame = taskCompletedBallScaledFrame(
                completedBall.frame,
                scale: taskCompletedBallScaleValues[1]
            )
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        layoutTaskAttentionViews()
        if interactionHoverPoint != nil {
            updateInteractionHover(at: interactionHoverPoint, animated: false)
        }
    }

    private var usesLayeredTaskBalls: Bool {
        panelConfig.theme.backgroundImage == "quota-panel-background.png"
            && taskBallViews.count == Self.taskBallSpecifications.count
    }

    private var canAnimateTaskEffects: Bool {
        let isVisible = taskAnimationsEnabled && window?.isVisible == true
            && !isHiddenOrHasHiddenAncestor
        let isOccluded = window.map {
            !$0.occlusionState.contains(.visible)
        } ?? true
        return shouldAnimateTaskEffects(
            isWindowVisible: isVisible,
            isWindowOccluded: isOccluded,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
    }

    private func configureTaskAttentionViews() {
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stopTaskBallClicks()
            self?.updateTaskAnimationState()
        }
        addSubview(taskCompletionCelebrationView)
        for specification in Self.taskBallSpecifications {
            guard let image = taskIcon(named: specification.assetName) else { continue }
            let clickView = TaskCompletionCelebrationView(frame: .zero)
            clickView.setTint(taskBallAccentColor(for: specification.kind))
            addSubview(clickView, positioned: .above, relativeTo: taskCompletionCelebrationView)
            taskBallClickViews[specification.kind] = clickView
            let imageView = TaskBallImageView(frame: .zero)
            imageView.image = image
            imageView.measureVisualCenter()
            imageView.imageAlignment = .alignCenter
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.imageFrameStyle = .none
            imageView.isEditable = false
            imageView.wantsLayer = true
            imageView.canDrawSubviewsIntoLayer = false
            imageView.layerContentsRedrawPolicy = .onSetNeedsDisplay
            imageView.layer?.masksToBounds = false
            imageView.isHidden = true
            imageView.setAccessibilityRole(.button)
            imageView.setAccessibilityLabel(specification.label + "状态球")
            imageView.onPress = { [weak self] in
                self?.playTaskBallClick(for: specification.kind,
                    reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) ?? false
            }
            // Ball and click feedback inherit the same motion, with the image above the effect layers.
            clickView.addSubview(imageView)
            taskBallViews[specification.kind] = imageView
        }
        collapsedTaskAttentionView.isHidden = true
        addSubview(collapsedTaskAttentionView)
        taskListClipView.wantsLayer = true
        taskListClipView.layer?.masksToBounds = true
        addSubview(taskListClipView)
    }

    private func layoutTaskAttentionViews() {
        let bodyRect = panelBodyRect()
        let showsBalls = usesLayeredTaskBalls && !isCollapsed
        let ballSize: CGFloat = 36
        let ballY = bodyRect.minY + 28
        taskCompletionCelebrationView.frame = bounds
        taskCompletionCelebrationView.alphaValue = showsBalls ? 1 : 0
        for specification in Self.taskBallSpecifications {
            guard let imageView = taskBallViews[specification.kind] else { continue }
            let centerX = bodyRect.minX
                + bodyRect.width * specification.horizontalFraction
            let ballFrame = NSRect(
                x: floor(centerX - ballSize / 2),
                y: ballY,
                width: ballSize,
                height: ballSize
            )
            imageView.isHidden = !showsBalls
            imageView.setAccessibilityElement(showsBalls)
            if let effect = taskBallClickViews[specification.kind] {
                effect.frame = ballFrame
                imageView.frame = effect.bounds
                effect.alphaValue = showsBalls ? 1 : 0
                if let center = imageView.visualCenter(convertedTo: effect) {
                    effect.updateCenter(center)
                }
            }
        }
        if let completedBall = taskBallViews[.completed],
           let visualCenter = completedBall.visualCenter(
                convertedTo: taskCompletionCelebrationView
           )
        {
            taskCompletionCelebrationView.updateCenter(visualCenter)
        }

        layoutTaskRows(in: bodyRect)
        collapsedTaskAttentionView.frame = bodyRect.insetBy(dx: 1, dy: 1)
    }

    private func layoutTaskRows(in bodyRect: NSRect) {
        let viewport = taskListViewport(in: bodyRect)
        taskListClipView.frame = viewport
        taskListClipView.isHidden = isCollapsed
        for (index, item) in renderedTaskItems.enumerated() {
            guard let taskID = rowAttentionIdentifier(for: item, index: index),
                  let rowView = taskRowAttentionViews[taskID]
            else { continue }
            rowView.frame = presentedTaskRowRect(index: index, in: bodyRect)
                .offsetBy(dx: -viewport.minX, dy: -viewport.minY)
            rowView.alphaValue = isCollapsed ? 0 : 1
        }
    }

    private func syncTaskAttentionRowViews() {
        let animationsEnabled = canAnimateTaskEffects && !isCollapsed
        var activeIDs = Set<String>()
        for (index, item) in renderedTaskItems.enumerated() {
            guard let taskID = rowAttentionIdentifier(for: item, index: index) else {
                continue
            }
            activeIDs.insert(taskID)
            let rowView: TaskAttentionRowView
            if let existing = taskRowAttentionViews[taskID] {
                rowView = existing
            } else {
                rowView = TaskAttentionRowView(frame: .zero)
                taskRowAttentionViews[taskID] = rowView
                taskListClipView.addSubview(rowView)
            }
            rowView.update(
                kind: item.kind,
                text: item.statusText,
                animationsEnabled: animationsEnabled
            )
        }

        let removedIDs = taskRowAttentionViews.keys.filter {
            !activeIDs.contains($0)
        }
        for taskID in removedIDs {
            guard let rowView = taskRowAttentionViews.removeValue(forKey: taskID) else {
                continue
            }
            rowView.stopAnimations()
            rowView.removeFromSuperview()
        }
    }

    private func rowAttentionIdentifier(
        for item: TaskProgressItem,
        index: Int
    ) -> String? {
        taskAttentionIdentifier(for: item)
            ?? "display:\(index + taskRowOffset):\(item.title):\(item.startedAt.timeIntervalSinceReferenceDate.bitPattern)"
    }

    private func enqueueAttentionEvents(_ events: [TaskAttentionEvent]) {
        for event in events {
            pendingAttentionEvents.removeAll { $0.taskID == event.taskID }
            switch event.kind {
            case .waitingForInput, .completed, .failed:
                pendingAttentionEvents.append(event)
            case .reading, .running, .idle:
                break
            }
        }
    }

    private func updateTaskAnimationState() {
        let animationsEnabled = canAnimateTaskEffects
        if !canInteractWithTaskBalls { stopTaskBallClicks() }
        if !animationsEnabled || isCollapsed { stopTaskScrolling() }
        if isCollapsed || !taskAnimationsEnabled || window?.isVisible != true
            || window?.occlusionState.contains(.visible) != true {
            updateInteractionHover(at: nil, animated: false)
        } else {
            updateInteractionHover(at: interactionHoverPoint, animated: animationsEnabled)
            if !animationsEnabled { interactionHoverLayer.removeAllAnimations() }
        }
        let dominantKind = ballActivity.dominantKind
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let showsReducedMotionCompletionHalo = !animationsEnabled
            && !isCollapsed
            && usesLayeredTaskBalls
            && ballActivity.counts[.completed, default: 0] > 0
            && reduceMotion
        let retainsAnimatedCompletionCelebration = animationsEnabled
            && !isCollapsed
            && usesLayeredTaskBalls
            && ballActivity.counts[.completed, default: 0] > 0

        syncTaskAttentionRowViews()
        collapsedTaskAttentionView.update(
            kind: dominantKind,
            animationsEnabled: animationsEnabled && isCollapsed
        )
        collapsedTaskAttentionView.isHidden = !isCollapsed || dominantKind == .idle
        updateTaskBallPresentation(
            animationsEnabled: animationsEnabled && !isCollapsed
        )

        if !retainsAnimatedCompletionCelebration {
            stopCompletionCelebration()
        }
        taskCompletionCelebrationView.setReducedMotionHaloVisible(
            showsReducedMotionCompletionHalo
        )

        guard animationsEnabled else {
            for imageView in taskBallViews.values {
                imageView.stopAnimations()
            }
            for rowView in taskRowAttentionViews.values {
                rowView.stopAnimations()
            }
            collapsedTaskAttentionView.stopAnimations()
            pendingAttentionEvents.removeAll(keepingCapacity: true)
            return
        }
        if isCollapsed {
            pendingAttentionEvents.removeAll(keepingCapacity: true)
        } else {
            playPendingAttentionEvents()
        }
    }

    private func updateTaskBallPresentation(
        animationsEnabled: Bool
    ) {
        let activity = ballActivity
        let dominantKind = activity.dominantKind
        let shouldAnimate = animationsEnabled && usesLayeredTaskBalls
        guard lastBallActivity != activity
                || lastBallAnimationsEnabled != shouldAnimate
        else { return }

        lastBallActivity = activity
        lastBallAnimationsEnabled = shouldAnimate
        let emphasizesUrgency = dominantKind == .waitingForInput
            || dominantKind == .failed

        for specification in Self.taskBallSpecifications {
            guard let imageView = taskBallViews[specification.kind],
                  let imageLayer = imageView.layer
            else { continue }
            let count = activity.counts[specification.kind, default: 0]
            let active = count > 0
            if !shouldAnimate || !active { imageView.stopAnimations() }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.shadowColor = taskBallAccentColor(for: specification.kind).cgColor
            imageLayer.shadowOffset = .zero
            imageLayer.shadowRadius = active ? 4 : 0
            imageLayer.shadowOpacity = active ? 0.30 : 0
            imageView.alphaValue = emphasizesUrgency
                && !active ? 0.62 : 1
            CATransaction.commit()
            imageView.updateEnergy(kind: specification.kind, count: count,
                                   emphasized: specification.kind == dominantKind,
                                   animated: shouldAnimate)
            imageView.updateRadar(
                color: taskAttentionColor(for: .waitingForInput),
                visible: specification.kind == .waitingForInput
                    && active,
                animated: shouldAnimate
            )
            let ambientLayer = specification.kind == .reading ? imageLayer : imageView.motionLayer
            if active && shouldAnimate, let ambientLayer,
               ambientLayer.animation(forKey: "ambient") == nil {
                addTaskBallAmbientAnimation(kind: specification.kind, to: ambientLayer)
            }
        }
    }

    private func addTaskBallAmbientAnimation(kind: TaskProgressKind, to activeLayer: CALayer) {
        let animation: CAKeyframeAnimation
        switch kind {
        case .reading:
            animation = Self.repeatingAnimation(
                keyPath: "opacity",
                values: [0.82, 1, 0.82],
                keyTimes: [0, 0.5, 1],
                duration: taskBallEffectProfile(for: kind).breathDuration
            )
        case .running:
            animation = Self.repeatingAnimation(
                keyPath: "transform.translation.y",
                values: [0, -1.8, 0],
                keyTimes: [0, 0.5, 1],
                duration: 2.2
            )
        case .waitingForInput:
            return
        case .failed:
            animation = Self.repeatingAnimation(
                keyPath: "transform.translation.x",
                values: [0, -0.8, 0.8, 0, 0],
                keyTimes: [0, 0.04, 0.08, 0.14, 1],
                duration: 6.2
            )
        case .completed, .idle:
            return
        }
        activeLayer.add(animation, forKey: "ambient")
    }

    private func playPendingAttentionEvents() {
        guard !pendingAttentionEvents.isEmpty else { return }
        let events = pendingAttentionEvents
        pendingAttentionEvents.removeAll(keepingCapacity: true)
        layoutSubtreeIfNeeded()

        for event in events {
            taskRowAttentionViews[event.taskID]?.playEntrance(for: event.kind)
        }

        for kind in Set(events.map(\.kind)) {
            guard ballActivity.counts[kind, default: 0] > 0 else { continue }
            playTaskBallEntrance(for: kind)
        }
    }

    private func playTaskBallEntrance(for kind: TaskProgressKind) {
        guard usesLayeredTaskBalls,
              let activeView = taskBallViews[kind],
              let activeLayer = activeView.motionLayer
        else { return }

        switch kind {
        case .waitingForInput:
            activeView.playRadarPing()
        case .completed:
            let startTime = CACurrentMediaTime()
            guard celebrationLifetime.start(at: startTime) else { return }
            guard let transformValues = activeView.completedBallPinnedTransforms(
                scales: taskCompletedBallScaleValues
            ) else {
                celebrationLifetime.stop()
                fputs("无法计算完成球缩放中心补偿\n", stderr)
                return
            }
            let entrance = Self.completionTransformCycleAnimation(
                values: transformValues,
                keyTimes: taskCompletedBallScaleKeyTimes,
                activeDuration: taskCompletedBallScaleDuration
            )
            entrance.beginTime = startTime
            activeLayer.add(entrance, forKey: "entrance")
            taskCompletionCelebrationView.play(startTime: startTime)
            celebrationStopWorkItem?.cancel()
            let stop = DispatchWorkItem { [weak self] in
                self?.stopCompletionCelebration()
            }
            celebrationStopWorkItem = stop
            DispatchQueue.main.asyncAfter(
                deadline: .now() + taskCompletionCelebrationProfile.totalDuration,
                execute: stop
            )
            for (index, kind) in taskCompletionWaveOrder.enumerated() {
                guard let imageLayer = taskBallViews[kind]?.motionLayer else {
                    continue
                }
                let wave = Self.completionCycleAnimation(
                    keyPath: "transform.translation.y",
                    values: [0, -4.2, 0.8, 0],
                    keyTimes: [0, 0.42, 0.68, 1],
                    activeDuration: 0.58,
                    delay: Double(index + 1)
                        * taskCompletionCelebrationProfile.waveStagger
                )
                wave.beginTime = startTime
                wave.isAdditive = true
                imageLayer.add(wave, forKey: "completionWave")
            }
        case .failed:
            activeLayer.add(Self.oneShotAnimation(
                keyPath: "transform.translation.x",
                values: [0, -1.6, 1.5, -0.8, 0.7, 0],
                keyTimes: [0, 0.16, 0.34, 0.52, 0.7, 1],
                duration: 0.42
            ), forKey: "entrance")
        case .reading, .running, .idle:
            break
        }
    }

    private func stopCompletionCelebration() {
        celebrationStopWorkItem?.cancel()
        celebrationStopWorkItem = nil
        celebrationLifetime.stop()
        taskCompletionCelebrationView.stopAnimations()
        taskBallViews[.completed]?.motionLayer?.removeAnimation(forKey: "entrance")
        for imageView in taskBallViews.values {
            imageView.motionLayer?.removeAnimation(forKey: "completionWave")
        }
    }

    private func stopAllTaskAnimations() {
        stopTaskScrolling()
        stopTaskBallClicks()
        updateInteractionHover(at: nil, animated: false)
        for imageView in taskBallViews.values {
            imageView.stopAnimations()
        }
        for rowView in taskRowAttentionViews.values {
            rowView.stopAnimations()
        }
        stopCompletionCelebration()
        collapsedTaskAttentionView.stopAnimations()
        lastBallActivity = nil
        lastBallAnimationsEnabled = false
    }

    private static func repeatingAnimation(
        keyPath: String,
        values: [CGFloat],
        keyTimes: [NSNumber],
        duration: CFTimeInterval
    ) -> CAKeyframeAnimation {
        let animation = oneShotAnimation(
            keyPath: keyPath,
            values: values,
            keyTimes: keyTimes,
            duration: duration
        )
        animation.repeatCount = .infinity
        return animation
    }

    private static func completionCycleAnimation(
        keyPath: String,
        values: [CGFloat],
        keyTimes: [NSNumber],
        activeDuration: CFTimeInterval,
        delay: CFTimeInterval = 0
    ) -> CAKeyframeAnimation {
        let cycleDuration = taskCompletionCelebrationProfile.cycleDuration
        var cycleValues = values
        var cycleKeyTimes = keyTimes.map {
            NSNumber(value: (delay + $0.doubleValue * activeDuration)
                / cycleDuration)
        }

        if delay > 0, let firstValue = values.first {
            cycleValues.insert(firstValue, at: 0)
            cycleKeyTimes.insert(0, at: 0)
        }
        if let lastValue = values.last,
           (cycleKeyTimes.last?.doubleValue ?? 0) < 1
        {
            cycleValues.append(lastValue)
            cycleKeyTimes.append(1)
        }

        let animation = oneShotAnimation(
            keyPath: keyPath,
            values: cycleValues,
            keyTimes: cycleKeyTimes,
            duration: cycleDuration
        )
        animation.repeatCount = Float(taskCompletionCelebrationProfile.cycleCount)
        return animation
    }

    private static func completionTransformCycleAnimation(
        values: [CATransform3D],
        keyTimes: [NSNumber],
        activeDuration: CFTimeInterval
    ) -> CAKeyframeAnimation {
        let cycleDuration = taskCompletionCelebrationProfile.cycleDuration
        var cycleValues = values
        var cycleKeyTimes = keyTimes.map {
            NSNumber(value: $0.doubleValue * activeDuration / cycleDuration)
        }
        if let lastValue = values.last,
           (cycleKeyTimes.last?.doubleValue ?? 0) < 1
        {
            cycleValues.append(lastValue)
            cycleKeyTimes.append(1)
        }

        let animation = CAKeyframeAnimation(keyPath: "transform")
        animation.values = cycleValues.map { NSValue(caTransform3D: $0) }
        animation.keyTimes = cycleKeyTimes
        animation.duration = cycleDuration
        animation.repeatCount = Float(taskCompletionCelebrationProfile.cycleCount)
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        return animation
    }

    private static func oneShotAnimation(
        keyPath: String,
        values: [CGFloat],
        keyTimes: [NSNumber],
        duration: CFTimeInterval
    ) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values.map { NSNumber(value: Double($0)) }
        animation.keyTimes = keyTimes
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        return animation
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        // NSView 的 draw 是即时绘制入口：状态变化只需设置 needsDisplay，AppKit 会稍后调用这里。
        NSGraphicsContext.current?.imageInterpolation = .high

        let bodyRect = panelBodyRect()

        let background = NSColor(calibratedRed: 0.035, green: 0.045, blue: 0.085, alpha: 0.97)
        let border = NSColor.white.withAlphaComponent(0.22)
        let bodyPath = NSBezierPath(roundedRect: bodyRect, xRadius: 17, yRadius: 17)
        background.setFill()
        bodyPath.fill()

        if !isCollapsed, usesLayeredTaskBalls || backgroundImage != nil {
            NSGraphicsContext.saveGraphicsState()
            bodyPath.addClip()
            if usesLayeredTaskBalls {
                NSColor.black.setFill()
                NSBezierPath(rect: NSRect(
                    x: bodyRect.minX,
                    y: bodyRect.minY,
                    width: bodyRect.width,
                    height: min(93, bodyRect.height)
                )).fill()
            } else if let backgroundImage {
                drawFiveBallBand(backgroundImage, in: bodyRect)
            }
            NSColor.black.withAlphaComponent(0.08).setFill()
            bodyPath.fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        border.setStroke()
        bodyPath.lineWidth = 1
        bodyPath.stroke()

        if !allowsWindowDragging {
            let arrow = NSBezierPath()
            switch pointerSide {
            case .left:
                let centerY = bodyRect.midY
                arrow.move(to: NSPoint(x: bodyRect.minX + 1, y: centerY - 8))
                arrow.line(to: NSPoint(x: panelVerticalCanvasInset, y: centerY))
                arrow.line(to: NSPoint(x: bodyRect.minX + 1, y: centerY + 8))
            case .right:
                let centerY = bodyRect.midY
                arrow.move(to: NSPoint(x: bodyRect.maxX - 1, y: centerY - 8))
                arrow.line(to: NSPoint(x: bounds.maxX - panelVerticalCanvasInset, y: centerY))
                arrow.line(to: NSPoint(x: bodyRect.maxX - 1, y: centerY + 8))
            case .bottom:
                let requestedCenterX = pointerCenterX ?? bodyRect.midX
                let centerX = min(
                    max(requestedCenterX, bodyRect.minX + 12),
                    bodyRect.maxX - 12
                )
                arrow.move(to: NSPoint(x: centerX - 8, y: bodyRect.maxY - 1))
                arrow.line(to: NSPoint(x: centerX, y: bounds.maxY - panelVerticalCanvasInset))
                arrow.line(to: NSPoint(x: centerX + 8, y: bodyRect.maxY - 1))
            }
            arrow.close()
            background.setFill()
            arrow.fill()
            border.setStroke()
            arrow.lineWidth = 1
            arrow.stroke()
        }

        if isCollapsed {
            let label = collapsedTaskCount.map { "展开 \($0)" } ?? "展开"
            let labelFont = NSFont.monospacedDigitSystemFont(ofSize: collapsedTaskCount == nil ? 11 : 9, weight: .semibold)
            let labelHeight = (label as NSString).size(withAttributes: [.font: labelFont]).height
            drawText(
                label,
                in: NSRect(
                    x: bodyRect.minX + (collapsedTaskCount == nil ? 0 : 4),
                    y: bodyRect.midY - labelHeight / 2,
                    width: bodyRect.width,
                    height: labelHeight
                ),
                font: labelFont,
                color: NSColor.white.withAlphaComponent(0.92),
                alignment: .center
            )
            drawCollapsedTaskIndicator(
                kind: ballActivity.dominantKind,
                in: bodyRect
            )
            return
        }

        let contentX = bodyRect.minX + 14
        let contentWidth = bodyRect.width - 28
        let hideButton = hideButtonRect(in: bodyRect)
        let hideButtonPath = NSBezierPath(roundedRect: hideButton, xRadius: 8, yRadius: 8)
        NSColor.white.withAlphaComponent(isHideButtonHovered ? 0.20 : 0.11).setFill()
        hideButtonPath.fill()
        NSColor.white.withAlphaComponent(isHideButtonHovered ? 0.38 : 0.20).setStroke()
        hideButtonPath.lineWidth = 0.75
        hideButtonPath.stroke()
        drawText(
            "折叠",
            in: NSRect(x: hideButton.minX, y: hideButton.minY + 2, width: hideButton.width, height: 15),
            font: .systemFont(ofSize: 9.5, weight: .medium),
            color: NSColor.white.withAlphaComponent(isHideButtonHovered ? 1.0 : 0.86),
            alignment: .center
        )

        if !panelConfig.widgets.codexQuota {
            drawText(
                panelConfig.theme.title,
                in: NSRect(x: contentX, y: bodyRect.minY + 11, width: contentWidth - 48, height: 18),
                font: .systemFont(ofSize: 12.4, weight: .semibold),
                color: NSColor.white.withAlphaComponent(0.88)
            )
        } else if let quotaPresentation {
            draw(
                presentation: quotaPresentation,
                bodyMinY: bodyRect.minY,
                x: contentX,
                width: contentWidth
            )
        } else if !hasUsageProviderConfiguration {
            drawText(
                "暂无用量数据",
                in: NSRect(x: contentX, y: bodyRect.minY + 11, width: contentWidth - 48, height: 18),
                font: .systemFont(ofSize: 12.4, weight: .semibold),
                color: NSColor.white.withAlphaComponent(0.88)
            )
            drawText(
                "配置 usageProvider 后显示额度和 Token",
                in: NSRect(x: contentX, y: bodyRect.minY + 74, width: contentWidth, height: 14),
                font: .systemFont(ofSize: 9.2, weight: .regular),
                color: NSColor.white.withAlphaComponent(0.66)
            )
        } else if let errorText {
            drawText(
                errorText,
                in: NSRect(x: contentX, y: bodyRect.minY + 11, width: contentWidth - 48, height: 38),
                font: .systemFont(ofSize: 12, weight: .medium),
                color: NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.38, alpha: 1)
            )
        } else {
            drawText(
                "正在向 \(quotaSourceName) 查询…",
                in: NSRect(x: contentX, y: bodyRect.minY + 11, width: contentWidth - 48, height: 20),
                font: .systemFont(ofSize: 11.5, weight: .medium),
                color: NSColor.white.withAlphaComponent(0.68)
            )
        }

        let taskItems = renderedTaskItems.isEmpty
            ? TaskProgressSnapshot.idle.items
            : renderedTaskItems
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: taskListViewport(in: bodyRect)).addClip()
        for (index, item) in taskItems.enumerated() {
            let rowRect = presentedTaskRowRect(index: index, in: bodyRect)
            drawTaskProgressItem(
                item,
                y: rowRect.minY + 7,
                separatorY: rowRect.minY,
                contentX: contentX,
                contentWidth: contentWidth
            )
        }
        NSGraphicsContext.restoreGraphicsState()
        if let thumb = taskScrollThumb {
            NSColor.white.withAlphaComponent(0.11).setFill()
            NSBezierPath(roundedRect: taskScrollTrack, xRadius: 1.25, yRadius: 1.25).fill()
            NSColor.white.withAlphaComponent(0.52).setFill()
            NSBezierPath(roundedRect: thumb, xRadius: 1.25, yRadius: 1.25).fill()
        }
        let taskSectionHeight = taskProgressRowHeight
            * CGFloat(max(1, taskProgress.items.count))
        var nextMarketY = bodyRect.minY + 100 + taskSectionHeight

        if showsMarketPrices {
            drawMarketPriceRow(
                symbol: "BTC/USDT",
                iconText: "₿",
                iconColor: NSColor(calibratedRed: 0.97, green: 0.58, blue: 0.11, alpha: 1),
                price: btcPrice,
                direction: btcPriceDirection,
                statusText: btcStatusText,
                y: nextMarketY,
                separatorY: bodyRect.minY + 93 + taskSectionHeight,
                contentX: contentX,
                contentWidth: contentWidth
            )
            drawMarketPriceRow(
                symbol: "ETH/USDT",
                iconText: "Ξ",
                iconColor: NSColor(calibratedRed: 0.38, green: 0.45, blue: 0.95, alpha: 1),
                price: ethPrice,
                direction: ethPriceDirection,
                statusText: ethStatusText,
                y: nextMarketY + marketPriceRowHeight,
                separatorY: nextMarketY + marketPriceRowHeight - 7,
                contentX: contentX,
                contentWidth: contentWidth
            )
            nextMarketY += marketPriceRowHeight * 2
        }

        if showsStockPrices {
            drawStockMarketHeader(
                y: nextMarketY,
                separatorY: nextMarketY - 7,
                contentX: contentX,
                contentWidth: contentWidth
            )
            let stockRowY = nextMarketY + stockMarketHeaderHeight
            if stockQuotePresentations.isEmpty {
                drawText(
                    "未配置 A 股行情",
                    in: NSRect(
                        x: contentX,
                        y: stockRowY + 1,
                        width: contentWidth,
                        height: 15
                    ),
                    font: .systemFont(ofSize: 9.5, weight: .medium),
                    color: NSColor.white.withAlphaComponent(0.58)
                )
            } else {
                for (index, presentation) in stockQuotePresentations.enumerated() {
                    drawStockQuoteRow(
                        presentation,
                        y: stockRowY
                            + CGFloat(index) * marketPriceRowHeight,
                        separatorY: stockRowY
                            + CGFloat(index) * marketPriceRowHeight - 7,
                        contentX: contentX,
                        contentWidth: contentWidth
                    )
                }
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let interactionTrackingArea {
            removeTrackingArea(interactionTrackingArea)
        }
        guard !isCollapsed else {
            interactionTrackingArea = nil
            updateInteractionHover(at: nil, animated: false)
            return
        }
        let trackingArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        interactionTrackingArea = trackingArea
    }

    override func mouseEntered(with event: NSEvent) {
        updateInteractionHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        updateInteractionHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        updateInteractionHover(at: nil)
    }

    private func taskRowIndex(at point: NSPoint, in body: CGRect) -> Int? {
        guard taskListViewport(in: body).contains(point) else { return nil }
        return renderedTaskItems.indices.first {
            presentedTaskRowRect(index: $0, in: body).contains(point)
        }
    }

    func interactionTarget(at point: NSPoint) -> PanelInteractionTarget? {
        guard !isCollapsed else { return nil }
        let bodyRect = panelBodyRect()
        if panelConfig.widgets.codexQuota,
           quotaPresentation?.hasSwitchableRateLimits == true,
           quotaValueRect(in: bodyRect).contains(point)
        {
            return .quota
        }
        if hideButtonRect(in: bodyRect).contains(point) { return .collapse }
        if usesLayeredTaskBalls {
            for specification in Self.taskBallSpecifications {
                guard let center = taskBallCenter(for: specification.kind) else { continue }
                if hypot(point.x - center.x, point.y - center.y) <= 16 {
                    return .ball(specification.kind)
                }
            }
        }
        if let index = taskRowIndex(at: point, in: bodyRect), renderedTaskItems[index].target != nil {
            return .task(index)
        }
        return nil
    }

    var interactionAnimationCount: Int { interactionHoverLayer.animationKeys()?.count ?? 0 }

    private func hint(at point: NSPoint, target: PanelInteractionTarget?) -> String? {
        guard !isCollapsed else { return nil }
        let body = panelBodyRect()
        if target == .quota { return "切换额度周期" }
        if let index = taskRowIndex(at: point, in: body) {
            let item = taskListItems[taskRowOffset + index]
            guard item.kind != .idle else { return nil }
            let position = maximumTaskScrollOffset > 0
                ? " · 第 \(taskRowOffset + index + 1)/\(taskListItems.count) 项，可滚动" : ""
            let action = item.target == nil ? "" : " · 点击打开会话"
            return "\(item.title)\n\(item.statusText)\(position)\(action)"
        }
        let stockTop = taskListViewport(in: body).maxY + (showsMarketPrices ? 2 * marketPriceRowHeight : 0)
        if showsStockPrices && body.contains(point) && point.y >= stockTop {
            return "东方财富提供行情，腾讯补查缺失报价。灰色时间或日期表示上次获取时间。行情可能延迟，数据不构成投资建议。"
        }
        return nil
    }

    func updateInteractionHover(at point: NSPoint?, animated: Bool = true) {
        interactionHoverPoint = point
        let target = point.flatMap { interactionTarget(at: $0) }
        let nextHint = point.flatMap { hint(at: $0, target: target) }
        if toolTip != nextHint { toolTip = nextHint }
        let bodyRect = panelBodyRect()
        let rect: CGRect
        let kind: TaskProgressKind?
        switch target {
        case .collapse:
            rect = hideButtonRect(in: bodyRect)
            kind = nil
        case .quota:
            rect = quotaValueRect(in: bodyRect).insetBy(dx: -3, dy: -2)
            kind = nil
        case .task(let index):
            rect = presentedTaskRowRect(index: index, in: bodyRect)
                .insetBy(dx: -4, dy: 1).intersection(taskListViewport(in: bodyRect))
            kind = renderedTaskItems[index].kind
        case .ball(let ballKind):
            guard let center = taskBallCenter(for: ballKind) else { return }
            rect = CGRect(x: center.x - 16, y: center.y - 16, width: 32, height: 32)
            kind = ballKind
        case nil:
            rect = interactionHoverRect
            kind = nil
        }
        guard target != hoveredInteraction || rect != interactionHoverRect
            || kind != interactionHoverKind else {
            if !animated { interactionHoverLayer.removeAllAnimations() }
            return
        }
        let previousOpacity = interactionHoverLayer.presentation()?.opacity ?? interactionHoverLayer.opacity
        let previousPosition = interactionHoverLayer.presentation()?.position ?? interactionHoverLayer.position
        let movesBetweenRows: Bool
        if case .task = hoveredInteraction, case .task = target { movesBetweenRows = true }
        else { movesBetweenRows = false }
        let redrawButton = hoveredInteraction == .collapse || target == .collapse
        hoveredInteraction = target
        interactionHoverRect = rect
        interactionHoverKind = kind
        let color = kind.map(taskBallAccentColor) ?? .white
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        interactionHoverLayer.bounds = CGRect(origin: .zero, size: rect.size)
        interactionHoverLayer.position = convertToLayer(CGPoint(x: rect.midX, y: rect.midY))
        if case .ball = target {
            interactionHoverLayer.path = CGPath(ellipseIn: interactionHoverLayer.bounds, transform: nil)
        } else {
            interactionHoverLayer.path = CGPath(roundedRect: interactionHoverLayer.bounds,
                                               cornerWidth: 4, cornerHeight: 4, transform: nil)
        }
        interactionHoverLayer.fillColor = color.withAlphaComponent(0.08).cgColor
        interactionHoverLayer.strokeColor = color.withAlphaComponent(0.30).cgColor
        interactionHoverLayer.opacity = target == nil || target == .collapse ? 0 : 1
        CATransaction.commit()
        interactionHoverLayer.removeAllAnimations()
        if animated && !taskScroll.isAnimating && canAnimateTaskEffects {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = previousOpacity
            fade.toValue = interactionHoverLayer.opacity
            fade.duration = 0.14
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            interactionHoverLayer.add(fade, forKey: "hoverFade")
            if movesBetweenRows {
                let move = CABasicAnimation(keyPath: "position")
                move.fromValue = NSValue(point: previousPosition)
                move.toValue = NSValue(point: interactionHoverLayer.position)
                move.duration = 0.14
                move.timingFunction = CAMediaTimingFunction(name: .easeOut)
                interactionHoverLayer.add(move, forKey: "hoverMove")
            }
        }
        if redrawButton { needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        stopTaskScrolling()
        let point = convert(event.locationInWindow, from: nil)
        if let target = interactionTarget(at: point) {
            updateInteractionHover(at: point)
            if canAnimateTaskEffects && target != .collapse {
                let pulse = CAKeyframeAnimation(keyPath: "opacity")
                pulse.values = [1, 0.35, 1]
                pulse.keyTimes = [0, 0.35, 1]
                pulse.duration = 0.22
                interactionHoverLayer.add(pulse, forKey: "interactionPulse")
            }
            switch target {
            case .quota: onCycleRateLimit?()
            case .collapse: onToggleCollapsed?()
            case .task(let index): onOpenTask?(renderedTaskItems[index])
            case .ball(let kind):
                playTaskBallClick(for: kind,
                    reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            }
            return
        }

        guard allowsWindowDragging, let window else {
            if isCollapsed {
                onToggleCollapsed?()
                return
            }
            super.mouseDown(with: event)
            return
        }

        let initialOrigin = window.frame.origin
        window.performDrag(with: event)
        if window.frame.origin != initialOrigin {
            onWindowDragCompleted?()
        } else if isCollapsed {
            onToggleCollapsed?()
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isCollapsed {
            addCursorRect(
                bounds,
                cursor: allowsWindowDragging ? .openHand : .pointingHand
            )
            return
        }
        if allowsWindowDragging {
            addCursorRect(bounds, cursor: .openHand)
        }
        let bodyRect = panelBodyRect()
        if usesLayeredTaskBalls {
            for kind in taskBallViews.keys {
                guard let center = taskBallCenter(for: kind) else { continue }
                addCursorRect(CGRect(x: center.x - 16, y: center.y - 16, width: 32, height: 32),
                              cursor: .pointingHand)
            }
        }
        addCursorRect(
            hideButtonRect(in: bodyRect),
            cursor: .pointingHand
        )
        if panelConfig.widgets.codexQuota,
           quotaPresentation?.hasSwitchableRateLimits == true
        {
            addCursorRect(
                quotaValueRect(in: bodyRect),
                cursor: .pointingHand
            )
        }
        for (index, item) in renderedTaskItems.enumerated()
            where item.target != nil
        {
            addCursorRect(
                presentedTaskRowRect(index: index, in: bodyRect)
                    .intersection(taskListViewport(in: bodyRect)),
                cursor: .pointingHand
            )
        }
    }

    private func panelBodyRect() -> NSRect {
        switch pointerSide {
        case .left:
            let x = panelVerticalCanvasInset + panelPointerLength - 1
            return NSRect(
                x: x,
                y: panelVerticalCanvasInset,
                width: bounds.width - x - panelHorizontalCanvasInset,
                height: bounds.height - panelVerticalCanvasInset * 2
            )
        case .right:
            return NSRect(
                x: panelHorizontalCanvasInset,
                y: panelVerticalCanvasInset,
                width: bounds.width - panelHorizontalCanvasInset - panelVerticalCanvasInset - panelPointerLength + 1,
                height: bounds.height - panelVerticalCanvasInset * 2
            )
        case .bottom:
            return NSRect(
                x: panelHorizontalCanvasInset,
                y: panelVerticalCanvasInset,
                width: bounds.width - panelHorizontalCanvasInset * 2,
                height: bounds.height - panelVerticalCanvasInset * 2 - panelPointerLength + 1
            )
        }
    }

    private func hideButtonRect(in bodyRect: NSRect) -> NSRect {
        NSRect(x: bodyRect.maxX - 48, y: bodyRect.minY + 7, width: 38, height: 18)
    }

    private func quotaValueRect(in bodyRect: NSRect) -> NSRect {
        let contentX = bodyRect.minX + 14
        let contentWidth = bodyRect.width - 28
        return quotaValueRect(
            bodyMinY: bodyRect.minY,
            x: contentX,
            width: contentWidth
        )
    }

    private func quotaValueRect(
        bodyMinY: CGFloat,
        x: CGFloat,
        width: CGFloat
    ) -> NSRect {
        let valueStart = x + 56
        let valueRight = x + width - 48
        return NSRect(
            x: valueStart,
            y: bodyMinY + 10,
            width: max(0, valueRight - valueStart),
            height: 16
        )
    }

    private func draw(
        presentation: QuotaPresentation,
        bodyMinY: CGFloat,
        x: CGFloat,
        width: CGFloat
    ) {
        let top = bodyMinY + 10
        let valueRect = quotaValueRect(
            bodyMinY: bodyMinY,
            x: x,
            width: width
        )

        drawText(
            presentation.sourceName,
            in: NSRect(x: x, y: top, width: 52, height: 16),
            font: .systemFont(ofSize: 10.8, weight: .semibold),
            color: NSColor.white.withAlphaComponent(0.88)
        )
        let topValueText: String?
        if presentation.showsInlineUsageMetrics {
            topValueText = presentation.progressPercent.map {
                let percent = max(0, min(100, $0))
                if let option = presentation.selectedRateLimitOption {
                    return "\(option.compactDisplayName)·剩余\(percent)%"
                }
                return "剩余 \(percent)%"
            }
        } else {
            topValueText = presentation.valueText
        }
        if let topValueText {
            drawText(
                topValueText,
                in: valueRect,
                font: .monospacedDigitSystemFont(ofSize: 10.8, weight: .semibold),
                color: quotaValueColor(for: presentation),
                alignment: .right
            )
        }

        if let rawPercent = presentation.progressPercent {
            let percent = max(0, min(100, rawPercent))
            let trackRect = NSRect(x: x, y: top + 55, width: width, height: 4)
            let track = NSBezierPath(
                roundedRect: trackRect,
                xRadius: 2,
                yRadius: 2
            )
            NSColor.white.withAlphaComponent(0.17).setFill()
            track.fill()

            let fillWidth = percent == 0
                ? 0 : min(trackRect.width, max(3, trackRect.width * CGFloat(percent) / 100))
            if fillWidth > 0 {
                let fill = NSBezierPath(
                    roundedRect: NSRect(
                        x: x,
                        y: top + 55,
                        width: fillWidth,
                        height: 4
                    ),
                    xRadius: 2,
                    yRadius: 2
                )
                progressColor(for: percent).setFill()
                fill.fill()
            }
        }

        if presentation.showsInlineUsageMetrics {
            drawInlineUsageMetrics(
                presentation,
                in: NSRect(x: x, y: top + 64, width: width, height: 14)
            )
        } else {
            let dailyTokenWidth = presentation.dailyTokenText == nil
                ? 0 : min(92, width * 0.46)
            let detailWidth = dailyTokenWidth == 0
                ? width : max(0, width - dailyTokenWidth - 8)
            drawText(
                presentation.detailText,
                in: NSRect(x: x, y: top + 64, width: detailWidth, height: 14),
                font: .systemFont(ofSize: 9.2, weight: .regular),
                color: NSColor.white.withAlphaComponent(0.72)
            )
            if let dailyTokenText = presentation.dailyTokenText {
                drawMetricText(
                    dailyTokenText,
                    in: NSRect(
                        x: x + width - dailyTokenWidth,
                        y: top + 64,
                        width: dailyTokenWidth,
                        height: 14
                    ),
                    valueColor: NSColor(
                        calibratedRed: 1.0,
                        green: 0.34,
                        blue: 0.39,
                        alpha: 1
                    ),
                    alignment: .right,
                    fontSize: 9.2
                )
            }
        }
    }

    private func drawInlineUsageMetrics(
        _ presentation: QuotaPresentation,
        in rect: NSRect
    ) {
        let gap: CGFloat = 3
        let tokenWidth = floor((rect.width - gap * 2) * 0.30)
        let usedWidth = floor((rect.width - gap * 2) * 0.38)
        let remainingWidth = rect.width - gap * 2 - tokenWidth - usedWidth
        let tokenText = (presentation.dailyTokenText ?? "今日Token --")
            .replacingOccurrences(of: "今日Token ", with: "Token ")
        let usedText = presentation.detailText.isEmpty
            ? "今日已用 --" : presentation.detailText

        drawMetricText(
            tokenText,
            in: NSRect(
                x: rect.minX,
                y: rect.minY,
                width: tokenWidth,
                height: rect.height
            ),
            valueColor: NSColor(
                calibratedRed: 1.0,
                green: 0.34,
                blue: 0.39,
                alpha: 1
            ),
            alignment: .left,
            fontSize: 8.2
        )
        drawMetricText(
            usedText,
            in: NSRect(
                x: rect.minX + tokenWidth + gap,
                y: rect.minY,
                width: usedWidth,
                height: rect.height
            ),
            valueColor: NSColor(
                calibratedRed: 1.0,
                green: 0.63,
                blue: 0.20,
                alpha: 1
            ),
            alignment: .center,
            fontSize: 8.2
        )
        drawMetricText(
            presentation.valueText,
            in: NSRect(
                x: rect.maxX - remainingWidth,
                y: rect.minY,
                width: remainingWidth,
                height: rect.height
            ),
            valueColor: NSColor(
                calibratedRed: 0.24,
                green: 0.86,
                blue: 0.58,
                alpha: 1
            ),
            alignment: .right,
            fontSize: 8.2
        )
    }

    private func drawMetricText(
        _ text: String,
        in rect: NSRect,
        valueColor: NSColor,
        alignment: NSTextAlignment,
        fontSize: CGFloat
    ) {
        let separator = " "
        guard let separatorRange = text.range(of: separator) else {
            drawText(
                text,
                in: rect,
                font: .systemFont(ofSize: fontSize, weight: .semibold),
                color: valueColor,
                alignment: alignment
            )
            return
        }

        let label = String(text[..<separatorRange.lowerBound])
        let value = String(text[separatorRange.upperBound...])
        let labelFont = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)
        let labelWidth = ceil((label as NSString).size(withAttributes: [.font: labelFont]).width)
        let valueWidth = ceil((value as NSString).size(withAttributes: [.font: valueFont]).width)
        let spacing: CGFloat = 2
        let contentWidth = labelWidth + spacing + valueWidth
        let startX: CGFloat
        switch alignment {
        case .right:
            startX = max(rect.minX, rect.maxX - contentWidth)
        case .center:
            startX = max(rect.minX, rect.midX - contentWidth / 2)
        default:
            startX = rect.minX
        }

        drawText(
            label,
            in: NSRect(x: startX, y: rect.minY, width: labelWidth, height: rect.height),
            font: labelFont,
            color: NSColor.white.withAlphaComponent(0.96)
        )
        drawText(
            value,
            in: NSRect(
                x: startX + labelWidth + spacing,
                y: rect.minY,
                width: valueWidth,
                height: rect.height
            ),
            font: valueFont,
            color: valueColor
        )
    }

    private func quotaValueColor(
        for presentation: QuotaPresentation
    ) -> NSColor {
        quotaColor(for: quotaDisplayTone(for: presentation))
    }

    private func quotaColor(for tone: QuotaDisplayTone) -> NSColor {
        switch tone {
        case .danger:
            return NSColor(
                calibratedRed: 1.0,
                green: 0.34,
                blue: 0.39,
                alpha: 1
            )
        case .warning:
            return NSColor(
                calibratedRed: 1.0,
                green: 0.70,
                blue: 0.22,
                alpha: 1
            )
        case .normal:
            return NSColor(
                calibratedRed: 0.22,
                green: 0.60,
                blue: 1.0,
                alpha: 1
            )
        }
    }

    private func drawFiveBallBand(_ image: NSImage, in destinationRect: NSRect) {
        let imageSize = image.size
        guard imageSize.width > 0, imageSize.height > 0 else { return }

        // 原图是竖版海报；中间 32% 只包含黑底五颗角色球，两条 MAYDAY 文字在裁剪区外。
        // 这个裁剪比例也更接近额度面板的横向尺寸。
        let sourceRect = NSRect(
            x: 0,
            y: imageSize.height * 0.34,
            width: imageSize.width,
            height: imageSize.height * 0.32
        )

        let imageRect = NSRect(
            x: destinationRect.minX,
            y: destinationRect.minY,
            width: destinationRect.width,
            height: min(93, destinationRect.height)
        )

        image.draw(
            in: imageRect,
            from: sourceRect,
            operation: .sourceOver,
            fraction: 1,
            respectFlipped: true,
            hints: [.interpolation: NSImageInterpolation.high]
        )
    }

    private func drawCollapsedTaskIndicator(
        kind: TaskProgressKind,
        in bodyRect: NSRect
    ) {
        guard kind != .idle else { return }
        let color = taskAttentionColor(for: kind)
        let dotRect = NSRect(
            x: bodyRect.minX + 6,
            y: bodyRect.midY - 2.5,
            width: 5,
            height: 5
        )
        color.withAlphaComponent(0.24).setFill()
        NSBezierPath(ovalIn: dotRect.insetBy(dx: -2, dy: -2)).fill()
        color.setFill()
        NSBezierPath(ovalIn: dotRect).fill()
    }

    private func drawTaskProgressItem(
        _ item: TaskProgressItem,
        y: CGFloat,
        separatorY: CGFloat,
        contentX: CGFloat,
        contentWidth: CGFloat
    ) {
        let separator = NSBezierPath()
        separator.move(to: NSPoint(x: contentX, y: separatorY))
        separator.line(to: NSPoint(
            x: contentX + contentWidth,
            y: separatorY
        ))
        NSColor.white.withAlphaComponent(0.13).setStroke()
        separator.lineWidth = 0.75
        separator.stroke()

        let color = taskProgressColor(for: item.kind)
        let urgent = item.kind == .waitingForInput || item.kind == .failed
        if urgent {
            let band = NSRect(x: contentX - 4, y: separatorY + 1,
                              width: contentWidth + 8, height: taskProgressRowHeight - 2)
            color.withAlphaComponent(0.095).setFill()
            NSBezierPath(roundedRect: band, xRadius: 4, yRadius: 4).fill()
        }
        let taskIcon: NSImage?
        switch item.kind {
        case .running:
            taskIcon = runningTaskIcon
        case .waitingForInput:
            taskIcon = waitingTaskIcon
        case .completed:
            taskIcon = completedTaskIcon
        case .failed:
            taskIcon = failedTaskIcon
        case .reading, .idle:
            taskIcon = nil
        }

        let usesStatusIcon = taskIcon != nil
        if let taskIcon {
            let iconRect = NSRect(
                x: contentX - 2,
                y: y,
                width: 20,
                height: 15
            )
            taskIcon.draw(
                in: iconRect,
                from: NSRect(origin: .zero, size: taskIcon.size),
                operation: .sourceOver,
                fraction: 1,
                respectFlipped: true,
                hints: [.interpolation: NSImageInterpolation.high]
            )
            drawTaskStatusBadge(for: item.kind, iconRect: iconRect)
        } else {
            let dot = NSBezierPath(ovalIn: NSRect(
                x: contentX,
                y: y + 4,
                width: 7,
                height: 7
            ))
            color.setFill()
            dot.fill()
        }

        let titleOffset: CGFloat = usesStatusIcon ? 22 : 13
        let titleReservedWidth: CGFloat = usesStatusIcon ? 89 : 80
        drawText(
            item.title,
            in: NSRect(
                x: contentX + titleOffset,
                y: y,
                width: contentWidth - titleReservedWidth,
                height: 15
            ),
            font: .systemFont(
                ofSize: 10,
                weight: urgent ? .semibold : .medium
            ),
            color: NSColor.white.withAlphaComponent(urgent ? 1 : 0.90)
        )
    }

    private func drawTaskStatusBadge(
        for kind: TaskProgressKind,
        iconRect: NSRect
    ) {
        guard kind != .completed && kind != .failed else { return }

        let badgeRect = NSRect(
            x: iconRect.minX + 10.6,
            y: iconRect.minY + 0.4,
            width: 8.4,
            height: 8.4
        )
        let badge = NSBezierPath(ovalIn: badgeRect)
        switch kind {
        case .running:
            // GIF 子视图只刷新角标；静态帧用于预览和资源加载失败回退。
            NSColor(
                calibratedRed: 0.12,
                green: 0.46,
                blue: 0.96,
                alpha: 1
            ).setFill()
            badge.fill()
            drawStaticRunningArrow(in: badgeRect)
        case .waitingForInput:
            NSColor(
                calibratedRed: 1.0,
                green: 0.76,
                blue: 0.10,
                alpha: 1
            ).setFill()
            badge.fill()
            drawText(
                "?",
                in: badgeRect.offsetBy(dx: 0, dy: -0.4),
                font: .systemFont(ofSize: 7.2, weight: .heavy),
                color: .white,
                alignment: .center
            )
        case .reading, .completed, .failed, .idle:
            break
        }
    }

    private func drawStaticRunningArrow(in badgeRect: NSRect) {
        let center = NSPoint(x: badgeRect.midX, y: badgeRect.midY)
        let radius = badgeRect.width * 0.31
        let rotation: CGFloat = 0
        let start: CGFloat = rotation - .pi * 0.40
        let sweep: CGFloat = .pi * 1.56
        let segments = 18
        let arc = NSBezierPath()
        for index in 0...segments {
            let angle = start + sweep * CGFloat(index) / CGFloat(segments)
            let point = NSPoint(
                x: center.x + cos(angle) * radius,
                y: center.y + sin(angle) * radius
            )
            if index == 0 {
                arc.move(to: point)
            } else {
                arc.line(to: point)
            }
        }
        NSColor.white.setStroke()
        arc.lineWidth = 1.05
        arc.lineCapStyle = .round
        arc.stroke()

        let end = start + sweep
        let tip = NSPoint(
            x: center.x + cos(end) * radius,
            y: center.y + sin(end) * radius
        )
        let tangent = NSPoint(x: -sin(end), y: cos(end))
        let normal = NSPoint(x: -tangent.y, y: tangent.x)
        let base = NSPoint(
            x: tip.x - tangent.x * 1.6,
            y: tip.y - tangent.y * 1.6
        )
        let head = NSBezierPath()
        head.move(to: tip)
        head.line(to: NSPoint(
            x: base.x + normal.x * 0.72,
            y: base.y + normal.y * 0.72
        ))
        head.line(to: NSPoint(
            x: base.x - normal.x * 0.72,
            y: base.y - normal.y * 0.72
        ))
        head.close()
        NSColor.white.setFill()
        head.fill()
    }

    private func drawMarketPriceRow(
        symbol: String,
        iconText: String,
        iconColor: NSColor,
        price: Double?,
        direction: Int,
        statusText: String,
        y: CGFloat,
        separatorY: CGFloat,
        contentX: CGFloat,
        contentWidth: CGFloat
    ) {
        let separator = NSBezierPath()
        separator.move(to: NSPoint(x: contentX, y: separatorY))
        separator.line(to: NSPoint(x: contentX + contentWidth, y: separatorY))
        NSColor.white.withAlphaComponent(0.13).setStroke()
        separator.lineWidth = 0.75
        separator.stroke()

        let iconRect = NSRect(x: contentX, y: y, width: 15, height: 15)
        let icon = NSBezierPath(ovalIn: iconRect)
        iconColor.setFill()
        icon.fill()
        drawText(
            iconText,
            in: NSRect(x: iconRect.minX, y: iconRect.minY + 0.5, width: iconRect.width, height: 14),
            font: .systemFont(ofSize: 10.2, weight: .bold),
            color: .white,
            alignment: .center
        )

        drawText(
            symbol,
            in: NSRect(x: contentX + 20, y: y, width: 62, height: 15),
            font: .systemFont(ofSize: 9.6, weight: .semibold),
            color: NSColor.white.withAlphaComponent(0.78)
        )

        if let price {
            let formattedPrice = Self.marketPriceFormatter.string(from: NSNumber(value: price)) ?? "--"
            drawText(
                formattedPrice,
                in: NSRect(x: contentX + 78, y: y - 1.5, width: 76, height: 17),
                font: .monospacedDigitSystemFont(ofSize: 11.4, weight: .bold),
                color: marketPriceColor(direction: direction),
                alignment: .right
            )
        } else {
            drawText(
                "--",
                in: NSRect(x: contentX + 78, y: y - 1.5, width: 76, height: 17),
                font: .monospacedDigitSystemFont(ofSize: 11.4, weight: .bold),
                color: NSColor.white.withAlphaComponent(0.70),
                alignment: .right
            )
        }

        drawText(
            statusText,
            in: NSRect(x: contentX + 158, y: y + 1, width: contentWidth - 158, height: 14),
            font: .systemFont(ofSize: 8.3, weight: .regular),
            color: NSColor.white.withAlphaComponent(0.54),
            alignment: .right
        )
    }

    private func drawStockMarketHeader(
        y: CGFloat,
        separatorY: CGFloat,
        contentX: CGFloat,
        contentWidth: CGFloat
    ) {
        let separator = NSBezierPath()
        separator.move(to: NSPoint(x: contentX, y: separatorY))
        separator.line(to: NSPoint(x: contentX + contentWidth, y: separatorY))
        NSColor.white.withAlphaComponent(0.17).setStroke()
        separator.lineWidth = 0.75
        separator.stroke()

        // 旧缓存没有来源字段，均来自东方财富。
        let sources = Set(stockQuotePresentations.compactMap(\.quote).map { $0.source ?? .eastMoney })
        let provider = sources.count > 1 ? "东财＋腾讯" : (sources.contains(.tencent) ? "腾讯行情" : "东方财富")
        drawText(
            "A股 · \(provider)",
            in: NSRect(x: contentX, y: y + 1, width: 90, height: 14),
            font: .systemFont(ofSize: 8.8, weight: .semibold),
            color: NSColor.white.withAlphaComponent(0.70)
        )
        let stateColor = stockMarketStateColor(stockMarketState)
        drawSystemSymbol(
            named: stockMarketState.symbolName,
            in: NSRect(x: contentX + 91, y: y + 1, width: 11, height: 11),
            color: stateColor
        )
        drawText(
            stockMarketState.text,
            in: NSRect(x: contentX + 105, y: y + 1, width: 53, height: 14),
            font: .systemFont(ofSize: 8.2, weight: .medium),
            color: stateColor
        )
        drawText(
            stockUpdatedText,
            in: NSRect(
                x: contentX + 158,
                y: y + 1,
                width: contentWidth - 158,
                height: 14
            ),
            font: .monospacedDigitSystemFont(ofSize: 7.8, weight: .regular),
            color: NSColor.white.withAlphaComponent(0.50),
            alignment: .right
        )
    }

    private func drawStockQuoteRow(
        _ presentation: StockQuotePresentation,
        y: CGFloat,
        separatorY: CGFloat,
        contentX: CGFloat,
        contentWidth: CGFloat
    ) {
        let separator = NSBezierPath()
        separator.move(to: NSPoint(x: contentX, y: separatorY))
        separator.line(to: NSPoint(x: contentX + contentWidth, y: separatorY))
        NSColor.white.withAlphaComponent(0.11).setStroke()
        separator.lineWidth = 0.75
        separator.stroke()

        let isDimmed = stockMarketState.dimsQuotes
            || presentation.isCached
            || presentation.isOffline
        let alpha: CGFloat = isDimmed ? 0.68 : 1
        let detailWidth: CGFloat = 43
        let detailX = contentX + contentWidth - detailWidth
        let priceX = contentX + 74
        let priceWidth = max(0, detailX - priceX - 4)
        let iconRect = NSRect(x: contentX, y: y, width: 15, height: 15)
        stockBadgeColor(for: presentation).withAlphaComponent(alpha).setFill()
        NSBezierPath(ovalIn: iconRect).fill()
        drawText(
            presentation.badge,
            in: NSRect(
                x: iconRect.minX,
                y: iconRect.minY + 0.7,
                width: iconRect.width,
                height: 13
            ),
            font: .systemFont(
                ofSize: presentation.badge.count > 1 ? 7.2 : 9.2,
                weight: .bold
            ),
            color: NSColor.white.withAlphaComponent(alpha),
            alignment: .center
        )
        drawText(
            presentation.displayName,
            in: NSRect(x: contentX + 20, y: y, width: 58, height: 15),
            font: .systemFont(ofSize: 9.2, weight: .semibold),
            color: NSColor.white.withAlphaComponent(0.80 * alpha)
        )

        if let quote = presentation.quote {
            let formatted = Self.marketPriceFormatter.string(
                from: NSNumber(value: quote.latest)
            ) ?? "--"
            drawText(
                formatted,
                in: NSRect(x: priceX, y: y - 1.5, width: priceWidth, height: 17),
                font: .monospacedDigitSystemFont(ofSize: 10.6, weight: .bold),
                color: marketPriceColor(direction: presentation.direction)
                    .withAlphaComponent(alpha),
                alignment: .right
            )
            let detail = presentation.isOffline || presentation.isCached
                ? stockQuoteTime(quote.fetchedAt)
                : String(format: "%+.2f%%", quote.changePercent)
            drawText(
                detail,
                in: NSRect(
                    x: detailX,
                    y: y + 1,
                    width: detailWidth,
                    height: 14
                ),
                font: .monospacedDigitSystemFont(ofSize: 8.4, weight: .semibold),
                color: presentation.isOffline || presentation.isCached
                    ? NSColor.white.withAlphaComponent(0.48)
                    : marketPriceColor(direction: presentation.direction)
                        .withAlphaComponent(alpha),
                alignment: .right
            )
        } else {
            drawText(
                "--",
                in: NSRect(x: priceX, y: y - 1.5, width: priceWidth, height: 17),
                font: .monospacedDigitSystemFont(ofSize: 10.6, weight: .bold),
                color: NSColor.white.withAlphaComponent(0.62),
                alignment: .right
            )
            drawText(
                presentation.isOffline ? (stockMarketState == .offline ? "离线" : "待更新") : "读取中",
                in: NSRect(
                    x: detailX,
                    y: y + 1,
                    width: detailWidth,
                    height: 14
                ),
                font: .systemFont(ofSize: 8.2, weight: .regular),
                color: NSColor.white.withAlphaComponent(0.48),
                alignment: .right
            )
        }
    }

    private func drawSystemSymbol(
        named name: String,
        in rect: NSRect,
        color: NSColor
    ) {
        let base = NSImage.SymbolConfiguration(pointSize: 9, weight: .medium)
        let tinted = base.applying(
            NSImage.SymbolConfiguration(hierarchicalColor: color)
        )
        guard let image = NSImage(
            systemSymbolName: name,
            accessibilityDescription: stockMarketState.text
        )?.withSymbolConfiguration(tinted) else { return }
        image.draw(in: rect)
    }

    private func stockBadgeColor(
        for presentation: StockQuotePresentation
    ) -> NSColor {
        if presentation.badge == "创" {
            return NSColor(
                calibratedRed: 0.56,
                green: 0.38,
                blue: 0.88,
                alpha: 1
            )
        }
        if presentation.configuration.secid.hasPrefix("1.") {
            return NSColor(
                calibratedRed: 0.84,
                green: 0.36,
                blue: 0.29,
                alpha: 1
            )
        }
        return NSColor(
            calibratedRed: 0.25,
            green: 0.48,
            blue: 0.84,
            alpha: 1
        )
    }

    private func stockMarketStateColor(
        _ state: StockMarketDisplayState
    ) -> NSColor {
        switch state {
        case .trading:
            return NSColor(calibratedRed: 0.20, green: 0.72, blue: 1, alpha: 1)
        case .stale, .retrying:
            return NSColor(calibratedRed: 1, green: 0.72, blue: 0.20, alpha: 1)
        case .offline:
            return NSColor(calibratedRed: 1, green: 0.55, blue: 0.33, alpha: 1)
        default:
            return NSColor.white.withAlphaComponent(0.58)
        }
    }

    private func taskProgressColor(for kind: TaskProgressKind) -> NSColor {
        taskAttentionColor(for: kind)
    }

    private func marketPriceColor(direction: Int) -> NSColor {
        switch direction {
        case 1:
            return NSColor(calibratedRed: 1.0, green: 0.39, blue: 0.43, alpha: 1)
        case -1:
            return NSColor(calibratedRed: 0.24, green: 0.86, blue: 0.58, alpha: 1)
        default:
            return NSColor.white.withAlphaComponent(0.94)
        }
    }

    private func progressColor(for remaining: Int) -> NSColor {
        quotaColor(for: quotaDisplayTone(remainingPercent: remaining))
    }

    private func drawText(
        _ text: String,
        in rect: NSRect,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment = .left
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byTruncatingTail
        (text as NSString).draw(
            in: rect,
            withAttributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
                .shadow: Self.textShadow,
            ]
        )
    }

    private static let textShadow: NSShadow = {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.72)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = NSSize(width: 0, height: 1)
        return shadow
    }()

    private static let marketPriceFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        formatter.usesGroupingSeparator = true
        return formatter
    }()
}
