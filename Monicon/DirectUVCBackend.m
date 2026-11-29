#import "DirectUVCBackend.h"
#include <libuvc/libuvc.h>
#include <stdatomic.h>
#include <string.h>

@interface MNDirectUVCBackend () {
@public // File-local C callback accesses these implementation-only fields.
    uvc_context_t *_context;
    uvc_device_t *_device;
    uvc_device_handle_t *_handle;
    uvc_stream_ctrl_t _streamControl;
    dispatch_queue_t _queue;
    atomic_bool _running;
    atomic_bool _framePending;
    atomic_ulong _generation;
}
@end

static void MNUVCFrameCallback(uvc_frame_t *frame, void *userPointer);

@implementation MNDirectUVCBackend

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.monicon.direct-uvc", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)startWithWidth:(NSUInteger)width height:(NSUInteger)height fps:(NSUInteger)fps {
    dispatch_async(_queue, ^{
        if (self->_context) return;
        self->_generation++;
        uvc_error_t result = uvc_init(&self->_context, NULL);
        if (result < 0) {
            [self fail:[NSString stringWithFormat:@"uvc_init failed: %s (%d)", uvc_strerror(result), result]];
            return;
        }

        result = uvc_find_device(self->_context, &self->_device, 0, 0, NULL);
        if (result < 0) {
            [self fail:[NSString stringWithFormat:@"uvc_find_device failed: %s (%d)", uvc_strerror(result), result]];
            return;
        }

        result = uvc_open(self->_device, &self->_handle);
        if (result < 0) {
            [self fail:[NSString stringWithFormat:@"uvc_open failed: %s (%d)", uvc_strerror(result), result]];
            return;
        }

        // Prefer MJPEG for USB bandwidth; enumerate only advertised dimensions.
        NSMutableArray<NSDictionary *> *modes = [NSMutableArray array];
        enum uvc_frame_format formats[] = { UVC_FRAME_FORMAT_MJPEG, UVC_FRAME_FORMAT_YUYV,
                                            UVC_FRAME_FORMAT_UYVY, UVC_FRAME_FORMAT_RGB };
        for (NSUInteger i = 0; i < sizeof(formats) / sizeof(formats[0]); i++) {
            for (const uvc_format_desc_t *format = uvc_get_format_descs(self->_handle);
                 format; format = format->next) {
                for (const uvc_frame_desc_t *frame = format->frame_descs; frame; frame = frame->next) {
                    if (!frame->wWidth || !frame->wHeight) continue;
                    if (width && height && (frame->wWidth != width || frame->wHeight != height)) continue;
                    NSMutableOrderedSet<NSNumber *> *rates = [NSMutableOrderedSet orderedSet];
                    if (fps) [rates addObject:@(fps)];
                    if (frame->intervals) {
                        for (uint32_t *interval = frame->intervals; *interval; interval++) {
                            [rates addObject:@(MAX(1, 10000000 / *interval))];
                        }
                    }
                    if (frame->dwDefaultFrameInterval)
                        [rates addObject:@(MAX(1, 10000000 / frame->dwDefaultFrameInterval))];
                    [rates addObjectsFromArray:@[@60, @30, @25, @24, @15]];
                    for (NSNumber *rate in rates) {
                        [modes addObject:@{@"format": @(formats[i]), @"width": @(frame->wWidth),
                                           @"height": @(frame->wHeight), @"fps": rate}];
                    }
                }
            }
        }
        [modes sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            // An explicit rate wins; otherwise favor resolution, then MJPEG and frame rate.
            if (fps && [a[@"fps"] unsignedIntegerValue] != [b[@"fps"] unsignedIntegerValue]) {
                if ([a[@"fps"] unsignedIntegerValue] == fps) return NSOrderedAscending;
                if ([b[@"fps"] unsignedIntegerValue] == fps) return NSOrderedDescending;
            }
            NSInteger areaA = [a[@"width"] integerValue] * [a[@"height"] integerValue];
            NSInteger areaB = [b[@"width"] integerValue] * [b[@"height"] integerValue];
            if (areaA != areaB) return areaA > areaB ? NSOrderedAscending : NSOrderedDescending;
            BOOL jpegA = [a[@"format"] intValue] == UVC_FRAME_FORMAT_MJPEG;
            BOOL jpegB = [b[@"format"] intValue] == UVC_FRAME_FORMAT_MJPEG;
            if (jpegA != jpegB) return jpegA ? NSOrderedAscending : NSOrderedDescending;
            return [b[@"fps"] compare:a[@"fps"]];
        }];
        int requestedWidth = 0, requestedHeight = 0, requestedFPS = 0;
        result = UVC_ERROR_INVALID_MODE;
        NSMutableSet<NSString *> *attempted = [NSMutableSet set];
        for (NSDictionary *mode in modes) {
            NSString *key = mode.description;
            if ([attempted containsObject:key]) continue;
            [attempted addObject:key];
            result = uvc_get_stream_ctrl_format_size(self->_handle, &self->_streamControl,
                (enum uvc_frame_format)[mode[@"format"] intValue],
                [mode[@"width"] intValue], [mode[@"height"] intValue], [mode[@"fps"] intValue]);
            if (result < 0) continue;
            atomic_store(&self->_running, true);
            result = uvc_start_streaming(self->_handle, &self->_streamControl,
                                        MNUVCFrameCallback, (__bridge void *)self, 0);
            if (result == UVC_SUCCESS) {
                requestedWidth = [mode[@"width"] intValue];
                requestedHeight = [mode[@"height"] intValue];
                requestedFPS = self->_streamControl.dwFrameInterval
                    ? (int)(10000000 / self->_streamControl.dwFrameInterval) : [mode[@"fps"] intValue];
                break;
            }
            atomic_store(&self->_running, false);
        }
        if (result < 0) {
            [self fail:[NSString stringWithFormat:@"No advertised MJPEG/YUYV/UYVY/RGB mode could start: %s (%d)",
                        uvc_strerror(result), result]];
            return;
        }
        const NSUInteger generation = self->_generation;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!atomic_load(&self->_running) || generation != self->_generation) return;
            [self.delegate uvcBackendDidStartWithWidth:(NSUInteger)requestedWidth height:(NSUInteger)requestedHeight fps:(NSUInteger)requestedFPS];
        });
    });
}

- (void)stop {
    atomic_store(&_running, false);
    dispatch_async(_queue, ^{
        self->_generation++;
        if (self->_handle) {
            uvc_stop_streaming(self->_handle);
        }
        atomic_store(&self->_running, false);
        if (self->_handle) {
            uvc_close(self->_handle);
            self->_handle = NULL;
        }
        if (self->_device) {
            uvc_unref_device(self->_device);
            self->_device = NULL;
        }
        if (self->_context) {
            uvc_exit(self->_context);
            self->_context = NULL;
        }
    });
}

- (void)fail:(NSString *)message {
    [self stop];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.delegate uvcBackendDidFail:message];
    });
}

static void MNUVCFrameCallback(uvc_frame_t *frame, void *userPointer) {
    MNDirectUVCBackend *backend = (__bridge MNDirectUVCBackend *)userPointer;
    if (!atomic_load(&backend->_running) || !frame || !frame->width || !frame->height ||
        frame->width > 8192 || frame->height > 8192) return;
    // Keep at most one display frame queued. Never let USB callbacks flood the main queue.
    if (atomic_exchange(&backend->_framePending, true)) return;
    const NSUInteger generation = backend->_generation;

    uvc_frame_t *rgb = uvc_allocate_frame(frame->width * frame->height * 3);
    if (!rgb) { atomic_store(&backend->_framePending, false); return; }

    uvc_error_t result = uvc_any2rgb(frame, rgb);
    if (result == UVC_SUCCESS) {
        const NSUInteger outputWidth = frame->width;
        const NSUInteger outputHeight = frame->height;
        const NSUInteger outputBytes = rgb->data_bytes;
        NSData *data = [NSData dataWithBytes:rgb->data length:outputBytes];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (atomic_load(&backend->_running) && generation == backend->_generation)
                [backend.delegate uvcBackendDidReceiveRGB:data width:outputWidth height:outputHeight];
            atomic_store(&backend->_framePending, false);
        });
    } else {
        atomic_store(&backend->_framePending, false);
    }
    uvc_free_frame(rgb);
}

@end
