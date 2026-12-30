#import "web_snapshot.h"
#include <time.h>

extern UIWindow *agent_window(CGPoint point);

// Fixed program in an isolated world, only in the main frame. Never accept
// code, selectors, or expressions from the client. Never inspect frame
// contents, input values, editable text, link destinations, or storage.
static NSString *const snapshotScript =
    @"(() => {"
    @" 'use strict';"
    @" if (window !== window.top || !document.body || document.readyState === 'loading') return null;"
    @" if (location.protocol !== 'file:' && !(location.protocol === 'about:' && location.pathname === 'blank')) return null;"
    @" const vp = window.visualViewport;"
    @" if (!vp || !(vp.width > 0 && vp.height > 0)) return null;"
    @" const ox = vp.offsetLeft, oy = vp.offsetTop, width = vp.width, height = vp.height;"
    @" const roles = {button:'button',link:'link',heading:'header',img:'image',switch:'switch',"
    @"   checkbox:'switch',radio:'switch',slider:'slider',textbox:'textField',searchbox:'searchField',"
    @"   combobox:'picker',option:'text',tab:'button',menuitem:'button'};"
    @" const tags = {A:'link',BUTTON:'button',TEXTAREA:'textField',INPUT:'textField',SELECT:'picker',"
    @"   H1:'header',H2:'header',H3:'header',H4:'header',H5:'header',H6:'header',"
    @"   P:'text',LI:'text',LABEL:'text',IMG:'image'};"
    @" const controls = {checkbox:'switch',radio:'switch',submit:'button',reset:'button',"
    @"   button:'button',range:'slider',search:'searchField'};"
    @" const lookup = (map,key) => Object.hasOwn(map,key) ? map[key] : '';"
    // Treat compound fields as one opaque subtree. Read-only and disabled
    // controls can still render their value in descendant text nodes.
    @" const field = el => /^(INPUT|TEXTAREA|SELECT|OUTPUT|DATALIST|OPTION)$/.test(el.tagName) ||"
    @"   /(?:^|\\s)(?:textbox|searchbox|combobox|spinbutton|listbox)(?:\\s|$)/i.test(el.getAttribute('role') || '');"
    @" const safe = s => {"
    @"   if (!s || s.length > 160 || /[:?&=#%@/\\\\]|\\bwww\\.|[a-z0-9-]+\\.[a-z]{2,}\\b/i.test(s)) return '';"
    @"   return s.replace(/\\s+/g,' ').trim();"
    @" };"
    @" const result = [], walker = document.createTreeWalker(document.body,NodeFilter.SHOW_ELEMENT);"
    @" for (let i=0,e; i<1024 && result.length<96 && (e=walker.nextNode()); ++i) {"
    @"   const tag = e.tagName, explicit = e.getAttribute('role');"
    @"   if (!e.matches('a[href],button,input,textarea,select,h1,h2,h3,h4,h5,h6,p,li,label,img,[role],[aria-label],[data-testid]')) continue;"
    @"   if (e.isContentEditable || explicit === 'none' || explicit === 'presentation') continue;"
    @"   if (tag === 'INPUT' && e.type === 'hidden') continue;"
    @"   const role = lookup(roles,explicit) || (tag === 'INPUT' && lookup(controls,e.type)) || lookup(tags,tag) || 'text';"
    @"   const r = e.getBoundingClientRect();"
    @"   let x=Math.max(r.left,ox), y=Math.max(r.top,oy), right=Math.min(r.right,ox+width), bottom=Math.min(r.bottom,oy+height);"
    @"   if (!(right-x>=1 && bottom-y>=1)) continue;"
    @"   let p=e;"
    @"   for (let j=0; p && j<48; ++j,p=p.parentElement) {"
    @"     if (p!==e && field(p)) break;"
    @"     const s=getComputedStyle(p);"
    @"     if (p.hidden || p.inert || p.getAttribute('aria-hidden')==='true' || p.isContentEditable ||"
    @"         s.visibility!=='visible' || s.display==='none' || Number(s.opacity)<0.02) break;"
    @"     if (p!==e && (s.overflowX!=='visible' || s.overflowY!=='visible')) {"
    @"       const b=p.getBoundingClientRect();"
    @"       if (s.overflowX!=='visible') { x=Math.max(x,b.left); right=Math.min(right,b.right); }"
    @"       if (s.overflowY!=='visible') { y=Math.max(y,b.top); bottom=Math.min(bottom,b.bottom); }"
    @"     }"
    @"   }"
    @"   if (p || !(right-x>=1 && bottom-y>=1)) continue;"
    @"   const hit = document.elementFromPoint((x+right)/2,(y+bottom)/2);"
    @"   if (!hit || !e.contains(hit)) continue;"
    @"   const node={role,frame:[x-ox,y-oy,right-x,bottom-y]};"
    @"   const isField = field(e);"
    @"   if (isField && (e.type==='password' || /password|one-time-code|cc-/i.test(e.autocomplete || ''))) node.secure=true;"
    @"   if (!node.secure) {"
    @"     const id=e.getAttribute('data-testid') || e.id;"
    @"     if (id && /^[a-zA-Z_][a-zA-Z0-9_.-]{0,79}$/.test(id)) node.id=id;"
    @"   }"
    @"   if (!isField) {"
    @"     let label = safe(e.getAttribute('aria-label')) || safe(e.getAttribute('alt'));"
    @"     if (!label && e.childNodes.length===1 && e.firstChild.nodeType===Node.TEXT_NODE)"
    @"       label=safe(e.firstChild.nodeValue);"
    @"     if (label) node.label=label;"
    @"   }"
    @"   if (!node.label && !node.id && !isField) continue;"
    @"   if (e.matches(':disabled') || e.getAttribute('aria-disabled')==='true') node.disabled=true;"
    @"   if (e.getAttribute('aria-selected')==='true' || e.matches(':checked')) node.selected=true;"
    @"   result.push(node);"
    @" }"
    @" return {width,height,nodes:result};"
    @"})()";

static uint64_t web_now(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1000000;
}

static BOOL local_page(NSURL *url) {
    if ([url.scheme isEqualToString:@"about"]) {
        // A fragment changes the scroll target but retains the same local
        // document. A query before the delimiter remains ineligible.
        NSString *value = url.absoluteString;
        return [value isEqualToString:@"about:blank"] || [value hasPrefix:@"about:blank#"];
    }
    if (!url.isFileURL || url.host.length) return NO;
    NSString *bundle = [NSBundle.mainBundle.bundlePath stringByAppendingString:@"/"];
    return [url.path.stringByStandardizingPath hasPrefix:bundle];
}

static BOOL usable(CGRect rect) {
    return !CGRectIsEmpty(rect) && !CGRectIsInfinite(rect) &&
        isfinite(rect.origin.x) && isfinite(rect.origin.y) &&
        isfinite(rect.size.width) && isfinite(rect.size.height);
}

static CGRect visible_region(WKWebView *view) {
    if (!view.window || view.loading) return CGRectNull;
    CGRect visible = view.window.bounds;
    for (UIView *v = view; v; v = v.superview) {
        if (v.hidden || v.alpha < .02 || v.accessibilityElementsHidden) return CGRectNull;
        if (v.clipsToBounds || v == view) {
            visible = CGRectIntersection(visible, [v convertRect:v.bounds toView:view.window]);
        }
    }
    return visible;
}

static NSArray *project(WKWebView *view, NSUInteger index, NSDictionary *data, uint64_t until) {
    if (![data isKindOfClass:NSDictionary.class] || ![data[@"nodes"] isKindOfClass:NSArray.class]
        || [data[@"nodes"] count] > 96) return nil;
    CGFloat width = [data[@"width"] doubleValue], height = [data[@"height"] doubleValue];
    if (!(width > 0 && height > 0 && isfinite(width) && isfinite(height))) return nil;
    CGRect viewport = UIEdgeInsetsInsetRect(view.bounds, view.scrollView.adjustedContentInset);
    CGRect clip = visible_region(view);
    if (!usable(viewport) || !usable(clip)) return nil;
    // CSS pixels remain square. A keyboard can shorten the visual viewport
    // without resizing the UIKit view, so scaling its height would move taps.
    CGFloat scale = viewport.size.width / width;
    viewport.size.height = MIN(viewport.size.height, height * scale);
    clip = CGRectIntersection(clip, [view convertRect:viewport toView:view.window]);
    if (!usable(clip)) return nil;
    NSMutableArray *result = [NSMutableArray array];
    for (NSDictionary *item in data[@"nodes"]) {
        if (web_now() >= until) return nil;
        NSArray *rect = item[@"frame"];
        if (![rect isKindOfClass:NSArray.class] || rect.count != 4) continue;
        CGRect css = CGRectMake([rect[0] doubleValue], [rect[1] doubleValue],
                                [rect[2] doubleValue], [rect[3] doubleValue]);
        if (!usable(css)) continue;
        CGRect local = CGRectMake(viewport.origin.x + css.origin.x * scale,
                                  viewport.origin.y + css.origin.y * scale,
                                  css.size.width * scale, css.size.height * scale);
        CGRect box = CGRectIntersection(clip, [view convertRect:local toView:view.window]);
        if (!usable(box)) continue;
        CGPoint center = CGPointMake(CGRectGetMidX(box), CGRectGetMidY(box));
        if (agent_window(center) != view.window) continue;
        UIView *hit = [view.window hitTest:center withEvent:nil];
        if (hit != view && ![hit isDescendantOfView:view]) continue;
        NSString *role = item[@"role"];
        if (![role isKindOfClass:NSString.class] || !role.length || role.length > 16) continue;
        NSMutableDictionary *node = [@{@"role":role, @"web":@YES, @"webView":@(index),
            @"frame":@[@(box.origin.x),@(box.origin.y),@(box.size.width),@(box.size.height)]} mutableCopy];
        for (NSString *key in @[@"secure",@"disabled",@"selected"]) {
            if ([item[key] isEqual:@YES]) node[key] = @YES;
        }
        if (!node[@"secure"]) {
            for (NSString *key in @[@"id",@"label"]) {
                NSString *text = item[key];
                if ([text isKindOfClass:NSString.class] && text.length && text.length <= 160) node[key] = text;
            }
        }
        [result addObject:node];
    }
    return result;
}

// One outstanding evaluation per view. A hung content process cannot accumulate
// callbacks across reads. The reply budget is shared by all views.
static NSHashTable<WKWebView *> *inflight;
typedef NSDictionary *(*SurfaceReader)(void);

@interface AppsimWebBatch : NSObject
@property (nonatomic, copy) void (^reply)(NSDictionary *);
@property (nonatomic, copy) NSArray *nativeNodes;
@property (nonatomic, copy) NSDictionary *geometry;
@property (nonatomic, strong) NSMutableArray *parts;
@property (nonatomic) NSUInteger count, pending;
@property (nonatomic) uint64_t until;
@property (nonatomic) SurfaceReader surface;
- (void)finish;
@end

@implementation AppsimWebBatch
- (void)finish {
    if (!self.reply) return;
    void (^reply)(NSDictionary *) = self.reply;
    self.reply = nil;
    NSDictionary *response;
    @try {
        NSDictionary *current = self.surface();
        if (![current[@"revision"] isEqual:self.geometry[@"revision"]]) {
            response = @{@"error":@"stale_geometry"};
        } else {
            NSMutableArray *nodes = self.nativeNodes.mutableCopy;
            NSUInteger observed = 0;
            for (id part in self.parts) {
                if ([part isKindOfClass:NSArray.class]) {
                    [nodes addObjectsFromArray:part];
                    observed++;
                }
            }
            response = @{@"geometry":self.geometry, @"nodes":nodes, @"partial":@YES,
                         @"web":@{@"views":@(self.count),@"observed":@(observed)}};
        }
    } @catch (NSException *exception) {
        response = @{@"error":@"agent_exception"};
    }
    self.parts = nil;
    self.nativeNodes = nil;
    reply(response);
}
@end

void appsim_web_snapshot(NSArray<WKWebView *> *views, NSArray *nativeNodes, NSDictionary *geometry,
                         uint64_t deadline, SurfaceReader surface, void (^reply)(NSDictionary *)) {
    uint64_t now = web_now();
    if (deadline <= now) {
        reply(@{@"error":@"deadline"});
        return;
    }
    if (!inflight) inflight = [NSHashTable weakObjectsHashTable];
    AppsimWebBatch *batch = [AppsimWebBatch new];
    batch.geometry = geometry;
    batch.nativeNodes = nativeNodes;
    batch.count = views.count;
    batch.surface = surface;
    batch.reply = reply;
    batch.pending = MIN(views.count, 4);
    batch.parts = [NSMutableArray arrayWithCapacity:batch.pending];
    if (deadline - now <= 40 || !batch.pending) {
        [batch finish];
        return;
    }
    batch.until = MIN(now + 400, deadline - 40);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(batch.until-now)*NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{ [batch finish]; });
    __weak AppsimWebBatch *weakBatch = batch;
    for (NSUInteger index = 0; index < MIN(views.count, 4); index++) {
        WKWebView *view = views[index];
        [batch.parts addObject:NSNull.null];
        @try {
            NSURL *url = view.URL;
            CGRect visible = visible_region(view);
            if (!usable(visible) || !local_page(url) || [inflight containsObject:view] ||
                inflight.count >= 4 || web_now() >= batch.until) {
                batch.pending--;
                continue;
            }
            __weak WKWebView *weakView = view;
            __weak UIWindow *window = view.window;
            CGRect frame = [view convertRect:view.bounds toView:view.window];
            UIEdgeInsets inset = view.scrollView.adjustedContentInset;
            CGPoint offset = view.scrollView.contentOffset;
            CGFloat zoom = view.scrollView.zoomScale;
            [inflight addObject:view];
            [view evaluateJavaScript:snapshotScript inFrame:nil
                inContentWorld:[WKContentWorld worldWithName:@"org.appsim.localSnapshot"]
                completionHandler:^(id data, NSError *error) {
                    AppsimWebBatch *active = weakBatch;
                    WKWebView *current = weakView;
                    if (current) [inflight removeObject:current];
                    if (!active.reply) return;
                    @try {
                        if (current && !error && web_now() < active.until &&
                            current.window == window && [current.URL isEqual:url] &&
                            CGRectEqualToRect(visible_region(current),visible) &&
                            CGRectEqualToRect([current convertRect:current.bounds toView:window],frame) &&
                            UIEdgeInsetsEqualToEdgeInsets(current.scrollView.adjustedContentInset,inset) &&
                            CGPointEqualToPoint(current.scrollView.contentOffset,offset) &&
                            current.scrollView.zoomScale == zoom) {
                            NSArray *part = project(current,index,data,active.until);
                            if (part) active.parts[index] = part;
                        }
                    } @catch (NSException *exception) {
                        // Preserve native evidence when WebKit or layout changes.
                    }
                    if (--active.pending == 0) [active finish];
                }];
        } @catch (NSException *exception) {
            [inflight removeObject:view];
            batch.pending--;
        }
    }
    if (!batch.pending) [batch finish];
}
