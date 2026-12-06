// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCSoundView.swift
//  通知铃声列表：试听、替换、还原。empty.mp3 是微信的通知音，单独标注。
//

import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

/// 微信通知音就是 Library/Sounds/empty.mp3，列表里给它加个标。
private let kWeChatNotificationSound = "empty.mp3"

@MainActor
final class WCSoundModel: ObservableObject {
    @Published var entries: [AppSoundEntry] = []
    @Published var loading = false
    @Published var partial = false
    @Published var message: String?
    @Published var busyPath: String?

    private let store = WCSoundStore()
    private var player: AVAudioPlayer?

    func scan(container: String?) async {
        guard let container, !container.isEmpty else {
            entries = []; message = "尚未定位微信容器"; return
        }
        loading = true; defer { loading = false }
        do {
            let scan = try await store.scan(container: container)
            entries = scan.files
            partial = scan.partial
        } catch is CancellationError {
        } catch {
            message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func preview(_ entry: AppSoundEntry, container: String, app: String) async {
        do {
            let selection = try await store.select(entry, container: container, app: app)
            try playData(selection.current.data, ext: (entry.path as NSString).pathExtension)
        } catch {
            message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func stopPreview() { player?.stop(); player = nil }

    private func playData(_ data: Data, ext: String) throws {
        stopPreview()
        try AVAudioSession.sharedInstance().setCategory(.playback, options: [.duckOthers])
        try AVAudioSession.sharedInstance().setActive(true)
        let p = try AVAudioPlayer(data: data, fileTypeHint: utTypeHint(ext))
        p.prepareToPlay(); p.play()
        player = p
    }

    private func utTypeHint(_ ext: String) -> String? {
        UTType(filenameExtension: ext.lowercased())?.identifier
    }

    /// 选一个铃声，拿到可还原状态后交给调用方弹详情。
    func select(_ entry: AppSoundEntry, container: String, app: String) async -> AppSoundSelection? {
        do { return try await store.select(entry, container: container, app: app) }
        catch { message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription; return nil }
    }

    func apply(url: URL, selection: AppSoundSelection, container: String, app: String) async {
        busyPath = selection.entry.path; defer { busyPath = nil }
        do {
            let data = try await store.prepareReplacement(from: url, selection: selection)
            try await store.apply(data, selection: selection, container: container, app: app)
            message = "已替换 \(selection.entry.path.components(separatedBy: "/").last ?? "")，重启微信后生效。"
            await scan(container: container)
        } catch {
            message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func restore(selection: AppSoundSelection, container: String, app: String) async {
        busyPath = selection.entry.path; defer { busyPath = nil }
        do {
            try await store.restore(selection, container: container, app: app)
            message = "已还原原始铃声，重启微信后生效。"
            await scan(container: container)
        } catch {
            message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}

struct WCSoundView: View {
    @EnvironmentObject private var store: WCLabStore
    @StateObject private var model = WCSoundModel()
    @State private var selection: AppSoundSelection?

    private var container: String? { store.selectedContainerPath ?? store.containerPath }
    private var appID: String {
        let bid = store.wechatApps.first { $0.containerPath == container }?.bundleID
        return (bid?.isEmpty == false ? bid! : "com.tencent.xin")
    }

    var body: some View {
        List {
            if model.loading && model.entries.isEmpty {
                Section { HStack { ProgressView(); Text("读取中…").foregroundStyle(.secondary) } }
            } else if model.entries.isEmpty {
                EmptyStatePlaceholder("没有铃声文件",
                                      systemImage: "bell.slash",
                                      description: Text(container == nil ? "先在「实验室」页定位微信容器。" : "微信容器里没有 Library/Sounds。"))
            } else {
                Section {
                    ForEach(model.entries) { entry in
                        Button {
                            Task {
                                guard let c = container else { return }
                                selection = await model.select(entry, container: c, app: appID)
                            }
                        } label: { row(entry) }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("empty.mp3 是微信的通知音，替换它即可换提示音。")
                        Text("列表中的音频不一定都是当前通知音，可先试听，确认后再替换。")
                        if model.partial { Text("部分目录没读全（容器授权受限）。").foregroundStyle(.orange) }
                    }
                }
            }
        }
        .navigationTitle("通知铃声")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: container) { await model.scan(container: container) }
        .onDisappear { model.stopPreview() }
        .sheet(item: Binding(get: { selection.map { SoundSheetItem(selection: $0) } },
                             set: { if $0 == nil { selection = nil } })) { item in
            NavigationStack {
                SoundDetailView(selection: item.selection, container: container ?? "", app: appID, model: model) {
                    selection = nil
                }
            }
            .presentationDetents([.medium])
        }
        .alert("通知铃声", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("好的", role: .cancel) { model.message = nil }
        } message: { Text(model.message ?? "") }
    }

    private func row(_ entry: AppSoundEntry) -> some View {
        let name = entry.path.components(separatedBy: "/").last ?? entry.path
        let isNotification = name == kWeChatNotificationSound
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.body)
                        .foregroundStyle(.primary)
                    if isNotification {
                        Text("通知音")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tint)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                }
                Text(entry.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Text(byteLabel(entry.bytes))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }

    private func byteLabel(_ bytes: Int64) -> String {
        bytes < 1024 ? "\(bytes) B" : String(format: "%.0f KB", Double(bytes) / 1024)
    }
}

private struct SoundSheetItem: Identifiable {
    let selection: AppSoundSelection
    var id: String { selection.entry.id }
}

struct SoundDetailView: View {
    let selection: AppSoundSelection
    let container: String
    let app: String
    @ObservedObject var model: WCSoundModel
    var onClose: () -> Void

    @State private var picking = false

    private var name: String { selection.entry.path.components(separatedBy: "/").last ?? selection.entry.path }
    private var isBusy: Bool { model.busyPath == selection.entry.path }

    var body: some View {
        List {
            Section {
                LabeledContent("文件", value: name)
                LabeledContent("路径", value: selection.entry.path)
                LabeledContent("时长", value: String(format: "%.1f 秒", selection.duration))
            } footer: {
                if name == kWeChatNotificationSound {
                    Text("这是微信的通知音，替换后收到消息就是新的提示音。")
                }
            }

            Section {
                Button {
                    Task { await model.preview(selection.entry, container: container, app: app) }
                } label: { Label("试听", systemImage: "play.circle") }

                Button {
                    picking = true
                } label: { Label("替换为…", systemImage: "square.and.arrow.down") }
                .disabled(isBusy)

                if selection.canRestore {
                    Button(role: .destructive) {
                        Task { await model.restore(selection: selection, container: container, app: app); onClose() }
                    } label: { Label("还原原始铃声", systemImage: "arrow.uturn.backward") }
                    .disabled(isBusy)
                }
            } footer: {
                Text("导入的音频会自动转成与原铃声相同的格式、采样率和声道。替换后需重启微信。")
            }

            if isBusy {
                Section { HStack { ProgressView(); Text("处理中…").foregroundStyle(.secondary) } }
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { model.stopPreview(); onClose() } } }
        .documentPicker(isPresented: $picking, types: audioTypes) { url in
            Task { await model.apply(url: url, selection: selection, container: container, app: app); onClose() }
        }
    }

    private var audioTypes: [UTType] {
        ["wav", "caf", "aif", "aiff", "m4a", "mp3", "aac", "flac"].compactMap { UTType(filenameExtension: $0) } + [.audio]
    }
}
