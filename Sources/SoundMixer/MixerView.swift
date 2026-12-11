import CoreAudio
import SwiftUI

struct MixerView: View {
    let model: MixerModel

    private let rowHeight: CGFloat = 46
    private let maxVisibleRows = 7

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            outputSection
            Divider()
            appsSection
            if let error = model.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 340)
    }

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Вывод").font(.headline)
                Spacer()
                Picker("Устройство вывода", selection: Binding(
                    get: { model.defaultOutputID },
                    set: { model.selectOutput($0) }
                )) {
                    ForEach(model.outputDevices) { device in
                        Text(device.name).tag(device.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            VolumeControl(
                volume: Binding(get: { model.masterVolume }, set: { model.setMasterVolume($0) }),
                muted: model.masterMuted,
                toggleMute: { model.setMasterMuted(!model.masterMuted) },
                enabled: model.canSetMasterVolume,
                muteEnabled: model.canMuteMaster)
            if !model.canSetMasterVolume {
                Text("У этого устройства громкость меняется только на нём самом.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var appsSection: some View {
        Text("Приложения").font(.headline)
        if model.apps.isEmpty {
            Text("Сейчас ни одно приложение не воспроизводит звук.")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if model.apps.count > maxVisibleRows {
            ScrollView { appList }
                .frame(height: rowHeight * CGFloat(maxVisibleRows))
        } else {
            appList
        }
    }

    private var appList: some View {
        VStack(spacing: 6) {
            ForEach(model.apps) { row in
                AppRowView(row: row, model: model)
                    .frame(height: rowHeight - 6)
            }
        }
    }

    private var footer: some View {
        HStack {
            Toggle("Запускать при входе", isOn: Binding(
                get: { model.launchAtLogin },
                set: { model.setLaunchAtLogin($0) }
            ))
            .toggleStyle(.checkbox)
            Spacer()
            Button("Выйти") { NSApp.terminate(nil) }
        }
        .controlSize(.small)
    }
}

private struct AppRowView: View {
    let row: AppRow
    let model: MixerModel

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: row.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Text(row.name)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if row.isPlaying {
                        Image(systemName: "waveform")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .help("Сейчас воспроизводит звук")
                    }
                }
                VolumeControl(
                    volume: Binding(get: { row.volume }, set: { model.setVolume(row.id, $0) }),
                    muted: row.muted,
                    toggleMute: { model.toggleMute(row.id) })
            }
        }
        .opacity(row.isPlaying ? 1 : 0.6)
    }
}

private struct VolumeControl: View {
    @Binding var volume: Double
    let muted: Bool
    let toggleMute: () -> Void
    var enabled = true
    var muteEnabled = true

    var body: some View {
        HStack(spacing: 8) {
            Button(action: toggleMute) {
                Image(systemName: symbol)
                    .frame(width: 20, alignment: .leading)
            }
            .buttonStyle(.borderless)
            .disabled(!muteEnabled)
            .help(muted ? "Включить звук" : "Выключить звук")

            Slider(value: $volume, in: 0...1)
                .controlSize(.small)
                .disabled(!enabled)

            Text("\(Int((volume * 100).rounded()))")
                .monospacedDigit()
                .foregroundStyle(muted ? .tertiary : .secondary)
                .frame(width: 30, alignment: .trailing)
        }
    }

    private var symbol: String {
        if muted || volume <= 0.001 { return "speaker.slash.fill" }
        if volume < 0.34 { return "speaker.wave.1.fill" }
        if volume < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }
}
