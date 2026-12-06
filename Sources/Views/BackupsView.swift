// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
import SwiftUI

struct BackupsView: View {
    @EnvironmentObject private var store: WCLabStore
    @State private var restoring: BackupItem?
    @State private var deleting: BackupItem?
    @State private var asksClearAll = false

    var body: some View {
        List {
            Section {
                Button {
                    store.createManualBackup()
                } label: {
                    Label("创建备份", systemImage: "plus.circle.fill")
                }
                .disabled(!store.sandboxReady)
            } footer: {
                Text("每次修改实验缓存前会自动创建一份备份，最多保留最近 15 份。")
            }

            if store.backups.isEmpty {
                ContentUnavailableView(
                    "暂无备份",
                    systemImage: "externaldrive.badge.timemachine",
                    description: Text("写入实验缓存前会自动备份原文件。")
                )
            }

            ForEach(store.backups) { item in
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Image(systemName: "archivebox")
                                .foregroundStyle(.tint)
                            Text(item.name)
                                .font(.system(.subheadline, design: .monospaced))
                                .fontWeight(.medium)
                            Spacer()
                        }
                        Text([item.accountLabel.map { "账号 \($0)" }, "\(item.fileCount) 个文件", item.sizeText]
                                .compactMap { $0 }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack {
                            Button("还原到此备份") {
                                restoring = item
                            }
                            .disabled(!store.sandboxReady)
                            Spacer()
                        }
                        .font(.subheadline)
                        .buttonStyle(.borderless)
                        .padding(.top, 4)
                    }
                    .padding(.vertical, 4)
                }
                .swipeActions(allowsFullSwipe: false) {
                    Button("删除") { deleting = item }
                        .tint(.red)
                }
            }
        }
        .navigationTitle("备份")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("清空", role: .destructive) { asksClearAll = true }
                    .tint(.red)
                    .disabled(store.backups.isEmpty)
            }
        }
        .disabled(store.isBusy)
        .refreshable { store.refreshBackups() }
        .alert("还原此备份？", isPresented: Binding(
            get: { restoring != nil },
            set: { if !$0 { restoring = nil } }
        )) {
            Button("取消", role: .cancel) { restoring = nil }
            Button("还原", role: .destructive) {
                if let b = restoring { store.restoreBackup(b) }
                restoring = nil
            }
        } message: {
            Text("将把备份中的缓存文件写回\(restoring?.accountLabel.map { "账号 \($0) 的" } ?? "")微信 mmexpt 目录，请确认微信已彻底退出后台。")
        }
        .alert("清空全部备份？", isPresented: $asksClearAll) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) { store.deleteAllBackups() }
        } message: {
            Text("将删除 \(store.backups.count) 份本地备份，不会改动微信缓存。")
        }
        .alert("删除此备份？", isPresented: Binding(
            get: { deleting != nil },
            set: { if !$0 { deleting = nil } }
        )) {
            Button("取消", role: .cancel) { deleting = nil }
            Button("删除", role: .destructive) {
                if let b = deleting { store.deleteBackup(b) }
                deleting = nil
            }
        } message: {
            Text("此操作仅移除本地备份文件，不会改动微信缓存。")
        }
    }
}
