// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
import Foundation

/// 精选实验的分类，由功能清单下发。
struct LabCategory: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let symbol: String
}

struct ExptKeyValue: Codable, Hashable {
    let key: String
    let value: String
}

/// 一个功能可能要同时改好几个键，开关时按整组写入和还原。
struct LabExperiment: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let desc: String?
    let category: String?
    let keys: [ExptKeyValue]
}

/// WCLabFeatures.json：分类 + 功能。App 里打包一份作为默认，启动时用远程的覆盖。
struct FeatureCatalog: Codable {
    let timestamp: Double?
    let categories: [LabCategory]?
    let features: [LabExperiment]
}

/// 旧版 ABTestConfigDesc.json，一项只对应一个键。
struct RemoteDescItem: Codable, Hashable {
    let key: String
    let value: String?
    let title: String?
    let desc: String?
}

struct RemoteDescPayload: Codable {
    let timestamp: Double?
    let items: [RemoteDescItem]
}

enum ConfigApplyMode: Int, CaseIterable, Identifiable {
    case merge = 0
    case replace = 1

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .merge: return "覆写"
        case .replace: return "替换"
        }
    }

    var subtitle: String {
        switch self {
        case .merge: return "保留微信原有实验，仅覆盖或新增配置包内的键。"
        case .replace: return "清空原实验缓存，完全以新配置包重建（写入前自动备份）。"
        }
    }
}

struct AccountSpace: Identifiable, Hashable {
    var id: String { path }
    let path: String
    let hashLabel: String

    init(path: String) {
        self.path = path
        let parent = (path as NSString).deletingLastPathComponent
        let folder = (parent as NSString).lastPathComponent
        if folder.count > 10 {
            self.hashLabel = String(folder.prefix(6)) + "…" + String(folder.suffix(4))
        } else {
            self.hashLabel = folder.isEmpty ? "默认账号" : folder
        }
    }
}

struct ExptKeyRecord: Identifiable, Hashable {
    var id: String { key }
    let key: String
    let value: String
    let exptId: String
    let isLabManaged: Bool
}

struct BackupItem: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let path: String
    let sizeText: String
    let fileCount: Int
    /// 备份来自哪个账号目录，旧备份没有记录。
    let sourceDirectory: String?

    var accountLabel: String? { sourceDirectory.map { AccountSpace(path: $0).hashLabel } }
}

struct OriginalKeySnapshot: Codable {
    let existed: Bool
    let exptId: String?
    let itemBytesBase64: String?
    let originalValue: String?
}

struct StagedConfigPack {
    let sourceName: String
    let entries: [String: String]
    /// 远程同步得到的包只含功能清单里的键，这里记下功能数用于展示。
    var featureCount: Int = 0
    let timestampText: String?
    let isRemote: Bool
}

struct HotUpdateInfo {
    let hasUpdate: Bool
    let versionHex: String?
    let md5Short: String?
    let zipFileName: String?
    let zipSize: UInt64
    let modifiedDate: Date?
    let hasExtractedDir: Bool
}

enum CuratedCatalog {
    static let bundled: FeatureCatalog = {
        guard let url = Bundle.main.url(forResource: "WCLabFeatures", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(FeatureCatalog.self, from: data) else {
            return FeatureCatalog(timestamp: nil, categories: nil, features: [])
        }
        return catalog
    }()

    /// 新格式直接解；旧版 desc（{items:[...]} 或数组）一键一项，分类按键名推断。
    static func decode(_ data: Data) -> FeatureCatalog? {
        let decoder = JSONDecoder()
        if let catalog = try? decoder.decode(FeatureCatalog.self, from: data), !catalog.features.isEmpty {
            return catalog
        }
        let legacy = (try? decoder.decode(RemoteDescPayload.self, from: data))
            ?? (try? decoder.decode([RemoteDescItem].self, from: data)).map { RemoteDescPayload(timestamp: nil, items: $0) }
        guard let legacy, !legacy.items.isEmpty else { return nil }
        let features = legacy.items.map { item in
            let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return LabExperiment(
                id: item.key,
                title: title.isEmpty ? item.key : title,
                desc: item.desc,
                category: inferCategory(for: item.key + " " + title),
                keys: [ExptKeyValue(key: item.key, value: item.value ?? "1")]
            )
        }
        return FeatureCatalog(timestamp: legacy.timestamp, categories: nil, features: features)
    }

    private static func inferCategory(for text: String) -> String {
        let lower = text.lowercased()
        if lower.contains("moment") || lower.contains("sns") || lower.contains("朋友圈") {
            return "moments"
        }
        if lower.contains("chat") || lower.contains("msg") || lower.contains("album") || lower.contains("聊天") || lower.contains("图片") {
            return "chat"
        }
        if lower.contains("redesign") || lower.contains("glass") || lower.contains("ui") || lower.contains("main_frame") || lower.contains("apns") || lower.contains("session") || lower.contains("首页") || lower.contains("通知") {
            return "visual"
        }
        return "utility"
    }
}

/// 一个已安装的微信实例（多开时分身各占一个）。
struct WeChatAppInfo: Identifiable, Hashable {
    let containerPath: String
    let bundleID: String
    let displayName: String

    var id: String { containerPath }
    /// 容器目录名就是 UUID。
    var uuid: String { (containerPath as NSString).lastPathComponent }
    /// 手动添加的目录只知道容器，不知道 Bundle ID，就用容器目录名代替。
    var shortName: String { bundleID.isEmpty ? String(uuid.prefix(8)) : bundleID }
}
