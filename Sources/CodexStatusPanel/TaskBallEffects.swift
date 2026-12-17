import AppKit
import QuartzCore

struct TaskBallEffectProfile {
    let orbitDuration: CFTimeInterval
    let breathDuration: CFTimeInterval
    let peakGlow: Float
    let reversesOrbit: Bool
}

func taskBallEffectProfile(for kind: TaskProgressKind) -> TaskBallEffectProfile {
    switch kind {
    case .reading:
        return TaskBallEffectProfile(orbitDuration: 5.2, breathDuration: 3.2,
                                     peakGlow: 0.48, reversesOrbit: true)
    case .running:
        return TaskBallEffectProfile(orbitDuration: 2.8, breathDuration: 2.2,
                                     peakGlow: 0.62, reversesOrbit: false)
    case .waitingForInput:
        return TaskBallEffectProfile(orbitDuration: 3.4, breathDuration: 2.6,
                                     peakGlow: 0.72, reversesOrbit: false)
    case .failed:
        return TaskBallEffectProfile(orbitDuration: 6.2, breathDuration: 4.8,
                                     peakGlow: 0.66, reversesOrbit: true)
    case .completed:
        return TaskBallEffectProfile(orbitDuration: 4.6, breathDuration: 3.6,
                                     peakGlow: 0.48, reversesOrbit: false)
    case .idle:
        return TaskBallEffectProfile(orbitDuration: 0, breathDuration: 0,
                                     peakGlow: 0, reversesOrbit: false)
    }
}

func taskBallAccentColor(for kind: TaskProgressKind) -> NSColor {
    switch kind {
    case .reading:
        return NSColor(calibratedRed: 1, green: 0.38, blue: 0.77, alpha: 1)
    case .running:
        return NSColor(calibratedRed: 0.16, green: 0.72, blue: 1, alpha: 1)
    case .waitingForInput:
        return NSColor(calibratedRed: 1, green: 0.66, blue: 0.16, alpha: 1)
    case .failed:
        return NSColor(calibratedRed: 1, green: 0.27, blue: 0.34, alpha: 1)
    case .completed:
        return NSColor(calibratedRed: 0.24, green: 0.92, blue: 0.58, alpha: 1)
    case .idle:
        return .white
    }
}

func taskBallParticlePosition(
    for kind: TaskProgressKind, index: Int, progress: CGFloat
) -> CGPoint {
    let startRadius: CGFloat
    let sweep: CGFloat
    switch kind {
    case .reading: (startRadius, sweep) = (11, -.pi * 0.85)
    case .running: (startRadius, sweep) = (14, .pi * 1.2)
    case .waitingForInput: (startRadius, sweep) = (10, .pi * 0.12)
    case .failed: (startRadius, sweep) = (9, -.pi * 0.18)
    case .completed, .idle: return CGPoint(x: 21, y: 21)
    }
    let radius = startRadius + (19 - startRadius) * progress
    let angle = CGFloat(index) * .pi * 2 / 12 + sweep * progress
    return CGPoint(x: 21 + cos(angle) * radius, y: 21 + sin(angle) * radius)
}

struct TaskBallActivity: Equatable {
    let counts: [TaskProgressKind: Int]
    let overflowCount: Int
    let dominantKind: TaskProgressKind

    init(items: [TaskProgressItem], visibleCount: Int) {
        self.init(uniqueItems: TaskProgressSnapshot.uniqueItems(items), visibleCount: visibleCount)
    }

    init(uniqueItems logicalItems: [TaskProgressItem], visibleCount: Int) {
        counts = Dictionary(grouping: logicalItems.filter { $0.kind != .idle },
                            by: \.kind).mapValues(\.count)
        overflowCount = max(0, logicalItems.count - visibleCount)
        dominantKind = dominantTaskProgressKind(in: logicalItems)
    }
}

struct TaskCelebrationLifetime {
    private(set) var deadline: CFTimeInterval?

    mutating func start(at time: CFTimeInterval) -> Bool {
        guard !isActive(at: time) else { return false }
        deadline = time + taskCompletionCelebrationProfile.totalDuration
        return true
    }

    func isActive(at time: CFTimeInterval) -> Bool {
        deadline.map { time < $0 } ?? false
    }

    mutating func stop() {
        deadline = nil
    }
}

// All ornaments use the visible asset's alpha bounds, not its transparent canvas.
func taskBallVisibleUnitRect(in image: NSImage) -> CGRect? {
    guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    else { return nil }
    let bitmap = NSBitmapImageRep(cgImage: cgImage)
    var minX = bitmap.pixelsWide
    var minY = bitmap.pixelsHigh
    var maxX = -1
    var maxY = -1
    for y in 0..<bitmap.pixelsHigh {
        for x in 0..<bitmap.pixelsWide {
            guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0
            else { continue }
            minX = min(minX, x)
            minY = min(minY, y)
            maxX = max(maxX, x)
            maxY = max(maxY, y)
        }
    }
    guard maxX >= minX, maxY >= minY else { return nil }
    return CGRect(
        x: CGFloat(minX) / CGFloat(bitmap.pixelsWide),
        y: CGFloat(minY) / CGFloat(bitmap.pixelsHigh),
        width: CGFloat(maxX - minX + 1) / CGFloat(bitmap.pixelsWide),
        height: CGFloat(maxY - minY + 1) / CGFloat(bitmap.pixelsHigh)
    )
}

func taskBallVisualCenterUnitPoint(in image: NSImage) -> CGPoint? {
    guard let rect = taskBallVisibleUnitRect(in: image) else { return nil }
    return CGPoint(x: rect.midX, y: rect.midY)
}

final class TaskBallEnergyLayers {
    let root = CALayer()
    private let glow = CAGradientLayer()
    private let orbit = CAGradientLayer()
    private let orbitMask = CAShapeLayer()
    private let counterOrbit = CAShapeLayer()
    private let satellites = CALayer()
    private let particles = CALayer()
    private let countBadge = CALayer()
    private let countLabel = CATextLayer()
    private var currentKind = TaskProgressKind.idle
    private var animated = false

    init() {
        root.masksToBounds = false
        glow.type = .radial
        glow.startPoint = CGPoint(x: 0.5, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 1)
        orbit.type = .conic
        orbit.startPoint = CGPoint(x: 0.5, y: 0.5)
        orbit.endPoint = CGPoint(x: 0.5, y: 0)
        orbit.mask = orbitMask
        orbitMask.fillColor = NSColor.clear.cgColor
        orbitMask.strokeColor = NSColor.white.cgColor
        orbitMask.lineWidth = 1.1
        counterOrbit.fillColor = NSColor.clear.cgColor
        counterOrbit.lineWidth = 0.65
        counterOrbit.lineDashPattern = [3, 6, 1, 6]
        for index in 0..<2 {
            let dot = CALayer()
            let size: CGFloat = index == 0 ? 2.6 : 1.6
            dot.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            dot.cornerRadius = size / 2
            dot.position = CGPoint(x: 21, y: index == 0 ? 5.5 : 36.5)
            dot.backgroundColor = NSColor.white.cgColor
            dot.shadowOffset = .zero
            dot.shadowRadius = 2
            dot.shadowOpacity = 0.9
            satellites.addSublayer(dot)
        }
        for _ in 0..<12 {
            let particle = CAGradientLayer()
            particle.startPoint = CGPoint(x: 0, y: 0.5)
            particle.endPoint = CGPoint(x: 1, y: 0.5)
            particle.shadowOffset = .zero
            particle.shadowRadius = 1.8
            particle.shadowOpacity = 0.85
            particles.addSublayer(particle)
        }
        particles.opacity = 0
        countBadge.borderWidth = 1
        countBadge.borderColor = NSColor.black.withAlphaComponent(0.75).cgColor
        countBadge.addSublayer(countLabel)
        countLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 7.5, weight: .semibold)
        countLabel.fontSize = 7.5
        countLabel.alignmentMode = .center
        countLabel.foregroundColor = NSColor.white.cgColor
        countLabel.contentsScale = 2
        [glow, counterOrbit, orbit, satellites, particles, countBadge].forEach(root.addSublayer)
        root.opacity = 0
    }

    func layout(center: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.bounds = CGRect(x: 0, y: 0, width: 42, height: 42)
        root.position = center
        // Setting frame on a rotated layer changes its local bounds and shifts its paths.
        for layer in [glow, orbit, counterOrbit, satellites, particles] {
            layer.bounds = root.bounds
            layer.position = CGPoint(x: root.bounds.midX, y: root.bounds.midY)
        }
        orbitMask.bounds = orbit.bounds
        orbitMask.position = CGPoint(x: orbit.bounds.midX, y: orbit.bounds.midY)
        orbitMask.path = CGPath(ellipseIn: root.bounds.insetBy(dx: 5.5, dy: 5.5),
                                transform: nil)
        counterOrbit.path = CGPath(ellipseIn: root.bounds.insetBy(dx: 3, dy: 3),
                                   transform: nil)
        countBadge.position = CGPoint(x: 33, y: 33)
        CATransaction.commit()
    }

    func update(kind: TaskProgressKind, count: Int, emphasized: Bool, animated: Bool) {
        let nextKind: TaskProgressKind = count > 0 ? kind : .idle
        let needsStyleUpdate = currentKind != nextKind
        let needsRestart = needsStyleUpdate || self.animated != animated
        if needsRestart { stopAnimations() }
        currentKind = nextKind
        self.animated = animated
        let color = taskBallAccentColor(for: kind)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.opacity = count > 0 ? (emphasized ? 1 : 0.72) : 0
        if needsStyleUpdate {
            glow.colors = [color.withAlphaComponent(0.04).cgColor,
                           color.withAlphaComponent(0.48).cgColor,
                           color.withAlphaComponent(0).cgColor]
            glow.locations = [0, 0.52, 1]
            orbit.colors = [color.withAlphaComponent(0).cgColor,
                            color.withAlphaComponent(0.12).cgColor,
                            color.withAlphaComponent(0.9).cgColor,
                            NSColor.white.cgColor,
                            color.withAlphaComponent(0).cgColor,
                            color.withAlphaComponent(0.48).cgColor,
                            color.withAlphaComponent(0).cgColor]
            orbit.locations = [0, 0.24, 0.43, 0.46, 0.48, 0.82, 1]
            counterOrbit.strokeColor = color.withAlphaComponent(0.5).cgColor
            satellites.sublayers?.forEach { $0.shadowColor = color.cgColor }
            for (index, layer) in (particles.sublayers ?? []).enumerated() {
                guard let particle = layer as? CAGradientLayer else { continue }
                let bright = index.isMultiple(of: 3)
                let height: CGFloat = bright ? 1.8 : 1.2
                let length: CGFloat = kind == .waitingForInput ? 1.8 : (bright ? 4.2 : 2.8)
                particle.bounds = CGRect(x: 0, y: 0, width: length, height: height)
                particle.cornerRadius = height / 2
                particle.colors = [color.withAlphaComponent(0).cgColor, color.cgColor,
                                   (color.blended(withFraction: 0.55, of: .white) ?? color).cgColor]
                particle.locations = [0, 0.65, 1]
                particle.shadowColor = color.cgColor
                particle.shadowPath = CGPath(roundedRect: particle.bounds,
                                             cornerWidth: height / 2, cornerHeight: height / 2,
                                             transform: nil)
            }
        }
        glow.opacity = 0.4
        orbit.opacity = animated ? 0.92 : 0.52
        satellites.opacity = animated ? 1 : 0
        particles.opacity = count > 0 && animated && kind != .completed && kind != .idle ? 1 : 0
        let countText = count > 9 ? "9+" : String(count)
        if countLabel.string as? String != countText {
            countLabel.string = countText
            let width: CGFloat = count > 9 ? 16 : 11
            countBadge.bounds = CGRect(x: 0, y: 0, width: width, height: 11)
            countBadge.cornerRadius = 5.5
            let font = NSFont.monospacedDigitSystemFont(ofSize: 7.5, weight: .semibold)
            let textHeight = ceil(font.ascender - font.descender)
            countLabel.frame = CGRect(x: 0, y: (11 - textHeight) / 2,
                                      width: width, height: textHeight)
        }
        countBadge.backgroundColor = (color.blended(withFraction: 0.6, of: .black) ?? color).cgColor
        countBadge.isHidden = count < 2
        CATransaction.commit()
        guard count > 0, animated, needsRestart else { return }

        let profile = taskBallEffectProfile(for: kind)
        let direction = profile.reversesOrbit ? -1.0 : 1.0
        orbit.add(rotation(duration: profile.orbitDuration, direction: direction),
                  forKey: "energyOrbit")
        satellites.add(rotation(duration: profile.orbitDuration, direction: direction),
                       forKey: "energySatellites")
        counterOrbit.add(rotation(duration: profile.orbitDuration * 1.7,
                                  direction: -direction), forKey: "energyCounterOrbit")
        let breath = CAKeyframeAnimation(keyPath: "opacity")
        breath.values = kind == .waitingForInput
            ? [0.2, profile.peakGlow, 0.28, profile.peakGlow, 0.2]
            : [0.18, profile.peakGlow, 0.18]
        breath.keyTimes = kind == .waitingForInput ? [0, 0.18, 0.36, 0.54, 1] : [0, 0.5, 1]
        breath.duration = profile.breathDuration
        breath.repeatCount = .infinity
        breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        glow.add(breath, forKey: "energyBreath")
        if particles.opacity > 0 {
            let startTime = CACurrentMediaTime()
            for (index, particle) in (particles.sublayers ?? []).enumerated() {
                let travel = CAKeyframeAnimation(keyPath: "position")
                let path = CGMutablePath()
                for step in 0...32 {
                    let position = taskBallParticlePosition(
                        for: kind, index: index, progress: CGFloat(step) / 32
                    )
                    if step == 0 { path.move(to: position) }
                    else { path.addLine(to: position) }
                }
                travel.path = path
                travel.calculationMode = .paced
                travel.rotationMode = .rotateAuto
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = [0, 1, 0.85, 0]
                fade.keyTimes = [0, 0.12, 0.6, 1]
                let shrink = CABasicAnimation(keyPath: "transform.scale")
                shrink.fromValue = 1.15
                shrink.toValue = 0.45
                let duration = kind == .failed ? 1.6 : profile.orbitDuration * 0.55
                [travel, fade, shrink].forEach { $0.duration = duration }
                let stream = CAAnimationGroup()
                stream.animations = [travel, fade, shrink]
                stream.duration = duration
                stream.beginTime = startTime
                stream.timeOffset = duration * Double(index) / 12
                stream.repeatCount = .infinity
                particle.add(stream, forKey: "energyParticle")
            }
        }
        if kind == .failed {
            let flicker = CAKeyframeAnimation(keyPath: "opacity")
            flicker.values = [0.85, 0.25, 1, 0.35, 0.85, 0.85]
            flicker.keyTimes = [0, 0.035, 0.06, 0.09, 0.14, 1]
            flicker.duration = profile.breathDuration
            flicker.repeatCount = .infinity
            orbit.add(flicker, forKey: "energyFault")
        }
    }

    func preparePreviewFrame() {
        stopAnimations()
        guard currentKind != .idle else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glow.opacity = taskBallEffectProfile(for: currentKind).peakGlow
        orbit.transform = CATransform3DMakeRotation(.pi / 4, 0, 0, 1)
        counterOrbit.transform = CATransform3DMakeRotation(-.pi / 6, 0, 0, 1)
        satellites.transform = orbit.transform
        satellites.opacity = 1
        particles.opacity = currentKind == .completed ? 0 : 1
        for (index, particle) in (particles.sublayers ?? []).enumerated() {
            let progress = CGFloat(index % 4 + 1) / 5
            let position = taskBallParticlePosition(for: currentKind, index: index, progress: progress)
            let next = taskBallParticlePosition(for: currentKind, index: index, progress: progress + 0.01)
            particle.position = position
            particle.transform = CATransform3DMakeRotation(
                atan2(next.y - position.y, next.x - position.x), 0, 0, 1
            )
            particle.opacity = Float(0.9 - Double(index % 4) * 0.12)
        }
        CATransaction.commit()
    }

    func stopAnimations() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ([root, glow, orbit, counterOrbit, satellites, particles]
            + (particles.sublayers ?? [])).forEach {
            $0.removeAllAnimations()
            $0.transform = CATransform3DIdentity
        }
        particles.opacity = 0
        animated = false
        CATransaction.commit()
    }

    var animationCount: Int {
        ([root, glow, orbit, counterOrbit, satellites, particles]
            + (particles.sublayers ?? [])).reduce(0) {
            $0 + ($1.animationKeys()?.count ?? 0)
        }
    }

    var presentationRotation: CGFloat? { orbit.presentation()?.transform.m11 }

    var particlePositions: [CGPoint] {
        guard particles.opacity > 0 else { return [] }
        return (particles.sublayers ?? []).map { $0.presentation()?.position ?? $0.position }
    }

    private func rotation(duration: CFTimeInterval, direction: Double) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: "transform.rotation.z")
        animation.fromValue = 0
        animation.toValue = direction * .pi * 2
        animation.duration = duration
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        return animation
    }
}
