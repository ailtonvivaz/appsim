// Standalone Foundation checks. No AVFoundation, app, or audio device.
#import "../native/microphone_wave.h"
#import "../native/permission_store.h"
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

#define CHECK(...) do { if (!(__VA_ARGS__)) { \
    fprintf(stderr, "microphone_wave.m:%d: %s\n", __LINE__, #__VA_ARGS__); exit(1); \
} } while (0)

static NSURL *folder;
static NSURL *file(NSString *name) {
    return [folder URLByAppendingPathComponent:name isDirectory:NO];
}

static NSData *readFile(NSURL *url) {
    NSData *bytes = [NSData dataWithContentsOfURL:url];
    CHECK(bytes);
    return bytes;
}

static NSArray<NSString *> *entries(void) {
    NSArray *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:folder.path error:NULL];
    CHECK(names);
    return names;
}

static void reject(NSURL *url) {
    CHECK(url && !appsim_microphone_url(url));
    CHECK(!appsim_microphone_publish(url, 64));
    CHECK(!appsim_microphone_delete(url));
}

static void wave(void) {
    NSURL *shorter = file(@"short.WAV"), *full = file(@"full.wav");
    CHECK(appsim_microphone_publish(file(@"one.wav"), 1));
    CHECK(appsim_microphone_publish(shorter, 48000 + 4097));
    NSData *first = readFile(shorter);
    CHECK(appsim_microphone_publish(shorter, 48000 + 4097));
    CHECK([first isEqual:readFile(shorter)]);
    CHECK(appsim_microphone_publish(full, 60 * 48000));
    CHECK(!appsim_microphone_publish(full, 0));
    CHECK(!appsim_microphone_publish(full, 60 * 48000 + 1));
    CHECK(!appsim_microphone_publish(full, UINT32_MAX));
    CHECK(entries().count == 3);
    uint32_t ends[] = {0, 1, 48, 192, 2399, 2400, 2401, 4095, 4096, 4097, 24000,
                       47999, 48000, 48001, 52097, 60 * 48000};
    for (size_t i = 0; i < sizeof(ends) / sizeof(ends[0]); i++) {
        float average = 0, peak = 0;
        appsim_microphone_meter(ends[i], &average, &peak);
        printf("%u %.9g %.9g\n", ends[i], average, peak);
    }
}

static void paths(void) {
    reject([NSURL URLWithString:@"custom:recording.wav"]);
    reject([NSURL URLWithString:@"relative.wav" relativeToURL:folder]);
    reject([folder.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"outside.wav"]);
    reject([folder URLByAppendingPathComponent:@"directory.wav" isDirectory:YES]);
    for (NSString *tail in @[@"side.wav?query", @"side.wav#fragment", @"%73ide.wav",
                              @"bad%00name.wav", @"bad%2Fname.wav", @"../outer.wav"])
        reject([NSURL URLWithString:[folder.absoluteString stringByAppendingString:tail]]);
    for (NSString *name in @[@".hidden.wav", @"plain", @"a.wav.bin", @"wrong.aac",
                              [[@"x" stringByPaddingToLength:252 withString:@"x" startingAtIndex:0]
                               stringByAppendingString:@".wav"]])
        reject(file(name));
    CHECK(!mkdir(file(@"inner").fileSystemRepresentation, 0700));
    reject(file(@"inner/other.wav"));
    CHECK(!mkfifo(file(@"pipe.wav").fileSystemRepresentation, 0600));
    reject(file(@"pipe.wav"));

    NSURL *foreign = file(@"foreign.wav"), *linkURL = file(@"link.wav");
    NSData *marker = [@"marker" dataUsingEncoding:NSUTF8StringEncoding];
    CHECK([marker writeToURL:foreign options:NSDataWritingWithoutOverwriting error:NULL]);
    CHECK(!chmod(foreign.fileSystemRepresentation, 0600));
    reject(foreign);
    CHECK(!symlink(foreign.fileSystemRepresentation, linkURL.fileSystemRepresentation));
    reject(linkURL);
    CHECK(!unlink(linkURL.fileSystemRepresentation));
    CHECK(!symlink("missing.wav", linkURL.fileSystemRepresentation));
    reject(linkURL);
    CHECK(!unlink(linkURL.fileSystemRepresentation));
    CHECK(!link(foreign.fileSystemRepresentation, linkURL.fileSystemRepresentation));
    reject(linkURL);
    CHECK([marker isEqual:readFile(foreign)]);
    CHECK(!unlink(linkURL.fileSystemRepresentation));

    NSURL *own = file(@"clip 01.wav");
    CHECK(appsim_microphone_publish(own, 32));
    NSData *saved = readFile(own);
    CHECK(!link(own.fileSystemRepresentation, linkURL.fileSystemRepresentation));
    reject(linkURL);
    reject(own);
    CHECK(!unlink(linkURL.fileSystemRepresentation));
    CHECK(!chmod(own.fileSystemRepresentation, 0644));
    reject(own);
    CHECK(!chmod(own.fileSystemRepresentation, 0600));
    CHECK([saved isEqual:readFile(own)]);
    CHECK(appsim_microphone_delete(own) && !appsim_microphone_delete(own));
    CHECK([marker isEqual:readFile(foreign)]);
}

static BOOL staging(void) {
    for (NSString *name in entries()) if ([name hasPrefix:@".appsim-"]) return YES;
    return NO;
}

// Hold the real permission store's lock while another queue prepares the
// bytes. Mutate the destination or grant before allowing the final rename.
static void interrupt(NSURL *url, void (^change)(void)) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL published = YES;
    CHECK(!staging());
    CHECK(appsim_while_microphone_granted(^BOOL{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            @autoreleasepool { published = appsim_microphone_publish(url, 8192); }
            dispatch_semaphore_signal(done);
        });
        for (int i = 0; i < 3000 && !staging(); i++) usleep(1000);
        CHECK(staging());
        change();
        return YES;
    }));
    CHECK(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
    CHECK(!published && !staging());
}

static void replacement(void) {
    NSURL *url = file(@"take.wav"), *moved = file(@"moved.wav");
    // A free name at preflight can acquire a new owner during the write.
    NSData *marker = [@"other owner" dataUsingEncoding:NSUTF8StringEncoding];
    CHECK(appsim_microphone_url(url));
    interrupt(url, ^{
        CHECK([marker writeToURL:url options:NSDataWritingWithoutOverwriting error:NULL]);
    });
    reject(url);
    CHECK([marker isEqual:readFile(url)] && !unlink(url.fileSystemRepresentation));

    CHECK(appsim_microphone_publish(url, 10));
    NSData *previous = readFile(url);
    interrupt(url, ^{
        CHECK(!rename(url.fileSystemRepresentation, moved.fileSystemRepresentation));
        // An identical private replacement still belongs to someone else.
        CHECK([previous writeToURL:url options:NSDataWritingWithoutOverwriting error:NULL]);
        CHECK(!chmod(url.fileSystemRepresentation, 0600));
    });
    reject(url);
    reject(moved);
    CHECK([readFile(url) isEqual:previous] && [readFile(moved) isEqual:previous]);
    CHECK(!unlink(url.fileSystemRepresentation));
    CHECK(!rename(moved.fileSystemRepresentation, url.fileSystemRepresentation));
    CHECK(appsim_microphone_url(url));

    NSURL *detached = [folder.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"old"];
    interrupt(url, ^{
        CHECK(!rename(folder.fileSystemRepresentation, detached.fileSystemRepresentation));
        CHECK(!mkdir(folder.fileSystemRepresentation, 0700));
    });
    reject(url);
    reject(file(@"fresh.wav"));
    CHECK(!entries().count);
    CHECK(!rmdir(folder.fileSystemRepresentation));
    CHECK(!symlink(detached.fileSystemRepresentation, folder.fileSystemRepresentation));
    reject(url);
    CHECK(!unlink(folder.fileSystemRepresentation));
    CHECK(!rename(detached.fileSystemRepresentation, folder.fileSystemRepresentation));
    CHECK(!chmod(folder.fileSystemRepresentation, 0755));
    reject(url);
    CHECK(!chmod(folder.fileSystemRepresentation, 0700));
    CHECK(!staging() && [previous isEqual:readFile(url)]);
    CHECK(appsim_microphone_delete(url) && !entries().count);
}

static void permission(void) {
    NSURL *url = file(@"private.wav");
    CHECK(appsim_microphone_publish(url, 192));
    NSData *saved = readFile(url);
    interrupt(url, ^{ CHECK(appsim_permissions_change(@"microphone", @"denied")); });
    CHECK(!appsim_microphone_publish(file(@"denied.wav"), 320));
    CHECK([saved isEqual:readFile(url)] && entries().count == 1);
    CHECK(appsim_permissions_change(@"microphone", @"granted"));
    struct rlimit prior;
    CHECK(!getrlimit(RLIMIT_FSIZE, &prior));
    struct rlimit shortFile = {73, prior.rlim_max};
    void (*handler)(int) = signal(SIGXFSZ, SIG_IGN);
    CHECK(handler != SIG_ERR && !setrlimit(RLIMIT_FSIZE, &shortFile));
    BOOL written = appsim_microphone_publish(url, 48000);
    CHECK(!setrlimit(RLIMIT_FSIZE, &prior) && signal(SIGXFSZ, handler) != SIG_ERR);
    CHECK(!written && [saved isEqual:readFile(url)] && entries().count == 1);
    CHECK(appsim_microphone_publish(url, 193) && readFile(url).length == saved.length + 2);
    CHECK(appsim_microphone_delete(url));
}

static void limit(void) {
    for (unsigned i = 0; i < 16; i++)
        CHECK(appsim_microphone_publish(file([NSString stringWithFormat:@"%u.wav", i]), i + 1));
    NSURL *another = file(@"extra.wav");
    reject(another);
    CHECK(appsim_microphone_publish(file(@"0.wav"), 100));
    CHECK(entries().count == 16);
    CHECK(appsim_microphone_delete(file(@"1.wav")));
    CHECK(appsim_microphone_publish(another, 20));
    CHECK(entries().count == 16 && !staging());
}

int main(int argc, char **argv) {
    @autoreleasepool {
        CHECK(argc == 3 && argv[2][0] == '/');
        NSString *test = @(argv[1]), *base = @(argv[2]);
        CHECK(!mkdir(argv[2], 0700));
        CHECK(!mkdir([base stringByAppendingPathComponent:@"state"].fileSystemRepresentation, 0700));
        CHECK(!mkdir([base stringByAppendingPathComponent:@"home"].fileSystemRepresentation, 0700));
        NSString *temp = [base stringByAppendingPathComponent:@"home/tmp"];
        folder = [NSURL fileURLWithPath:temp isDirectory:YES];
        CHECK(!mkdir(temp.fileSystemRepresentation, 0700));
        CHECK(!setenv("APPSIM_DIR", argv[2], 1));
        CHECK(!setenv("APPSIM_TMP", temp.fileSystemRepresentation, 1));
        CHECK(!appsim_microphone_wave_install());
        CHECK(!setenv("APPSIM_TMP", [temp stringByAppendingString:@"/"].fileSystemRepresentation, 1));
        CHECK(!chmod(temp.fileSystemRepresentation, 0755) && !appsim_microphone_wave_install());
        CHECK(!chmod(temp.fileSystemRepresentation, 0700) && appsim_microphone_wave_install());
        CHECK(!appsim_microphone_wave_install() && appsim_permissions_load());
        CHECK(!appsim_microphone_publish(file(@"pending.wav"), 1) && !entries().count);
        CHECK(appsim_permissions_change(@"microphone", @"granted"));
        if ([test isEqual:@"wave"]) wave();
        else if ([test isEqual:@"paths"]) paths();
        else if ([test isEqual:@"replacement"]) replacement();
        else if ([test isEqual:@"permission"]) permission();
        else if ([test isEqual:@"limit"]) limit();
        else return 2;
        return 0;
    }
}
