#import <UIKit/UIKit.h>
#import <VLCKit/VLCKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Surface vidéo de VLC, capable de passer en image dans l'image.
@interface PiPSurface : UIView <VLCDrawable, VLCPictureInPictureDrawable, VLCPictureInPictureMediaControlling>
@property (nonatomic, weak, nullable) VLCMediaPlayer *player;
@property (nonatomic, readonly) BOOL canPiP;
- (void)startPiP;
- (void)stopPiP;
- (void)refreshPiP;
@end

NS_ASSUME_NONNULL_END
