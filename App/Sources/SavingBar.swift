import DashKit
import SwiftUI

struct SavingBar: View {
    let job: SaveJob, open: () -> Void
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var saver: Saver
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(saver.running.count == 1 ? "Saving 1 clip" : "Saving \(saver.running.count) clips").font(.headline)
                Text(saver.bytesLeft > 0 ? "\(Say.long(Double(saver.bytesLeft) / hub.planningSpeed)) left" : "Getting ready").font(.subheadline).foregroundStyle(Color.soft)
            }
            Spacer()
            Button("See transfers", action: open).buttonStyle(Pill(fill: .sky, ink: .ink, height: 44))
        }.padding(.horizontal, 20).padding(.vertical, 10).background(Color.panel)
    }
}

