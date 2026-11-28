import SwiftUI

struct ContentView: View {
    var body: some View {
        VStack(spacing: 8) {
            Text("Phaslit")
                .font(.title2.weight(.semibold))
            Text("Stereo Panning Audio Processor")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(minWidth: 360, minHeight: 220)
        .padding()
    }
}
