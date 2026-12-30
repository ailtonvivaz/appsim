#import "microphone_wave.h"
#import "permission_store.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// This diagnostic signal is defined by the frame number, independent of timer
// cadence. The meter and the saved file use precisely the same samples.
enum { Rate = 48000, MaxFrames = 60 * Rate, MaxFiles = 16 };

// Keep only the rendered prefix on a live switch, never a growing list
// of input files. Pauses and meters use the same 48 kHz timeline as save.
static NSString *kind = @"tone";
static NSData *pcm;
static BOOL looping;
static NSMutableData *prefix;
static uint32_t offset;

static int16_t sampleAt(uint32_t frame) {
    if (frame < offset) return ((const int16_t *)prefix.bytes)[frame];
    frame -= offset;
    if (pcm) {
        NSUInteger count = pcm.length / 2;
        if (frame >= count && !looping) return 0;
        return ((const int16_t *)pcm.bytes)[frame % count];
    }
    if (![kind isEqual:@"tone"]) return 0;
    int tick = frame % Rate, phase = frame % 192;
    int volume = 180 + 1620 * MIN(tick, Rate - tick) / (Rate / 2);
    return (int16_t)((MIN(phase, 192 - phase) - 48) * volume / 48);
}

static uint32_t le32(const uint8_t *p) {
    return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24;
}

static NSData *decodeWave(NSData *wav) {
    NSUInteger end = wav.length;
    const uint8_t *b = wav.bytes;
    if (end < 44 || memcmp(b, "RIFF", 4) || le32(b + 4) != end - 8 || memcmp(b + 8, "WAVE", 4))
        return nil;
    BOOL format = NO;
    NSData *data = nil;
    for (NSUInteger i = 12; i < end;) {
        if (end - i < 8) return nil;
        NSUInteger length = le32(b + i + 4);
        const uint8_t *chunk = b + i + 8;
        if (length + (length & 1) > end - i - 8) return nil;
        if (!memcmp(b + i, "fmt ", 4)) {
            if (format || length < 16 || le32(chunk) != 0x00010001 || le32(chunk + 4) != Rate ||
                le32(chunk + 8) != Rate * 2 || le32(chunk + 12) != 0x00100002) return nil;
            format = YES;
        } else if (!memcmp(b + i, "data", 4)) {
            if (!format || data || !length || length % 2) return nil;
            data = [NSData dataWithBytes:chunk length:length];
        }
        i += 8 + length + (length & 1);
    }
    return data;
}

void appsim_wave_reset(void) {
    prefix = nil;
    offset = 0;
}

BOOL appsim_wave_source(NSString *source, NSData *wav, BOOL repeat, uint32_t frames) {
    NSData *next = nil;
    if ([source isEqual:@"wav"]) {
        next = decodeWave(wav);
        if (!next) return NO;
    } else if (repeat || wav || ![@[@"off", @"silence", @"tone"] containsObject:source]) return NO;
    if (frames > MaxFrames) return NO;
    if (!frames) appsim_wave_reset();
    if (frames > offset) {
        if (!prefix) prefix = [NSMutableData data];
        prefix.length = frames * 2;
        int16_t *samples = prefix.mutableBytes;
        for (uint32_t i = offset; i < frames; ++i) samples[i] = sampleAt(i);
        offset = frames;
    }
    pcm = next;
    looping = repeat;
    kind = [source copy];
    return YES;
}

NSDictionary *appsim_wave_status(void) {
    return @{@"source": kind, @"repeat": @(looping)};
}

static float decibels(double amplitude) {
    return amplitude > 0 ? (float)fmax(-160, 20 * log10(amplitude / 32768)) : -160;
}

void appsim_microphone_meter(uint32_t frames, float *average, float *peak) {
    uint32_t width = MIN(frames, Rate / 20);
    double sum = 0, highest = 0;
    for (uint32_t i = frames - width; i < frames; i++) {
        double value = sampleAt(i);
        sum += value * value;
        highest = fmax(highest, fabs(value));
    }
    *average = decibels(width ? sqrt(sum / width) : 0);
    *peak = decibels(highest);
}

static BOOL writeAll(int fd, const void *source, size_t bytes) {
    const uint8_t *p = source;
    while (bytes) {
        ssize_t n = write(fd, p, bytes);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        p += n;
        bytes -= n;
    }
    return YES;
}

static void put32(uint8_t *p, uint32_t value) {
    for (unsigned i = 0; i < 4; i++) p[i] = (uint8_t)(value >> (8 * i));
}

static BOOL writeWave(int fd, uint32_t frames, uint32_t rate) {
    uint32_t stride = Rate / rate;
    frames = (frames + stride - 1) / stride;
    uint8_t header[44] = {
        'R','I','F','F', 0,0,0,0, 'W','A','V','E', 'f','m','t',' ',
        16,0,0,0, 1,0, 1,0, 0,0,0,0, 0,0,0,0, 2,0, 16,0, 'd','a','t','a', 0,0,0,0
    };
    put32(header + 4, 36 + 2 * frames);
    put32(header + 24, rate);
    put32(header + 28, 2 * rate);
    put32(header + 40, 2 * frames);
    if (!writeAll(fd, header, sizeof header)) return NO;
    uint8_t chunk[8192];
    for (uint32_t i = 0; i < frames;) {
        uint32_t count = MIN(frames - i, sizeof chunk / 2);
        for (uint32_t j = 0; j < count; j++) {
            uint16_t value = (uint16_t)sampleAt((i + j) * stride);
            chunk[j * 2] = (uint8_t)value;
            chunk[j * 2 + 1] = (uint8_t)(value >> 8);
        }
        if (!writeAll(fd, chunk, count * 2)) return NO;
        i += count;
    }
    return YES;
}

// Only a direct child of this generation's private temporary directory is
// eligible. Pin both the directory and any published inode for later reuse.
static int directory = -1;
static NSString *root;
static NSMutableDictionary<NSString *, NSFileHandle *> *published;

static int openDirectory(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY);
    if (fd < 0) return -1;
    struct stat status;
    if (fstat(fd, &status) || status.st_uid != geteuid() || (status.st_mode & 0077)) {
        close(fd);
        return -1;
    }
    return fd;
}

BOOL appsim_microphone_wave_install(void) {
    const char *base = getenv("APPSIM_DIR"), *temporary = getenv("APPSIM_TMP");
    if (directory >= 0 || !base || *base != '/' || !temporary) return NO;
    NSString *parent = [NSString stringWithUTF8String:base];
    NSString *path = [parent stringByAppendingPathComponent:@"home/tmp"];
    if (!path || ![[path stringByAppendingString:@"/"] isEqual:[NSString stringWithUTF8String:temporary]])
        return NO;
    directory = openDirectory(path);
    if (directory < 0) return NO;
    root = path;
    published = [NSMutableDictionary dictionary];
    return YES;
}

static BOOL sameFile(struct stat a, struct stat b) {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino;
}

static BOOL sameDirectory(void) {
    int fd = openDirectory(root);
    if (fd < 0) return NO;
    struct stat original, current;
    BOOL matches = !fstat(directory, &original) && !fstat(fd, &current) && sameFile(original, current);
    close(fd);
    return matches;
}

static BOOL matchesFile(const char *leaf, int fd) {
    struct stat info, current;
    return !fstat(fd, &info) && S_ISREG(info.st_mode) && info.st_nlink == 1 &&
           info.st_uid == geteuid() && !(info.st_mode & 0077) &&
           !fstatat(directory, leaf, &current, AT_SYMLINK_NOFOLLOW) && sameFile(info, current);
}

static NSString *checkedName(NSURL *url) {
    if (!published || ![url isKindOfClass:NSURL.class] || !url.isFileURL || url.baseURL ||
        url.hasDirectoryPath || ![url.pathExtension.lowercaseString isEqual:@"wav"]) return nil;
    NSString *leaf = url.lastPathComponent;
    if (!leaf.length || [leaf hasPrefix:@"."] || [leaf containsString:@"/"] ||
        [leaf rangeOfString:@"\0"].location != NSNotFound ||
        [leaf lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > NAME_MAX) return nil;
    NSURL *allowed = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:leaf] isDirectory:NO];
    if (![url.absoluteString isEqual:allowed.absoluteString] || !sameDirectory()) return nil;
    return leaf;
}

static BOOL writable(NSString *leaf) {
    const char *name = leaf.fileSystemRepresentation;
    NSFileHandle *prior = published[leaf];
    if (prior && matchesFile(name, prior.fileDescriptor)) return YES;
    struct stat info;
    if (fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != -1 || errno != ENOENT) return NO;
    if (prior) [published removeObjectForKey:leaf];
    return published.count < MaxFiles;
}

BOOL appsim_microphone_url(NSURL *url) {
    @synchronized (published) {
        NSString *leaf = checkedName(url);
        return leaf && writable(leaf);
    }
}

BOOL appsim_microphone_publish(NSURL *url, uint32_t frames) {
    return appsim_wave_publish_rate(url, frames, Rate);
}

BOOL appsim_wave_publish_rate(NSURL *url, uint32_t frames, uint32_t rate) {
    if (!frames || frames > MaxFrames || (rate != Rate && rate != 16000)) return NO;
    @synchronized (published) {
        NSString *leaf = checkedName(url);
        if (!leaf || !writable(leaf)) return NO;
        NSString *stage = [@".appsim-" stringByAppendingString:NSUUID.UUID.UUIDString];
        int fd = openat(directory, stage.fileSystemRepresentation,
                        O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0600);
        if (fd < 0) return NO;
        BOOL saved = writeWave(fd, frames, rate) && !fsync(fd) && appsim_while_microphone_granted(^BOOL{
            if (!sameDirectory() || !matchesFile(stage.fileSystemRepresentation, fd) || !writable(leaf))
                return NO;
            unsigned flags = published[leaf] ? 0 : RENAME_EXCL;
            return !renameatx_np(directory, stage.fileSystemRepresentation,
                                 directory, leaf.fileSystemRepresentation, flags);
        });
        if (saved) {
            published[leaf] = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
        } else {
            if (matchesFile(stage.fileSystemRepresentation, fd)) unlinkat(directory, stage.fileSystemRepresentation, 0);
            close(fd);
        }
        return saved;
    }
}

BOOL appsim_microphone_delete(NSURL *url) {
    @synchronized (published) {
        NSString *leaf = checkedName(url);
        NSFileHandle *prior = leaf ? published[leaf] : nil;
        if (!prior || !matchesFile(leaf.fileSystemRepresentation, prior.fileDescriptor) ||
            unlinkat(directory, leaf.fileSystemRepresentation, 0)) return NO;
        [published removeObjectForKey:leaf];
        return YES;
    }
}
