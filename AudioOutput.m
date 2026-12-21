#import "Player.h"
#import <CoreAudio/CoreAudio.h>

static const AudioObjectPropertyAddress defaultOutput = {
    kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
};

// Some devices expose individual channels instead of a main volume control.
static const AudioObjectPropertyAddress controls[] = {
    {kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementWildcard},
    {kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementWildcard}
};

@implementation AudioOutput {
    AudioDeviceID _device;
    AudioObjectPropertyListenerBlock _routeChanged, _controlChanged;
}

- (void)watchDevice:(AudioDeviceID)device {
    if (_device == device) return;
    for (size_t i = 0; i < sizeof controls / sizeof *controls; i++) {
        if (_device != kAudioObjectUnknown)
            AudioObjectRemovePropertyListenerBlock(_device, &controls[i], dispatch_get_main_queue(), _controlChanged);
        // Fixed-volume devices may lack either control. The periodic snapshot
        // still works even if Core Audio can't register a listener.
        if (device != kAudioObjectUnknown)
            AudioObjectAddPropertyListenerBlock(device, &controls[i], dispatch_get_main_queue(), _controlChanged);
    }
    _device = device;
}

- (void)followDefaultOutput {
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof device;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &defaultOutput, 0, NULL, &size, &device) == noErr)
        [self watchDevice:device];
}

- (instancetype)initWithChangeHandler:(dispatch_block_t)changed {
    if ((self = [super init])) {
        __weak AudioOutput *weakSelf = self;
        _routeChanged = ^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
            (void)count; (void)addresses;
            [weakSelf followDefaultOutput];
            changed();
        };
        _controlChanged = ^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
            (void)count; (void)addresses;
            changed();
        };
        AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &defaultOutput,
                                            dispatch_get_main_queue(), _routeChanged);
        [self followDefaultOutput];
    }
    return self;
}

- (void)dealloc {
    AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &defaultOutput,
                                           dispatch_get_main_queue(), _routeChanged);
    [self watchDevice:kAudioObjectUnknown];
}
@end
