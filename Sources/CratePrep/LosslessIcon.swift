import SwiftUI

/// Petite onde qui signale un fichier sans perte.
struct LosslessIcon: View {
    var body: some View {
        LosslessWave()
            .stroke(style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
            .frame(width: 17, height: 9)
            .foregroundStyle(.secondary)
            .help("Sans perte")
            .accessibilityElement()
            .accessibilityLabel("Sans perte")
    }
}

private struct LosslessWave: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            for step in 0...60 {
                let x = Double(step) / 60
                // Trois ondulations, plus amples au milieu.
                let height = sin(x * .pi * 6) * sin(x * .pi)
                let point = CGPoint(x: rect.minX + x * rect.width, y: rect.midY - height * rect.height / 2)
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
    }
}
