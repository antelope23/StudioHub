#import <AppKit/AppKit.h>
#import <CoreAudioKit/CoreAudioKit.h>
#import "VocalAURender.h"
#import "StudioHubVocalStripAU-Swift.h"

@interface StudioHubVocalAUFactory : AUViewController <AUAudioUnitFactory>
@end

@implementation StudioHubVocalAUFactory {
    StudioHubVocalAudioUnit *_unit;
}

- (AUAudioUnit *)createAudioUnitWithComponentDescription:(AudioComponentDescription)description
                                                  error:(NSError **)error {
    auto *unit = [[StudioHubVocalAudioUnit alloc] initWithComponentDescription:description options:0 error:error];
    if (unit) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_unit = unit;
            if (self.isViewLoaded) [self showVocalStrip];
        });
    }
    return unit;
}

- (void)loadView {
    const NSSize size = NSMakeSize(560, 456);
    self.view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
    self.preferredContentSize = size;
    [self showVocalStrip];
}

- (void)showVocalStrip {
    if (!_unit) return;
    NSView *content = [StudioHubVocalInterface viewWith:_unit];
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
