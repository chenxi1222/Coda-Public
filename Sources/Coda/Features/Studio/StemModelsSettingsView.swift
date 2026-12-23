import SwiftUI
import UniformTypeIdentifiers

/// AI 分轨模型与引擎设置（移植自 mihua17 v1.5.1 `StemModelsSettingsView`
/// 的 `StemModelsManagementPage`；同文件其余设置分区本地已有，不重复移植）。
struct StemModelsManagementPage: View {
    @ObservedObject private var manager = StemModelManager.shared
    @ObservedObject private var settings = SettingsManager.shared
    @State private var method: SeparationMethod = SeparationSettings.method
    @State private var replicateToken: String = SeparationSettings.replicateToken ?? ""
    @State private var replicateModel: String = SeparationSettings.replicateModel
    @State private var hfSpace: String = SeparationSettings.huggingFaceSpace
    @State private var hfToken: String = SeparationSettings.huggingFaceToken ?? ""
    @State private var customURL: String = SeparationSettings.customAPIURL
    @State private var customKey: String = SeparationSettings.customAPIKey ?? ""
    @State private var customModel: String = SeparationSettings.customModel
    @State private var showFileImporter = false
    @State private var showFolderImporter = false
    @State private var importError: String?

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.aiStemsEnabled) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("启用 AI 本地/云端分轨伴奏（升级版）")
                        Text("默认关闭，零模型加载与后台耗电；关闭时自动取消下载并释放模型，但保留已下载文件和缓存。你仍可免费使用「在线伴奏搜索」。")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(Theme.accent)

                if settings.aiStemsEnabled {
                    Toggle(isOn: $settings.aiStemsFloatingButtonEnabled) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("播放页显示可拖动「伴奏」悬浮球")
                            Text("开启后在播放页可直接一键唤起 AI 双轨伴奏面板，支持任意拖动位置")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(Theme.accent)
                }
            }

            Section {
                Picker("分轨方式", selection: $method) {
                    ForEach(SeparationMethod.allCases) { item in
                        Text(item.label).tag(item)
                    }
                }
                .onChange(of: method) { SeparationSettings.method = $0 }

                Text(method.summary)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)

                switch method {
                case .local:
                    EmptyView()
                case .replicate:
                    SecureField("Replicate API Token（存于系统钥匙串）", text: $replicateToken)
                        .onChange(of: replicateToken) { SeparationSettings.replicateToken = $0 }
                    TextField("模型（默认 ryan5453/demucs）", text: $replicateModel)
                        .onChange(of: replicateModel) { SeparationSettings.replicateModel = $0 }
                case .huggingFace:
                    TextField("Space 地址（如 owiedotch/demucs-stem-separation）", text: $hfSpace)
                        .onChange(of: hfSpace) { SeparationSettings.huggingFaceSpace = $0 }
                    SecureField("HuggingFace Token（可选，提高配额）", text: $hfToken)
                        .onChange(of: hfToken) { SeparationSettings.huggingFaceToken = $0 }
                case .custom:
                    TextField("API 地址（https://...）", text: $customURL)
                        .onChange(of: customURL) { SeparationSettings.customAPIURL = $0 }
                    SecureField("Bearer API Key（可选，存于系统钥匙串）", text: $customKey)
                        .onChange(of: customKey) { SeparationSettings.customAPIKey = $0 }
                    TextField("模型名（默认 htdemucs）", text: $customModel)
                        .onChange(of: customModel) { SeparationSettings.customModel = $0 }
                }
            } header: {
                Text("分轨引擎（4 通道可选）")
            } footer: {
                Text("云端密钥仅加密存于本机钥匙串，绝不写入配置文件或日志；本地与云端结果写入同一缓存目录，双轨切伴奏体验完全一致。")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }

            Section("开源 CoreML 本地分轨模型（6 连接镜像断点续传）") {
                ForEach(manager.allModels) { model in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(model.name)
                                        .font(Theme.Typography.cardTitle)
                                    Text(model.formattedSize)
                                        .font(Theme.Typography.badge)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.primary.opacity(0.08), in: Capsule())
                                }
                                Text("\(model.version) · \(model.license)")
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                                Text("适用设备：\(model.deviceGuidance)")
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                                Text(model.performanceNote)
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                                Text("支持音轨：\(model.stemNames.joined(separator: " / "))")
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }

                        modelActionBar(for: model)
                    }
                    .padding(.vertical, 4)
                }

                Button {
                    showFileImporter = true
                } label: {
                    Label("导入本地模型文件（.mlmodel / .mlpackage / .mlmodelc）", systemImage: "doc.badge.plus")
                }

                Button {
                    showFolderImporter = true
                } label: {
                    Label("导入已解压模型文件夹（含 .mlmodelc / .mlpackage 目录）", systemImage: "folder.badge.plus")
                }

                if let importError {
                    Text(importError)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("分轨缓存管理（跨平台模糊命中复用）") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已缓存的伴奏与分轨音频（\(manager.stemCacheCount) 首）")
                        Text("同一首歌分轨后自动跨平台复用，无需重复下载或计算")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: manager.stemCacheBytes, countStyle: .file))
                        .font(Theme.Typography.secondary.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Button {
                    Task {
                        await CacheExportService.exportStemCacheInteractive()
                    }
                } label: {
                    Label("导出伴奏与分轨音频", systemImage: "square.and.arrow.up")
                }
                .disabled(manager.stemCacheBytes == 0)

                Button(role: .destructive) {
                    manager.clearStemCache()
                } label: {
                    Label("清空分轨缓存", systemImage: "trash")
                }
                .disabled(manager.stemCacheBytes == 0)
            }
        }
        .navigationTitle("AI 伴奏与分轨引擎")
        .onAppear { manager.refreshStates() }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item, .data, .zip, .archive, .package],
            allowsMultipleSelection: false
        ) { result in
            handleModelImportResult(result)
        }
        .fileImporter(
            isPresented: $showFolderImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            handleModelImportResult(result)
        }
    }

    private func handleModelImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            Task {
                do {
                    _ = try await manager.importLocalModel(from: url)
                    importError = nil
                } catch {
                    importError = error.localizedDescription
                }
            }
        case .failure(let error):
            importError = error.localizedDescription
        }
    }

    @ViewBuilder
    private func modelActionBar(for model: StemModelDescriptor) -> some View {
        let state = manager.states[model.id] ?? .notInstalled
        switch state {
        case .notInstalled:
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("来源：\(model.sourceLabel)")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    if let partial = manager.unfinishedBytes[model.id], partial > 0 {
                        Button("清除断点") {
                            manager.clearUnfinishedDownloads(for: model.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Button(manager.unfinishedBytes[model.id] != nil ? "继续下载" : "下载模型") {
                        manager.startDownload(for: model)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    .controlSize(.small)
                }
                if let partial = manager.unfinishedBytes[model.id], partial > 0 {
                    Text("已保留断点进度：\(ByteCountFormatter.string(fromByteCount: partial, countStyle: .file))，点击继续下载即可断点续传")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

        case .downloading(let progress, let downloaded, let total, let speed, let sourceLabel):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    let dlStr = ByteCountFormatter.string(fromByteCount: downloaded, countStyle: .file)
                    let totalStr = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                    let speedStr = speed > 1024 ? String(format: " · %.1f MB/s", speed / 1_000_000) : ""
                    Text("正在下载 \(dlStr) / \(totalStr)\(speedStr)")
                        .font(Theme.Typography.caption.monospacedDigit())
                    Spacer()
                    Button("暂停") {
                        manager.cancelDownload(for: model.id)
                    }
                    .font(Theme.Typography.caption)
                    .foregroundStyle(Theme.accent)
                    .buttonStyle(.plain)
                }
                ProgressView(value: progress)
                    .tint(Theme.accent)
                HStack {
                    Text("通道：\(sourceLabel)（6 连接并行）")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if speed > 1024, total > downloaded {
                        let eta = Int(Double(total - downloaded) / speed)
                        Text("预计剩余 \(eta)s")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

        case .compiling:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在为本机芯片编译优化 CoreML 模型…")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }

        case .installed:
            HStack {
                Label(manager.selectedModelID == model.id ? "当前使用 · 可离线分轨" : "已下载 · 可离线分轨",
                      systemImage: "checkmark.circle.fill")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.green)
                Spacer()
                if manager.selectedModelID != model.id {
                    Button("设为默认") {
                        manager.selectedModelID = model.id
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Button("删除模型", role: .destructive) {
                    manager.deleteModel(model.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.orange)
                HStack {
                    Button("断点重试") {
                        manager.startDownload(for: model)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    if manager.unfinishedBytes[model.id] != nil {
                        Button("清除进度重下", role: .destructive) {
                            manager.clearUnfinishedDownloads(for: model.id)
                            manager.startDownload(for: model)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }
}
