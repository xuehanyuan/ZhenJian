#import "../Engine/RedScreenCore.h"
#import <VLCKit/VLCMediaPlayer.h>
#import <VLCKit/vlc/vlc.h>

@interface VLCMediaPlayer (FrameNativeHandle)
@property (nonatomic, readonly) libvlc_media_player_t *libVLCMediaPlayer;
@end
