import Contacts
import SwiftUI
import UIKit

/// What the live scenes play on: every kind of step has something on screen that shows it arrived.
@main struct ShowcaseLiveApp: App {
    var body: some Scene { WindowGroup { Screen() } }
}

struct Screen: View {
    @AppStorage("launches") private var launches = 0
    @State private var taps = 0
    @State private var doubles = 0
    @State private var scale = 1.0
    @State private var angle = 0.0
    @State private var text = ""
    @State private var loading = false
    @State private var loaded = false
    @State private var link = "none"
    @State private var access = "unknown"
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Launch \(launches)").font(.title.bold()).padding(.leading, 60)
                HStack {
                    Button("Tap \(taps)") { taps += 1 }.accessibilityIdentifier("tap")
                    Button("Load") { loading = true; Task { try? await Task.sleep(for: .seconds(3)); loading = false; loaded = true } }
                    Button("Ask") { CNContactStore().requestAccess(for: .contacts) { granted, _ in Task { @MainActor in access = granted ? "granted" : "denied" } } }
                }.buttonStyle(.borderedProminent)
                if loading { Text("Loading") }
                if loaded { Text("Loaded") }
                Text("Access \(access)")
                Text("Link \(link)")
                TextField("Message", text: $text).textFieldStyle(.roundedBorder).focused($focused).frame(maxWidth: 300)
                Text("Doubles \(doubles)").padding(20).background(.yellow.opacity(0.4)).onTapGesture(count: 2) { doubles += 1 }
                RoundedRectangle(cornerRadius: 20).fill(Color(.displayP3, red: 1, green: 0, blue: 0)).frame(width: 220, height: 220)
                    .overlay(Text(verbatim: "Zoom \(String(format: "%.1f", scale)) turn \(Int(angle))").foregroundStyle(.white))
                    .scaleEffect(min(scale, 1.4)).rotationEffect(.degrees(angle))
                    .gesture(MagnifyGesture().onChanged { scale = $0.magnification }.simultaneously(with: RotateGesture().onChanged { if $0.rotation.degrees.isFinite { angle = $0.rotation.degrees } }))
                    .accessibilityElement(children: .combine).accessibilityIdentifier("zoom")
                ForEach(1..<40) { Text("Row \($0)").frame(maxWidth: .infinity, alignment: .leading).padding(8) }
            }.padding()
        }
        .onAppear { launches += 1 }
        .onOpenURL { link = $0.host() ?? "?" }
    }
}
