import SwiftUI
import UniformTypeIdentifiers

struct RAGSettingsSection: View {
    @ObservedObject private var rag = CharacterRAGService.shared
    @ObservedObject private var packs = AmadeusPackCenter.shared

    @State private var isImporterPresented = false

    var body: some View {
        Section {
            Toggle("启用本地 RAG", isOn: Binding(get: { rag.enabled }, set: { rag.setEnabled($0) }))
            if rag.enabled || rag.activeTurnCount > 0 {
                HStack(spacing: 8) {
                    if rag.state == .loading { ProgressView() }
                    Text(rag.statusText)
                        .font(.footnote)
                        .foregroundStyle(statusColor)
                }
                .accessibilityElement(children: .combine)

                if rag.state == .failed && rag.hasInstalledPack {
                    Button("重新加载") { rag.setEnabled(true) }
                } else if rag.state == .ready {
                    Button("释放内存（转待机）") {
                        rag.requestIdleEvictionIfNeeded(reason: "manual_standby")
                    }
                }

                if let last = rag.lastRetrievalText {
                    Text(last).font(.footnote).foregroundStyle(.secondary)
                }
            }

            ragPackRow
        } header: {
            Text("RAG")
        } footer: {
            Text("开启后加载本地 E5 模型，由聊天模型按需调用资料检索工具。可导入含预编译 E5SmallFP32.mlmodelc 的完整或脱敏 RAG 知识包；空闲或内存紧张时会自动转入待机状态，下次检索时透明重载。")
        }
        .onAppear {
            rag.startIfNeeded()
            packs.refresh()
        }
        .fileImporter(
            isPresented: $isImporterPresented,
            allowedContentTypes: [.folder, .package],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    packs.importPack(kind: .rag, from: url)
                }
            case .failure(let error):
                packs.recordPickerError(kind: .rag, error: error)
            }
        }
    }

    private var statusColor: Color {
        switch rag.state {
        case .failed:
            return rag.hasInstalledPack ? .red : .secondary
        case .standby:
            return .orange
        default:
            return .secondary
        }
    }

    @ViewBuilder
    private var ragPackRow: some View {
        let descriptor = packs.activeDescriptors[.rag]
        let isImporting = packs.importingKinds.contains(.rag)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(AmadeusPackKind.rag.displayTitle)
                        .font(.subheadline)
                    Text(descriptor.map(ragPackSummary) ?? "未导入（请导入含 mobile-manifest.json 的知识包目录）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isImporting {
                    ProgressView()
                } else {
                    Button(descriptor == nil ? "导入" : "替换") {
                        isImporterPresented = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if descriptor != nil {
                        Button("移除", role: .destructive) {
                            packs.removePack(kind: .rag)
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }
                }
            }

            if let error = packs.lastErrors[.rag], !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if let info = packs.lastSuccessMessages[.rag], !info.isEmpty {
                Label(info, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        }
        .padding(.vertical, 2)
    }

    private func ragPackSummary(_ descriptor: AmadeusPackDescriptor) -> String {
        var parts: [String] = [descriptor.displayName]
        if let count = descriptor.metadata["chunk_count"] {
            parts.append("\(count) 条片段")
        }
        if descriptor.metadata["sanitized"] == "true" {
            parts.append("纯中文脱敏")
        }
        return parts.joined(separator: " · ")
    }
}
