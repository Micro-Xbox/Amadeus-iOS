import SwiftUI
import UniformTypeIdentifiers

struct AmadeusSettingsSection: View {
    @ObservedObject private var amadeus = AmadeusSpeechService.shared
    @ObservedObject private var live2D = AmadeusSpeechService.shared.live2DController
    @ObservedObject private var packs = AmadeusPackCenter.shared

    @AppStorage(AmadeusDubbingMode.preferenceKey) private var dubbingMode = AmadeusDubbingMode.full

    @State private var importingKind: AmadeusPackKind?
    @State private var isImporterPresented = false

    var body: some View {
        Section {
            // Stage backdrop (procedural digital wall / optional Live2D) is completely independent of Voice TTS.
            Toggle("聊天舞台背景（数字墙 / Live2D）", isOn: Binding(
                get: { amadeus.live2DBackgroundEnabled },
                set: { amadeus.setLive2DBackgroundEnabled($0) }
            ))
            if amadeus.live2DBackgroundEnabled {
                Picker("Live2D 帧率", selection: Binding(
                    get: { live2D.frameRate },
                    set: { live2D.setFrameRate($0) }
                )) {
                    ForEach(Live2DController.frameRates, id: \.self) { rate in
                        Text("\(rate) FPS").tag(rate)
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(webSceneStatusLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let error = live2D.lastError, !error.isEmpty {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .accessibilityElement(children: .combine)
            }

            Toggle("启用 Amadeus 日语语音", isOn: Binding(
                get: { amadeus.enabled },
                set: { amadeus.setEnabled($0) }
            ))
            Picker("日语配音模式", selection: $dubbingMode) {
                Text("完整配音").tag(AmadeusDubbingMode.full)
                Text("简短配音").tag(AmadeusDubbingMode.brief)
            }
            if amadeus.enabled || amadeus.isBusy {
                HStack(spacing: 8) {
                    Circle()
                        .fill(amadeus.isBusy ? Color.orange : (amadeus.isVoicePerformanceAvailable ? Color.green : Color.secondary))
                        .frame(width: 7, height: 7)
                    Text(amadeus.statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(amadeus.isBusy ? "播放锁占用" : "播放锁空闲")
                        .font(.caption2.monospaced())
                        .foregroundStyle(amadeus.isBusy ? .orange : .secondary)
                }
                .accessibilityElement(children: .combine)

                Button("释放语音模型缓存") {
                    amadeus.unloadCachesManually()
                }
            }

            packRow(
                kind: .voice,
                emptySummary: "未导入（请导入 .gsvbundle 语音包目录）",
                detailBuilder: { descriptor in
                    var parts: [String] = [descriptor.displayName]
                    if let sr = descriptor.metadata["sample_rate"] {
                        parts.append("\(sr)Hz")
                    }
                    if let voices = descriptor.metadata["voices"] {
                        parts.append("\(voices) 音色")
                    }
                    return parts.joined(separator: " · ")
                }
            )

            packRow(
                kind: .live2d,
                emptySummary: "未导入（当前使用纯动态背景）",
                detailBuilder: { descriptor in
                    var parts: [String] = [descriptor.displayName]
                    if let patched = descriptor.metadata["patched_motions"], patched != "0" {
                        parts.append("已修复 \(patched) 个动作")
                    }
                    return parts.joined(separator: " · ")
                }
            )
        } header: {
            Text("Amadeus")
        } footer: {
            Text("聊天舞台背景、本地 GPT-SoVITS 日语语音与 Live2D 角色包均可独立开关与热导入。未导入语音包时，聊天不会触发语音合成；遇到内存紧张时可手动释放桶缓存。")
        }
        .onAppear {
            amadeus.startIfNeeded()
            packs.refresh()
        }
        .fileImporter(
            isPresented: $isImporterPresented,
            allowedContentTypes: [.folder, .package],
            allowsMultipleSelection: false
        ) { result in
            guard let kind = importingKind else { return }
            importingKind = nil
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    packs.importPack(kind: kind, from: url)
                }
            case .failure(let error):
                packs.recordPickerError(kind: kind, error: error)
            }
        }
    }

    private var webSceneStatusLabel: String {
        guard amadeus.isWebSceneReady else {
            return "WebScene：待加载"
        }
        return live2D.hasCharacter
            ? "WebScene：已就绪（含 Live2D 角色）"
            : "WebScene：已就绪（纯动态背景）"
    }

    @ViewBuilder
    private func packRow(
        kind: AmadeusPackKind,
        emptySummary: String,
        detailBuilder: (AmadeusPackDescriptor) -> String
    ) -> some View {
        let descriptor = packs.activeDescriptors[kind]
        let isImporting = packs.importingKinds.contains(kind)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(kind.displayTitle)
                        .font(.subheadline)
                    Text(descriptor.map(detailBuilder) ?? emptySummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isImporting {
                    ProgressView()
                } else {
                    Button(descriptor == nil ? "导入" : "替换") {
                        importingKind = kind
                        isImporterPresented = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if descriptor != nil {
                        Button("移除", role: .destructive) {
                            packs.removePack(kind: kind)
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }
                }
            }

            if let error = packs.lastErrors[kind], !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if let info = packs.lastSuccessMessages[kind], !info.isEmpty {
                Label(info, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        }
        .padding(.vertical, 2)
    }
}
