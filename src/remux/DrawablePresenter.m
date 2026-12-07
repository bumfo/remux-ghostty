// iOS display and readback have different lifetimes. Core Animation owns
// the displayed textures. The detached publication layer is for embedders
// reading pixels and row metadata on the main thread.
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurfaceRef.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

@protocol RMXWindowOwner <NSObject>
- (id)window;
@end

@interface RMXMetalFrame : NSObject
@property(nonatomic, readonly) id<MTLTexture> texture;
@property(nonatomic, readonly) IOSurfaceRef surface;
@property(nonatomic, readonly) NSData *rows;
@property(nonatomic, readonly) uint64_t serial;
@end

@implementation RMXMetalFrame
- (instancetype)initWithTexture:(id<MTLTexture>)texture surface:(IOSurfaceRef)surface
                           rows:(NSData *)rows serial:(uint64_t)serial {
    if ((self = [super init])) {
        _texture = texture;
        _surface = (IOSurfaceRef)CFRetain(surface);
        IOSurfaceIncrementUseCount(surface);
        _rows = rows;
        _serial = serial;
    }
    return self;
}
- (void)dealloc {
    IOSurfaceDecrementUseCount(_surface);
    CFRelease(_surface);
}
@end

@interface RMXMetalHostLayer : CALayer
@property(nonatomic, readonly) CALayer *remuxPublishedFrame;
- (BOOL)configure:(id<MTLDevice>)device;
- (void)submit:(RMXMetalFrame *)frame;
- (void)stop;
@end

@implementation RMXMetalHostLayer {
    CAMetalLayer *_screen;
    id<MTLCommandQueue> _queue;
    dispatch_queue_t _worker;
    RMXMetalFrame *_published;       // Main thread. Owns the readable pixels.
    RMXMetalFrame *_incoming;        // Protected by @synchronized(self).
    RMXMetalFrame *_pendingDisplay;
    uint64_t _newestSerial;
    uint64_t _lastEnqueued;
    BOOL _mainScheduled;
    BOOL _workerScheduled;
    BOOL _stopped;
}

- (BOOL)configure:(id<MTLDevice>)device {
    _queue = [device newCommandQueue];
    if (!_queue) return NO;
    _screen = [CAMetalLayer layer];
    _screen.device = device;
    _screen.framebufferOnly = NO; // Destination of a GPU blit.
    _screen.opaque = NO;
    _screen.contentsGravity = kCAGravityTopLeft;
    CGColorSpaceRef colors = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
    _screen.colorspace = colors;
    CGColorSpaceRelease(colors);
    _screen.actions = @{@"bounds": NSNull.null, @"position": NSNull.null,
                        @"contents": NSNull.null, @"contentsScale": NSNull.null};
    _remuxPublishedFrame = [CALayer layer];
    _remuxPublishedFrame.actions = _screen.actions;
    _worker = dispatch_queue_create("dev.remux.metal.presentation", DISPATCH_QUEUE_SERIAL);
    [self addSublayer:_screen];
    return YES;
}

- (void)layoutSublayers {
    [super layoutSublayers];
    if (!_screen) return;
    _screen.frame = self.bounds;
    _screen.contentsScale = self.contentsScale;
    [self enqueuePublishedFrame];
}

- (void)submit:(RMXMetalFrame *)frame {
    BOOL onMain = NSThread.isMainThread;
    @synchronized (self) {
        if (_stopped || frame.serial <= _newestSerial) return;
        _newestSerial = frame.serial;
        _incoming = frame;
        if (!onMain && _mainScheduled) return;
        if (!onMain) _mainScheduled = YES;
    }
    if (onMain) [self publishLatest];
    else dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized (self) { self->_mainScheduled = NO; }
        [self publishLatest];
    });
}

- (BOOL)matchesBounds:(RMXMetalFrame *)frame {
    return frame && frame.texture.width == (NSUInteger)(self.bounds.size.width * self.contentsScale)
                 && frame.texture.height == (NSUInteger)(self.bounds.size.height * self.contentsScale);
}

- (void)publishLatest {
    RMXMetalFrame *frame;
    @synchronized (self) {
        if (_stopped) return;
        frame = _incoming;
        _incoming = nil;
    }
    if (![self matchesBounds:frame]) return;
    _published = frame;
    _remuxPublishedFrame.bounds = self.bounds;
    _remuxPublishedFrame.contentsScale = self.contentsScale;
    if (![frame.rows isEqual:[_remuxPublishedFrame valueForKey:@"remuxFrameRows"]]) {
        [_remuxPublishedFrame setValue:frame.rows forKey:@"remuxFrameRows"];
    }
    _remuxPublishedFrame.contents = (__bridge id)frame.surface;
    [self enqueuePublishedFrame];
}

- (void)enqueuePublishedFrame {
    RMXMetalFrame *frame = _published;
    if (![self matchesBounds:frame]) return;
    // Detached panes still publish snapshots and satisfy preparation gates.
    id<RMXWindowOwner> view = (id)self.superlayer.delegate;
    if (!view || ([view respondsToSelector:@selector(window)] && !view.window)) {
        @synchronized (self) { _lastEnqueued = 0; _pendingDisplay = nil; }
        return;
    }
    _screen.frame = self.bounds;
    _screen.contentsScale = self.contentsScale;
    CGSize size = CGSizeMake(frame.texture.width, frame.texture.height);
    if (!CGSizeEqualToSize(_screen.drawableSize, size)) _screen.drawableSize = size;
    if (_screen.pixelFormat != frame.texture.pixelFormat) _screen.pixelFormat = frame.texture.pixelFormat;
    @synchronized (self) {
        if (_stopped || frame.serial == _lastEnqueued) return;
        _lastEnqueued = frame.serial;
        _pendingDisplay = frame;
        if (_workerScheduled) return;
        _workerScheduled = YES;
    }
    dispatch_async(_worker, ^{ [self displayLatest]; });
}

- (void)displayLatest {
    for (;;) {
        @autoreleasepool {
            @synchronized (self) {
                if (_stopped || !_pendingDisplay) { _workerScheduled = NO; return; }
            }
            // May wait for the display. Never hold the renderer lock or the
            // main thread here. Pick the latest picture *after* waiting.
            id<CAMetalDrawable> drawable = [_screen nextDrawable];
            __attribute__((objc_precise_lifetime)) RMXMetalFrame *frame;
            @synchronized (self) {
                if (_stopped) { _workerScheduled = NO; return; }
                frame = _pendingDisplay;
                _pendingDisplay = nil;
            }
            if (!frame) continue;  // Detached while nextDrawable was waiting.
            id<MTLTexture> src = frame.texture, dst = drawable.texture;
            if (!drawable || src.width != dst.width || src.height != dst.height || src.pixelFormat != dst.pixelFormat) {
                [self retryLatest];
                return;
            }
            id<MTLCommandBuffer> command = [_queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
            if (!blit) {
                [self retryLatest];
                return;
            }
            [blit copyFromTexture:src toTexture:dst];
            [blit endEncoding];
            [command presentDrawable:drawable];
            [command commit];
            // Bound GPU work and keep the source lease through the copy.
            [command waitUntilCompleted];
            if (command.status == MTLCommandBufferStatusError) {
                [self retryLatest];
                return;
            }
        }
    }
}

// Retry the current publication after a resize, temporary drawable starvation,
// or a GPU submission error. Newer publications can restart the worker sooner.
- (void)retryLatest {
    @synchronized (self) {
        _workerScheduled = NO;
        _pendingDisplay = nil;
        _lastEnqueued = 0;
        if (_stopped) return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 33 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{ [self enqueuePublishedFrame]; });
}

- (void)stop {
    @synchronized (self) {
        _stopped = YES;
        _incoming = nil;
        _pendingDisplay = nil;
    }
}
@end

void remux_link_metal_host(void) { (void)[RMXMetalHostLayer class]; }
bool remux_configure_metal_host(void *host, void *device) {
    return [(__bridge RMXMetalHostLayer *)host configure:(__bridge id<MTLDevice>)device];
}
void remux_stop_metal_host(void *host) { [(__bridge RMXMetalHostLayer *)host stop]; }

void *remux_acquire_metal_frame(void *texture, IOSurfaceRef surface, const void *rows, size_t count, uint64_t serial) {
    RMXMetalFrame *frame = [[RMXMetalFrame alloc] initWithTexture:(__bridge id<MTLTexture>)texture
        surface:surface rows:[NSData dataWithBytes:rows length:count] serial:serial];
    return (__bridge_retained void *)frame;
}
void remux_finish_metal_frame(void *host, void *opaqueFrame, bool healthy) {
    RMXMetalFrame *frame = (__bridge_transfer RMXMetalFrame *)opaqueFrame;
    if (healthy) [(__bridge RMXMetalHostLayer *)host submit:frame];
}
