#import <AudioToolbox/AudioToolbox.h>
#import <CStudioDSP.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

typedef struct StudioHubAURender StudioHubAURender;

StudioHubAURender * _Nullable StudioHubAUCreateRender(void);
void StudioHubAUDestroyRender(StudioHubAURender *render);
StudioDSPEffect *StudioHubAUEffect(StudioHubAURender *render);
bool StudioHubAUPrepare(StudioHubAURender *render, uint32_t rate, uint32_t channels,
                        uint32_t maxFrames, bool inputInterleaved, bool outputInterleaved);
void StudioHubAURelease(StudioHubAURender *render);
AUInternalRenderBlock StudioHubAUMakeRenderBlock(StudioHubAURender *render);
void StudioHubAUConnectParameters(StudioHubAURender *render, AUParameterTree *tree);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
