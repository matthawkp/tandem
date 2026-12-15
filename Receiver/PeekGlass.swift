import AppKit

/// The cutout, its rim and drag hit testing all use this same transform. Stretch along the
/// direction of travel without spinning the light source when the pointer changes direction.
struct PeekGeometry {
    let transform: CGAffineTransform
    let aperture: CGPath

    init(center: CGPoint, radius: CGFloat, velocity: CGVector) {
        let angle = atan2(velocity.dy, velocity.dx)
        let stretch = 1 + min(0.105, hypot(velocity.dx, velocity.dy) / 11000)
        transform = CGAffineTransform(rotationAngle: angle)
            .scaledBy(x: stretch, y: 1 / stretch).rotated(by: -angle)
        let placement = CGAffineTransform(translationX: center.x, y: center.y)
        let path = CGMutablePath()
        path.addEllipse(in: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius),
                        transform: transform.concatenating(placement))
        aperture = path
    }
}

/// Draw once at Retina resolution. Only the outer few points of the desktop catch the light.
/// The centre is fully transparent so text and files underneath keep their original contrast.
enum PeekGlass {
    static let margin: CGFloat = 32

    static func image(radius r: CGFloat) -> CGImage? {
        let extent = r + margin
        let side = Int(extent * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let c = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.scaleBy(x: 2, y: 2)
        c.translateBy(x: extent, y: extent)
        func circle(_ radius: CGFloat) -> CGRect {
            CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)
        }
        func white(_ a: CGFloat) -> CGColor { CGColor(gray: 1, alpha: a) }
        func ink(_ a: CGFloat) -> CGColor { CGColor(gray: 0, alpha: a) }
        func gradient(_ colors: [CGColor], _ stops: [CGFloat]) -> CGGradient {
            CGGradient(colorsSpace: space, colors: colors as CFArray, locations: stops)!
        }

        // The narrow contact shadow separates the rim from white windows.
        c.drawRadialGradient(gradient([ink(0), ink(0.07), ink(0.35), ink(0.2), ink(0)],
                                      [0, 0.32, 0.5, 0.62, 1]),
                             startCenter: .zero, startRadius: r - 26,
                             endCenter: .zero, endRadius: r + 26, options: [])
        let ice = CGColor(red: 0.38, green: 0.94, blue: 1, alpha: 0.94)
        let lilac = CGColor(red: 0.70, green: 0.61, blue: 1, alpha: 0.9)
        let rose = CGColor(red: 1, green: 0.69, blue: 0.82, alpha: 0.96)
        func band(_ outer: CGFloat, _ inner: CGFloat, _ colors: [CGColor], _ stops: [CGFloat]) {
            c.saveGState()
            c.addEllipse(in: circle(outer))
            c.addEllipse(in: circle(inner))
            c.clip(using: .evenOdd)
            c.drawLinearGradient(gradient(colors, stops), start: CGPoint(x: -0.65 * r, y: 0.76 * r),
                                 end: CGPoint(x: 0.65 * r, y: -0.76 * r), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            c.restoreGState()
        }
        band(r + 1, r - 2.5, [white(1), ice, lilac, rose, white(1), ice], [0, 0.19, 0.46, 0.68, 0.86, 1])
        band(r - 2.5, r - 6, [white(0.55), white(0.02), white(0.32)], [0, 0.42, 1])
        band(r - 6, r - 6.75, [white(0.75), white(0.10), white(0.85)], [0, 0.5, 1])

        // Tapered reflections, like a softbox reflected in a curved edge.
        func glint(_ start: CGFloat, _ end: CGFloat, inset: CGFloat, width: CGFloat, alpha: CGFloat) {
            let path = CGMutablePath()
            for i in 0...160 {
                let t = CGFloat(min(i, 160 - i)) / 80
                let angle = (start + (end - start) * t) * .pi / 180
                let distance = r - inset + (i < 80 ? 1 : -1) * width * sin(t * .pi) / 2
                let p = CGPoint(x: distance * cos(angle), y: distance * sin(angle))
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            c.saveGState()
            c.setShadow(offset: .zero, blur: 5, color: white(alpha))
            c.setFillColor(white(alpha))
            c.addPath(path)
            c.fillPath()
            c.restoreGState()
        }
        glint(96, 150, inset: 9, width: 3.3, alpha: 0.95)
        glint(152, 163, inset: 9, width: 1.8, alpha: 0.68)
        glint(276, 325, inset: 5, width: 2, alpha: 0.85)
        return c.makeImage()
    }
}
