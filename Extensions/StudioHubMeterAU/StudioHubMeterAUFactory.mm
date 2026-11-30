#import <AppKit/AppKit.h>
#import <CoreAudioKit/CoreAudioKit.h>
#import "StudioHubAURender.h"
#import "StudioHubMeterAU-Swift.h"

// ExtensionFoundation can instantiate the principal class off the main queue.
@interface StudioHubMeterAUFactory : AUViewController <AUAudioUnitFactory>
@end

@implementation StudioHubMeterAUFactory {
    StudioHubMeterAudioUnit *_audioUnit;
}

- (AUAudioUnit *)createAudioUnitWithComponentDescription:(AudioComponentDescription)description
                                                  error:(NSError **)error {
    auto *unit = [[StudioHubMeterAudioUnit alloc] initWithComponentDescription:description options:0 error:error];
    if (unit) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_audioUnit = unit;
            if (self.isViewLoaded) {
                [self showMeter];
            }
        });
    }
    return unit;
}

- (void)loadView {
    const NSSize size = NSMakeSize(440, 310);
    self.view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
    self.preferredContentSize = size;
    [self showMeter];
}

- (void)showMeter {
    if (!_audioUnit) {
        return;
    }
    NSView *content = [StudioHubMeterInterface viewWithUnit:_audioUnit];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    self.view.subviews = @[content];
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [content.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [content.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
}

@end
