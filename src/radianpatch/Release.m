#import "Release.h"
#import <CommonCrypto/CommonDigest.h>

#ifndef RT_REPO
#define RT_REPO ""
#endif

static NSString *const kZip = @"RadianTweaks.zip", *const kStaged = @"staged/RadianTweaks", *const kInfo = @"release.plist";

/// Each file of a release and where it goes. The add-on and its list go first, so a new
/// radianpatch never works with an old list.
static NSArray<NSArray<NSString *> *> *files(void) {
    return @[ @[ @"RadianTweaks.dylib", @"RadianTweaks.dylib" ], @[ @"patches.json", @"patches.json" ],
              @[ @"radiantweaks", @"bin/radiantweaks" ], @[ @"radianpatch", @"bin/radianpatch" ],
              @[ @"safari-passkey", @"bin/safari-passkey" ], @[ @"apple-passwords", @"bin/apple-passwords" ], @[ @"radian-libc.so", @"bin/radian-libc.so" ], @[ @"radian", @"bin/radian" ], @[ kInfo, kInfo ] ];
}

NSDictionary *installedRelease(void) { return [NSDictionary dictionaryWithContentsOfFile:inHome(kInfo)]; }
NSDictionary *stagedRelease(void) { return [NSDictionary dictionaryWithContentsOfFile:[inHome(kStaged) stringByAppendingPathComponent:kInfo]]; }

/// Where releases are. Tests use a folder.
static NSString *source(void) {
    NSString *folder = testing() ? env("RADIANPATCH_RELEASES") : nil;
    return folder ?: sizeof RT_REPO > 1 ? [@"https://github.com/" RT_REPO stringByAppendingString:@"/releases"] : nil;
}

static BOOL fetch(NSString *url, int seconds, NSString *file, NSString **output) {
    NSString *protocols = testing() ? @"=https,file" : @"=https";
    return run(@[ @"/usr/bin/curl", @"-fsSL", @"--proto", protocols, @"--proto-redir", @"=https", @"--max-time", @(seconds).stringValue,
                  url, @"-o", file ], output) == 0;
}

NSDictionary *latestRelease(NSString **problem) {
    NSString *base = source(), *output;
    if (!base) return *problem = @"This build doesn't know where RadianTweaks is released.", nil;
    NSString *file = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    BOOL fetched = fetch([base stringByAppendingString:@"/latest/download/release.json"], 15, file, &output);
    NSData *data = fetched ? [NSData dataWithContentsOfFile:file] : nil;
    [NSFileManager.defaultManager removeItemAtPath:file error:nil];
    if (!data) return *problem = [NSString stringWithFormat:@"Can't check for a new RadianTweaks: %@", output], nil;
    NSDictionary *release = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if ([release isKindOfClass:NSDictionary.class]) {
        NSString *tag = release[@"tag"], *digest = release[@"digest"], *radian = release[@"radian"];
        NSRegularExpression *safe = [NSRegularExpression regularExpressionWithPattern:@"^v[0-9]+(\\.[0-9]+)*$" options:0 error:nil];
        if ([tag isKindOfClass:NSString.class] && [safe firstMatchInString:tag options:0 range:NSMakeRange(0, tag.length)]
            && [digest isKindOfClass:NSString.class] && digest.length == 64)
            return @{ @"tag" : tag, @"digest" : digest.lowercaseString, @"radian" : [radian isKindOfClass:NSString.class] ? radian : @"" };
    }
    return *problem = @"The latest RadianTweaks release isn't one this version understands.", nil;
}

BOOL isNewRelease(NSDictionary *latest) {
    // Someone who builds from source updates with git, and may be ahead of the release.
    NSDictionary *installed = installedRelease();
    return latest != nil && installed != nil && ![installed[@"digest"] isEqual:latest[@"digest"]];
}

static NSString *digestOf(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (!data) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *text = [NSMutableString string];
    for (size_t i = 0; i < sizeof digest; i++) [text appendFormat:@"%02x", digest[i]];
    return text;
}

static BOOL isComplete(NSString *folder) {
    for (NSArray<NSString *> *file in files())
        if (!exists([folder stringByAppendingPathComponent:file[0]])) return fail(@"This RadianTweaks release has no %@.", file[0]);
    return YES;
}

static BOOL download(NSDictionary *latest, NSString *work) {
    NSString *zip = [work stringByAppendingPathComponent:kZip], *output, *tag = latest[@"tag"];
    NSString *contents = [work stringByAppendingPathComponent:@"contents"];
    note(@"downloading RadianTweaks %@", tag);
    if (!fetch([NSString stringWithFormat:@"%@/download/%@/%@", source(), tag, kZip], 600, zip, &output))
        return fail(@"Can't download RadianTweaks %@: %@", tag, output);
    if (![digestOf(zip) isEqual:latest[@"digest"]]) return fail(@"The RadianTweaks %@ download is damaged. Try again.", tag);
    if (!makeFolder(contents) || !check(@[ @"/usr/bin/ditto", @"-x", @"-k", zip, contents ])) return NO;
    removeQuarantine(contents);
    if (![latest writeToURL:[NSURL fileURLWithPath:[contents stringByAppendingPathComponent:kInfo]] error:nil]) return fail(@"Can't write to %@.", contents);
    return isComplete(contents) && removeItem(inHome(kStaged)) && moveFile(contents, inHome(kStaged));
}

BOOL takeRelease(NSString *folder) { return isComplete(folder) && copyItem(folder, inHome(kStaged)); }

BOOL stageRelease(void) {
    if (!installedRelease()) return say(@"RadianTweaks was built from source. Update it with git pull, then ./install.sh.");
    NSString *problem;
    NSDictionary *latest = latestRelease(&problem);
    if (!latest) return fail(@"%@", problem);
    if (!isNewRelease(latest)) return say(@"RadianTweaks %@ is up to date.", latest[@"tag"]);
    if ([stagedRelease()[@"digest"] isEqual:latest[@"digest"]]) return say(@"RadianTweaks %@ is ready to install.", latest[@"tag"]);
    NSString *work = inHome(@"staged/.download");
    BOOL ok = removeItem(work) && makeFolder(work) && download(latest, work);
    removeItem(work);
    return ok && say(@"RadianTweaks %@ is ready to install.", latest[@"tag"]);
}

BOOL applyRelease(void) {
    NSString *staged = inHome(kStaged), *tag = stagedRelease()[@"tag"];
    if (!tag) return removeItem(staged);
    if (!makeFolder(inHome(@"bin"))) return NO;
    // release.plist goes last. If this stops halfway, the next run moves what's left.
    for (NSArray<NSString *> *file in files()) {
        NSString *from = [staged stringByAppendingPathComponent:file[0]];
        if (exists(from) && !moveFile(from, inHome(file[1]))) return NO;
    }
    return removeItem(staged) && say(@"Installed RadianTweaks %@.", tag);
}
