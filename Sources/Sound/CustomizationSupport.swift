// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  CustomizationSupport.swift
//  通知铃声 / 启动图功能的公共支撑：移植自 GestaltX（同为 GPL-3.0），
//  错误文案换成中文，去掉 L() 本地化依赖。
//

import Foundation
import CryptoKit

/// 带可读提示的失败。沿用 GestaltX 里抛出的英文消息做键，这里翻成中文；没翻到的原样显示。
struct CustomizationFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { CustomizationFailure.table[message] ?? message }

    private static let table: [String: String] = [
        "The files changed. Read again before applying.": "文件已变化，请重新读取后再操作。",
        "A file with this name already exists. Select it from the list to replace it.": "已有同名文件，请从列表里选中它再替换。",
        "The device container could not be located. Read again.": "没能定位到容器，请重新读取。",
        "The app replaced this file. Its existing backup was kept.": "微信改写了这个文件，已保留原有备份。",
        "This audio format is not supported.": "不支持这种音频格式。",
        "Choose notification audio shorter than 30 seconds and smaller than 32 MB.": "请选择时长 30 秒内、不超过 32 MB 的音频。",
        "This format cannot be converted. Import audio with the same format, sample rate and channel count.": "这种格式无法转换，请导入格式、采样率、声道数都一致的音频。",
        "Enter the notification sound's exact filename, including its extension.": "请填铃声完整文件名，含扩展名。",
        "No saved original was found for this sound. The app may have replaced it after the last edit.": "没找到这个铃声的原始备份，可能微信在上次替换后又改写过。",
        "The original backup is invalid or belongs to another file. It was kept unchanged.": "原始备份无效或属于别的文件，已原样保留。",
        "This image could not be used. Choose another image.": "这张图片用不了，换一张。",
        "No launch images found. Open the app once, close it, then read again.": "没找到启动图，先打开一次微信再退出，然后重新读取。",
        "Some files could not be restored. The backup has been kept.": "有文件没能还原，备份已保留。",
        "No saved original was found for this launch image.": "没找到启动图的原始备份。",
    ]
}

enum CustomizationFiles {
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
