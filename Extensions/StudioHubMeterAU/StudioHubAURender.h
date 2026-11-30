#import <AudioToolbox/AudioToolbox.h>
#import <CStudioDSP.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

typedef struct StudioHubAURender StudioHubAURender;

StudioDSPEffect *StudioHubAUEffect(StudioHubAURender *render);
bool StudioHubAUPrepare(StudioHubAURender *render, uint32_t rate, uint32_t channels,
                        uint32_t maxFrames, bool inputInterleaved, bool outputInterleaved);
void StudioHubAURelease(StudioHubAURender *render);
void StudioHubAUConnectParameters(StudioHubAURender *render, AUParameterTree *tree);

#ifdef __cplusplus
}
#endif

// Returning a native block through a Swift override creates a reabstraction
// thunk that retains and allocates on every render. Keep the getter native.
@interface StudioHubNativeAudioUnit : AUAudioUnit
@property (nonatomic, readonly) StudioHubAURender *studioRender;
@end

NS_ASSUME_NONNULL_END
