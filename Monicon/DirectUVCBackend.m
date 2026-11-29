#import "DirectUVCBackend.h"
#include <libuvc/libuvc.h>
#include <stdatomic.h>
#include <string.h>
#include <math.h>

@interface MNDirectUVCBackend () {
@public
    uvc_context_t *_context;
    uvc_device_t *_device;
    uvc_device_handle_t *_handle;
    dispatch_queue_t _queue, _deliveryQueue;
    atomic_bool _running, _framePending;
    atomic_ulong _generation;
    uvc_frame_t *_rgb;
    NSMutableSet<NSString *> *_unusableModes;
    NSString *_lastModeID;
}
@end
static void MNUVCFrameCallback(uvc_frame_t *frame, void *userPointer);

@implementation MNDirectUVCBackend
- (instancetype)init {
    if ((self = [super init])) {
        _unusableModes = [NSMutableSet set];
        _queue = dispatch_queue_create("com.monicon.uvc.control", DISPATCH_QUEUE_SERIAL);
        _deliveryQueue = dispatch_queue_create("com.monicon.uvc.frames", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}
- (void)closeDevice {
    atomic_store(&_running, false);
    if (_handle) { uvc_stop_streaming(_handle); uvc_close(_handle); _handle = NULL; }
    if (_device) { uvc_unref_device(_device); _device = NULL; }
    if (_context) { uvc_exit(_context); _context = NULL; }
    if (_rgb) { uvc_free_frame(_rgb); _rgb = NULL; }
}
- (uvc_error_t)openDevice {
    uvc_error_t result = uvc_init(&_context, NULL);
    if (result < 0) return result;
    result = uvc_find_device(_context, &_device, 0, 0, NULL);
    if (result < 0) return result;
    return uvc_open(_device, &_handle);
}
- (NSArray<NSDictionary *> *)advertisedModes {
    NSMutableArray *modes = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (const uvc_format_desc_t *format = uvc_get_format_descs(_handle); format; format = format->next) {
        enum uvc_frame_format encoding;
        NSString *name;
        if (format->bDescriptorSubtype == UVC_VS_FORMAT_MJPEG) {
            encoding = UVC_FRAME_FORMAT_MJPEG; name = @"MJPEG";
        } else if (!memcmp(format->fourccFormat, "YUY2", 4) || !memcmp(format->fourccFormat, "YUYV", 4)) {
            encoding = UVC_FRAME_FORMAT_YUYV; name = @"YUYV";
        } else if (!memcmp(format->fourccFormat, "UYVY", 4)) {
            encoding = UVC_FRAME_FORMAT_UYVY; name = @"UYVY";
        } else if (!memcmp(format->fourccFormat, "RGB3", 4)) {
            encoding = UVC_FRAME_FORMAT_RGB; name = @"RGB";
        } else continue;
        for (const uvc_frame_desc_t *frame = format->frame_descs; frame; frame = frame->next) {
            if (!frame->wWidth || !frame->wHeight || frame->wWidth > 4096 || frame->wHeight > 2160) continue;
            NSMutableOrderedSet<NSNumber *> *intervals = [NSMutableOrderedSet orderedSet];
            if (frame->intervals && frame->bFrameIntervalType) {
                for (NSUInteger i = 0; i < frame->bFrameIntervalType && frame->intervals[i]; i++)
                    [intervals addObject:@(frame->intervals[i])];
            } else if (frame->dwMinFrameInterval && frame->dwMaxFrameInterval) {
                // Continuous ranges: expose sensible rates aligned to the advertised step.
                for (NSNumber *rate in @[@60, @50, @30, @25, @24, @15]) {
                    uint32_t interval = 10000000 / rate.unsignedIntValue;
                    if (interval < frame->dwMinFrameInterval || interval > frame->dwMaxFrameInterval) continue;
                    if (frame->dwFrameIntervalStep)
                        interval = frame->dwMinFrameInterval + ((interval - frame->dwMinFrameInterval) /
                            frame->dwFrameIntervalStep) * frame->dwFrameIntervalStep;
                    [intervals addObject:@(interval)];
                }
            }
            if (frame->dwDefaultFrameInterval) [intervals addObject:@(frame->dwDefaultFrameInterval)];
            for (NSNumber *interval in intervals) {
                if (!interval.unsignedIntValue) continue;
                double fps = 10000000.0 / interval.unsignedIntValue;
                NSString *key = [NSString stringWithFormat:@"%@:%u:%u:%u", name, frame->wWidth,
                                 frame->wHeight, interval.unsignedIntValue];
                if ([seen containsObject:key]) continue;
                [seen addObject:key];
                [modes addObject:@{@"id": key, @"width": @(frame->wWidth), @"height": @(frame->wHeight),
                    @"fps": @(fps), @"interval": interval, @"formatIndex": @(format->bFormatIndex),
                    @"frameIndex": @(frame->bFrameIndex), @"format": @(encoding), @"encoding": name}];
            }
        }
    }
    return modes;
}
- (void)publishModes:(NSArray *)modes generation:(NSUInteger)generation {
    NSString *name = @"USB UVC";
    uvc_device_descriptor_t *desc = NULL;
    if (_device && uvc_get_device_descriptor(_device, &desc) == UVC_SUCCESS) {
        if (desc->product) name = [NSString stringWithUTF8String:desc->product] ?: name;
        uvc_free_device_descriptor(desc);
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:modes options:0 error:NULL];
    NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"[]";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (generation == atomic_load(&self->_generation))
            [self.delegate uvcBackendDidDiscoverModesJSON:json deviceName:name];
    });
}
- (void)reportError:(uvc_error_t)error stage:(NSString *)stage generation:(NSUInteger)generation {
    NSString *reason = error == UVC_ERROR_NO_DEVICE || error == UVC_ERROR_NOT_FOUND ? @"未检测到采集卡或设备已断开" :
        error == UVC_ERROR_ACCESS ? @"USB 访问被拒绝" : error == UVC_ERROR_BUSY ? @"USB 设备正被占用" : @"USB 操作失败";
    NSString *message = [NSString stringWithFormat:@"%@ · %@: %s (%d)", reason, stage, uvc_strerror(error), error];
    [self closeDevice];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (generation == atomic_load(&self->_generation)) [self.delegate uvcBackendDidFail:message];
    });
}
- (void)refreshModes {
    const NSUInteger generation = atomic_load(&_generation);
    dispatch_async(_queue, ^{
        if (generation != atomic_load(&self->_generation)) return;
        if (self->_handle) { [self publishModes:[self advertisedModes] generation:generation]; return; }
        uvc_error_t result = [self openDevice];
        if (result < 0) { [self reportError:result stage:@"枚举设备" generation:generation]; return; }
        [self publishModes:[self advertisedModes] generation:generation];
        [self closeDevice];
    });
}
- (void)startWithModeID:(NSString *)modeID policy:(NSString *)policy encoding:(NSString *)encoding retryIndex:(NSUInteger)retryIndex {
    const NSUInteger generation = atomic_fetch_add(&_generation, 1) + 1;
    dispatch_async(_queue, ^{
        [self closeDevice];
        if (generation != atomic_load(&self->_generation)) return;
        uvc_error_t result = [self openDevice];
        if (result < 0) { [self reportError:result stage:@"打开设备" generation:generation]; return; }
        if (retryIndex == 0) { [self->_unusableModes removeAllObjects]; self->_lastModeID = nil; }
        else if (!modeID.length && self->_lastModeID) { [self->_unusableModes addObject:self->_lastModeID]; }
        NSArray *advertised = [self advertisedModes];
        [self publishModes:advertised generation:generation];
        NSMutableArray *modes = [NSMutableArray array];
        for (NSDictionary *mode in advertised) {
            if ([self->_unusableModes containsObject:mode[@"id"]]) continue;
            if (modeID.length && ![mode[@"id"] isEqual:modeID]) continue;
            if (![encoding isEqual:@"Auto"] && ![mode[@"encoding"] isEqual:encoding]) continue;
            [modes addObject:mode];
        }
        [modes sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            double (^score)(NSDictionary *) = ^double(NSDictionary *m) {
                double area = [m[@"width"] doubleValue] * [m[@"height"] doubleValue];
                double fps = [m[@"fps"] doubleValue];
                BOOL jpeg = [m[@"encoding"] isEqual:@"MJPEG"];
                if ([policy isEqual:@"compatibility"]) {
                    // Prefer <=720p30 MJPEG; still retain other advertised modes as fallbacks.
                    return (jpeg ? 1e12 : 0) + (area <= 1280*720 && fps <= 30.1 ? 1e11 : 0)
                        + MIN(area, 1280*720)*MIN(fps, 30) - MAX(0, area-1280*720)*100;
                }
                if ([policy isEqual:@"quality"]) return area * 1000 + fps * 100 + (jpeg ? 1 : 0);
                // Smooth: prioritize up to 60fps within a sensible 1080p ceiling.
                return (area <= 1920*1080 ? 1e12 : 0) + MIN(fps, 60)*1e8
                    + MIN(area, 1920*1080)*10 + (jpeg ? 1 : 0);
            };
            double sa = score(a), sb = score(b);
            return sa > sb ? NSOrderedAscending : sa < sb ? NSOrderedDescending : NSOrderedSame;
        }];
        result = UVC_ERROR_INVALID_MODE;
        for (NSDictionary *mode in modes) {
            if (generation != atomic_load(&self->_generation)) { [self closeDevice]; return; }
            uvc_stream_ctrl_t ctrl;
            result = uvc_get_stream_ctrl_format_size(self->_handle, &ctrl,
                (enum uvc_frame_format)[mode[@"format"] intValue], [mode[@"width"] intValue],
                [mode[@"height"] intValue], 0); // 0 permits fractional rates such as 59.94.
            if (result < 0) continue;
            ctrl.bFormatIndex = [mode[@"formatIndex"] unsignedCharValue];
            ctrl.bFrameIndex = [mode[@"frameIndex"] unsignedCharValue];
            ctrl.dwFrameInterval = [mode[@"interval"] unsignedIntValue];
            result = uvc_probe_stream_ctrl(self->_handle, &ctrl);
            if (result < 0 || ctrl.bFormatIndex != [mode[@"formatIndex"] unsignedCharValue] ||
                ctrl.bFrameIndex != [mode[@"frameIndex"] unsignedCharValue]) continue;
            atomic_store(&self->_running, true);
            result = uvc_start_streaming(self->_handle, &ctrl, MNUVCFrameCallback, (__bridge void *)self, 0);
            if (result < 0) { atomic_store(&self->_running, false); continue; }
            self->_lastModeID = mode[@"id"];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation == atomic_load(&self->_generation)) {
                    [self.delegate uvcBackendDidSelectModeID:mode[@"id"]];
                    [self.delegate uvcBackendDidStartWithWidth:[mode[@"width"] unsignedIntegerValue]
                        height:[mode[@"height"] unsignedIntegerValue] fps:(NSUInteger)llround(10000000.0 / MAX(1, ctrl.dwFrameInterval))];
                }
            });
            return;
        }
        [self reportError:result stage:@"启动所选采集模式" generation:generation];
    });
}
- (void)stop {
    atomic_fetch_add(&_generation, 1);
    atomic_store(&_running, false);
    dispatch_async(_queue, ^{ [self closeDevice]; });
}
static void MNUVCFrameCallback(uvc_frame_t *frame, void *userPointer) {
    MNDirectUVCBackend *backend = (__bridge MNDirectUVCBackend *)userPointer;
    if (!atomic_load(&backend->_running) || !frame || !frame->width || !frame->height ||
        frame->width > 4096 || frame->height > 2160) return;
    if (atomic_exchange(&backend->_framePending, true)) return;
    const NSUInteger generation = atomic_load(&backend->_generation);
    @autoreleasepool {
        if (!backend->_rgb) backend->_rgb = uvc_allocate_frame(frame->width * frame->height * 3);
        if (!backend->_rgb || uvc_any2rgb(frame, backend->_rgb) != UVC_SUCCESS) {
            atomic_store(&backend->_framePending, false); return;
        }
        // libuvc reuses its frame. Copy only once across the asynchronous ownership boundary.
        NSData *data = [NSData dataWithBytes:backend->_rgb->data length:backend->_rgb->data_bytes];
        const NSUInteger width = frame->width, height = frame->height;
        dispatch_async(backend->_deliveryQueue, ^{
            @autoreleasepool {
                if (generation == atomic_load(&backend->_generation) && atomic_load(&backend->_running))
                    [backend.delegate uvcBackendDidReceiveRGB:data width:width height:height];
                atomic_store(&backend->_framePending, false);
            }
        });
    }
}
@end
