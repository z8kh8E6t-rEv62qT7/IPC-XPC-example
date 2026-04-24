import SwiftUI

struct ContentView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("IPC XPC Example")
                .font(.title2.weight(.semibold))
            Text("The app registers the Quick Look extension and bundled XPC service.")
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: 420, height: 180)
    }
}
