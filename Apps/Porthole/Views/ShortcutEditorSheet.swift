import PortholeProtocol
import SwiftUI

/// Two-step shortcut creator per SPEC §2.5:
/// 1) Press the shortcut on the Porthole Mac keyboard, 2) Pick an SF Symbol + Every app / This app.
struct ShortcutEditorSheet: View {
    @Bindable var session: ActiveClientSession
    let shortcutStore: ShortcutStore
    let hapticsEnabled: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var recordedKeyCode: UInt16 = 21 // '4'
    @State private var recordedModifiers: KeyModifiers = [.shift, .command]
    @State private var hasRecordedCustom: Bool = false
    @State private var selectedSymbol: String = "camera.viewfinder"
    @State private var restrictToCurrentApp: Bool = false

    private var chordString: String {
        MacKeyCatalog.displayChord(keyCode: recordedKeyCode, modifiers: recordedModifiers)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                VStack(spacing: 6) {
                    Text(chordString)
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                    Text(hasRecordedCustom ? "Recorded shortcut" : "Tap modifier keys + a key on the keyboard below")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal)

                // Scope picker: Every app vs Current front app
                if let frontApp = session.hostState.frontApp {
                    Picker("Scope", selection: $restrictToCurrentApp) {
                        Text("Every App").tag(false)
                        Text("Only \(frontApp.name)").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                }

                // Curated SF Symbol picker grid
                VStack(alignment: .leading, spacing: 8) {
                    Text("Icon")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)

                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 6), spacing: 10) {
                        ForEach(UserShortcut.curatedSymbols, id: \.self) { symbol in
                            Button {
                                selectedSymbol = symbol
                            } label: {
                                Image(systemName: symbol)
                                    .font(.system(size: 17, weight: .medium))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 38)
                                    .background(
                                        selectedSymbol == symbol ? Color.accentColor : Color.secondary.opacity(0.14),
                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    )
                                    .foregroundStyle(selectedSymbol == symbol ? .white : .primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }

                Spacer(minLength: 4)

                // Live Porthole keyboard in recording mode
                MacKeyboardSurface(
                    session: session,
                    compactPhoneLayout: true,
                    hapticsEnabled: hapticsEnabled,
                    recordingHandler: { keyCode, modifiers in
                        recordedKeyCode = keyCode
                        recordedModifiers = modifiers
                        hasRecordedCustom = true
                    }
                )
                .frame(height: 215)
                .padding(.horizontal, 6)
            }
            .padding(.top, 10)
            .navigationTitle("New Button")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let front = session.hostState.frontApp
                        let created = UserShortcut(
                            label: chordString,
                            symbolName: selectedSymbol,
                            keyCode: recordedKeyCode,
                            modifiers: recordedModifiers,
                            appBundleID: restrictToCurrentApp ? front?.bundleID : nil,
                            appDisplayName: restrictToCurrentApp ? front?.name : nil
                        )
                        shortcutStore.add(created)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}
