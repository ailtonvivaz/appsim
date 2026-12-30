// Present app activities, Copy and Save to Files inside the phone window.
// No system sharing extensions, link fetches, file pickers or host pasteboard.
#import "simulation.h"
#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>
#import <LinkPresentation/LinkPresentation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString *const saveToFiles = @"com.apple.DocumentManagerUICore.SaveToFiles";
static char panelKey, finishedKey, activityKey;
typedef void (^ShareCompletion)(BOOL);

// A file URL can refer only to the copied bundle or the app's own home.
// Resolve the source once and use the open file for both metadata and reads.
static int openSource(NSURL *url, struct stat *info) {
    const char *base = getenv("APPSIM_DIR");
    if (!base || *base != '/' || !url.isFileURL || url.host.length) return -1;
    NSString *path = url.path;
    if (!path.length || [path.pathComponents containsObject:@".."] ||
        [path rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound)
        return -1;
    NSString *root = [NSString stringWithUTF8String:base];
    if (![path hasPrefix:[root stringByAppendingString:@"/home/"]] &&
        ![path hasPrefix:[root stringByAppendingString:@"/app.app/"]]) return -1;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC);
    if (fd < 0) return -1;
    if (fstat(fd, info) || !S_ISREG(info->st_mode) || info->st_uid != geteuid() || info->st_nlink != 1) {
        close(fd);
        return -1;
    }
    return fd;
}

static NSData *readSource(int fd) {
    NSFileHandle *file = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
    NSError *error = nil;
    NSData *bytes = [file readDataToEndOfFileAndReturnError:&error];
    [file closeAndReturnError:NULL];
    return error ? nil : (bytes ?: NSData.data);
}

static NSString *shareText(NSString *english, NSString *portuguese) {
    const char *language = getenv("APPSIM_LANGUAGE");
    return language && !strcmp(language, "pt-BR") ? portuguese : english;
}

// Bridged apps can share encoded bytes without a filename or a declared type.
// Keep the original representation. Only decode a bounded thumbnail, never
// an arbitrary document or an entire high-resolution image for the sheet.
static UTType *encodedImage(NSData *data, UIImage **thumbnail) {
    if (data.length < 12 || data.length > 32 * 1024 * 1024) return nil;
    const unsigned char *bytes = data.bytes;
    UTType *type;
    if (!memcmp(bytes, "\x89PNG\r\n\x1a\n", 8)) type = UTTypePNG;
    else if (!memcmp(bytes, "\xff\xd8\xff", 3)) type = UTTypeJPEG;
    else return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return nil;
    BOOL valid = [type.identifier isEqual:(__bridge NSString *)CGImageSourceGetType(source)]
        && CGImageSourceGetStatus(source) == kCGImageStatusComplete
        && CGImageSourceGetCount(source) == 1;
    if (valid) {
        NSDictionary *info = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
        uint64_t width = [info[(__bridge NSString *)kCGImagePropertyPixelWidth] unsignedLongLongValue];
        uint64_t height = [info[(__bridge NSString *)kCGImagePropertyPixelHeight] unsignedLongLongValue];
        valid = width > 0 && height > 0 && width <= 64000000 / height
            && CGImageSourceGetStatusAtIndex(source, 0) == kCGImageStatusComplete;
    }
    if (valid && thumbnail) {
        NSDictionary *options = @{
            (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @192
        };
        CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
        if (image) {
            *thumbnail = [UIImage imageWithCGImage:image];
            CGImageRelease(image);
        }
    }
    CFRelease(source);
    return valid ? type : nil;
}

static int filesDirectory(void) {
    const char *base = getenv("APPSIM_DIR");
    if (!base || *base != '/') return -1;
    int dir = open(base, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
    if (dir < 0) return -1;
    struct stat root;
    if (fstat(dir, &root) || root.st_uid != geteuid() || (root.st_mode & 0077)) {
        close(dir);
        return -1;
    }
    for (NSString *component in @[@"home", @"Files"]) {
        const char *name = component.fileSystemRepresentation;
        if ([component isEqual:@"Files"] && mkdirat(dir, name, 0700) && errno != EEXIST) {
            close(dir);
            return -1;
        }
        int child = openat(dir, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        close(dir);
        if (child < 0) return -1;
        struct stat info;
        if (fstat(child, &info) || info.st_dev != root.st_dev ||
            info.st_uid != geteuid() || (info.st_mode & 0077)) {
            close(child);
            return -1;
        }
        dir = child;
    }
    return dir;
}

static NSString *filename(NSString *suggested, UTType *type) {
    NSString *name = suggested.lastPathComponent;
    if (!name.length || [name isEqual:@"."] || [name isEqual:@".."] || [name containsString:@"/"] ||
        [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) {
        if ([type conformsToType:UTTypeText]) name = @"text";
        else if ([type conformsToType:UTTypeImage]) name = @"image";
        else name = @"data";
    }
    if (name.pathExtension.length) return name;
    NSString *ext = [type conformsToType:UTTypePlainText] ? @"txt" : type.preferredFilenameExtension;
    return [name stringByAppendingPathExtension:ext ?: @"dat"];
}

// Publish a complete new file. A competing writer or a preexisting symlink
// at the suggested name can only cause a numbered alternative to be chosen.
static BOOL publishFile(int dir, NSString *name, NSData *data) {
    NSString *temp = [@".share-" stringByAppendingString:NSUUID.UUID.UUIDString];
    const char *source = temp.fileSystemRepresentation;
    int fd = openat(dir, source, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0600);
    if (fd < 0) return NO;
    NSUInteger used = 0;
    while (used < data.length) {
        ssize_t n = write(fd, (const char *)data.bytes + used, data.length - used);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        used += (NSUInteger)n;
    }
    BOOL saved = NO;
    struct stat opened, named;
    if (used == data.length && !fstat(fd, &opened)) {
        for (NSUInteger number = 1; ; number++) {
            NSString *candidate = name;
            if (number > 1) {
                NSString *stem = [NSString stringWithFormat:@"%@ %lu", name.stringByDeletingPathExtension,
                                  (unsigned long)number];
                candidate = [stem stringByAppendingPathExtension:name.pathExtension];
            }
            if (!candidate.length || [candidate containsString:@"/"] ||
                fstatat(dir, source, &named, AT_SYMLINK_NOFOLLOW) || named.st_dev != opened.st_dev ||
                named.st_ino != opened.st_ino || named.st_nlink != 1) break;
            if (renameatx_np(dir, source, dir, candidate.fileSystemRepresentation, RENAME_EXCL) == 0) {
                saved = YES;
                break;
            }
            if (errno != EEXIST) break;
        }
    }
    close(fd);
    if (!saved) unlinkat(dir, source, 0);
    return saved;
}

// The mobile activity controller is a bridge on this runtime. Keep all
// optional, platform-specific lookups here and tolerate a missing property.
static id property(id object, NSString *key) {
    @try {
        return [object valueForKey:key];
    } @catch (NSException *exception) {
        return nil;
    }
}

static id optionalObject(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static NSArray *providedItems(UIActivityViewController *controller) {
    NSArray *items = property(controller, @"activityItems");
    if (items.count) return items;
    id configuration = property(controller, @"cachedActivityItemsConfiguration");
    return optionalObject(configuration, @"itemProvidersForActivityItemsConfiguration") ?: @[];
}

static id placeholder(UIActivityViewController *controller, id item) {
    if ([item respondsToSelector:@selector(activityViewControllerPlaceholderItem:)])
        return [item activityViewControllerPlaceholderItem:controller];
    return item;
}

typedef NS_ENUM(NSUInteger, ShareKind) {
    UnknownItem, TextItem, LinkItem, ImageItem, FileItem, DataItem
};

static ShareKind itemKind(id item) {
    if ([item isKindOfClass:NSURL.class]) return [item isFileURL] ? FileItem : LinkItem;
    if ([item isKindOfClass:NSString.class] || [item isKindOfClass:NSAttributedString.class])
        return TextItem;
    if ([item isKindOfClass:UIImage.class]) return ImageItem;
    if ([item isKindOfClass:NSData.class]) return DataItem;
    if ([item isKindOfClass:NSItemProvider.class]) {
        NSItemProvider *provider = item;
        if ([provider hasItemConformingToTypeIdentifier:UTTypeFileURL.identifier]) return FileItem;
        if ([provider hasItemConformingToTypeIdentifier:UTTypeImage.identifier]) return ImageItem;
        if ([provider hasItemConformingToTypeIdentifier:UTTypeURL.identifier]) return LinkItem;
        if ([provider hasItemConformingToTypeIdentifier:UTTypeText.identifier]) return TextItem;
        return DataItem;
    }
    return UnknownItem;
}

static NSString *plainText(id item) {
    return [item isKindOfClass:NSAttributedString.class] ? [item string] : item;
}

// Only ask for actual provider values once an activity is selected. Run
// UIActivityItemProvider operations away from UIKit, preserving input order.
static void resolveItems(UIActivityViewController *controller, NSString *type, void (^ready)(NSArray *)) {
    NSArray *items = providedItems(controller);
    dispatch_group_t group = dispatch_group_create();
    NSHashTable *scheduled = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    for (id item in items) {
        if (![item isKindOfClass:UIActivityItemProvider.class]) continue;
        UIActivityItemProvider *provider = item;
        if ([scheduled containsObject:provider]) continue;
        [scheduled addObject:provider];
        SEL setType = NSSelectorFromString(@"_setActivityType:");
        if ([provider respondsToSelector:setType])
            ((void (*)(id, SEL, id))objc_msgSend)(provider, setType, type);
        if (provider.isExecuting || provider.isFinished) continue;
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [provider start];
        });
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        if (objc_getAssociatedObject(controller, &finishedKey)) return;
        NSMutableArray *resolved = [NSMutableArray array];
        for (id item in items) {
            id value = item;
            if ([item respondsToSelector:@selector(activityViewController:itemForActivityType:)])
                value = [item activityViewController:controller itemForActivityType:type];
            if (value) [resolved addObject:value];
        }
        ready(resolved);
    });
}

@interface AppsimSharePart : NSObject
@property(nonatomic, copy) NSString *name;
@property(nonatomic, strong) NSMutableDictionary<NSString *, id> *values;
@end
@implementation AppsimSharePart
@end

static void representations(NSArray *items, void (^ready)(NSArray<AppsimSharePart *> *)) {
    NSMutableArray *parts = [NSMutableArray array];
    dispatch_group_t group = dispatch_group_create();
    for (id item in items) {
        AppsimSharePart *part = [AppsimSharePart new];
        part.values = [NSMutableDictionary dictionary];
        [parts addObject:part];
        if ([item isKindOfClass:NSItemProvider.class]) {
            NSItemProvider *provider = item;
            part.name = provider.suggestedName;
            for (NSString *type in provider.registeredTypeIdentifiers) {
                dispatch_group_enter(group);
                [provider loadDataRepresentationForTypeIdentifier:type
                    completionHandler:^(NSData *data, NSError *error) {
                        if (!error && data) {
                            @synchronized (part) { part.values[type] = data; }
                        }
                        dispatch_group_leave(group);
                    }];
            }
            continue;
        }
        switch (itemKind(item)) {
            case FileItem: {
                NSURL *url = item;
                part.name = url.lastPathComponent;
                dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    struct stat info;
                    int fd = openSource(url, &info);
                    if (fd < 0) return;
                    UTType *type = [UTType typeWithFilenameExtension:url.pathExtension] ?: UTTypeData;
                    part.values[type.identifier] = readSource(fd);
                });
                break;
            }
            case LinkItem: part.values[UTTypeURL.identifier] = item; break;
            case ImageItem: part.values[UTTypePNG.identifier] = UIImagePNGRepresentation(item); break;
            case TextItem: part.values[UTTypeUTF8PlainText.identifier] = plainText(item); break;
            case DataItem: {
                UTType *type = encodedImage(item, NULL) ?: UTTypeData;
                part.values[type.identifier] = item;
                break;
            }
            case UnknownItem: break;
        }
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{ ready(parts); });
}

static BOOL copyParts(NSArray<AppsimSharePart *> *parts) {
    NSMutableArray *items = [NSMutableArray array];
    for (AppsimSharePart *part in parts) {
        if (part.values.count) [items addObject:part.values.copy];
    }
    return items.count && appsim_copy_share_items(items);
}

static BOOL saveParts(NSArray<AppsimSharePart *> *parts) {
    int dir = filesDirectory();
    if (dir < 0) return NO;
    BOOL saved = NO;
    for (AppsimSharePart *part in parts) {
        for (NSString *type in [part.values.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            if ([type isEqual:UTTypeURL.identifier]) continue;
            id value = part.values[type];
            NSData *data = [value isKindOfClass:NSString.class]
                ? [value dataUsingEncoding:NSUTF8StringEncoding] : value;
            if (![data isKindOfClass:NSData.class]) continue;
            NSString *suggested = part.name;
            UTType *contentType = [UTType typeWithIdentifier:type];
            if ([type isEqual:UTTypeFileURL.identifier]) {
                // An item provider may supply just a file URL. Save the
                // local file itself without writing an absolute path.
                NSURL *url = [NSURL URLWithDataRepresentation:data relativeToURL:nil];
                struct stat info;
                int fd = openSource(url, &info);
                if (fd < 0) continue;
                data = readSource(fd);
                if (!data) continue;
                suggested = suggested ?: url.lastPathComponent;
                contentType = [UTType typeWithFilenameExtension:url.pathExtension];
            }
            NSString *name = filename(suggested, contentType);
            if (publishFile(dir, name, data)) saved = YES;
            break;
        }
    }
    close(dir);
    return saved;
}

static UIImage *symbol(NSString *name) {
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:27
        weight:UIImageSymbolWeightRegular];
    return [UIImage systemImageNamed:name withConfiguration:config];
}

// Prefer metadata supplied by the app. Never fetch a URL for a preview.
static NSDictionary *preview(UIActivityViewController *controller) {
    NSArray *items = providedItems(controller);
    id source = items.firstObject;
    id sample = placeholder(controller, source);
    ShareKind kind = itemKind(sample);
    LPLinkMetadata *metadata = nil;
    if ([source respondsToSelector:@selector(activityViewControllerLinkMetadata:)])
        metadata = [source activityViewControllerLinkMetadata:controller];
    NSString *title = nil, *subtitle = nil, *icon = @"doc";
    UIImage *image = nil;
    if (kind == TextItem) icon = @"character.cursor.ibeam";
    if (kind == LinkItem) icon = @"safari";
    if (kind == ImageItem) icon = @"photo";
    if ([sample isKindOfClass:NSItemProvider.class]) {
        title = [sample suggestedName];
    } else if (kind == TextItem) {
        title = plainText(sample);
    } else if (kind == LinkItem) {
        NSURL *url = sample;
        title = url.host ?: url.absoluteString;
    } else if (kind == ImageItem) {
        title = shareText(@"Image", @"Imagem");
        image = sample;
    } else if (kind == DataItem) {
        NSData *data = sample;
        UTType *type = encodedImage(data, &image);
        title = type ? shareText(@"Image", @"Imagem") : shareText(@"Document", @"Documento");
        NSString *size = [NSByteCountFormatter stringFromByteCount:data.length
            countStyle:NSByteCountFormatterCountStyleFile];
        if (type) {
            icon = @"photo";
            subtitle = [NSString stringWithFormat:@"%@ · %@", type.localizedDescription, size];
        } else {
            subtitle = size;
        }
    } else if (kind == FileItem) {
        NSURL *url = sample;
        title = url.lastPathComponent.stringByDeletingPathExtension;
        UTType *type = [UTType typeWithFilenameExtension:url.pathExtension];
        subtitle = type.localizedDescription ?: shareText(@"Document", @"Documento");
        struct stat info;
        int fd = openSource(url, &info);
        if (fd >= 0) {
            NSString *size = [NSByteCountFormatter stringFromByteCount:info.st_size
                countStyle:NSByteCountFormatterCountStyleFile];
            subtitle = [NSString stringWithFormat:@"%@ · %@", subtitle, size];
            if ([type conformsToType:UTTypeImage]) {
                NSData *data = readSource(fd);
                if (data.length) image = [UIImage imageWithData:data];
            } else {
                close(fd);
            }
        }
    }
    if (metadata.title) title = metadata.title;
    if (metadata.originalURL.host && ![metadata.originalURL.host isEqual:title])
        subtitle = metadata.originalURL.host;
    if (items.count > 1 && !metadata)
        subtitle = [NSString stringWithFormat:shareText(@"%lu items", @"%lu itens"), (unsigned long)items.count];
    NSMutableDictionary *result = [@{@"title": title ?: @"", @"symbol": icon} mutableCopy];
    if (subtitle) result[@"subtitle"] = subtitle;
    if (image) result[@"image"] = image;
    result[@"provider"] = metadata.iconProvider ?: metadata.imageProvider;
    return result;
}

static void finish(UIActivityViewController *controller, NSString *type, BOOL success, BOOL dismissed) {
    if (!controller || objc_getAssociatedObject(controller, &finishedKey)) return;
    objc_setAssociatedObject(controller, &finishedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    void (^notify)(void) = ^{
        UIActivityViewControllerCompletionWithItemsHandler completion = controller.completionWithItemsHandler;
        if (completion) {
            completion(type, success, nil, nil);
        } else {
            void (^legacy)(NSString *, BOOL) = property(controller, @"completionHandler");
            if (legacy) legacy(type, success);
        }
    };
    if (dismissed || !controller.presentingViewController) notify();
    else [controller.presentingViewController dismissViewControllerAnimated:YES completion:notify];
}

@interface AppSimShareItem : UIControl
@property(nonatomic, strong) UIImageView *face;
@property(nonatomic, strong) UILabel *name;
@end

@implementation AppSimShareItem
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.5 : 1;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = self.bounds.size.width;
    _face.frame = CGRectMake((width - 66) / 2, 0, 66, 66);
    CGFloat height = [_name sizeThatFits:CGSizeMake(width, 100)].height;
    _name.frame = CGRectMake(0, 73, width, height);
}
@end

static AppSimShareItem *actionItem(NSString *title, UIImage *image, BOOL app, void (^perform)(void)) {
    AppSimShareItem *item = [AppSimShareItem new];
    UIImageView *icon = [[UIImageView alloc] initWithImage:image];
    icon.contentMode = app ? UIViewContentModeScaleAspectFit : UIViewContentModeCenter;
    icon.tintColor = app ? UIColor.systemGrayColor : UIColor.labelColor;
    icon.clipsToBounds = YES;
    icon.layer.cornerCurve = kCACornerCurveContinuous;
    icon.layer.cornerRadius = app ? 0 : 33;
    if (!app) {
        icon.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
            BOOL dark = traits.userInterfaceStyle == UIUserInterfaceStyleDark;
            return [UIColor colorWithWhite:dark ? 1 : 0 alpha:dark ? 0.125 : 0.095];
        }];
    }
    UILabel *name = [UILabel new];
    name.text = title;
    name.font = [UIFont systemFontOfSize:12];
    name.textColor = UIColor.labelColor;
    name.textAlignment = NSTextAlignmentCenter;
    name.numberOfLines = 2;
    item.face = icon;
    item.name = name;
    [item addSubview:icon];
    [item addSubview:name];
    item.isAccessibilityElement = YES;
    item.accessibilityLabel = title;
    item.accessibilityTraits = UIAccessibilityTraitButton;
    [item addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
        perform();
    }] forControlEvents:UIControlEventTouchUpInside];
    return item;
}

static UIImage *activityIcon(UIImage *image) {
    CGFloat side = MAX(image.size.width, image.size.height);
    if (image.isSymbolImage) {
        UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:27
            weight:UIImageSymbolWeightRegular];
        image = [image imageByApplyingSymbolConfiguration:config];
    } else if (side > 40) {
        CGFloat scale = 33 * 3 / side;
        CGSize size = CGSizeMake(image.size.width * scale, image.size.height * scale);
        UIImage *thumb = [image imageByPreparingThumbnailOfSize:size];
        if (thumb.CGImage)
            image = [UIImage imageWithCGImage:thumb.CGImage scale:3 orientation:thumb.imageOrientation];
    }
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

@interface AppSimShare : UIView
- (instancetype)initWith:(UIActivityViewController *)controller;
- (CGFloat)height;
@end

@implementation AppSimShare {
    __weak UIActivityViewController *_controller;
    UIImageView *_artwork;
    UILabel *_titleLabel, *_subtitle;
    NSMutableArray<UIScrollView *> *_rows;
    NSMutableArray<UIView *> *_separators;
}

- (instancetype)initWith:(UIActivityViewController *)controller {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    _controller = controller;
    _rows = [NSMutableArray array];
    _separators = [NSMutableArray array];
    [self displayPreview:preview(controller)];
    [self displayActivities:controller];
    return self;
}

- (void)displayPreview:(NSDictionary *)details {
    UIImage *image = details[@"image"];
    _artwork = [[UIImageView alloc] initWithImage:image ?: symbol(details[@"symbol"])];
    _artwork.contentMode = image ? UIViewContentModeScaleAspectFill : UIViewContentModeCenter;
    _artwork.tintColor = [UIColor colorWithWhite:0.55 alpha:1];
    _artwork.backgroundColor = UIColor.whiteColor;
    _artwork.layer.cornerRadius = 14;
    _artwork.layer.cornerCurve = kCACornerCurveContinuous;
    _artwork.clipsToBounds = YES;
    [self addSubview:_artwork];
    __weak UIImageView *artwork = _artwork;
    NSItemProvider *provider = details[@"provider"];
    [provider loadObjectOfClass:UIImage.class completionHandler:^(id object, NSError *error) {
        if (error || ![object isKindOfClass:UIImage.class]) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            artwork.image = object;
            artwork.contentMode = UIViewContentModeScaleAspectFill;
        });
    }];
    BOOL plain = !details[@"subtitle"] && !image && !provider && ![details[@"symbol"] isEqual:@"doc"];
    _titleLabel = [UILabel new];
    _titleLabel.text = details[@"title"];
    _titleLabel.numberOfLines = 2;
    _titleLabel.font = [UIFont systemFontOfSize:15 weight:plain ? UIFontWeightRegular : UIFontWeightSemibold];
    _titleLabel.textColor = plain ? UIColor.secondaryLabelColor : UIColor.labelColor;
    _subtitle = [UILabel new];
    _subtitle.text = details[@"subtitle"];
    _subtitle.font = [UIFont systemFontOfSize:15];
    _subtitle.textColor = UIColor.secondaryLabelColor;
    [self addSubview:_titleLabel];
    [self addSubview:_subtitle];
}

- (void)addRow:(NSArray<UIView *> *)items {
    if (!items.count) return;
    UIScrollView *row = [UIScrollView new];
    row.showsHorizontalScrollIndicator = NO;
    row.clipsToBounds = NO;
    for (NSUInteger i = 0; i < items.count; i++) {
        items[i].frame = CGRectMake(17 + i * 88, 0, 88, 106);
        [row addSubview:items[i]];
    }
    row.contentSize = CGSizeMake(34 + items.count * 88, 106);
    [self addSubview:row];
    [_rows addObject:row];
    UIView *separator = [UIView new];
    separator.backgroundColor = UIColor.separatorColor;
    [self addSubview:separator];
    [_separators addObject:separator];
}

- (void)displayActivities:(UIActivityViewController *)controller {
    NSArray *excluded = controller.excludedActivityTypes;
    NSMutableArray *apps = [NSMutableArray array], *actions = [NSMutableArray array];
    BOOL canCopy = NO, canSave = NO;
    for (id item in providedItems(controller)) {
        ShareKind kind = itemKind(placeholder(controller, item));
        if (kind != UnknownItem) canCopy = YES;
        if (kind != UnknownItem && kind != LinkItem) canSave = YES;
    }
    __weak AppSimShare *panel = self;
    if (canCopy && ![excluded containsObject:UIActivityTypeCopyToPasteboard]) {
        AppSimShareItem *copyItem = actionItem(shareText(@"Copy", @"Copiar"), symbol(@"doc.on.doc"), NO, ^{
            [panel run:UIActivityTypeCopyToPasteboard];
        });
        copyItem.accessibilityIdentifier = @"appsim.share.copy";
        [actions addObject:copyItem];
    }
    for (UIActivity *activity in optionalObject(controller, @"compatibleApplicationActivities")) {
        if (activity.activityType && [excluded containsObject:activity.activityType]) continue;
        BOOL share = [activity.class activityCategory] == UIActivityCategoryShare;
        UIImage *icon = activity.activityImage;
        AppSimShareItem *item = actionItem(activity.activityTitle, share ? icon : activityIcon(icon),
                                          share, ^{ [panel perform:activity]; });
        [(share ? apps : actions) addObject:item];
    }
    if (canSave && ![excluded containsObject:saveToFiles]) {
        NSString *title = shareText(@"Save to Files", @"Salvar em Arquivos");
        AppSimShareItem *saveItem = actionItem(title, symbol(@"folder"), NO, ^{
            [panel run:saveToFiles];
        });
        saveItem.accessibilityIdentifier = @"appsim.share.save";
        [actions addObject:saveItem];
    }
    [self addRow:apps];
    [self addRow:actions];
}

- (CGFloat)height {
    return 107 + _rows.count * 121 + (_rows.count ? 14 : 0);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = self.bounds.size.width;
    _artwork.frame = CGRectMake(28, 27, 64, 64);
    CGFloat available = MAX(0, width - 107 - 28);
    CGFloat title = MIN(38, [_titleLabel sizeThatFits:CGSizeMake(available, 100)].height);
    CGFloat subtitle = _subtitle.text.length ? 20 : 0;
    CGFloat top = 59 - (title + subtitle) / 2;
    _titleLabel.frame = CGRectMake(107, top, available, title);
    _subtitle.frame = CGRectMake(107, top + title, available, subtitle);
    CGFloat y = 107;
    for (NSUInteger i = 0; i < _rows.count; i++) {
        _separators[i].frame = CGRectMake(28, y, MAX(0, width - 56), 2.0 / 3);
        _rows[i].frame = CGRectMake(0, y + 16, width, 106);
        y += 121;
    }
}

- (void)run:(NSString *)type {
    UIActivityViewController *controller = _controller;
    if (!controller || !self.userInteractionEnabled) return;
    self.userInteractionEnabled = NO;
    resolveItems(controller, type, ^(NSArray *items) {
        representations(items, ^(NSArray *parts) {
            if (objc_getAssociatedObject(controller, &finishedKey)) return;
            if ([type isEqual:UIActivityTypeCopyToPasteboard]) {
                finish(controller, type, copyParts(parts), NO);
                return;
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                BOOL saved = saveParts(parts);
                dispatch_async(dispatch_get_main_queue(), ^{ finish(controller, type, saved, NO); });
            });
        });
    });
}

// A failed custom action leaves the sheet open. A dismissal of the action's
// own view also returns to the sheet instead of finishing the entire share.
- (void)perform:(UIActivity *)activity {
    UIActivityViewController *controller = _controller;
    if (!controller || !self.userInteractionEnabled) return;
    self.userInteractionEnabled = NO;
    __weak AppSimShare *panel = self;
    __weak UIActivity *weakActivity = activity;
    __weak UIActivityViewController *presenter = controller;
    ShareCompletion completed = ^(BOOL success) {
        if (success) finish(presenter, weakActivity.activityType, YES, NO);
        else panel.userInteractionEnabled = YES;
    };
    objc_setAssociatedObject(activity, &activityKey, completed, OBJC_ASSOCIATION_COPY_NONATOMIC);
    resolveItems(controller, activity.activityType, ^(NSArray *items) {
        [activity prepareWithActivityItems:items];
        UIViewController *view = activity.activityViewController;
        if (view) {
            [controller presentViewController:view animated:YES completion:nil];
            panel.userInteractionEnabled = YES;
        } else {
            [activity performActivity];
        }
    });
}
@end

// The compact sheet floats nine points from both edges. Account for the
// system's scale in both the detent and the displayed panel.
static CGFloat sheetScale(UIView *view) {
    CGFloat width = view.bounds.size.width;
    return width > 18 ? width / (width - 18) : 1;
}

static void configureSheet(UIActivityViewController *controller) {
    __weak UIActivityViewController *weakController = controller;
    __weak AppSimShare *panel = objc_getAssociatedObject(controller, &panelKey);
    if (!panel) return;
    UISheetPresentationControllerDetent *detent = [UISheetPresentationControllerDetent
        customDetentWithIdentifier:@"appsim.share"
        resolver:^CGFloat(__unused id<UISheetPresentationControllerDetentResolutionContext> context) {
            UIView *window = weakController.presentingViewController.view.window;
            return panel.height * sheetScale(window) - window.safeAreaInsets.bottom;
        }];
    UIPresentationController *presentation = controller.presentationController;
    for (NSString *key in @[@"", @"_activePresentationController",
            @"_adaptiveFormSheetPresentationController", @"adaptiveSheetPresentationController"]) {
        id candidate = key.length ? optionalObject(presentation, key) : presentation;
        if ([candidate isKindOfClass:UISheetPresentationController.class])
            ((UISheetPresentationController *)candidate).detents = @[detent];
    }
}

static void loadPanel(UIActivityViewController *controller, SEL selector) {
    struct objc_super parent = {controller, UIViewController.class};
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&parent, selector);
    AppSimShare *panel = [[AppSimShare alloc] initWith:controller];
    [controller.view addSubview:panel];
    objc_setAssociatedObject(controller, &panelKey, panel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void showPanel(UIActivityViewController *controller, SEL selector, BOOL animated) {
    struct objc_super parent = {controller, UIViewController.class};
    ((void (*)(struct objc_super *, SEL, BOOL))objc_msgSendSuper)(&parent, selector, animated);
    configureSheet(controller);
}

static void layoutPanel(UIActivityViewController *controller, SEL selector) {
    struct objc_super parent = {controller, UIViewController.class};
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&parent, selector);
    AppSimShare *panel = objc_getAssociatedObject(controller, &panelKey);
    CGSize size = controller.view.bounds.size;
    CGFloat scale = sheetScale(controller.view);
    panel.transform = CGAffineTransformMakeScale(scale, scale);
    panel.bounds = CGRectMake(0, 0, size.width / scale, size.height / scale);
    panel.center = CGPointMake(size.width / 2, size.height / 2);
}

static void hidePanel(UIActivityViewController *controller, SEL selector, BOOL animated) {
    struct objc_super parent = {controller, UIViewController.class};
    ((void (*)(struct objc_super *, SEL, BOOL))objc_msgSendSuper)(&parent, selector, animated);
    if (!controller.presentedViewController &&
        (controller.isBeingDismissed || !controller.presentingViewController))
        finish(controller, nil, NO, YES);
}

static void dim(UIPresentationController *presentation, UIColor *color) {
    id sheet = optionalObject(presentation, @"_activePresentationController") ?: presentation;
    SEL setColor = NSSelectorFromString(@"setDimmingColor:");
    for (NSString *key in @[@"dimmingView", @"_confinedDimmingView"]) {
        id view = optionalObject(sheet, key);
        if ([view respondsToSelector:setColor])
            ((void (*)(id, SEL, id))objc_msgSend)(view, setColor, color);
    }
}

// Leave the app visible behind the share sheet. Only dim it while the
// activity's own controller is presented on top.
static void installDimming(void) {
    Class sheet = UISheetPresentationController.class;
    SEL begin = @selector(presentationTransitionWillBegin);
    SEL end = @selector(dismissalTransitionDidEnd:);
    Method startMethod = class_getInstanceMethod(sheet, begin);
    Method endMethod = class_getInstanceMethod(sheet, end);
    if (!startMethod || !endMethod) return;
    void (*start)(id, SEL) = (void *)method_getImplementation(startMethod);
    void (*finishTransition)(id, SEL, BOOL) = (void *)method_getImplementation(endMethod);
    IMP present = imp_implementationWithBlock(^(UISheetPresentationController *presentation) {
        start(presentation, begin);
        UIViewController *presenter = presentation.presentingViewController;
        if ([presentation.presentedViewController isKindOfClass:UIActivityViewController.class])
            dim(presentation, UIColor.clearColor);
        else if ([presenter isKindOfClass:UIActivityViewController.class])
            dim(presenter.presentationController, [UIColor colorWithWhite:0 alpha:0.2]);
    });
    IMP dismiss = imp_implementationWithBlock(^(UISheetPresentationController *presentation, BOOL done) {
        UIViewController *presenter = presentation.presentingViewController;
        finishTransition(presentation, end, done);
        if (done && [presenter isKindOfClass:UIActivityViewController.class])
            dim(presenter.presentationController, UIColor.clearColor);
    });
    class_replaceMethod(sheet, begin, present, method_getTypeEncoding(startMethod));
    class_replaceMethod(sheet, end, dismiss, method_getTypeEncoding(endMethod));
}

// ShareLink can ask for a popover. Adapt only activity controllers, leaving
// the original popover policy and its exact signature intact for other views.
static void installPopoverAdaptation(void) {
    Class popover = UIPopoverPresentationController.class;
    SEL style = @selector(adaptivePresentationStyle);
    SEL traitsStyle = @selector(adaptivePresentationStyleForTraitCollection:);
    Method method = class_getInstanceMethod(popover, style);
    if (method) {
        UIModalPresentationStyle (*original)(id, SEL) = (void *)method_getImplementation(method);
        IMP replacement = imp_implementationWithBlock(^UIModalPresentationStyle(UIPresentationController *p) {
            if ([p.presentedViewController isKindOfClass:UIActivityViewController.class])
                return UIModalPresentationFormSheet;
            return original(p, style);
        });
        class_replaceMethod(popover, style, replacement, method_getTypeEncoding(method));
    }
    method = class_getInstanceMethod(popover, traitsStyle);
    if (method) {
        UIModalPresentationStyle (*original)(id, SEL, id) = (void *)method_getImplementation(method);
        IMP replacement = imp_implementationWithBlock(
            ^UIModalPresentationStyle(UIPresentationController *p, UITraitCollection *traits) {
                if ([p.presentedViewController isKindOfClass:UIActivityViewController.class])
                    return UIModalPresentationFormSheet;
                return original(p, traitsStyle, traits);
            });
        class_replaceMethod(popover, traitsStyle, replacement, method_getTypeEncoding(method));
    }
}

static void completeActivity(UIActivity *activity, __unused SEL selector, BOOL success) {
    dispatch_async(dispatch_get_main_queue(), ^{
        ShareCompletion completion = objc_getAssociatedObject(activity, &activityKey);
        if (!completion) return;
        objc_setAssociatedObject(activity, &activityKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
        completion(success);
    });
}

static BOOL useHostPresentation(__unused id object, __unused SEL selector) {
    return NO;
}

__attribute__((constructor)) static void installShareSheet(void) {
    if (!getenv("APPSIM_SOCK") || !getenv("APPSIM_PHONE")) return;
    @autoreleasepool {
        Class cls = UIActivityViewController.class;
        SEL bridge = NSSelectorFromString(@"_requiresBridgedPresentation");
        if (!class_getInstanceMethod(cls, bridge) ||
            !class_getInstanceMethod(cls, NSSelectorFromString(@"compatibleApplicationActivities"))) return;
        class_replaceMethod(cls, bridge, (IMP)useHostPresentation, "B@:");
        class_replaceMethod(object_getClass(cls), NSSelectorFromString(@"_isBridgedPresentation"),
                            (IMP)useHostPresentation, "B@:");
        class_addMethod(cls, @selector(viewDidLoad), (IMP)loadPanel, "v@:");
        class_addMethod(cls, @selector(viewWillAppear:), (IMP)showPanel, "v@:B");
        class_addMethod(cls, @selector(viewDidLayoutSubviews), (IMP)layoutPanel, "v@:");
        class_addMethod(cls, @selector(viewDidDisappear:), (IMP)hidePanel, "v@:B");
        installDimming();
        installPopoverAdaptation();
        class_replaceMethod(UIActivity.class, @selector(activityDidFinish:), (IMP)completeActivity, "v@:B");
    }
}
