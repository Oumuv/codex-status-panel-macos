#!/usr/bin/env swift

import AppKit
import Foundation

private struct Options {
    var assetPath: String?
    var previewPath: String?
    var logicalPanelWidth = 232.0
    var alphaThreshold = 128
    var maxCenterErrorPoints = 0.5
    var maxCircleDeltaPoints = 0.5
    var energyKind: String?
    var clickKind: String?
    var referencePreviewPath: String?
}

private struct PixelImage {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let pixels: [UInt8]

    func rgba(x: Int, y: Int) -> (red: Int, green: Int, blue: Int, alpha: Int) {
        let index = y * bytesPerRow + x * 4
        return (
            Int(pixels[index]),
            Int(pixels[index + 1]),
            Int(pixels[index + 2]),
            Int(pixels[index + 3])
        )
    }
}

private struct PixelBounds {
    var minX: Int
    var minY: Int
    var maxX: Int
    var maxY: Int

    var center: CGPoint {
        CGPoint(
            x: (CGFloat(minX + maxX) + 1) / 2,
            y: (CGFloat(minY + maxY) + 1) / 2
        )
    }

    var width: Int { maxX - minX + 1 }
    var height: Int { maxY - minY + 1 }
}

private struct PixelRegion {
    let bounds: PixelBounds
    let points: [CGPoint]
}

private struct PixelCircle {
    let center: CGPoint
    let radius: CGFloat
}

private struct DetectedRing {
    let bounds: PixelBounds
    let circle: PixelCircle
}

private enum VerificationError: LocalizedError {
    case usage(String)
    case imageLoad(String)
    case pixels(String)
    case detection(String)
    case verification(String)

    var errorDescription: String? {
        switch self {
        case .usage(let message),
             .imageLoad(let message),
             .pixels(let message),
             .detection(let message),
             .verification(let message):
            return message
        }
    }
}

private let usage = """
用法：verify-task-animation-visual.swift \
  --asset <05-green.png> \
  --preview <completed-preview.png> \
  [--logical-panel-width 232] \
  [--max-center-error-pt 0.5] \
  [--max-circle-delta-pt 0.5] \
  [--energy-kind reading|running|waiting|failed|completed --reference-preview <idle.png>] \
  [--click-kind reading|running|waiting|failed|completed --reference-preview <idle.png>]
"""

private func parsePositiveDouble(_ value: String, name: String) throws -> Double {
    guard let parsed = Double(value), parsed > 0 else {
        throw VerificationError.usage("\(name) 必须是正数：\(value)\n\(usage)")
    }
    return parsed
}

private func parseOptions() throws -> Options {
    var options = Options()
    let arguments = Array(CommandLine.arguments.dropFirst())
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        if argument == "--help" || argument == "-h" {
            print(usage)
            exit(0)
        }
        guard index + 1 < arguments.count else {
            throw VerificationError.usage("参数缺少值：\(argument)\n\(usage)")
        }
        let value = arguments[index + 1]
        switch argument {
        case "--asset":
            options.assetPath = value
        case "--preview":
            options.previewPath = value
        case "--energy-kind":
            guard ["reading", "running", "waiting", "failed", "completed"].contains(value) else {
                throw VerificationError.usage("未知球体状态：\(value)")
            }
            options.energyKind = value
        case "--click-kind":
            guard ["reading", "running", "waiting", "failed", "completed"].contains(value) else {
                throw VerificationError.usage("未知点击球体：\(value)")
            }
            options.clickKind = value
        case "--reference-preview":
            options.referencePreviewPath = value
        case "--logical-panel-width":
            options.logicalPanelWidth = try parsePositiveDouble(
                value,
                name: argument
            )
        case "--max-center-error-pt":
            options.maxCenterErrorPoints = try parsePositiveDouble(
                value,
                name: argument
            )
        case "--max-circle-delta-pt":
            options.maxCircleDeltaPoints = try parsePositiveDouble(
                value,
                name: argument
            )
        default:
            throw VerificationError.usage("未知参数：\(argument)\n\(usage)")
        }
        index += 2
    }

    guard options.assetPath != nil, options.previewPath != nil else {
        throw VerificationError.usage(usage)
    }
    return options
}

private func loadPixelImage(at path: String) throws -> PixelImage {
    guard let source = NSImage(contentsOfFile: path),
          let image = source.cgImage(
              forProposedRect: nil,
              context: nil,
              hints: nil
          )
    else {
        throw VerificationError.imageLoad("无法读取图片：\(path)")
    }

    let bytesPerRow = image.width * 4
    var pixels = [UInt8](
        repeating: 0,
        count: image.height * bytesPerRow
    )
    guard let context = CGContext(
        data: &pixels,
        width: image.width,
        height: image.height,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw VerificationError.pixels("无法创建像素上下文：\(path)")
    }
    context.draw(
        image,
        in: CGRect(x: 0, y: 0, width: image.width, height: image.height)
    )
    return PixelImage(
        width: image.width,
        height: image.height,
        bytesPerRow: bytesPerRow,
        pixels: pixels
    )
}

private func bounds(
    in image: PixelImage,
    xRange: Range<Int>,
    yRange: Range<Int>,
    matching: (Int, Int, Int, Int) -> Bool
) throws -> PixelBounds {
    var result = PixelBounds(
        minX: image.width,
        minY: image.height,
        maxX: -1,
        maxY: -1
    )
    for y in yRange {
        for x in xRange {
            let pixel = image.rgba(x: x, y: y)
            guard matching(
                pixel.red,
                pixel.green,
                pixel.blue,
                pixel.alpha
            ) else { continue }
            result.minX = min(result.minX, x)
            result.minY = min(result.minY, y)
            result.maxX = max(result.maxX, x)
            result.maxY = max(result.maxY, y)
        }
    }
    guard result.maxX >= result.minX, result.maxY >= result.minY else {
        throw VerificationError.detection("没有检测到符合条件的像素区域")
    }
    return result
}

private func isCompletedBallPixel(
    red: Int,
    green: Int,
    blue: Int,
    alpha: Int
) -> Bool {
    alpha > 0
        && red > 35
        && green > 120
        && blue > 60
        && blue < 180
        && green - blue > 48
        && green - red > 60
}

private func isOuterRingPixel(
    red: Int,
    green: Int,
    blue: Int,
    alpha: Int
) -> Bool {
    alpha > 0
        && red < 80
        && green > 70
        && blue > 70
        && green - red > 45
        && blue - red > 40
        && abs(green - blue) < 45
}

private func median(_ values: [CGFloat]) -> CGFloat? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let middle = sorted.count / 2
    if sorted.count.isMultiple(of: 2) {
        return (sorted[middle - 1] + sorted[middle]) / 2
    }
    return sorted[middle]
}

private func matchingRegions(
    in image: PixelImage,
    searchX: Range<Int>,
    searchY: Range<Int>,
    matching: (Int, Int, Int, Int) -> Bool
) -> [PixelRegion] {
    var candidates = [Bool](
        repeating: false,
        count: image.width * image.height
    )
    for y in searchY {
        for x in searchX {
            let pixel = image.rgba(x: x, y: y)
            candidates[y * image.width + x] = matching(
                pixel.red, pixel.green, pixel.blue, pixel.alpha
            )
        }
    }

    var visited = [Bool](repeating: false, count: candidates.count)
    var ringRegions: [PixelRegion] = []
    for y in searchY {
        for x in searchX {
            let start = y * image.width + x
            guard candidates[start], !visited[start] else { continue }

            var queue = [start]
            var cursor = 0
            var regionBounds = PixelBounds(
                minX: x,
                minY: y,
                maxX: x,
                maxY: y
            )
            visited[start] = true
            while cursor < queue.count {
                let index = queue[cursor]
                cursor += 1
                let currentX = index % image.width
                let currentY = index / image.width
                regionBounds.minX = min(regionBounds.minX, currentX)
                regionBounds.minY = min(regionBounds.minY, currentY)
                regionBounds.maxX = max(regionBounds.maxX, currentX)
                regionBounds.maxY = max(regionBounds.maxY, currentY)

                for offsetY in -1...1 {
                    for offsetX in -1...1 where offsetX != 0 || offsetY != 0 {
                        let neighborX = currentX + offsetX
                        let neighborY = currentY + offsetY
                        guard searchX.contains(neighborX),
                              searchY.contains(neighborY)
                        else { continue }
                        let neighbor = neighborY * image.width + neighborX
                        guard candidates[neighbor], !visited[neighbor] else {
                            continue
                        }
                        visited[neighbor] = true
                        queue.append(neighbor)
                    }
                }
            }

            ringRegions.append(PixelRegion(
                bounds: regionBounds,
                points: queue.map {
                    CGPoint(
                        x: CGFloat($0 % image.width) + 0.5,
                        y: CGFloat($0 / image.width) + 0.5
                    )
                }
            ))
        }
    }
    return ringRegions
}

private func completedBallBounds(
    in image: PixelImage, searchX: Range<Int>, searchY: Range<Int>
) throws -> PixelBounds {
    // Detached glow and orbit pixels are not part of the ball's silhouette.
    guard let ball = matchingRegions(
        in: image, searchX: searchX, searchY: searchY, matching: isCompletedBallPixel
    ).max(by: { $0.points.count < $1.points.count }) else {
        throw VerificationError.detection("没有检测到绿色球体")
    }
    return ball.bounds
}

private func detectOuterRing(
    in image: PixelImage,
    searchX: Range<Int>,
    searchY: Range<Int>
) throws -> DetectedRing {
    let ringRegions = matchingRegions(
        in: image, searchX: searchX, searchY: searchY, matching: isOuterRingPixel
    ).filter { min($0.bounds.width, $0.bounds.height) >= 16 }

    guard let firstRegion = ringRegions.first else {
        throw VerificationError.detection("没有独立检测到完整的圆形外环")
    }
    let ringBounds = ringRegions.dropFirst().reduce(firstRegion.bounds) { result, region in
        PixelBounds(
            minX: min(result.minX, region.bounds.minX),
            minY: min(result.minY, region.bounds.minY),
            maxX: max(result.maxX, region.bounds.maxX),
            maxY: max(result.maxY, region.bounds.maxY)
        )
    }
    let ringPoints = ringRegions.flatMap(\.points)
    let edgeBand = max(1, Int(round(CGFloat(ringBounds.width) * 0.02)))
    let leftLimit = CGFloat(ringBounds.minX + edgeBand)
    let rightLimit = CGFloat(ringBounds.maxX - edgeBand + 1)
    guard let leftCenterY = median(
        ringPoints.filter { $0.x <= leftLimit }.map(\.y)
    ), let rightCenterY = median(
        ringPoints.filter { $0.x >= rightLimit }.map(\.y)
    ) else {
        throw VerificationError.detection("无法从外环两侧弧段计算圆心")
    }
    let circle = PixelCircle(
        center: CGPoint(
            x: ringBounds.center.x,
            y: (leftCenterY + rightCenterY) / 2
        ),
        radius: CGFloat(ringBounds.width) / 2
    )
    return DetectedRing(bounds: ringBounds, circle: circle)
}

private func format(_ value: CGFloat) -> String {
    String(format: "%.3f", Double(value))
}

private func verifyEnergyCenter(
    in image: PixelImage, reference: PixelImage, kind: String, options: Options
) throws {
    guard image.width == reference.width else {
        throw VerificationError.verification("动效与空闲预览的宽度不一致")
    }
    let scale = CGFloat(Double(image.width) / options.logicalPanelWidth)
    let fraction: Double
    switch kind {
    case "failed": fraction = 0.15
    case "running": fraction = 0.33
    case "reading": fraction = 0.51
    case "waiting": fraction = 0.69
    default: fraction = 0.86
    }
    func matches(_ r: Int, _ g: Int, _ b: Int, _ a: Int) -> Bool {
        guard a > 0 else { return false }
        switch kind {
        case "failed": return r - g > 30 && r - b > 20
        case "running": return b - r > 25 && g - r > 15 && b - g > 5
        case "reading": return r - g > 20 && b - g > 10 && b * 3 > r
        case "waiting": return r - g > 15 && g - b > 15
        default: return g - r > 20 && g - b > 15
        }
    }
    let searchStart = max(0, Int((fraction - 0.08) * Double(image.width)))
    let searchEnd = min(image.width, Int((fraction + 0.08) * Double(image.width)))
    let searchX = searchStart..<searchEnd
    let searchY = Int(30 * scale)..<min(image.height, Int(72 * scale))
    guard let body = matchingRegions(
        in: reference, searchX: searchX, searchY: searchY,
        matching: { r, g, b, a in matches(r, g, b, a) && max(r, g, b) > 150 }
    ).max(by: { $0.points.count < $1.points.count }), body.points.count > 100 else {
        throw VerificationError.detection("没有检测到 \(kind) 球体")
    }

    var signal = [CGFloat](repeating: 0, count: image.width * image.height)
    for y in 0..<min(image.height, Int(80 * scale)) {
        for x in 0..<image.width {
            let p = image.rgba(x: x, y: y)
            let distance = hypot(CGFloat(x) + 0.5 - body.bounds.center.x,
                                 CGFloat(y) + 0.5 - body.bounds.center.y)
            if matches(p.red, p.green, p.blue, p.alpha),
               max(p.red, p.green, p.blue) <= 150,
               abs(distance - 18 * scale) <= scale {
                signal[y * image.width + x] = CGFloat(max(p.red, p.green, p.blue))
            }
        }
    }
    func sample(_ point: CGPoint) -> CGFloat {
        let x = Int(floor(point.x - 0.5)), y = Int(floor(point.y - 0.5))
        guard x >= 0, y >= 0, x + 1 < image.width, y + 1 < image.height else { return 0 }
        let dx = point.x - 0.5 - CGFloat(x), dy = point.y - 0.5 - CGFloat(y)
        let offset = y * image.width + x
        return (signal[offset] * (1 - dx) + signal[offset + 1] * dx) * (1 - dy)
            + (signal[offset + image.width] * (1 - dx)
                + signal[offset + image.width + 1] * dx) * dy
    }
    let directions = (0..<360).map { index -> CGPoint in
        let angle = CGFloat(index) * .pi / 180
        return CGPoint(x: cos(angle), y: sin(angle))
    }
    // Fit the visible dashed 18pt ring, rejecting the diffuse glow on either side.
    func score(_ center: CGPoint) -> CGFloat {
        directions.reduce(0) { result, unit in
            func at(_ radius: CGFloat) -> CGPoint {
                CGPoint(x: center.x + unit.x * radius, y: center.y + unit.y * radius)
            }
            let radius = 18 * scale
            return result + max(0, sample(at(radius))
                - (sample(at(radius - 2)) + sample(at(radius + 2))) / 2)
        }
    }
    var center = body.bounds.center
    var bestScore: CGFloat = -1
    let searchRadius = Int(8 * scale)
    for dy in -searchRadius...searchRadius {
        for dx in -searchRadius...searchRadius {
            let candidate = CGPoint(x: body.bounds.center.x + CGFloat(dx),
                                    y: body.bounds.center.y + CGFloat(dy))
            let value = score(candidate)
            if value > bestScore { bestScore = value; center = candidate }
        }
    }
    let coarseCenter = center
    for dy in -8...8 {
        for dx in -8...8 {
            let candidate = CGPoint(x: coarseCenter.x + CGFloat(dx) / 8,
                                    y: coarseCenter.y + CGFloat(dy) / 8)
            let value = score(candidate)
            if value > bestScore { bestScore = value; center = candidate }
        }
    }
    let error = hypot(center.x - body.bounds.center.x, center.y - body.bounds.center.y) / scale
    print("energy[\(kind)]: ball=(\(format(body.bounds.center.x)),\(format(body.bounds.center.y)))px"
        + " ring=(\(format(center.x)),\(format(center.y)))px centerError=\(format(error))pt"
        + " signal=\(format(bestScore))")
    guard bestScore > 500, error <= CGFloat(options.maxCenterErrorPoints) else {
        throw VerificationError.verification("\(kind) 环绕层中心检查失败")
    }
}

private func verifyClickFeedback(in image: PixelImage, reference: PixelImage,
                                 kind: String, options: Options) throws {
    guard image.width == reference.width, image.height == reference.height else {
        throw VerificationError.verification("点击前后画布尺寸不同")
    }
    let scale = CGFloat(Double(image.width) / options.logicalPanelWidth)
    let fraction: Double
    switch kind {
    case "failed": fraction = 0.15
    case "running": fraction = 0.33
    case "reading": fraction = 0.51
    case "waiting": fraction = 0.69
    default: fraction = 0.86
    }
    func matches(_ r: Int, _ g: Int, _ b: Int) -> Bool {
        switch kind {
        case "failed": return r - g > r * 2 / 5 && r - b > r * 2 / 5
        case "running": return b - r > b * 2 / 5 && g - r > g * 2 / 5 && b > g
        case "reading": return r - g > r * 2 / 5 && b - g > b * 3 / 10 && b * 2 > r
        case "waiting": return r - g > r * 3 / 20 && g - b > g * 2 / 5
        default: return g - r > g * 2 / 5 && g - b > g / 5
        }
    }
    let swatches = ["failed": [255, 69, 87], "running": [41, 184, 255],
                    "reading": [255, 97, 196], "waiting": [255, 168, 41],
                    "completed": [61, 235, 148]]
    for (name, rgb) in swatches {
        for divisor in [1, 10] {
            guard matches(rgb[0] / divisor, rgb[1] / divisor, rgb[2] / divisor) == (name == kind) else {
                throw VerificationError.verification("点击颜色检查无法区分 \(kind) 与 \(name)")
            }
        }
    }
    let searchX = max(0, Int((fraction - 0.08) * Double(image.width)))..<min(image.width, Int((fraction + 0.08) * Double(image.width)))
    let searchTop = Int(30 * scale)
    let searchBottom = min(image.height, Int(72 * scale))
    guard searchTop < searchBottom else {
        throw VerificationError.detection("点击预览没有状态球区域")
    }
    let searchY = searchTop..<searchBottom
    guard let body = matchingRegions(
        in: reference, searchX: searchX, searchY: searchY,
        matching: { r, g, b, a in a > 0 && matches(r, g, b) && max(r, g, b) > 150 }
    ).max(by: { $0.points.count < $1.points.count }) else {
        throw VerificationError.detection("没有检测到点击球体：\(kind)")
    }
    var changed = 0
    var matching = 0
    var outside = 0
    var boundary = 0
    var neighbor = 0
    var neighborBodies: [PixelBounds] = []
    for f in [0.15, 0.33, 0.51, 0.69, 0.86] where f != fraction {
        let startX = max(0, Int((f - 0.08) * Double(image.width)))
        let endX = min(image.width, Int((f + 0.08) * Double(image.width)))
        let regions = matchingRegions(in: reference,
            searchX: startX..<endX, searchY: searchY,
            matching: { r, g, b, a in a > 0 && max(r, g, b) > 150 && max(r, g, b) - min(r, g, b) > 80 }
        )
        if let body = regions.max(by: { $0.points.count < $1.points.count }) {
            neighborBodies.append(body.bounds)
        }
    }
    guard neighborBodies.count == 4 else {
        throw VerificationError.detection("没有检测到其余四个球体")
    }
    for y in 0..<image.height {
        for x in 0..<image.width {
            let p = image.rgba(x: x, y: y), original = reference.rgba(x: x, y: y)
            guard max(abs(p.red - original.red), abs(p.green - original.green),
                      abs(p.blue - original.blue), abs(p.alpha - original.alpha)) > 24 else { continue }
            let distance = hypot(CGFloat(x) + 0.5 - body.bounds.center.x,
                                 CGFloat(y) + 0.5 - body.bounds.center.y) / scale
            if distance > 35 { outside += 1 }
            if x == 0 || y == 0 || x == image.width - 1 || y == image.height - 1 { boundary += 1 }
            let touchesNeighbor = neighborBodies.contains { bounds in
                let dx = CGFloat(x) + 0.5 - bounds.center.x
                let dy = CGFloat(y) + 0.5 - bounds.center.y
                let radius = CGFloat(min(bounds.width, bounds.height)) / 2 - scale
                return hypot(dx, dy) < radius
            }
            if touchesNeighbor { neighbor += 1 }
            // Judge tint against the dark band, not where the halo blends with the quota bar.
            if distance > 17, max(original.red, original.green, original.blue) <= 24 {
                changed += 1
                if matches(p.red, p.green, p.blue) { matching += 1 }
            }
        }
    }
    guard changed > 50, Double(matching) / Double(changed) > 0.9,
          outside == 0, boundary == 0, neighbor == 0 else {
        throw VerificationError.verification("click[\(kind)]: changed=\(changed) matching=\(matching) outside=\(outside) boundary=\(boundary) neighbor=\(neighbor)")
    }
    print("click[\(kind)]: visible=pass; same-color=\(matching)/\(changed); bounded=pass; neighbors=clean")
}

private func run() throws {
    let options = try parseOptions()
    var testPixels = [UInt8](repeating: 0, count: 8 * 8 * 4)
    for (x, y) in [(0, 0), (7, 0), (2, 3), (3, 3), (2, 4), (3, 4)] {
        let offset = (y * 8 + x) * 4
        testPixels.replaceSubrange(offset..<offset + 4, with: [60, 220, 100, 255])
    }
    let testBall = try completedBallBounds(
        in: PixelImage(width: 8, height: 8, bytesPerRow: 32, pixels: testPixels),
        searchX: 0..<8, searchY: 0..<8
    )
    guard testBall.minX == 2, testBall.maxX == 3,
          testBall.minY == 3, testBall.maxY == 4 else {
        throw VerificationError.verification("球体分割自测失败：未排除零散光效像素")
    }
    let asset = try loadPixelImage(at: options.assetPath!)
    let preview = try loadPixelImage(at: options.previewPath!)
    if let kind = options.clickKind {
        guard let path = options.referencePreviewPath else {
            throw VerificationError.usage("点击检查需要 --reference-preview")
        }
        try verifyClickFeedback(in: preview, reference: loadPixelImage(at: path), kind: kind, options: options)
        return
    }
    if let kind = options.energyKind {
        guard let referencePath = options.referencePreviewPath else {
            throw VerificationError.usage("环绕层检查需要 --reference-preview <idle.png>")
        }
        try verifyEnergyCenter(in: preview, reference: loadPixelImage(at: referencePath),
                               kind: kind, options: options)
        return
    }
    let assetBounds = try bounds(
        in: asset,
        xRange: 0..<asset.width,
        yRange: 0..<asset.height
    ) { _, _, _, alpha in
        alpha >= options.alphaThreshold
    }

    let searchXStart = min(preview.width - 1, Int(Double(preview.width) * 0.65))
    let searchYEnd = max(1, min(
        preview.height,
        Int(ceil(Double(preview.height) * 0.36))
    ))
    let searchX = searchXStart..<preview.width
    let searchY = 0..<searchYEnd
    let ballBounds = try completedBallBounds(
        in: preview,
        searchX: searchX,
        searchY: searchY
    )
    let ring = try detectOuterRing(
        in: preview,
        searchX: searchX,
        searchY: searchY
    )
    let ringBounds = ring.bounds

    let scale = CGFloat(Double(preview.width) / options.logicalPanelWidth)
    guard scale > 0 else {
        throw VerificationError.verification("无法从预览宽度计算 backing scale")
    }
    let centerErrorPixels = hypot(
        ballBounds.center.x - ring.circle.center.x,
        ballBounds.center.y - ring.circle.center.y
    )
    let centerErrorPoints = centerErrorPixels / scale
    let ringWidthPixels = CGFloat(ringBounds.width)
    let ringHeightPixels = max(
        0,
        (ring.circle.center.y - CGFloat(ringBounds.minY)) * 2
    )
    let circleDeltaPoints = abs(ringWidthPixels - ringHeightPixels) / scale
    let ringIsClipped = ringBounds.minX <= 0
        || ringBounds.minY <= 0
        || ringBounds.maxX >= preview.width - 1
        || ringBounds.maxY >= preview.height - 1

    let assetCanvasCenter = CGPoint(
        x: CGFloat(asset.width) / 2,
        y: CGFloat(asset.height) / 2
    )
    let assetOffset = CGPoint(
        x: assetBounds.center.x - assetCanvasCenter.x,
        y: assetBounds.center.y - assetCanvasCenter.y
    )

    print(
        "assetAlphaBounds=[\(assetBounds.minX),\(assetBounds.minY)]"
            + "-[\(assetBounds.maxX),\(assetBounds.maxY)]"
    )
    print(
        "assetVisualCenter=(\(format(assetBounds.center.x)),"
            + "\(format(assetBounds.center.y)))px"
            + " canvasOffset=(\(format(assetOffset.x)),"
            + "\(format(assetOffset.y)))px"
    )
    print(
        "renderedBallBounds=[\(ballBounds.minX),\(ballBounds.minY)]"
            + "-[\(ballBounds.maxX),\(ballBounds.maxY)]"
            + " center=(\(format(ballBounds.center.x)),"
            + "\(format(ballBounds.center.y)))px"
    )
    print(
        "outerRingBounds=[\(ringBounds.minX),\(ringBounds.minY)]"
            + "-[\(ringBounds.maxX),\(ringBounds.maxY)]"
            + " fittedCenter=(\(format(ring.circle.center.x)),"
            + "\(format(ring.circle.center.y)))px"
            + " radius=\(format(ring.circle.radius))px"
    )
    print(
        "centerError=\(format(centerErrorPoints))pt/"
            + "\(format(CGFloat(options.maxCenterErrorPoints)))pt"
            + " circleDelta=\(format(circleDeltaPoints))pt/"
            + "\(format(CGFloat(options.maxCircleDeltaPoints)))pt"
            + " clipped=\(ringIsClipped) scale=\(format(scale))x"
    )

    var failures: [String] = []
    if centerErrorPoints > CGFloat(options.maxCenterErrorPoints) {
        failures.append("光环与绿球中心误差超限")
    }
    if circleDeltaPoints > CGFloat(options.maxCircleDeltaPoints) {
        failures.append("光环横纵直径差超限")
    }
    if ringIsClipped {
        failures.append("光环接触预览边界，可能被裁切")
    }
    guard failures.isEmpty else {
        throw VerificationError.verification(
            "task_animation_visual_check: failed: "
                + failures.joined(separator: "；")
        )
    }
    print("task_animation_visual_check: passed")
}

do {
    try run()
} catch {
    fputs("\(error.localizedDescription)\n", stderr)
    exit(1)
}
