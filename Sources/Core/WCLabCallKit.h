// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCLabCallKit.h
//  改微信动态配置里的 VoipUseCallKitSwitch，打开系统来电界面（CallKit）。
//
//  微信判断能否用 CallKit（+[VoIPPushKitNotifyService isCallkitAvailable]）时，要求动态配置里
//  VoipUseCallKitSwitch == 0，没下发按 1（关）处理。动态配置存在
//    <账号目录>/dynacfg.xml            <sysmsg><dynacfg><Item key="…">值</Item>…</dynacfg></sysmsg>
//    <账号目录>/DynaCfg_split.archive  NSKeyedArchiver 归档的字典，加载时覆盖在 xml 上
//  账号目录就是 mmexpt 的上一级（新版在 Library/WechatPrivate/<md5>）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 两个文件里 VoipUseCallKitSwitch 的值；文件不存在时 exists 为 NO，键不存在时 value 为 nil。
@interface WCLabCallKitState : NSObject
@property (nonatomic, copy) NSString *xmlPath;
@property (nonatomic, copy) NSString *splitPath;
@property (nonatomic) BOOL xmlExists;
@property (nonatomic) BOOL splitExists;
@property (nonatomic, copy, nullable) NSString *xmlValue;
@property (nonatomic, copy, nullable) NSString *splitValue;
@property (nonatomic) BOOL locked;
/// split 里有值就以它为准，否则用 xml 的；都没有按 1。
@property (nonatomic, readonly) BOOL enabled;
@end

@interface WCLabCallKit : NSObject

/// 由账号的 mmexpt 目录推出动态配置所在的账号目录。
+ (nullable NSString *)cacheDirectoryForExptDirectory:(NSString *)exptDir;

+ (nullable WCLabCallKitState *)stateForExptDirectory:(NSString *)exptDir;

/// 删掉 dynacfg.xml（还原“原本没有这个文件”）。
+ (BOOL)removeXmlForExptDirectory:(NSString *)exptDir error:(NSString * _Nullable * _Nullable)outError;

/// 两个文件里都写入 value；value 为 nil 表示删掉这个键（还原“原本没有”）。
/// dynacfg.xml 不存在时会新建一个只含这一项的文件。
/// xmlValue / splitValue 分开传，便于各自还原成原值。
+ (BOOL)writeXmlValue:(nullable NSString *)xmlValue
           splitValue:(nullable NSString *)splitValue
     forExptDirectory:(NSString *)exptDir
                 lock:(BOOL)lock
                error:(NSString * _Nullable * _Nullable)outError;

@end

NS_ASSUME_NONNULL_END
