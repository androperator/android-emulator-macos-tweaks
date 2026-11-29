#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#include <mach-o/dyld.h>
#include <sys/stat.h>
#include <unistd.h>
#include <limits.h>

static BOOL ownedEntry(NSString *path, mode_t type) {
    struct stat info;
    return !lstat(path.fileSystemRepresentation, &info) &&
        (info.st_mode & S_IFMT) == type && info.st_uid == getuid() && !(info.st_mode & 0022);
}

static NSString *hashString(const unsigned char *digest) {
    NSMutableString *result = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [result appendFormat:@"%02x", digest[i]];
    return result;
}

static NSString *hashFile(NSString *path) {
    if (!ownedEntry(path, S_IFREG)) return nil;
    NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!file) return nil;
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    for (;;) {
        NSData *bytes = [file readDataUpToLength:65536 error:NULL];
        if (!bytes) return nil;
        if (!bytes.length) break;
        CC_SHA256_Update(&context, bytes.bytes, (CC_LONG)bytes.length);
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);
    return hashString(digest);
}

static NSString *const BackendName = @"qemu-system-aarch64";
static NSString *const BackendDirectory = @"emulator/qemu/darwin-aarch64";
static NSString *const ConfigurationName = @".emulator-tweaks-launch.json";

static NSString *selectedName(NSArray<NSString *> *arguments) {
    NSString *name = nil;
    for (NSUInteger i = 0; i < arguments.count; i++) {
        NSString *argument = arguments[i];
        NSString *candidate = nil;
        if ([argument isEqualToString:@"-avd"] && i + 1 < arguments.count) candidate = arguments[++i];
        else if ([argument hasPrefix:@"@"]) candidate = [argument substringFromIndex:1];
        if (!candidate) continue;
        if (name && ![name isEqualToString:candidate]) return nil;
        name = candidate;
    }
    if (name) {
        NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-"];
        if (!name.length || name.length > 255 ||
            [name rangeOfCharacterFromSet:allowed.invertedSet].location != NSNotFound ||
            [@[@".", @"..", BackendName] containsObject:name.lowercaseString]) return nil;
    }
    return [arguments containsObject:@"-no-window"] ? BackendName : (name ?: BackendName);
}

static NSString *sdkRevision(NSString *sdk) {
    NSString *properties = [NSString stringWithContentsOfFile:
        [sdk stringByAppendingPathComponent:@"emulator/source.properties"] encoding:NSUTF8StringEncoding error:NULL];
    if (!properties) return nil;
    NSRegularExpression *pattern = [NSRegularExpression regularExpressionWithPattern:
        @"(?m)^Pkg\\.Revision[ \\t]*=[ \\t]*(\\S+)[ \\t\\r]*$" options:0 error:NULL];
    NSTextCheckingResult *match = [pattern firstMatchInString:properties options:0 range:NSMakeRange(0, properties.length)];
    return match ? [properties substringWithRange:[match rangeAtIndex:1]] : nil;
}

static BOOL cloneSDK(NSFileManager *files, NSString *sdk, NSString *destination, NSString *relative) {
    NSDictionary *permissions = @{NSFilePosixPermissions: @0700};
    if (![files createDirectoryAtPath:destination withIntermediateDirectories:NO attributes:permissions error:NULL]) return NO;
    NSString *directory = relative.length ? [sdk stringByAppendingPathComponent:relative] : sdk;
    NSArray *entries = [files contentsOfDirectoryAtPath:directory error:NULL];
    if (!entries) return NO;
    for (NSString *entry in entries) {
        if ([entry isEqualToString:ConfigurationName] || [entry isEqualToString:@".emulator-icon-macos.lock"]) continue;
        NSString *key = [relative stringByAppendingPathComponent:entry];
        NSString *output = [destination stringByAppendingPathComponent:entry];
        if ([key isEqualToString:[BackendDirectory stringByAppendingPathComponent:BackendName]]) continue;
        if ([@[@"emulator", @"emulator/qemu", BackendDirectory] containsObject:key]) {
            if (!cloneSDK(files, sdk, output, key)) return NO;
        } else if (![files createSymbolicLinkAtPath:output withDestinationPath:[sdk stringByAppendingPathComponent:key] error:NULL]) {
            return NO;
        }
    }
    return YES;
}

static NSString *prepareLaunch(NSString *sdk, NSString *directory, NSString *name, NSString *expectedHash) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *backend = [directory stringByAppendingPathComponent:@"backend"];
    if (![hashFile(backend) isEqualToString:expectedHash]) return nil;

    NSString *launches = [directory stringByAppendingPathComponent:@"launches"];
    if (mkdir(launches.fileSystemRepresentation, 0700) && errno != EEXIST) return nil;
    if (!ownedEntry(launches, S_IFDIR)) return nil;
    NSData *nameBytes = [name dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(nameBytes.bytes, (CC_LONG)nameBytes.length, digest);
    NSString *destination = [launches stringByAppendingPathComponent:hashString(digest)];
    NSString *relativeExecutable = [[@"sdk" stringByAppendingPathComponent:BackendDirectory] stringByAppendingPathComponent:name];
    NSString *executable = [destination stringByAppendingPathComponent:relativeExecutable];
    struct stat info;
    if (!lstat(destination.fileSystemRepresentation, &info)) {
        return ownedEntry(destination, S_IFDIR) && [hashFile(executable) isEqualToString:expectedHash] ? executable : nil;
    }
    if (errno != ENOENT) return nil;

    NSString *temporary = [launches stringByAppendingPathComponent:
        [@".prepare-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    if (mkdir(temporary.fileSystemRepresentation, 0700)) return nil;
    NSString *candidate = [temporary stringByAppendingPathComponent:relativeExecutable];
    BOOL prepared = cloneSDK(files, sdk, [temporary stringByAppendingPathComponent:@"sdk"], @"") &&
        [files copyItemAtPath:backend toPath:candidate error:NULL] &&
        [hashFile(candidate) isEqualToString:expectedHash];
    if (prepared && renamex_np(temporary.fileSystemRepresentation, destination.fileSystemRepresentation, RENAME_EXCL)) {
        prepared = errno == EEXIST;
    }
    [files removeItemAtPath:temporary error:NULL];
    return prepared && ownedEntry(destination, S_IFDIR) &&
        [hashFile(executable) isEqualToString:expectedHash] ? executable : nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        char loaded[PATH_MAX], executable[PATH_MAX];
        uint32_t size = sizeof(loaded);
        if (_NSGetExecutablePath(loaded, &size) || !realpath(loaded, executable)) return 1;
        NSString *target = @(executable);
        NSString *path = [target.stringByDeletingLastPathComponent stringByAppendingPathComponent:ConfigurationName];
        NSData *configuration = ownedEntry(path, S_IFREG) ? [NSData dataWithContentsOfFile:path] : nil;
        id value = configuration ? [NSJSONSerialization JSONObjectWithData:configuration options:0 error:NULL] : nil;
        NSDictionary *config = [value isKindOfClass:NSDictionary.class] ? value : nil;
        NSString *sdk = config[@"sdk"];
        NSString *directory = config[@"directory"];
        NSString *revision = config[@"revision"];
        NSString *backendHash = config[@"backendHash"];
        if (![config[@"schema"] isEqual:@2] || ![config[@"target"] isEqual:target] ||
            ![sdk isKindOfClass:NSString.class] || !sdk.isAbsolutePath ||
            ![target isEqualToString:[[sdk stringByAppendingPathComponent:BackendDirectory] stringByAppendingPathComponent:BackendName]] ||
            ![directory isKindOfClass:NSString.class] || !directory.isAbsolutePath || !ownedEntry(directory, S_IFDIR) ||
            ![revision isKindOfClass:NSString.class] || ![backendHash isKindOfClass:NSString.class]) {
            fprintf(stderr, "Emulator naming configuration is missing or invalid. Reapply or restore emulator tweaks.\n");
            return 1;
        }
        if (![sdkRevision(sdk) isEqualToString:revision]) {
            fprintf(stderr, "SDK version changed. Restore or reapply emulator tweaks.\n");
            return 1;
        }

        NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithCapacity:(NSUInteger)argc];
        for (int i = 1; i < argc; i++) [arguments addObject:@(argv[i]) ?: @""];
        NSString *name = selectedName(arguments);
        if (!name) {
            fprintf(stderr, "Invalid, conflicting or reserved AVD name.\n");
            return 1;
        }
        NSString *selected = prepareLaunch(sdk, directory, name, backendHash);
        if (!selected) {
            fprintf(stderr, "Could not prepare the verified emulator backend. Reapply or restore emulator tweaks.\n");
            return 1;
        }
        argv[0] = (char *)selected.fileSystemRepresentation;
        execv(argv[0], argv);
        perror("Could not start emulator");
        return 1;
    }
}
