#import <UIKit/UIKit.h>
#import <sqlite3.h>
#include <sys/stat.h>

// Foundation can return /tmp where the engine holds the canonical
// /private/tmp spelling. Require the same directory on the same volume.
static BOOL sameDirectory(NSString *actual, NSString *expected) {
    struct stat a, b;
    return actual.length && expected.length &&
        lstat(actual.fileSystemRepresentation, &a) == 0 &&
        lstat(expected.fileSystemRepresentation, &b) == 0 &&
        S_ISDIR(a.st_mode) && S_ISDIR(b.st_mode) && a.st_dev == b.st_dev && a.st_ino == b.st_ino;
}

// Keep the WAL open with both committed rows and an in-flight update.
static NSString *seedData(void) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *documents = [files URLForDirectory:NSDocumentDirectory inDomain:NSUserDomainMask
                           appropriateForURL:nil create:YES error:nil];
    NSURL *support = [files URLForDirectory:NSApplicationSupportDirectory inDomain:NSUserDomainMask
                         appropriateForURL:nil create:YES error:nil];
    if (!documents) return @"Documents unavailable";
    if (!support) return @"Application Support unavailable";
    NSString *home = NSProcessInfo.processInfo.environment[@"HOME"];
    if (!sameDirectory(documents.path, [home stringByAppendingPathComponent:@"Documents"]))
        return @"Documents outside home";
    if (!sameDirectory(support.path, [home stringByAppendingPathComponent:@"Library/Application Support"]))
        return @"Support outside home";
    NSURL *note = [documents URLByAppendingPathComponent:@"note.txt"];
    NSError *error = nil;
    if (![@"hello café\n" writeToURL:note atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
        NSError *cause = error.userInfo[NSUnderlyingErrorKey];
        return [NSString stringWithFormat:@"Note failed %ld (%ld)", (long)error.code, (long)cause.code];
    }
    NSDictionary *item = @{@"label":@"Example", @"items":@[@1, @2],
                           @"account":@{@"access_token":@"json-canary"}};
    NSData *data = [NSJSONSerialization dataWithJSONObject:item options:0 error:nil];
    if (![data writeToURL:[documents URLByAppendingPathComponent:@"card.json"] atomically:YES]) return @"JSON failed";

    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setInteger:42 forKey:@"score"];
    [defaults setObject:@"preferences-canary" forKey:@"password"];
    if (![defaults synchronize]) return @"Preferences failed";

    static sqlite3 *db;
    NSURL *url = [support URLByAppendingPathComponent:@"items.sqlite"];
    if (sqlite3_open(url.fileSystemRepresentation, &db) != SQLITE_OK) return @"Open failed";
    const char *sql =
        "PRAGMA journal_mode=WAL;"
        "PRAGMA wal_autocheckpoint=0;"
        "CREATE TABLE IF NOT EXISTS items (id INTEGER PRIMARY KEY, name TEXT, payload BLOB, api_key TEXT);"
        "CREATE TABLE IF NOT EXISTS \"quoted \"\"table\" (value REAL);"
        "CREATE TABLE IF NOT EXISTS credentials (v TEXT);"
        "CREATE VIEW IF NOT EXISTS names AS SELECT name FROM items;"
        "DELETE FROM items;"
        "INSERT INTO items VALUES (1, 'red', X'001122', 'sqlite-canary'),"
        "(2, 'green', NULL, 'sqlite-canary'), (3, 'blue', NULL, 'sqlite-canary');"
        "BEGIN IMMEDIATE;"
        "UPDATE items SET name='uncommitted' WHERE id=1;";
    if (sqlite3_exec(db, sql, NULL, NULL, NULL) != SQLITE_OK) {
        return [NSString stringWithFormat:@"SQL failed %d", sqlite3_extended_errcode(db)];
    }
    if (sqlite3_db_cacheflush(db) != SQLITE_OK) return @"Write failed";
    return @"Ready";
}

@interface CounterScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation CounterScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    UIViewController *screen = [UIViewController new];
    screen.view.backgroundColor = UIColor.systemBackgroundColor;
    UILabel *state = [[UILabel alloc] initWithFrame:CGRectMake(24, 100, 320, 44)];
    state.accessibilityIdentifier = @"state";
    state.text = seedData();
    [screen.view addSubview:state];
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = screen;
    [self.window makeKeyAndVisible];
}
@end

@interface DataApp : UIResponder <UIApplicationDelegate>
@end
@implementation DataApp
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(DataApp.class));
    }
}
