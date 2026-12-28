#import "PiPSurface.h"

@interface PiPSurface ()
@property (atomic, weak, nullable) id<VLCPictureInPictureWindowControlling> controller;
@end

@implementation PiPSurface

- (BOOL)canPiP { return self.controller != nil; }
- (void)startPiP { [self.controller startPictureInPicture]; }
- (void)stopPiP { [self.controller stopPictureInPicture]; }
- (void)refreshPiP { [self.controller invalidatePlaybackState]; }

#pragma mark - VLCPictureInPictureDrawable

- (id<VLCPictureInPictureMediaControlling>)mediaController { return self; }

- (void (^)(id<VLCPictureInPictureWindowControlling>))pictureInPictureReady {
    __weak PiPSurface *weakSelf = self;
    return ^(id<VLCPictureInPictureWindowControlling> controller) {
        weakSelf.controller = controller;
    };
}

#pragma mark - VLCPictureInPictureMediaControlling

- (void)play { [self.player play]; }
- (void)pause { [self.player pause]; }
- (void)seekBy:(int64_t)offset completion:(dispatch_block_t)completion {
    [self.player jumpWithOffset:(int)offset completion:completion];
}
- (int64_t)mediaLength { return self.player.media.length.value.longLongValue; }
- (int64_t)mediaTime { return self.player.time.value.longLongValue; }
- (BOOL)isMediaSeekable { return [self.player isSeekable]; }
- (BOOL)isMediaPlaying { return [self.player isPlaying]; }

@end
