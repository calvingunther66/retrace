import CoreGraphics

/// Hides excluded-window regions of a screenshot behind a blurred copy of it.
/// Returns nil when any step fails, so an unprotected screenshot can never stand in for a masked one.
enum ExcludedWindowMasker {
    private static let cornerRadius: CGFloat = 12
    private static let borderWidth: CGFloat = 2

    /// - Parameter regions: Areas to hide, in image pixels with a top-left origin.
    static func mask(
        _ image: CGImage,
        regions: [CGRect],
        blur: (CGImage) -> CGImage?,
        contextFactory: (CGImage) -> CGContext? = makeContext,
        imageFactory: (CGContext) -> CGImage? = { $0.makeImage() }
    ) -> CGImage? {
        guard !regions.isEmpty else { return image }
        guard regions.allSatisfy({ isDrawable($0) }),
              let context = contextFactory(image),
              let blurredImage = blur(image) else {
            return nil
        }

        let imageRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        // CGContext's origin is bottom-left.
        let flippedRegions = regions.map { region in
            CGRect(
                x: region.minX,
                y: imageRect.height - region.maxY,
                width: region.width,
                height: region.height
            )
        }

        context.draw(image, in: imageRect)

        // Clip to whole pixels covering each full region: insetting or rounding the clip would leave
        // edges, corners and very small regions readable.
        context.saveGState()
        context.clip(to: flippedRegions.map(\.integral))
        // Replace the pixels rather than blending over them.
        context.setBlendMode(.copy)
        context.draw(blurredImage, in: imageRect)
        context.restoreGState()

        strokeBorders(around: flippedRegions, in: context)

        return imageFactory(context)
    }

    static func makeContext(_ image: CGImage) -> CGContext? {
        guard let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }

    private static func isDrawable(_ region: CGRect) -> Bool {
        region.origin.x.isFinite && region.origin.y.isFinite
            && region.width.isFinite && region.height.isFinite
            && region.width > 0 && region.height > 0
    }

    /// Decorative only, so regions too small for a border simply go without one.
    private static func strokeBorders(around regions: [CGRect], in context: CGContext) {
        context.saveGState()
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.35))
        context.setLineWidth(borderWidth)
        for region in regions {
            let borderRect = region.insetBy(dx: borderWidth / 2, dy: borderWidth / 2)
            guard !borderRect.isNull, borderRect.width > 1, borderRect.height > 1 else { continue }
            // CGPath traps when a corner radius exceeds half the side.
            let radius = min(cornerRadius, borderRect.width / 2, borderRect.height / 2)
            context.addPath(CGPath(
                roundedRect: borderRect,
                cornerWidth: radius,
                cornerHeight: radius,
                transform: nil
            ))
        }
        context.strokePath()
        context.restoreGState()
    }
}
