import SwiftUI

struct GalleryScenery: View {
    var body: some View {
        Canvas(opaque: true) { context, size in
            let w = size.width, h = size.height
            guard w > 0, h > 0 else { return }
            let unit = min(w, h * 0.62)
            let sun = CGPoint(x: 0.72 * w, y: 0.645 * h)
            let horizon = 0.731 * h
            var seed: UInt64 = 7123
            func random() -> CGFloat {
                seed = seed &* 6364136223846793005 &+ 1
                return CGFloat(seed >> 40) / 16777216
            }
            func rgb(_ hex: Int) -> Color {
                Color(red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255)
            }
            func wash(_ colors: [Color], from y: CGFloat, to end: CGFloat) -> GraphicsContext.Shading {
                .linearGradient(Gradient(colors: colors), startPoint: CGPoint(x: 0, y: y), endPoint: CGPoint(x: 0, y: end))
            }
            func glow(_ center: CGPoint, _ radius: CGFloat, _ color: Color) {
                let circle = CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
                context.fill(Path(ellipseIn: circle), with: .radialGradient(Gradient(colors: [color, color.opacity(0.3), color.opacity(0)]),
                             center: center, startRadius: 0, endRadius: radius))
            }

            let sky = Path(CGRect(origin: .zero, size: size))
            context.fill(sky, with: wash([0x96CCDF, 0xBCE2E8, 0xDBEAE1, 0xFFDDC1, 0xFFAB89].map(rgb), from: 0, to: horizon))
            glow(CGPoint(x: w * 0.92, y: 0.21 * h), 0.73 * unit, rgb(0xFFF2D2).opacity(0.44))
            glow(sun, unit * 0.52, rgb(0xFFF6B8))
            glow(sun, unit * 0.17, rgb(0xFFF7CC))
            let r = unit * 0.037
            context.fill(Path(ellipseIn: CGRect(x: sun.x - r, y: sun.y - r, width: 2*r, height: 2*r)), with: .color(rgb(0xFFFEEA)))

            // Irregular ridgelines with successively finer contours.
            func ridge(_ heights: [CGFloat], _ color: Int, _ mist: Int, end: CGFloat, trees: CGFloat = 0) {
                let samples = 460
                let phase = random() * 10
                var path = Path()
                var pines = Path()
                path.move(to: CGPoint(x: 0, y: end))
                for index in 0...samples {
                    let u = CGFloat(index) / CGFloat(samples)
                    let t = u * CGFloat(heights.count - 1)
                    let i = min(Int(t), heights.count - 2)
                    let f = t - CGFloat(i)
                    let a = heights[max(0, i-1)], b = heights[i]
                    let c = heights[i+1], d = heights[min(heights.count - 1, i+2)]
                    let slope = (c-a) + f * ((2*a - 5*b + 4*c - d) + f * (3*(b-c) + d-a))
                    let wave = sin(u*63 + phase) + 0.5*sin(u*128 - phase) + 0.26*sin(u*305 + phase)
                    let x = w*u
                    let y = min(end, (b + slope*f*0.5) * h + (wave + random()*0.36) * unit*0.004)
                    path.addLine(to: CGPoint(x: x, y: y))
                    if trees > 0 && index % 3 == 0 && y < end - 2 {
                        let height = trees * unit * (0.2 + pow(random(), 3))
                        let width = height * 0.17
                        for tier in 0..<4 {
                            let level = CGFloat(tier)
                            let half = width * (1 - level * 0.2)
                            let base = y - level * height * 0.19
                            pines.move(to: CGPoint(x: x - half, y: base + height * 0.04))
                            pines.addLine(to: CGPoint(x: x, y: base - height * 0.43))
                            pines.addLine(to: CGPoint(x: x + half, y: base + height * 0.04))
                            pines.closeSubpath()
                        }
                    }
                }
                path.addLine(to: CGPoint(x: w, y: end))
                path.addLine(to: CGPoint(x: 0, y: end))
                path.closeSubpath()
                path.addPath(pines)
                context.fill(path, with: wash([rgb(color), rgb(mist)], from: end - h * 0.13, to: end))
            }
            ridge([0.57,0.59,0.608,0.592,0.619,0.65,0.664,0.654,0.669,0.643,0.62], 0xB294A0, 0xFFCEAA, end: horizon)
            ridge([0.59,0.608,0.641,0.665,0.651,0.677,0.699,0.685,0.674,0.648,0.633], 0x83839A, 0xF5B49D, end: horizon)
            ridge([0.622,0.654,0.659,0.681,0.692,0.706,0.696,0.702,0.688,0.676,0.643], 0x5D778D, 0xBEA4A3, end: horizon)
            ridge([0.683,0.685,0.704,0.717,0.72,0.724,0.708,0.718,0.7,0.69,0.661], 0x3F607B, 0x938B9B, end: horizon)
            glow(sun, unit * 0.23, rgb(0xFFD5A0).opacity(0.52))

            let water = Path(CGRect(x: 0, y: horizon, width: w, height: h - horizon))
            context.fill(water, with: wash([0xFAD8BB, 0x92BAC3, 0x458497, 0x183F57].map(rgb), from: horizon, to: h))
            glow(CGPoint(x: sun.x, y: horizon), unit * 0.32, rgb(0xFFC28B).opacity(0.6))
            var glints = Path(), ripples = Path()
            for _ in 0..<1100 {
                let t = random()
                let y = horizon + t*t*(h-horizon)
                let x = random() * w
                let length = unit * (0.003 + random()*0.035) * (0.5 + t)
                let rect = CGRect(x: x, y: y, width: length, height: 0.28 + random()*0.4)
                ripples.addRect(rect)
                if t < 0.73 {
                    let offset = (random() - random()) * unit * (0.075 + 0.15*t)
                    glints.addRect(CGRect(x: sun.x + offset - length/2, y: y, width: length, height: random()*0.85))
                }
            }
            context.fill(ripples, with: .color(.white.opacity(0.13)))
            context.fill(glints, with: wash([rgb(0xFFFFD7), rgb(0xFFF2C1).opacity(0)], from: horizon, to: 0.88*h))
            ridge([0.626,0.65,0.688,0.708,0.729,0.741,0.75,0.757,0.768], 0x305670, 0x638599, end: h*0.756)
            ridge([0.8,0.8,0.8,0.8,0.8,0.788,0.77,0.754,0.729,0.695], 0x244958, 0x477783, end: h*0.775)
            ridge([0.713,0.737,0.776,0.798,0.821,0.857,0.87,0.88], 0x183E53, 0x285667, end: h*0.829)
            ridge([0.828,0.852,0.883,0.921,0.93,0.952,0.938,0.916,0.894,0.865], 0x153748, 0x081D2E, end: h, trees: 0.057)
        }
        .accessibilityHidden(true)
    }
}
