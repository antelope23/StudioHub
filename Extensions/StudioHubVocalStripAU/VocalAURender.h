#import <AudioToolbox/AudioToolbox.h>
#import <StudioVocalDSP.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

typedef struct VocalAURender VocalAURender;

StudioVocalStrip *VocalAUStrip(VocalAURender *render);
bool VocalAUPrepare(VocalAURender *render, double rate, UInt32 channels, UInt32 maxFrames,
                    bool interleavedInput, bool interleavedOutput);
void VocalAURelease(VocalAURender *render);
void VocalAUConnectParameters(VocalAURender *render, AUParameterTree *tree);
float VocalAUCorrelation(VocalAURender *render);

#ifdef __cplusplus
}
#endif

@interface StudioHubVocalNativeUnit : AUAudioUnit
@property (nonatomic, readonly) VocalAURender *vocalRender;
@end

NS_ASSUME_NONNULL_END
