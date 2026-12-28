import SwiftUI

/// The background of the disk image. Icon positions match Packaging/dmg.py.
struct Installer: View {
    static let size = CGSize(width: 560, height: 300)

    private func blue(_ red: Double, _ green: Double, _ blue: Double) -> Color {
        Color(red: red, green: green, blue: blue)
    }

    private func wave(_ start: CGFloat, _ first: CGFloat, _ second: CGFloat, _ end: CGFloat) -> Path {
        let size = Self.size
        return Path { path in
            path.move(to: CGPoint(x: 0, y: size.height * start))
            path.addCurve(
                to: CGPoint(x: size.width, y: size.height * end),
                control1: CGPoint(x: size.width * 0.34, y: size.height * first),
                control2: CGPoint(x: size.width * 0.62, y: size.height * second))
            path.addLine(to: CGPoint(x: size.width, y: size.height))
            path.addLine(to: CGPoint(x: 0, y: size.height))
            path.closeSubpath()
        }
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [blue(0.72, 0.89, 1), blue(0.89, 0.96, 1)], startPoint: .topLeading, endPoint: .bottomTrailing)
            wave(0.72, 0.25, 0.6, 0.2).fill(blue(0.80, 0.92, 1))
            wave(0.95, 0.55, 0.9, 0.5).fill(blue(0.70, 0.86, 1))
            wave(0.9, 1.1, 0.75, 0.88).fill(blue(0.62, 0.79, 1))

            Text(verbatim: "Drag Relay Preview to Applications")
                .font(.system(size: 23, weight: .semibold)).position(x: 280, y: 44)
            Path { path in
                path.move(to: CGPoint(x: 222, y: 138))
                path.addLine(to: CGPoint(x: 338, y: 138))
                path.move(to: CGPoint(x: 327, y: 127))
                path.addLine(to: CGPoint(x: 338, y: 138))
                path.addLine(to: CGPoint(x: 327, y: 149))
            }
            .stroke(blue(0.05, 0.45, 0.95), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            // Finder writes names in black or white, depending on the appearance. Both work on this.
            ForEach([132, 428], id: \.self) { x in
                Capsule().fill(blue(0.33, 0.58, 0.90))
                    .frame(width: 118, height: 23).position(x: CGFloat(x), y: 203)
            }
            Text(verbatim: "Open Relay Preview to get started.")
                .font(.system(size: 14)).opacity(0.75).position(x: 280, y: 258)
        }
        .foregroundStyle(blue(0.05, 0.13, 0.30))
        .frame(width: Self.size.width, height: Self.size.height)
        .environment(\.colorScheme, .light)
    }
}

// dmgbuild combines the two into one image for standard and Retina displays.
for (scale, name) in [(1, "installer.png"), (2, "installer@2x.png")] {
    let renderer = ImageRenderer(content: Installer())
    renderer.scale = CGFloat(scale)
    let bitmap = NSBitmapImageRep(cgImage: renderer.cgImage!)
    bitmap.size = Installer.size
    let folder = URL(filePath: CommandLine.arguments[1])
    try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appending(path: name))
}
