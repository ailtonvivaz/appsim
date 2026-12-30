#import "state_file.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

// An open descriptor pins each inode until commit. Reopening the directory
// by path also detects substitutions above the leaf.
static int stateDirectory(void) {
    const char *base = getenv("APPSIM_DIR");
    if (!base || *base != '/') return -1;
    int root = open(base, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
    if (root < 0) return -1;
    struct stat parent, info;
    BOOL privateRoot = !fstat(root, &parent) && parent.st_uid == geteuid() && !(parent.st_mode & 0077);
    int fd = privateRoot ? openat(root, "state", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) : -1;
    close(root);
    if (fd < 0) return -1;
    if (fstat(fd, &info) || info.st_dev != parent.st_dev || info.st_uid != geteuid() || (info.st_mode & 0077)) {
        close(fd);
        return -1;
    }
    return fd;
}

static BOOL sameFile(struct stat a, struct stat b) {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino;
}

static BOOL sameDescriptor(int a, int b) {
    struct stat lhs, rhs;
    return !fstat(a, &lhs) && !fstat(b, &rhs) && sameFile(lhs, rhs);
}

static BOOL sameEntry(int dir, const char *name, int fd) {
    struct stat named, opened;
    return !fstatat(dir, name, &named, AT_SYMLINK_NOFOLLOW) && !fstat(fd, &opened) &&
           sameFile(named, opened) && S_ISREG(named.st_mode) && named.st_nlink == 1 &&
           named.st_uid == geteuid();
}

static NSData *snapshot(int dir, const char *name, NSUInteger limit, int *pinned) {
    struct stat parent, before, after;
    *pinned = -1;
    if (fstat(dir, &parent)) return nil;
    if (fstatat(dir, name, &before, AT_SYMLINK_NOFOLLOW))
        return errno == ENOENT ? [NSData data] : nil;
    if (!S_ISREG(before.st_mode) || before.st_dev != parent.st_dev || before.st_nlink != 1 ||
        before.st_uid != geteuid() || before.st_size <= 0 || (uint64_t)before.st_size > limit) return nil;
    int fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return nil;
    struct stat opened;
    if (fstat(fd, &opened) || !sameFile(opened, before) || opened.st_size != before.st_size) {
        close(fd);
        return nil;
    }
    NSMutableData *bytes = [NSMutableData dataWithLength:(NSUInteger)opened.st_size];
    size_t used = 0;
    while (used < bytes.length) {
        ssize_t n = read(fd, (char *)bytes.mutableBytes + used, bytes.length - used);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        used += (size_t)n;
    }
    if (used != bytes.length || !sameEntry(dir, name, fd) || fstat(fd, &after) ||
        after.st_size != opened.st_size || after.st_mtimespec.tv_sec != opened.st_mtimespec.tv_sec ||
        after.st_mtimespec.tv_nsec != opened.st_mtimespec.tv_nsec) {
        close(fd);
        return nil;
    }
    *pinned = fd;
    return [bytes copy];
}

@implementation AppsimStateFile {
    NSString *_name;
    NSUInteger _limit;
    int _directory;
    int _pinned;
}

- (instancetype)initWithName:(NSString *)name maxBytes:(NSUInteger)limit {
    self = [super init];
    if (!self) return nil;
    _directory = _pinned = -1;
    if (![name isKindOfClass:NSString.class] || !limit ||
        (![name isEqual:@"permissions.json"] && ![name isEqual:@"keychain.plist"])) return nil;
    _name = [name copy];
    _limit = limit;
    _directory = stateDirectory();
    if (_directory < 0) return nil;
    _image = snapshot(_directory, _name.UTF8String, _limit, &_pinned);
    if (!_image) return nil;
    return self;
}

- (void)dealloc {
    if (_pinned >= 0) close(_pinned);
    if (_directory >= 0) close(_directory);
}

- (BOOL)unchanged {
    int check = stateDirectory();
    if (check < 0) return NO;
    BOOL valid = sameDescriptor(_directory, check);
    close(check);
    if (!valid) return NO;
    int file = -1;
    NSData *data = snapshot(_directory, _name.UTF8String, _limit, &file);
    valid = [data isEqualToData:_image] &&
            (file < 0 ? _pinned < 0 : _pinned >= 0 && sameDescriptor(_pinned, file));
    if (file >= 0) close(file);
    return valid;
}

- (BOOL)publish:(NSData *)data {
    data = [data copy];
    if (!data.length || data.length > _limit || ![self unchanged]) return NO;
    NSString *temp = [NSString stringWithFormat:@".%@-%@", _name, NSUUID.UUID.UUIDString];
    const char *stage = temp.UTF8String;
    int fd = openat(_directory, stage, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return NO;
    size_t offset = 0;
    while (offset < data.length) {
        ssize_t n = write(fd, (const char *)data.bytes + offset, data.length - offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        offset += (size_t)n;
    }
    int verified = -1;
    NSData *staged = offset == data.length && !fsync(fd)
        ? snapshot(_directory, stage, _limit, &verified) : nil;
    BOOL complete = verified >= 0 && sameDescriptor(fd, verified) && [staged isEqualToData:data];
    if (verified >= 0) close(verified);
    if (complete && [self unchanged] && sameEntry(_directory, stage, fd) &&
        !renameatx_np(_directory, stage, _directory, _name.UTF8String, _pinned < 0 ? RENAME_EXCL : 0)) {
        // Rename commits the operation. A directory sync failure cannot
        // turn a visible change into a rejected mutation.
        if (_pinned >= 0) close(_pinned);
        _pinned = fd;
        _image = data;
        fsync(_directory);
        return YES;
    }
    if (sameEntry(_directory, stage, fd)) unlinkat(_directory, stage, 0);
    close(fd);
    return NO;
}
@end
