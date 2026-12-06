// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCSandbox.m
//  沙盒扩展获取 + 微信数据容器定位。
//
//  App Group 的选择与授权流程对齐 GestaltX 的可用实现：
//    1. 先取「生效签名」里的 App Group（SecTask），取不到就解析 Mach-O 内嵌签名；
//    2. 逐个 Group、逐个 flag 组合去试，而不是押注在第一个上；
//    3. -4（软链没建起来）时补建 Library/Caches 再重试；
//    4. 记住成功的 Group，后续授权直接复用。
//

#import "WCSandbox.h"
#import "worse_query.h"

#include <dlfcn.h>
#include <xpc/xpc.h>
#include <sys/stat.h>
#include <sys/mount.h>
#include <sys/sysctl.h>
#include <sys/fsgetpath.h>
#include <dirent.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/fat.h>
#include <libkern/OSByteOrder.h>

static NSString *const kOwnGroup = @"group.com.huami.wclab";
/// GestaltX 使用的 Group，已在该设备上验证可以签发扩展，作为兜底。
static NSString *const kPeerGroup = @"group.com.huami.gestultx";
static NSString *const kOverrideKey = @"wclab.appGroupOverride";
static NSString *const kAppsRoot = @"/private/var/mobile/Containers/Data/Application";

static NSString *WCLastGoodGroup;   // 只在授权串行调用里读写
static NSString *WCPreferredContainerPath;   // 多开时选中的微信容器
NSString *WCPreferredContainer(void);

static void WCSandboxLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void WCSandboxLog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    NSLog(@"[WCSandbox] %@", message);
    [[NSNotificationCenter defaultCenter] postNotificationName:@"WCLab.sandbox.log"
                                                        object:nil
                                                      userInfo:@{@"message": message}];
}

#pragma mark - 生效签名里的 App Group

static id WCCopyEntitlement(NSString *key) {
    void *security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
    if (!security) return nil;
    typedef void *(*create_fn)(CFAllocatorRef);
    typedef CFTypeRef (*copy_fn)(void *, CFStringRef, CFErrorRef *);
    create_fn createTask = (create_fn)dlsym(security, "SecTaskCreateFromSelf");
    copy_fn copyValue = (copy_fn)dlsym(security, "SecTaskCopyValueForEntitlement");
    id value = nil;
    if (createTask && copyValue) {
        void *task = createTask(kCFAllocatorDefault);
        if (task) {
            CFTypeRef raw = copyValue(task, (__bridge CFStringRef)key, NULL);
            value = CFBridgingRelease(raw);
            CFRelease(task);
        }
    }
    dlclose(security);
    return value;
}

static NSArray<NSString *> *WCStringsFromEntitlement(id value) {
    NSMutableArray<NSString *> *groups = [NSMutableArray array];
    if ([value isKindOfClass:NSString.class]) [groups addObject:value];
    if ([value isKindOfClass:NSArray.class]) {
        for (id item in value) {
            if ([item isKindOfClass:NSString.class] && [item length]) [groups addObject:item];
        }
    }
    return groups;
}

NSArray<NSString *> *WCEntitledAppGroups(void) {
    return WCStringsFromEntitlement(WCCopyEntitlement(@"com.apple.security.application-groups"));
}

#pragma mark - Mach-O 内嵌签名解析（SecTask 取不到时的兜底）

static BOOL WCRange(NSUInteger offset, NSUInteger length, NSUInteger size) {
    return offset <= size && length <= size - offset;
}
static uint32_t WCRead32(const uint8_t *p, NSUInteger offset) {
    uint32_t value; memcpy(&value, p + offset, sizeof(value)); return value;
}
static uint64_t WCRead64(const uint8_t *p, NSUInteger offset) {
    uint64_t value; memcpy(&value, p + offset, sizeof(value)); return value;
}

static NSDictionary *WCSignatureEntitlements(const uint8_t *bytes, NSUInteger size) {
    if (size < 12 || OSSwapBigToHostInt32(WCRead32(bytes, 0)) != 0xfade0cc0) return nil;
    NSUInteger total = OSSwapBigToHostInt32(WCRead32(bytes, 4));
    NSUInteger count = OSSwapBigToHostInt32(WCRead32(bytes, 8));
    if (total < 12 || total > size || count > (total - 12) / 8) return nil;
    for (NSUInteger i = 0; i < count; i++) {
        NSUInteger offset = OSSwapBigToHostInt32(WCRead32(bytes, 12 + i * 8 + 4));
        if (!WCRange(offset, 8, total)) continue;
        uint32_t magic = OSSwapBigToHostInt32(WCRead32(bytes, offset));
        NSUInteger length = OSSwapBigToHostInt32(WCRead32(bytes, offset + 4));
        if (magic != 0xfade7171 || length < 8 || !WCRange(offset, length, total)) continue;
        NSData *plist = [NSData dataWithBytes:bytes + offset + 8 length:length - 8];
        id value = [NSPropertyListSerialization propertyListWithData:plist
                                                             options:NSPropertyListImmutable
                                                              format:NULL
                                                               error:nil];
        if ([value isKindOfClass:NSDictionary.class]) return value;
    }
    return nil;
}

static NSDictionary *WCThinEntitlements(const uint8_t *bytes, NSUInteger size) {
    if (size < sizeof(struct mach_header)) return nil;
    uint32_t magic = WCRead32(bytes, 0);
    BOOL is64 = magic == MH_MAGIC_64;
    if (!is64 && magic != MH_MAGIC) return nil;
    NSUInteger headerSize = is64 ? sizeof(struct mach_header_64) : sizeof(struct mach_header);
    if (size < headerSize) return nil;
    uint32_t count = WCRead32(bytes, 16), commandBytes = WCRead32(bytes, 20);
    if (!WCRange(headerSize, commandBytes, size) || count > commandBytes / sizeof(struct load_command)) return nil;
    NSUInteger cursor = headerSize, end = headerSize + commandBytes;
    for (uint32_t i = 0; i < count; i++) {
        if (!WCRange(cursor, sizeof(struct load_command), end)) return nil;
        uint32_t command = WCRead32(bytes, cursor), length = WCRead32(bytes, cursor + 4);
        if (length < sizeof(struct load_command) || !WCRange(cursor, length, end)) return nil;
        if (command == LC_CODE_SIGNATURE) {
            if (length < sizeof(struct linkedit_data_command)) return nil;
            NSUInteger offset = WCRead32(bytes, cursor + 8), signatureSize = WCRead32(bytes, cursor + 12);
            if (!WCRange(offset, signatureSize, size)) return nil;
            return WCSignatureEntitlements(bytes + offset, signatureSize);
        }
        cursor += length;
    }
    return nil;
}

static NSDictionary *WCEntitlementsInMachOData(NSData *data) {
    const uint8_t *bytes = data.bytes;
    NSUInteger size = data.length;
    if (size < sizeof(struct fat_header)) return nil;
    NSDictionary *thin = WCThinEntitlements(bytes, size);
    if (thin) return thin;
    uint32_t magic = OSSwapBigToHostInt32(WCRead32(bytes, 0));
    BOOL is64 = magic == FAT_MAGIC_64;
    if (!is64 && magic != FAT_MAGIC) return nil;
    NSUInteger count = OSSwapBigToHostInt32(WCRead32(bytes, 4));
    NSUInteger stride = is64 ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
    if (count > (size - sizeof(struct fat_header)) / stride) return nil;
    const struct mach_header *loaded = _dyld_get_image_header(0);
    for (NSUInteger i = 0; i < count; i++) {
        NSUInteger item = sizeof(struct fat_header) + i * stride;
        cpu_type_t cpu = (cpu_type_t)OSSwapBigToHostInt32(WCRead32(bytes, item));
        cpu_subtype_t subtype = (cpu_subtype_t)OSSwapBigToHostInt32(WCRead32(bytes, item + 4));
        if (loaded && (cpu != loaded->cputype ||
                       (subtype & ~CPU_SUBTYPE_MASK) != (loaded->cpusubtype & ~CPU_SUBTYPE_MASK))) continue;
        uint64_t offset = is64 ? OSSwapBigToHostInt64(WCRead64(bytes, item + 8))
                               : OSSwapBigToHostInt32(WCRead32(bytes, item + 8));
        uint64_t length = is64 ? OSSwapBigToHostInt64(WCRead64(bytes, item + 16))
                               : OSSwapBigToHostInt32(WCRead32(bytes, item + 12));
        if (offset > NSUIntegerMax || length > NSUIntegerMax ||
            !WCRange((NSUInteger)offset, (NSUInteger)length, size)) continue;
        NSDictionary *value = WCThinEntitlements(bytes + offset, (NSUInteger)length);
        if (value) return value;
    }
    return nil;
}

static NSArray<NSString *> *WCSignedAppGroupsFallback(void) {
    const char *mainImage = _dyld_get_image_name(0);
    NSString *path = mainImage ? [NSString stringWithUTF8String:mainImage] : NSBundle.mainBundle.executablePath;
    NSData *binary = path ? [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil] : nil;
    NSDictionary *entitlements = binary ? WCEntitlementsInMachOData(binary) : nil;
    return WCStringsFromEntitlement(entitlements[@"com.apple.security.application-groups"]);
}

#pragma mark - 候选 Group

NSString *WCAppGroupOverride(void) {
    NSString *value = [NSUserDefaults.standardUserDefaults stringForKey:kOverrideKey];
    value = [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return value.length ? value : nil;
}

void WCSetAppGroupOverride(NSString *_Nullable group) {
    NSString *value = [group stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (value.length) {
        [NSUserDefaults.standardUserDefaults setObject:value forKey:kOverrideKey];
    } else {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:kOverrideKey];
    }
    WCLastGoodGroup = nil;
}

NSArray<NSString *> *WCAppGroupCandidates(void) {
    NSMutableOrderedSet<NSString *> *ordered = [NSMutableOrderedSet orderedSet];
    NSString *override = WCAppGroupOverride();
    if (override) [ordered addObject:override];
    if (WCLastGoodGroup) [ordered addObject:WCLastGoodGroup];

    // 自己的 Group 放前面，其次才是同签名的其它 Group。
    NSMutableArray<NSString *> *signedGroups = [NSMutableArray array];
    [signedGroups addObjectsFromArray:WCEntitledAppGroups()];
    if (!signedGroups.count) [signedGroups addObjectsFromArray:WCSignedAppGroupsFallback()];
    for (NSString *group in signedGroups) {
        if ([group isEqualToString:kOwnGroup]) [ordered addObject:group];
    }
    for (NSString *group in signedGroups) [ordered addObject:group];

    [ordered addObject:kOwnGroup];
    [ordered addObject:kPeerGroup];
    NSString *bundleGroup = [@"group." stringByAppendingString:NSBundle.mainBundle.bundleIdentifier ?: @"com.huami.wclab"];
    [ordered addObject:bundleGroup];

    NSMutableArray<NSString *> *result = [NSMutableArray array];
    for (NSString *group in ordered) {
        if (group.length && ![result containsObject:group]) [result addObject:group];
    }
    return result;
}

NSArray<NSString *> *WCUsableAppGroups(void) {
    NSMutableArray<NSString *> *usable = [NSMutableArray array];
    for (NSString *group in WCAppGroupCandidates()) {
        if ([NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group]) {
            [usable addObject:group];
        }
    }
    return usable;
}

NSString *WCResolvedAppGroup(void) {
    if (WCLastGoodGroup) return WCLastGoodGroup;
    NSString *override = WCAppGroupOverride();
    if (override && [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:override]) {
        return override;
    }
    return WCUsableAppGroups().firstObject;
}

#pragma mark - 授权

static NSString *WCDescribe(int64_t code) {
    switch (code) {
        case -1: return @"group unavailable";
        case -2: return @"API missing";
        case -3: return @"query create failed";
        case -4: return @"symlink failed";
        case -5: return @"query rejected";
        case -6: return @"no token";
        case -8: return @"token does not open target";
        case -255: return @"target missing";
        default: return [NSString stringWithFormat:@"%lld", code];
    }
}

static BOOL WCEnsureGroupCaches(NSString *group) {
    NSURL *root = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
    if (!root) return NO;
    NSURL *caches = [root URLByAppendingPathComponent:@"Library/Caches"];
    return [NSFileManager.defaultManager createDirectoryAtURL:caches
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:nil];
}

static BOOL WCTargetOpens(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd >= 0) { close(fd); return YES; }
    return errno != EPERM;
}

/// 逐个 Group / flag 组合尝试，返回第一个真正能打开 target 的 handle。
static int64_t WCGrantAccessVerbose(NSString *path, NSMutableArray<NSString *> *attempts) {
    NSArray<NSString *> *usable = WCUsableAppGroups();
    if (!usable.count) {
        if (attempts) [attempts addObject:@"没有可用的 App Group（签名里没有 group，或容器不存在）"];
        return -1;
    }
    for (NSString *group in usable) {
        for (int pass = 0; pass < 2; ++pass) {
            BOOL alt = (pass == 1);
            NSString *label = [NSString stringWithFormat:@"%@/%@", group, alt ? @"alt" : @"std"];
            int64_t handle = worse_query(path, group, alt, false);
            if (handle == -4) {
                // 软链建不起来通常是 Group 容器里还没有 Library/Caches。
                WCEnsureGroupCaches(group);
                handle = worse_query(path, group, alt, false);
            }
            if (handle >= 0) {
                if (WCTargetOpens(path)) {
                    WCLastGoodGroup = group;
                    if (attempts) [attempts insertObject:[NSString stringWithFormat:@"%@: ok", label] atIndex:0];
                    return handle;
                }
                worse_query_release(handle);
                handle = -8;
            }
            if (attempts) [attempts addObject:[NSString stringWithFormat:@"%@: %@", label, WCDescribe(handle)]];
            if (handle == -2) break; // 系统没有这套 API，换 flag 也没用
        }
    }
    return -1;
}

int64_t WCGrantAccess(NSString *path, NSString *_Nullable *_Nullable method) {
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0 && errno == ENOENT) {
        if (method) *method = WCDescribe(-255);
        return -1;
    }
    NSMutableArray<NSString *> *attempts = [NSMutableArray array];
    int64_t handle = WCGrantAccessVerbose(path, attempts);
    if (method) *method = [attempts componentsJoinedByString:@"; "];
    return handle;
}

void WCReleaseAccess(int64_t handle) {
    worse_query_release(handle);
}

BOOL WCSetCacheFilesLocked(NSString *dir, BOOL locked) {
    if (!dir.length) return NO;
    BOOL ok = YES;
    for (NSString *name in @[@"exptappkey.cache", @"exptappitem.cache"]) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        struct stat info;
        if (lstat(path.fileSystemRepresentation, &info) != 0) { ok = NO; continue; }
        u_int32_t flags = locked ? (info.st_flags | UF_IMMUTABLE) : (info.st_flags & ~UF_IMMUTABLE);
        if (flags != info.st_flags && chflags(path.fileSystemRepresentation, flags) != 0) ok = NO;
    }
    return ok;
}

BOOL WCCacheFilesLocked(NSString *dir) {
    if (!dir.length) return NO;
    NSString *path = [dir stringByAppendingPathComponent:@"exptappkey.cache"];
    struct stat info;
    if (lstat(path.fileSystemRepresentation, &info) != 0) return NO;
    return (info.st_flags & UF_IMMUTABLE) != 0;
}

BOOL WCProcessIsRunning(NSString *name) {
    if (!name.length) return NO;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) return NO;
    NSMutableData *buffer = [NSMutableData dataWithLength:size];
    if (sysctl(mib, 4, buffer.mutableBytes, &size, NULL, 0) != 0) return NO;
    struct kinfo_proc *procs = (struct kinfo_proc *)buffer.mutableBytes;
    size_t count = size / sizeof(struct kinfo_proc);
    const char *target = name.UTF8String;
    for (size_t i = 0; i < count; i++) {
        const char *comm = procs[i].kp_proc.p_comm;
        if (comm && strcmp(comm, target) == 0) return YES;
    }
    return NO;
}

#pragma mark - 诊断

NSString *WCAppGroupDiagnostics(void) {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"Bundle ID：%@\n", NSBundle.mainBundle.bundleIdentifier ?: @"?"];
    NSString *override = WCAppGroupOverride();
    [out appendFormat:@"手动指定：%@\n", override ?: @"（无）"];
    [out appendFormat:@"成功过：%@\n", WCLastGoodGroup ?: @"（无）"];

    NSArray<NSString *> *effective = WCEntitledAppGroups();
    NSArray<NSString *> *embedded = WCSignedAppGroupsFallback();
    [out appendFormat:@"生效签名 Group（%lu）：%@\n", (unsigned long)effective.count,
     effective.count ? [effective componentsJoinedByString:@", "] : @"空"];
    [out appendFormat:@"内嵌签名 Group（%lu）：%@\n", (unsigned long)embedded.count,
     embedded.count ? [embedded componentsJoinedByString:@", "] : @"空"];

    [out appendString:@"\n候选与容器：\n"];
    for (NSString *group in WCAppGroupCandidates()) {
        NSURL *url = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
        [out appendFormat:@"  %@ %@\n", url ? @"✓" : @"✗", group];
        if (url) [out appendFormat:@"      %@\n", url.path];
    }

    NSMutableArray<NSString *> *attempts = [NSMutableArray array];
    int64_t handle = WCGrantAccessVerbose(@"/private/var/mobile/Library", attempts);
    if (handle >= 0) WCReleaseAccess(handle);
    [out appendFormat:@"\n授权 /private/var/mobile/Library：%@\n", handle >= 0 ? @"成功" : @"失败"];
    for (NSString *line in attempts) [out appendFormat:@"  %@\n", line];

    [attempts removeAllObjects];
    NSString *container = nil;
    handle = -1;
    NSString *probe = WCWeChatDataContainer(nil);
    if (probe) {
        handle = WCGrantAccessVerbose(probe, attempts);
        container = probe;
    }
    [out appendFormat:@"\n微信容器：%@\n", container ?: @"未定位"];
    for (NSString *line in attempts) [out appendFormat:@"  %@\n", line];
    if (handle >= 0) WCReleaseAccess(handle);

    NSFileManager *files = NSFileManager.defaultManager;
    for (NSString *group in WCUsableAppGroups()) {
        NSURL *root = [files containerURLForSecurityApplicationGroupIdentifier:group];
        NSURL *caches = [root URLByAppendingPathComponent:@"Library/Caches"];
        struct stat info;
        if (lstat(caches.fileSystemRepresentation, &info) == 0) {
            [out appendFormat:@"\n%@ 的 Library/Caches：%@\n", group,
             S_ISLNK(info.st_mode) ? @"是软链（上次没还原干净）" : (S_ISDIR(info.st_mode) ? @"目录" : @"其它类型")];
        } else {
            [out appendFormat:@"\n%@ 的 Library/Caches：不存在\n", group];
        }
    }
    return out;
}

#pragma mark - 微信容器定位

/// 直接列 .../Data/Application，靠每个容器的 metadata plist 认出微信。
/// 比 inode 反查快，也不依赖 LaunchServices 数据库格式。
static NSString *WCContainerFromMetadata(NSString **diagnostic) {
    NSMutableString *log = [NSMutableString string];
    NSString *method = nil;
    int64_t token = WCGrantAccess(kAppsRoot, &method);
    [log appendFormat:@"授权 App 容器父目录：%@\n", method ?: @"(nil)"];
    if (token < 0) {
        if (diagnostic) *diagnostic = log;
        return nil;
    }

    NSString *found = nil;
    DIR *dir = opendir(kAppsRoot.fileSystemRepresentation);
    if (!dir) {
        [log appendFormat:@"opendir 失败 errno=%d (%s)\n", errno, strerror(errno)];
        WCReleaseAccess(token);
        if (diagnostic) *diagnostic = log;
        return nil;
    }
    NSUInteger scanned = 0;
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL && !found) {
        const char *raw = entry->d_name;
        if (raw[0] == '.') continue;
        NSString *uuid = [NSString stringWithUTF8String:raw];
        if (![[NSUUID alloc] initWithUUIDString:uuid]) continue;
        scanned++;
        NSString *container = [kAppsRoot stringByAppendingPathComponent:uuid];
        NSString *meta = [container stringByAppendingPathComponent:
                          @".com.apple.mobile_container_manager.metadata.plist"];
        NSData *data = [NSData dataWithContentsOfFile:meta options:0 error:nil];
        if (!data.length || data.length > 64 * 1024) continue;
        NSDictionary *plist = [NSPropertyListSerialization propertyListWithData:data
                                                                       options:NSPropertyListImmutable
                                                                        format:NULL
                                                                         error:nil];
        NSString *identifier = plist[@"MCMMetadataIdentifier"];
        if ([identifier isEqualToString:@"com.tencent.xin"]) {
            found = container;
            [log appendFormat:@"命中 %@ → %@\n", uuid, identifier];
        }
    }
    closedir(dir);
    [log appendFormat:@"扫描 %lu 个容器目录%@\n", (unsigned long)scanned, found ? @"" : @"，未命中"];
    WCReleaseAccess(token);
    if (diagnostic) *diagnostic = log;
    return found;
}

typedef void *(*q_create_fn)(void);
typedef void (*q_set_class_fn)(void *, uint64_t);
typedef void (*q_set_identifiers_fn)(void *, xpc_object_t);
typedef void (*q_set_flags_fn)(void *, uint64_t);
typedef void *(*q_get_one_fn)(void *);
typedef const char *(*q_obj_path_fn)(void *);
typedef void (*q_free_fn)(void *);

/// 用 fsgetpath 做 inode 反查，扫描出微信数据容器的 UUID。
static NSString *WCInodeScanWeChatContainer(NSMutableString *log) {
    struct statfs volume;
    if (statfs(NSHomeDirectory().fileSystemRepresentation, &volume) != 0) {
        [log appendString:@"inode 扫描：statfs 失败\n"];
        return nil;
    }
    uint64_t top = 0;
    NSString *probe = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    int fd = open(probe.fileSystemRepresentation, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) == 0) top = st.st_ino;
        close(fd);
        unlink(probe.fileSystemRepresentation);
    }
    const uint64_t margin = 262144, fallbackTop = 40000000;
    uint64_t start = top ? top + margin : fallbackTop;

    char path[PATH_MAX];
    NSTimeInterval began = NSProcessInfo.processInfo.systemUptime;
    uint64_t scanned = 0, hits = 0;
    NSString *found = nil;

    for (uint64_t inode = start; inode >= 16; --inode) {
        if ((inode & 4095) == 0 && NSProcessInfo.processInfo.systemUptime - began > 20.0) break;
        scanned++;
        if (fsgetpath(path, sizeof(path), &volume.f_fsid, inode) <= 0) continue;
        if (!strstr(path, "Containers/Data/Application/")) continue;
        if (!strstr(path, "com.tencent.xin")) continue;
        hits++;
        NSString *full = [NSString stringWithUTF8String:path];
        if (!full.length) continue;
        if ([full hasPrefix:@"/var/"]) full = [@"/private" stringByAppendingString:full];
        NSArray<NSString *> *parts = [full componentsSeparatedByString:@"/"];
        NSUInteger idx = [parts indexOfObject:@"Application"];
        if (idx == NSNotFound || idx + 1 >= parts.count) continue;
        NSString *uuid = parts[idx + 1];
        if (![[NSUUID alloc] initWithUUIDString:uuid]) continue;
        found = [kAppsRoot stringByAppendingPathComponent:uuid];
        [log appendFormat:@"inode %llu → %@\n", inode, full];
        break;
    }
    [log appendFormat:@"inode 扫描：从 %llu 向下扫 %llu 个 inode，命中 %llu 个，用时 %.2fs%@\n",
     start, scanned, hits, NSProcessInfo.processInfo.systemUptime - began,
     found ? @"" : @"（未找到）"];
    return found;
}

NSString *WCWeChatDataContainer(NSString **diagnostic) {
    NSString *preferred = WCPreferredContainer();
    if (preferred.length) {
        if (diagnostic) *diagnostic = [NSString stringWithFormat:@"使用已选容器：%@\n", preferred];
        return preferred;
    }
    NSMutableString *log = [NSMutableString string];

    // 方法 1：metadata plist 反查（最快、最准）。
    NSString *metaDiag = nil;
    NSString *found = WCContainerFromMetadata(&metaDiag);
    if (metaDiag.length) [log appendString:metaDiag];
    if (found) {
        if (diagnostic) *diagnostic = log;
        return found;
    }

    // 方法 2：LaunchServices 的 LSApplicationProxy。
    dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY | RTLD_LOCAL);
    Class proxy = NSClassFromString(@"LSApplicationProxy");
    SEL proxySel = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (proxy && [proxy respondsToSelector:proxySel]) {
        id appProxy = ((id (*)(id, SEL, NSString *))objc_msgSend)(proxy, proxySel, @"com.tencent.xin");
        if (appProxy) {
            for (NSString *key in @[@"dataContainerURL", @"containerURL", @"bundleURL"]) {
                SEL getter = NSSelectorFromString(key);
                if (![appProxy respondsToSelector:getter]) continue;
                id value = ((id (*)(id, SEL))objc_msgSend)(appProxy, getter);
                NSString *path = [value isKindOfClass:NSURL.class] ? ((NSURL *)value).path : nil;
                [log appendFormat:@"LSApplicationProxy.%@ = %@\n", key, path ?: @"(nil)"];
                if (path.length && [path hasPrefix:kAppsRoot]) {
                    if (diagnostic) *diagnostic = log;
                    return path;
                }
            }
        } else {
            [log appendString:@"LSApplicationProxy 返回 nil —— 微信可能没有安装\n"];
        }
        SEL groupsSel = NSSelectorFromString(@"groupContainerURLs");
        if (appProxy && [appProxy respondsToSelector:groupsSel]) {
            id groups = ((id (*)(id, SEL))objc_msgSend)(appProxy, groupsSel);
            [log appendFormat:@"LSApplicationProxy.groupContainerURLs = %@\n", groups ?: @"(nil)"];
        }
    }

    // 方法 3：container_query 逐个 class 探测。这是系统自己的查询接口，
    // 拿到的路径带 metadata 身份，比猜容器目录可靠。
    void *manager = dlopen("/usr/lib/system/libsystem_containermanager.dylib", RTLD_NOW | RTLD_LOCAL);
    if (manager) {
        q_create_fn create = (q_create_fn)dlsym(manager, "container_query_create");
        q_set_class_fn setClass = (q_set_class_fn)dlsym(manager, "container_query_set_class");
        q_set_identifiers_fn setIdentifiers = (q_set_identifiers_fn)dlsym(manager, "container_query_set_identifiers");
        q_set_flags_fn setFlags = (q_set_flags_fn)dlsym(manager, "container_query_operation_set_flags");
        q_get_one_fn getOne = (q_get_one_fn)dlsym(manager, "container_query_get_single_result");
        q_obj_path_fn getPath = (q_obj_path_fn)dlsym(manager, "container_object_get_path");
        q_free_fn freeQuery = (q_free_fn)dlsym(manager, "container_query_free");
        if (create && setClass && setIdentifiers && setFlags && getOne && getPath && freeQuery) {
            for (uint64_t cls = 1; cls <= 16 && !found; ++cls) {
                void *query = create();
                if (!query) continue;
                setClass(query, cls);
                setIdentifiers(query, xpc_string_create("com.tencent.xin"));
                setFlags(query, 0x100000000ULL); // metadata only，绝不创建容器
                void *object = getOne(query);
                const char *raw = object ? getPath(object) : NULL;
                NSString *path = raw ? [NSString stringWithUTF8String:raw] : nil;
                freeQuery(query);
                if (!path.length) continue;
                if ([path hasPrefix:@"/var/"]) path = [@"/private" stringByAppendingString:path];
                [log appendFormat:@"container_query class %llu → %@\n", cls, path];
                if ([path hasPrefix:kAppsRoot]) found = path;
            }
        }
        dlclose(manager);
    }
    if (found) {
        if (diagnostic) *diagnostic = log;
        return found;
    }

    // 方法 4：inode 反查。
    NSString *scanned = WCInodeScanWeChatContainer(log);
    if (diagnostic) *diagnostic = log;
    return scanned;
}

#pragma mark - 递归查找 mmexpt

typedef struct {
    NSMutableArray<NSString *> *exptDirs;
    NSMutableArray<NSString *> *exptish;
    NSMutableString *tree;
    NSUInteger treeLines;
    NSUInteger budget;
    NSUInteger visited;
    NSUInteger dirs;
    NSUInteger openFailed;
    NSUInteger depthLimited;
    NSTimeInterval deadline;
    BOOL timedOut;
    BOOL budgetHit;
} WCTreeScan;

static const NSUInteger kTreeLineLimit = 400;
static const int kMaxDepth = 12;

/// 读容器自己的 metadata，确认这个 UUID 到底属于谁。
/// 用 open/read 而不是 NSData 映射，绕开带点前缀文件的读取限制。
static NSString *WCContainerIdentity(NSString *container) {
    NSString *meta = [container stringByAppendingPathComponent:
                      @".com.apple.mobile_container_manager.metadata.plist"];
    int fd = open(meta.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return [NSString stringWithFormat:@"(metadata 打不开 errno=%d %s)", errno, strerror(errno)];
    uint8_t buffer[65536];
    ssize_t got = read(fd, buffer, sizeof(buffer));
    close(fd);
    if (got <= 0) return @"(metadata 读不到)";
    NSData *data = [NSData dataWithBytes:buffer length:(NSUInteger)got];
    NSDictionary *plist = [NSPropertyListSerialization propertyListWithData:data
                                                                   options:NSPropertyListImmutable
                                                                    format:NULL
                                                                     error:nil];
    NSString *identifier = [plist isKindOfClass:NSDictionary.class] ? plist[@"MCMMetadataIdentifier"] : nil;
    return identifier.length ? identifier : @"(无标识)";
}

/// 列出一层目录里的文件（名字+大小），用于确认实验目录里还有哪些落盘文件。
static NSString *WCFileListing(NSString *dir, NSUInteger limit) {
    DIR *stream = opendir(dir.fileSystemRepresentation);
    if (!stream) return [NSString stringWithFormat:@"打不开 errno=%d", errno];
    NSMutableArray<NSString *> *items = [NSMutableArray array];
    struct dirent *entry;
    while ((entry = readdir(stream)) != NULL && items.count < limit) {
        const char *raw = entry->d_name;
        if (raw[0] == '.') continue;
        NSString *name = [NSString stringWithUTF8String:raw];
        if (!name.length) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];
        struct stat info;
        if (lstat(full.fileSystemRepresentation, &info) == 0 && S_ISREG(info.st_mode)) {
            [items addObject:[NSString stringWithFormat:@"%@(%lldB)", name, (long long)info.st_size]];
        } else if (S_ISDIR(info.st_mode)) {
            [items addObject:[name stringByAppendingString:@"/"]];
        }
    }
    closedir(stream);
    return items.count ? [items componentsJoinedByString:@", "] : @"（空）";
}

static BOOL WCNameHasExpt(NSString *name) {
    return [name rangeOfString:@"expt" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

/// 列一层目录，用于确认我们到底进到了谁的容器。
static NSString *WCRootListing(NSString *dir, NSUInteger limit) {
    DIR *d = opendir(dir.fileSystemRepresentation);
    if (!d) return [NSString stringWithFormat:@"opendir 失败 errno=%d (%s)", errno, strerror(errno)];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    struct dirent *entry;
    while ((entry = readdir(d)) != NULL && names.count < limit) {
        NSString *name = [NSString stringWithUTF8String:entry->d_name];
        if (name.length) [names addObject:entry->d_type == DT_DIR ? [name stringByAppendingString:@"/"] : name];
    }
    closedir(d);
    return names.count ? [names componentsJoinedByString:@", "] : @"（空目录）";
}

static void WCScanTree(WCTreeScan *s, NSString *dir, int depth) {
    if (s->timedOut || s->budgetHit) return;
    if (depth > kMaxDepth) { s->depthLimited++; return; }

    DIR *d = opendir(dir.fileSystemRepresentation);
    if (!d) {
        s->openFailed++;
        if (depth <= 1) {
            [s->tree appendFormat:@"%@opendir 失败 errno=%d (%s)\n",
             [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0],
             errno, strerror(errno)];
        }
        return;
    }
    s->dirs++;

    struct dirent *entry;
    while ((entry = readdir(d)) != NULL) {
        if (s->timedOut || s->budgetHit) break;
        const char *raw = entry->d_name;
        if (raw[0] == '.' && (raw[1] == '\0' || (raw[1] == '.' && raw[2] == '\0'))) continue;

        if (s->budget == 0) { s->budgetHit = YES; break; }
        s->budget--;
        s->visited++;
        if ((s->visited & 2047) == 0 &&
            NSProcessInfo.processInfo.systemUptime > s->deadline) {
            s->timedOut = YES;
            break;
        }

        NSString *name = [NSString stringWithUTF8String:raw];
        if (!name.length) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];

        BOOL isDir = NO, isLink = NO;
        if (entry->d_type == DT_DIR) {
            isDir = YES;
        } else if (entry->d_type == DT_LNK) {
            isLink = YES;
        } else if (entry->d_type == DT_UNKNOWN) {
            struct stat st;
            if (lstat(full.fileSystemRepresentation, &st) == 0) {
                isDir = S_ISDIR(st.st_mode);
                isLink = S_ISLNK(st.st_mode);
            }
        }

        if (isDir && [name isEqualToString:@"mmexpt"]) {
            [s->exptDirs addObject:full];
            [s->tree appendFormat:@"%@★ %@  ← 实验目录\n",
             [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0], name];
            s->treeLines++;
            continue;
        }

        if (WCNameHasExpt(name)) {
            [s->exptish addObject:full];
            if (s->exptish.count > 200) [s->exptish removeObjectAtIndex:0];
        }

        if (depth <= 2 && s->treeLines < kTreeLineLimit) {
            [s->tree appendFormat:@"%@%@%@\n",
             [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0],
             name, isDir ? @"/" : (isLink ? @" →" : @"")];
            s->treeLines++;
        }

        if (isDir && !isLink) WCScanTree(s, full, depth + 1);
    }
    closedir(d);
}

static BOOL WCEntryIsDir(NSString *full, struct dirent *entry) {
    if (entry->d_type == DT_DIR) return YES;
    if (entry->d_type == DT_LNK || entry->d_type == DT_REG) return NO;
    struct stat st;
    return lstat(full.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode);
}

/// 微信的实验缓存在 <容器>/Library/Caches/<账号哈希>/mmexpt/。
/// 这里按这个结构定点找：先看账号目录下的 mmexpt，再看一层里有没有 mmexpt
/// （个别版本会再套一层），全程只读目录项，不碰文件内容。
static BOOL WCDirExists(NSString *path) {
    struct stat info;
    return lstat(path.fileSystemRepresentation, &info) == 0 && S_ISDIR(info.st_mode);
}

static NSString *WCExptInAccountDir(NSString *account, NSUInteger *budget) {
    if (WCDirExists([account stringByAppendingPathComponent:@"mmexpt"])) {
        return [account stringByAppendingPathComponent:@"mmexpt"];
    }
    if (*budget == 0) return nil;
    DIR *dir = opendir(account.fileSystemRepresentation);
    if (!dir) return nil;
    NSString *found = nil;
    struct dirent *entry;
    NSUInteger seen = 0;
    while ((entry = readdir(dir)) != NULL && seen < 200 && !found) {
        const char *raw = entry->d_name;
        if (raw[0] == '.' && (raw[1] == '\0' || (raw[1] == '.' && raw[2] == '\0'))) continue;
        seen++;
        NSString *name = [NSString stringWithUTF8String:raw];
        if (!name.length) continue;
        NSString *child = [account stringByAppendingPathComponent:name];
        if (!WCEntryIsDir(child, entry)) continue;
        (*budget)--;
        if (WCDirExists([child stringByAppendingPathComponent:@"mmexpt"])) {
            found = [child stringByAppendingPathComponent:@"mmexpt"];
        }
        if (*budget == 0) break;
    }
    closedir(dir);
    return found;
}

static NSArray<NSString *> *WCTargetedExptSearch(NSString *container, NSMutableString *log) {
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    NSArray<NSString *> *bases = @[@"Library/Caches", @"Documents", @"Library", @"SystemData", @"tmp"];
    NSTimeInterval began = NSProcessInfo.processInfo.systemUptime;
    NSUInteger budget = 800;

    for (NSString *relative in bases) {
        NSString *base = [container stringByAppendingPathComponent:relative];
        DIR *dir = opendir(base.fileSystemRepresentation);
        if (!dir) {
            [log appendFormat:@"定点查找 %@：打不开 errno=%d (%s)\n", relative, errno, strerror(errno)];
            continue;
        }
        NSUInteger seen = 0, hits = 0;
        NSMutableArray<NSString *> *childNames = [NSMutableArray array];
        struct dirent *entry;
        while ((entry = readdir(dir)) != NULL && seen < 8000) {
            const char *raw = entry->d_name;
            if (raw[0] == '.' && (raw[1] == '\0' || (raw[1] == '.' && raw[2] == '\0'))) continue;
            seen++;
            NSString *name = [NSString stringWithUTF8String:raw];
            if (!name.length) continue;
            NSString *full = [base stringByAppendingPathComponent:name];
            if (!WCEntryIsDir(full, entry)) continue;
            if (childNames.count < 10) [childNames addObject:name];

            if ([name isEqualToString:@"mmexpt"]) {
                if (![found containsObject:full]) [found addObject:full];
                hits++;
                continue;
            }
            NSString *nested = WCExptInAccountDir(full, &budget);
            if (nested && ![found containsObject:nested]) {
                [found addObject:nested];
                hits++;
            }
        }
        closedir(dir);
        [log appendFormat:@"定点查找 %@：看 %lu 项，命中 %lu\n",
         relative, (unsigned long)seen, (unsigned long)hits];
        if (!hits && childNames.count) {
            [log appendFormat:@"  子目录示例：%@\n", [childNames componentsJoinedByString:@", "]];
            if ([relative isEqualToString:@"Library/Caches"]) {
                WCSandboxLog(@"Library/Caches 子目录：%@", [childNames componentsJoinedByString:@", "]);
            }
        }
    }
    [log appendFormat:@"定点查找用时 %.2fs\n", NSProcessInfo.processInfo.systemUptime - began];
    return found;
}


#pragma mark - 多开：枚举所有微信

@implementation WCWeChatApp
@end

static NSString *WCProxyString(id proxy, NSString *selectorName) {
    SEL sel = NSSelectorFromString(selectorName);
    if (!proxy || ![proxy respondsToSelector:sel]) return nil;
    id value = ((id (*)(id, SEL))objc_msgSend)(proxy, sel);
    if ([value isKindOfClass:NSURL.class]) return ((NSURL *)value).path;
    if ([value isKindOfClass:NSString.class]) return value;
    return nil;
}

static BOOL WCIsWeChatBundle(NSString *bundleID, NSString *name) {
    NSString *lower = bundleID.lowercaseString;
    if ([lower containsString:@"com.tencent.xin"]) return YES;
    if ([lower containsString:@"wechat"] || [lower containsString:@"weixin"]) return YES;
    if ([name containsString:@"微信"]) return YES;
    return NO;
}

void WCSetPreferredContainer(NSString *path) {
    WCPreferredContainerPath = [path copy];
}

NSString *WCPreferredContainer(void) {
    return WCPreferredContainerPath;
}

NSArray<WCWeChatApp *> *WCWeChatApps(void) {
    dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY | RTLD_LOCAL);
    NSMutableArray<WCWeChatApp *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    NSArray *proxies = nil;
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (workspaceClass) {
        id workspace = ((id (*)(id, SEL))objc_msgSend)(workspaceClass, NSSelectorFromString(@"defaultWorkspace"));
        for (NSString *name in @[@"allInstalledApplications", @"allApplications"]) {
            SEL sel = NSSelectorFromString(name);
            if (workspace && [workspace respondsToSelector:sel]) {
                proxies = ((id (*)(id, SEL))objc_msgSend)(workspace, sel);
                if (proxies.count) break;
            }
        }
    }
    if (!proxies.count) {
        Class proxyClass = NSClassFromString(@"LSApplicationProxy");
        for (NSString *name in @[@"allInstalledApplications", @"installedApplications"]) {
            SEL sel = NSSelectorFromString(name);
            if (proxyClass && [proxyClass respondsToSelector:sel]) {
                proxies = ((id (*)(id, SEL))objc_msgSend)(proxyClass, sel);
                if (proxies.count) break;
            }
        }
    }

    void (^add)(id) = ^(id proxy) {
        NSString *bundleID = WCProxyString(proxy, @"bundleIdentifier") ?: WCProxyString(proxy, @"applicationIdentifier");
        NSString *container = WCProxyString(proxy, @"dataContainerURL");
        NSString *name = WCProxyString(proxy, @"localizedName") ?: WCProxyString(proxy, @"itemName") ?: bundleID;
        if (!bundleID.length || !container.length) return;
        if (!WCIsWeChatBundle(bundleID, name)) return;
        if ([seen containsObject:container]) return;
        [seen addObject:container];
        WCWeChatApp *app = [WCWeChatApp new];
        app.bundleID = bundleID;
        app.displayName = name;
        app.containerPath = container;
        [result addObject:app];
    };

    if (proxies.count) {
        for (id proxy in proxies) add(proxy);
    }

    // 枚举不可用时至少保底主 App。
    if (!result.count) {
        Class proxyClass = NSClassFromString(@"LSApplicationProxy");
        SEL sel = NSSelectorFromString(@"applicationProxyForIdentifier:");
        if (proxyClass && [proxyClass respondsToSelector:sel]) {
            add(((id (*)(id, SEL, NSString *))objc_msgSend)(proxyClass, sel, @"com.tencent.xin"));
        }
    }

    [result sortUsingComparator:^NSComparisonResult(WCWeChatApp *a, WCWeChatApp *b) {
        return [a.bundleID compare:b.bundleID];
    }];
    return result;
}

NSArray<NSString *> *WCExptDirectoriesInContainer(NSString *container, NSString **diagnostic) {
    NSMutableString *log = [NSMutableString string];
    if (!container.length) {
        if (diagnostic) *diagnostic = @"没有指定微信容器";
        return @[];
    }

    NSString *method = nil;
    int64_t token = WCGrantAccess(container, &method);
    [log appendFormat:@"授权容器根 %@\n  → %@\n", container, method ?: @"(nil)"];
    WCSandboxLog(@"容器 %@ 授权：%@", container, token >= 0 ? @"成功" : (method ?: @"失败"));
    if (token < 0) {
        if (diagnostic) *diagnostic = log;
        return @[];
    }
    WCSandboxLog(@"容器根条目：%@", WCRootListing(container, 14));
    WCSandboxLog(@"Library 内容：%@", WCRootListing([container stringByAppendingPathComponent:@"Library"], 12));

    // 用几个微信特有的路径确认这个容器确实是微信的。
    NSMutableArray<NSString *> *known = [NSMutableArray array];
    for (NSString *relative in @[@"Library/WeChatPrivate", @"Documents/mmdatastorage",
                                 @"Library/Preferences/com.tencent.xin.plist",
                                 @"Library/Caches/com.tencent.xin"]) {
        struct stat info;
        NSString *probe = [container stringByAppendingPathComponent:relative];
        if (lstat(probe.fileSystemRepresentation, &info) == 0) [known addObject:relative];
    }
    WCSandboxLog(@"微信特征路径：%@", known.count ? [known componentsJoinedByString:@", "] : @"一个都没命中");

    // 扩展是否覆盖整棵子树、这个容器到底属于谁，直接测出来。
    NSString *library = [container stringByAppendingPathComponent:@"Library"];
    int libFD = open(library.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    int libErrno = errno;
    if (libFD >= 0) close(libFD);
    WCSandboxLog(@"容器身份：%@；Library 目录%@", WCContainerIdentity(container),
                 libFD >= 0 ? @"可进入" : [NSString stringWithFormat:@"打不开 errno=%d (%s)", libErrno, strerror(libErrno)]);

    // 先按微信的实际结构定点找：<容器>/Library/Caches/<账号哈希>/mmexpt。
    NSArray<NSString *> *targeted = WCTargetedExptSearch(container, log);
    if (targeted.count) {
        NSArray<NSString *> *sorted = [targeted sortedArrayUsingSelector:@selector(compare:)];
        WCSandboxLog(@"定点查找命中 mmexpt %lu 个：%@", (unsigned long)sorted.count,
                     [sorted componentsJoinedByString:@", "]);
        for (NSString *dir in sorted) {
            WCSandboxLog(@"实验目录 %@ 内容：%@", dir.lastPathComponent, WCFileListing(dir, 20));
        }
        [log appendFormat:@"\n── 定点查找命中（%lu 个）──\n", (unsigned long)sorted.count];
        for (NSString *path in sorted) [log appendFormat:@"  %@\n", path];
        WCReleaseAccess(token);
        if (diagnostic) *diagnostic = log;
        return sorted;
    }

    WCTreeScan scan;
    scan.exptDirs = [NSMutableArray array];
    scan.exptish = [NSMutableArray array];
    scan.tree = [NSMutableString string];
    scan.treeLines = 0;
    scan.budget = 2500000;
    scan.visited = 0;
    scan.dirs = 0;
    scan.openFailed = 0;
    scan.depthLimited = 0;
    scan.timedOut = NO;
    scan.budgetHit = NO;
    NSTimeInterval began = NSProcessInfo.processInfo.systemUptime;
    scan.deadline = began + 25.0;

    WCScanTree(&scan, container, 0);

    [log appendString:@"\n── 容器结构（深度 ≤ 2，最多 400 行）──\n"];
    [log appendString:scan.tree];
    if (scan.treeLines >= kTreeLineLimit) [log appendString:@"…（结构输出已达上限）\n"];

    [log appendFormat:@"\n── 遍历统计 ──\n"
                       @"访问条目 %lu，进入目录 %lu，opendir 失败 %lu，"
                       @"因深度上限未下钻 %lu\n用时 %.2fs%@%@\n",
     (unsigned long)scan.visited, (unsigned long)scan.dirs,
     (unsigned long)scan.openFailed, (unsigned long)scan.depthLimited,
     NSProcessInfo.processInfo.systemUptime - began,
     scan.timedOut ? @"（超时中止，结果可能不完整）" : @"",
     scan.budgetHit ? @"（条目预算用尽，结果可能不完整）" : @""];

    if (scan.exptish.count) {
        [log appendFormat:@"\n── 名字带 expt 的条目（%lu 个，最多列 40）──\n",
         (unsigned long)scan.exptish.count];
        NSUInteger shown = 0;
        for (NSString *path in scan.exptish) {
            if (shown++ >= 40) break;
            [log appendFormat:@"  %@\n", path];
        }
    }

    NSArray<NSString *> *result = [scan.exptDirs sortedArrayUsingSelector:@selector(compare:)];
    WCSandboxLog(@"扫描完成：条目 %lu，目录 %lu，opendir 失败 %lu，mmexpt %lu%@%@",
                 (unsigned long)scan.visited, (unsigned long)scan.dirs,
                 (unsigned long)scan.openFailed, (unsigned long)result.count,
                 scan.timedOut ? @"（超时）" : @"", scan.budgetHit ? @"（预算用尽）" : @"");
    if (!result.count && scan.exptish.count) {
        NSArray *sample = [scan.exptish subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)5, scan.exptish.count))];
        WCSandboxLog(@"名字带 expt 的条目示例：%@", [sample componentsJoinedByString:@" | "]);
    }
    if (result.count) {
        [log appendFormat:@"\n── 命中 mmexpt（%lu 个）──\n", (unsigned long)result.count];
        for (NSString *path in result) [log appendFormat:@"  %@\n", path];
    } else {
        [log appendString:@"\n整棵容器树里没有名为 mmexpt 的目录。\n"];
    }

    WCReleaseAccess(token);
    if (diagnostic) *diagnostic = log;
    return result;
}

NSArray<NSString *> *WCExptDirectories(NSString **diagnostic) {
    NSMutableString *log = [NSMutableString string];
    NSString *container = WCPreferredContainer();
    if (!container.length) container = WCWeChatDataContainer(&log);
    if (!container) {
        if (diagnostic) *diagnostic = log;
        return @[];
    }
    NSString *inner = nil;
    NSArray<NSString *> *dirs = WCExptDirectoriesInContainer(container, &inner);
    if (inner.length) [log appendString:inner];
    if (diagnostic) *diagnostic = log;
    return dirs;
}
