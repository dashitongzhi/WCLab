// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCLabCallKit.m
//

#import "WCLabCallKit.h"
#import "ExptStore.h"
#import "WCSandbox.h"

#include <sys/stat.h>
#include <unistd.h>
#include <errno.h>

static NSString *const kCallKitKey = @"VoipUseCallKitSwitch";

@implementation WCLabCallKitState

- (BOOL)enabled {
    NSString *value = self.splitValue ?: self.xmlValue;
    return value != nil && value.integerValue == 0 && [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length > 0;
}

@end

@implementation WCLabCallKit

/// 微信的 +[CUtility GetLibraryCachePath] 返回的是 Library/WechatPrivate，不是 Library/Caches，
/// 所以动态配置和 mmexpt 在同一个账号目录下。
+ (NSString *)cacheDirectoryForExptDirectory:(NSString *)exptDir {
    NSString *dir = exptDir.stringByDeletingLastPathComponent;
    return dir.lastPathComponent.length >= 16 ? dir : nil;
}

#pragma mark - xml

static NSRegularExpression *WCItemRegex(void) {
    static NSRegularExpression *regex;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *pattern = [NSString stringWithFormat:@"<Item\\s+key\\s*=\\s*\"%@\"\\s*>([\\s\\S]*?)</Item>", kCallKitKey];
        regex = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    });
    return regex;
}

static NSString *WCStripCDATA(NSString *text) {
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([trimmed hasPrefix:@"<![CDATA["] && [trimmed hasSuffix:@"]]>"]) {
        trimmed = [trimmed substringWithRange:NSMakeRange(9, trimmed.length - 12)];
    }
    return trimmed;
}

static NSString *WCXmlValue(NSString *xml) {
    NSTextCheckingResult *match = [WCItemRegex() firstMatchInString:xml options:0 range:NSMakeRange(0, xml.length)];
    return match ? WCStripCDATA([xml substringWithRange:[match rangeAtIndex:1]]) : nil;
}

/// 改 xml 里这一项；value 为 nil 时删掉。没有这一项时插到 </dynacfg> 前面。
static NSString *WCXmlSettingValue(NSString *xml, NSString *value) {
    NSTextCheckingResult *match = [WCItemRegex() firstMatchInString:xml options:0 range:NSMakeRange(0, xml.length)];
    if (match) {
        if (!value) return [xml stringByReplacingCharactersInRange:match.range withString:@""];
        return [xml stringByReplacingCharactersInRange:[match rangeAtIndex:1] withString:value];
    }
    if (!value) return xml;
    NSRange end = [xml rangeOfString:@"</dynacfg>" options:NSBackwardsSearch];
    if (end.location == NSNotFound) return nil;
    NSString *item = [NSString stringWithFormat:@"<Item key=\"%@\">%@</Item>", kCallKitKey, value];
    return [xml stringByReplacingCharactersInRange:NSMakeRange(end.location, 0) withString:item];
}

#pragma mark - split archive

static NSDictionary *WCUnarchiveSplit(NSData *data) {
    if (!data.length) return nil;
    NSError *error = nil;
    NSKeyedUnarchiver *unarchiver = [[NSKeyedUnarchiver alloc] initForReadingFromData:data error:&error];
    if (!unarchiver) return nil;
    unarchiver.requiresSecureCoding = NO;
    id root = nil;
    @try {
        root = [unarchiver decodeObjectForKey:NSKeyedArchiveRootObjectKey];
    } @catch (__unused NSException *exception) {
        root = nil;
    }
    [unarchiver finishDecoding];
    return [root isKindOfClass:NSDictionary.class] ? root : nil;
}

static NSString *WCSplitValue(NSDictionary *dict) {
    id value = dict[kCallKitKey];
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) return [value stringValue];
    return nil;
}

#pragma mark - 锁定

static BOOL WCPathExists(NSString *path) {
    struct stat info;
    return lstat(path.fileSystemRepresentation, &info) == 0;
}

static BOOL WCPathLocked(NSString *path) {
    struct stat info;
    return lstat(path.fileSystemRepresentation, &info) == 0 && (info.st_flags & UF_IMMUTABLE) != 0;
}

static void WCSetPathLocked(NSString *path, BOOL locked) {
    struct stat info;
    if (lstat(path.fileSystemRepresentation, &info) != 0) return;
    u_int32_t flags = locked ? (info.st_flags | UF_IMMUTABLE) : (info.st_flags & ~UF_IMMUTABLE);
    if (flags != info.st_flags) chflags(path.fileSystemRepresentation, flags);
}

#pragma mark -

+ (BOOL)removeXmlForExptDirectory:(NSString *)exptDir error:(NSString **)outError {
    NSString *dir = [self cacheDirectoryForExptDirectory:exptDir];
    if (!dir) return YES;
    NSString *path = [dir stringByAppendingPathComponent:@"dynacfg.xml"];
    int64_t token = WCGrantAccess(dir, nil);
    WCSetPathLocked(path, NO);
    BOOL ok = unlink(path.fileSystemRepresentation) == 0 || errno == ENOENT;
    int err = errno;
    if (token >= 0) WCReleaseAccess(token);
    if (!ok && outError) *outError = [NSString stringWithFormat:@"删除 dynacfg.xml 失败 errno=%d", err];
    return ok;
}

+ (WCLabCallKitState *)stateForExptDirectory:(NSString *)exptDir {
    NSString *dir = [self cacheDirectoryForExptDirectory:exptDir];
    if (!dir) return nil;
    WCLabCallKitState *state = [WCLabCallKitState new];
    state.xmlPath = [dir stringByAppendingPathComponent:@"dynacfg.xml"];
    state.splitPath = [dir stringByAppendingPathComponent:@"DynaCfg_split.archive"];

    int64_t token = WCGrantAccess(dir, nil);
    state.xmlExists = WCPathExists(state.xmlPath);
    state.splitExists = WCPathExists(state.splitPath);
    state.locked = WCPathLocked(state.xmlPath);
    if (token >= 0) WCReleaseAccess(token);

    if (state.xmlExists) {
        NSData *data = [WCExptStore readFile:state.xmlPath diagnostic:nil];
        NSString *xml = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        state.xmlValue = xml ? WCXmlValue(xml) : nil;
    }
    if (state.splitExists) {
        state.splitValue = WCSplitValue(WCUnarchiveSplit([WCExptStore readFile:state.splitPath diagnostic:nil]));
    }
    return state;
}

+ (BOOL)writeXmlValue:(NSString *)xmlValue
           splitValue:(NSString *)splitValue
     forExptDirectory:(NSString *)exptDir
                 lock:(BOOL)lock
                error:(NSString **)outError {
    WCLabCallKitState *state = [self stateForExptDirectory:exptDir];
    if (!state) {
        if (outError) *outError = @"找不到账号的缓存目录";
        return NO;
    }
    NSString *dir = state.xmlPath.stringByDeletingLastPathComponent;
    int64_t token = WCGrantAccess(dir, nil);
    WCSetPathLocked(state.xmlPath, NO);
    WCSetPathLocked(state.splitPath, NO);
    if (token >= 0) WCReleaseAccess(token);

    NSString *diag = nil;
    NSString *xml = nil;
    if (state.xmlExists) {
        NSData *xmlData = [WCExptStore readFile:state.xmlPath diagnostic:&diag];
        xml = xmlData ? [[NSString alloc] initWithData:xmlData encoding:NSUTF8StringEncoding] : nil;
    } else {
        // 没收到过服务端动态配置时没有这个文件，新建一个只含这一项的；微信启动时会读它。
        if (!xmlValue) return YES;
        xml = @"<sysmsg><dynacfg></dynacfg></sysmsg>";
    }
    NSString *newXml = xml ? WCXmlSettingValue(xml, xmlValue) : nil;
    if (!newXml) {
        if (outError) *outError = xml ? @"dynacfg.xml 里没有 </dynacfg>，格式不认识" : (diag ?: @"读不了 dynacfg.xml");
        return NO;
    }
    if ((!state.xmlExists || ![newXml isEqualToString:xml]) &&
        ![WCExptStore writeData:[newXml dataUsingEncoding:NSUTF8StringEncoding] toPath:state.xmlPath diagnostic:&diag]) {
        if (outError) *outError = [NSString stringWithFormat:@"写 dynacfg.xml 失败：%@", diag ?: @"未知"];
        return NO;
    }

    // split 里有这个键时才改；它在 xml 之后加载，不改会把 xml 的值盖掉。
    if (state.splitExists) {
        NSDictionary *split = WCUnarchiveSplit([WCExptStore readFile:state.splitPath diagnostic:nil]);
        if (split && (split[kCallKitKey] || splitValue)) {
            NSMutableDictionary *updated = [split mutableCopy];
            if (splitValue) updated[kCallKitKey] = splitValue;
            else [updated removeObjectForKey:kCallKitKey];
            NSData *archived = [NSKeyedArchiver archivedDataWithRootObject:updated requiringSecureCoding:NO error:nil];
            if (!archived || ![WCExptStore writeData:archived toPath:state.splitPath diagnostic:&diag]) {
                if (outError) *outError = [NSString stringWithFormat:@"写 DynaCfg_split.archive 失败：%@", diag ?: @"归档失败"];
                return NO;
            }
        }
    }

    if (lock) {
        token = WCGrantAccess(dir, nil);
        WCSetPathLocked(state.xmlPath, YES);
        WCSetPathLocked(state.splitPath, YES);
        if (token >= 0) WCReleaseAccess(token);
    }
    return YES;
}

@end
