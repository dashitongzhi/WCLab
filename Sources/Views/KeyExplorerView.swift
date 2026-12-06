// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
import SwiftUI

struct KeyExplorerView: View {
    @EnvironmentObject private var store: WCLabStore
    @State private var search = ""
    @State private var onlyLab = false
    @State private var editingDraft: KeyDraft?
    @State private var deletingKey: String?

    private var filtered: [ExptKeyRecord] {
        store.allEntries.filter { rec in
            if onlyLab && !rec.isLabManaged { return false }
            if search.isEmpty { return true }
            return rec.key.localizedCaseInsensitiveContains(search)
                || rec.value.localizedCaseInsensitiveContains(search)
                || rec.exptId.contains(search)
        }
    }

    var body: some View {
        List {
            if store.allEntries.isEmpty {
                ContentUnavailableView(
                    "无实验数据",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("请在「实验室」页检测并读取微信本地实验缓存。")
                )
            } else {
                Section {
                    ForEach(filtered) { rec in
                        Button {
                            editingDraft = KeyDraft(originalKey: rec.key, key: rec.key, value: rec.value)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(rec.key)
                                        .font(.system(.subheadline, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Spacer(minLength: 6)
                                    if rec.isLabManaged {
                                        Text("WCLab")
                                            .font(.caption2)
                                            .foregroundStyle(.tint)
                                    }
                                }
                                Text(rec.value)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .swipeActions(allowsFullSwipe: false) {
                            Button("移除") { deletingKey = rec.key }
                                .tint(.red)
                        }
                    }
                } header: {
                    Text(onlyLab ? "WCLab 写入 (\(filtered.count))" : "exptappkey (\(filtered.count))")
                }

                if filtered.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
        }
        .navigationTitle("键值")
        .searchable(text: $search, prompt: "搜索 Key 或 Value")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Button {
                        onlyLab = false
                    } label: {
                        Label("全部键值", systemImage: onlyLab ? "" : "checkmark")
                    }
                    Button {
                        onlyLab = true
                    } label: {
                        Label("仅 WCLab 写入", systemImage: onlyLab ? "checkmark" : "")
                    }
                } label: {
                    Image(systemName: onlyLab ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                .disabled(store.allEntries.isEmpty)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    editingDraft = KeyDraft(originalKey: nil, key: "", value: "1")
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(!store.sandboxReady)
            }
        }
        .sheet(item: $editingDraft) { draft in
            KeyEditorView(draft: draft)
                .environmentObject(store)
        }
        .alert("移除该实验键？", isPresented: Binding(
            get: { deletingKey != nil },
            set: { if !$0 { deletingKey = nil } }
        )) {
            Button("取消", role: .cancel) { deletingKey = nil }
            Button("移除", role: .destructive) {
                if let key = deletingKey {
                    store.restoreKeys([key])
                }
                deletingKey = nil
            }
        } message: {
            Text("若有首次修改前的原始快照，将优先恢复为原始条目，否则从缓存中删除。")
        }
    }
}

struct KeyDraft: Identifiable {
    let id = UUID()
    let originalKey: String?
    var key: String
    var value: String
}

struct KeyEditorView: View {
    @State var draft: KeyDraft
    @EnvironmentObject private var store: WCLabStore
    @Environment(\.dismiss) private var dismiss
    @State private var verifyReport: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Key") {
                    TextField("clicfg_...", text: $draft.key)
                        .font(.system(.subheadline, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(draft.originalKey != nil)
                }
                Section("Value") {
                    TextField("值", text: $draft.value)
                        .font(.system(.subheadline, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if let orig = draft.originalKey {
                    Section {
                        Button("校验结构") {
                            verifyReport = store.verifyKeyReport(orig)
                        }
                        Button("还原 / 移除", role: .destructive) {
                            store.restoreKeys([orig])
                            dismiss()
                        }
                    }
                }
                if let verifyReport {
                    Section("校验结果") {
                        Text(verifyReport)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle(draft.originalKey == nil ? "新增键值" : "编辑键值")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("写入") {
                        store.writeCustomKey(key: draft.key, value: draft.value)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(draft.key.trimmingCharacters(in: .whitespaces).isEmpty
                              || draft.value.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}
