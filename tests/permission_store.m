// Standalone Foundation test. The store, its files and all fault injection
// live in this test process and its private temporary directory.
#import "../native/permission_store.h"
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

#define CHECK(...) do { if (!(__VA_ARGS__)) [NSException raise:@"Check" format:@"line %d", __LINE__]; } while (0)

static void put(NSString *file, NSString *text) {
    CHECK([text writeToFile:file atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
}

static NSDictionary *readJSON(NSString *file) {
    NSData *contents = [NSData dataWithContentsOfFile:file];
    CHECK(contents);
    return [NSJSONSerialization JSONObjectWithData:contents options:0 error:NULL];
}

static void checkDefaults(void) {
    NSDictionary *snapshot = appsim_permissions_current();
    CHECK(appsim_permission_names().count == 12 && snapshot.count == 13);
    CHECK(![snapshot isKindOfClass:NSMutableDictionary.class]);
    for (NSString *name in [appsim_permission_names() arrayByAddingObject:@"*"])
        CHECK([snapshot[name] isEqual:@"undetermined"]);
}

static void roundTrip(NSString *file) {
    CHECK(appsim_permissions_load());
    checkDefaults();
    CHECK(!appsim_permissions_change(@"unknown", @"granted"));
    CHECK(!appsim_permissions_change(@"camera", @"once"));
    CHECK(!appsim_permissions_change(@"photos-add", @"limited"));
    CHECK(!appsim_permissions_change(@"*", @"always"));
    CHECK(!appsim_permission_valid(nil, nil));
    CHECK(!appsim_permission_valid(@"camera", (id)@1));
    CHECK(appsim_permission_valid(@"calendar", @"limited"));
    CHECK(appsim_permission_valid(@"contacts", @"limited"));
    CHECK(appsim_permission_valid(@"location", @"always"));
    CHECK(appsim_permissions_change(@"*", @"denied"));
    CHECK(appsim_permissions_change(@"location", @"once"));
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:file]);
    CHECK(appsim_permissions_load());
    checkDefaults();

    put(file, @" { \"location-accuracy\": \"approximate\", \"camera\": \"denied\","
              @" \"location\": \"granted\", \"photos\": \"limited\", \"notifications\": \"provisional\" }\n");
    CHECK(appsim_permissions_load());
    NSDictionary *prior = appsim_permissions_current();
    CHECK(prior.count == 13 && [prior[@"location"] isEqual:@"granted_approximate"]);
    CHECK([prior[@"photos"] isEqual:@"limited"] && [prior[@"notifications"] isEqual:@"provisional"]);
    CHECK(appsim_permissions_change(@"*", @"granted"));
    CHECK([appsim_permissions_current()[@"*"] isEqual:@"granted"]);
    CHECK([appsim_permissions_current()[@"camera"] isEqual:@"denied"]);
    NSMutableString *value = [@"granted" mutableCopy];
    CHECK(appsim_permissions_change(@"camera", value));
    [value setString:@"denied"];
    CHECK([appsim_permissions_current()[@"camera"] isEqual:@"granted"]);
    CHECK([prior[@"camera"] isEqual:@"denied"]);
    NSDictionary *saved = readJSON(file);
    CHECK(!saved[@"*"] && [saved[@"location"] isEqual:@"granted"] &&
          [saved[@"location-accuracy"] isEqual:@"approximate"]);
    struct stat info;
    CHECK(!lstat(file.fileSystemRepresentation, &info) && (info.st_mode & 0777) == 0600);
    CHECK(appsim_permissions_change(@"location", @"once"));
    saved = readJSON(file);
    CHECK(!saved[@"location"] && !saved[@"location-accuracy"]);
    CHECK(appsim_permissions_load());
    CHECK([appsim_permissions_current()[@"camera"] isEqual:@"granted"]);
    CHECK([appsim_permissions_current()[@"*"] isEqual:@"undetermined"]);
    CHECK([appsim_permissions_current()[@"location"] isEqual:@"undetermined"]);
    CHECK(appsim_permissions_change(@"location", @"granted_approximate"));
    CHECK(appsim_permissions_load());
    CHECK([appsim_permissions_current()[@"location"] isEqual:@"granted_approximate"]);
    CHECK(appsim_permissions_change(@"*", @"undetermined"));
    CHECK(readJSON(file).count == 0);
    checkDefaults();
    put(file, @"{\"location\":\"always\",\"location-accuracy\":\"approximate\"}");
    CHECK(appsim_permissions_load());
    CHECK([appsim_permissions_current()[@"location"] isEqual:@"granted_approximate"]);
}

static void malformed(NSString *file) {
    CHECK(appsim_permissions_change(@"camera", @"granted"));
    for (NSString *input in @[@"", @"[{}]", @"{", @"{} trailing", @"{\"camera\":true}",
                             @"{\"camera\":\"granted\",}", @"{\"camera\":\"granted\",\"unknown\":\"denied\"}",
                             @"{\"camera\":\"denied\",\"camera\":\"granted\"}", @"{\"camera\":\"limited\"}",
                             @"{\"location-accuracy\":\"approximate\"}", @"{\"location\":\"once\"}",
                             @"{\"location\":\"denied\",\"location-accuracy\":\"approximate\"}",
                             @"{\"*\":\"granted\"}", [@"{}" stringByPaddingToLength:4097 withString:@" " startingAtIndex:0]]) {
        put(file, input);
        CHECK(!appsim_permissions_load());
        checkDefaults();
        CHECK(!appsim_permissions_change(@"camera", @"granted"));
    }
}

static void substitutions(NSString *root, NSString *state, NSString *file) {
    NSString *sentinel = [root stringByAppendingPathComponent:@"sentinel"];
    put(sentinel, @"{\"camera\":\"granted\"}");
    put(file, @"{}");
    CHECK(appsim_permissions_load());
    NSString *detachedFile = [root stringByAppendingPathComponent:@"previous.json"];
    CHECK(!rename(file.fileSystemRepresentation, detachedFile.fileSystemRepresentation));
    put(file, @"{}");
    CHECK(!appsim_permissions_change(@"camera", @"granted"));
    CHECK(readJSON(file).count == 0 && readJSON(detachedFile).count == 0);
    CHECK(!unlink(file.fileSystemRepresentation));
    CHECK(!rename(detachedFile.fileSystemRepresentation, file.fileSystemRepresentation));
    CHECK(appsim_permissions_change(@"camera", @"granted"));
    put(file, @"{\"camera\":\"denied\"}");
    CHECK(!appsim_permissions_change(@"camera", @"granted"));
    CHECK([readJSON(file)[@"camera"] isEqual:@"denied"]);
    CHECK([appsim_permissions_current()[@"camera"] isEqual:@"granted"]);
    CHECK(appsim_permissions_load());
    const char *path = file.fileSystemRepresentation;
    CHECK(!unlink(path) && !symlink(sentinel.fileSystemRepresentation, path));
    CHECK(!appsim_permissions_change(@"camera", @"denied"));
    CHECK([readJSON(sentinel)[@"camera"] isEqual:@"granted"]);
    CHECK(!appsim_permissions_load());
    checkDefaults();
    CHECK(!unlink(path) && !link(sentinel.fileSystemRepresentation, path));
    CHECK(!appsim_permissions_load());
    CHECK(!unlink(path) && !mkfifo(path, 0600));
    CHECK(!appsim_permissions_load());
    CHECK(!unlink(path) && appsim_permissions_load());
    put(file, @"{}");
    CHECK(!appsim_permissions_change(@"camera", @"granted"));
    CHECK(readJSON(file).count == 0 && !unlink(path));
    NSString *detached = [root stringByAppendingPathComponent:@"detached"];
    CHECK(!rename(state.fileSystemRepresentation, detached.fileSystemRepresentation));
    CHECK(!mkdir(state.fileSystemRepresentation, 0700));
    CHECK(!appsim_permissions_change(@"camera", @"granted"));
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:file]);
    CHECK([NSFileManager.defaultManager contentsOfDirectoryAtPath:detached error:NULL].count == 0);
    CHECK(!rmdir(state.fileSystemRepresentation));
    CHECK(!symlink(detached.fileSystemRepresentation, state.fileSystemRepresentation));
    CHECK(!appsim_permissions_load());
    CHECK(!unlink(state.fileSystemRepresentation));
    CHECK(!rename(detached.fileSystemRepresentation, state.fileSystemRepresentation));
    CHECK(appsim_permissions_load());
}

static void partialWrite(NSString *file) {
    CHECK(appsim_permissions_change(@"camera", @"denied"));
    struct rlimit saved;
    CHECK(!getrlimit(RLIMIT_FSIZE, &saved));
    struct rlimit shortFile = {5, saved.rlim_max};
    void (*handler)(int) = signal(SIGXFSZ, SIG_IGN);
    CHECK(handler != SIG_ERR && !setrlimit(RLIMIT_FSIZE, &shortFile));
    BOOL changed = appsim_permissions_change(@"camera", @"granted");
    CHECK(!setrlimit(RLIMIT_FSIZE, &saved));
    CHECK(signal(SIGXFSZ, handler) != SIG_ERR);
    CHECK(!changed && [appsim_permissions_current()[@"camera"] isEqual:@"denied"]);
    CHECK([readJSON(file)[@"camera"] isEqual:@"denied"]);
    NSArray *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:file.stringByDeletingLastPathComponent
                                                                      error:NULL];
    CHECK([files isEqual:@[@"permissions.json"]]);
}

static void concurrentChanges(void) {
    CHECK(appsim_permissions_change(@"*", @"undetermined"));
    NSArray *names = appsim_permission_names();
    NSMutableIndexSet *completed = [NSMutableIndexSet new];
    dispatch_apply(names.count, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t index) {
        @autoreleasepool {
            if (appsim_permissions_change(names[index], @"granted") &&
                [appsim_permissions_current()[names[index]] isEqual:@"granted"]) {
                @synchronized (completed) { [completed addIndex:index]; }
            }
        }
    });
    CHECK(completed.count == names.count);
    CHECK(appsim_permissions_load());
    for (NSString *name in names) CHECK([appsim_permissions_current()[name] isEqual:@"granted"]);
}

int main(void) {
    @autoreleasepool {
        char path[] = "/private/tmp/appsim-store-XXXXXX";
        if (!mkdtemp(path)) return 1;
        NSString *root = @(path);
        NSString *state = [root stringByAppendingPathComponent:@"state"];
        NSString *file = [state stringByAppendingPathComponent:@"permissions.json"];
        int result = 0;
        @try {
            CHECK(!unsetenv("APPSIM_DIR") && !appsim_permissions_load());
            checkDefaults();
            CHECK(!setenv("APPSIM_DIR", path, 1));
            CHECK(!appsim_permissions_load());
            CHECK(!mkdir(state.fileSystemRepresentation, 0700));
            roundTrip(file);
            malformed(file);
            substitutions(root, state, file);
            partialWrite(file);
            concurrentChanges();
        } @catch (NSException *failure) {
            fprintf(stderr, "Permission store test failed at %s\n", failure.reason.UTF8String);
            result = 1;
        } @finally {
            if (![NSFileManager.defaultManager removeItemAtPath:root error:NULL]) result = 1;
        }
        if (!result) puts("Permission store checks passed");
        return result;
    }
}
