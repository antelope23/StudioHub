#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(uint8_t, RemakeVoice) {
    RemakeVoicePiano,
    RemakeVoiceSubBass,
    RemakeVoiceKick,
    RemakeVoiceSnare,
    RemakeVoiceHiHat,
    RemakeVoicePercussion,
};

typedef struct {
    double startSeconds;
    double durationSeconds;
    uint8_t pitch;
    uint8_t velocity;
    RemakeVoice voice;
} RemakeSynthNote;

@interface RemakeMIDIRenderer : NSObject

/// Notes must be sorted by start time. The renderer copies the schedule.
- (nullable instancetype)initWithNotes:(const RemakeSynthNote *)notes
                                 count:(NSUInteger)count
                                format:(AVAudioFormat *)format;
- (instancetype)init NS_UNAVAILABLE;

/// A renderer owns one timeline and supplies one mono Float32 source node.
@property (nonatomic, readonly) AVAudioSourceNode *sourceNode;
@property (nonatomic, readonly, getter=isFinished) BOOL finished;

@end

NS_ASSUME_NONNULL_END
