// Stereo HFP and the silent input hold, adapted from Hex (MIT).
// The Bluetooth properties are private. Treat missing properties as unsupported.
#import <CoreAudio/CoreAudio.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <stddef.h>
#include <unistd.h>

static const UInt32 global = kAudioObjectPropertyScopeGlobal;
static const UInt32 input = kAudioObjectPropertyScopeInput;
static const UInt32 output = kAudioObjectPropertyScopeOutput;

static bool readProperty(UInt32 device, UInt32 key, UInt32 scope, UInt32 channel,
                         void *value, UInt32 bytes) {
    AudioObjectPropertyAddress address = {key, scope, channel};
    UInt32 size = bytes;
    return AudioObjectGetPropertyData(device, &address, 0, NULL, &size, value) == noErr &&
           size == bytes;
}

static UInt32 number(UInt32 device, UInt32 key) {
    UInt32 value = 0;
    return readProperty(device, key, global, 0, &value, sizeof(value)) ? value : 0;
}

static NSData *ids(UInt32 device, UInt32 key, UInt32 scope) {
    AudioObjectPropertyAddress address = {key, scope, 0};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device, &address, 0, NULL, &size) != noErr ||
        size % sizeof(UInt32)) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:size];
    if (size && !readProperty(device, key, scope, 0, data.mutableBytes, size)) return nil;
    return data;
}

static NSString *uid(UInt32 device) {
    CFStringRef value = NULL;
    if (!readProperty(device, kAudioDevicePropertyDeviceUID, global, 0,
                      &value, sizeof(value))) return nil;
    return CFBridgingRelease(value);
}

bool tm_mac_active(void) {
    @autoreleasepool {
        NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
        return session && ![session[@"CGSSessionScreenIsLocked"] boolValue] &&
               [session[(__bridge NSString *)kCGSessionOnConsoleKey] boolValue];
    }
}

// Resolve the matching output only. Never change the system default output.
UInt32 tm_stereo_output(UInt32 mic) {
    @autoreleasepool {
        UInt32 speaker = 0;
        NSString *name = uid(mic);
        if ([name hasSuffix:@":input"]) {
            NSString *paired = [[name substringToIndex:name.length - 6] stringByAppendingString:@":output"];
            AudioObjectPropertyAddress lookup = {kAudioHardwarePropertyTranslateUIDToDevice, global, 0};
            UInt32 size = sizeof(speaker);
            CFStringRef key = (__bridge CFStringRef)paired;
            if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &lookup, sizeof(key),
                                           &key, &size, &speaker) != noErr) speaker = 0;
        }
        if (!speaker && ids(mic, kAudioDevicePropertyStreams, output).length) speaker = mic;
        if (!speaker) {
            NSData *related = ids(mic, kAudioDevicePropertyRelatedDevices, global);
            const UInt32 *devices = related.bytes;
            for (NSUInteger i = 0; i < related.length / sizeof(UInt32); i++) {
                if (!ids(devices[i], kAudioDevicePropertyStreams, output).length) continue;
                if (speaker) return 0; // Ambiguous pair.
                speaker = devices[i];
            }
        }
        if (!speaker || number(speaker, 'shsp') != 1 || number(speaker, 'shen') != 1) return 0;
        AudioObjectPropertyAddress format = {'btfo', global, 0};
        Boolean writable = false;
        if (AudioObjectIsPropertySettable(speaker, &format, &writable) != noErr || !writable)
            return 0;
        return speaker;
    }
}

bool tm_headset_running(UInt32 device) {
    return number(device, kAudioDevicePropertyDeviceIsRunningSomewhere) != 0;
}

// A unified headset reports playback and capture as activity on the same
// device. Check each direction separately so standby doesn't count as music.
static bool clients(UInt32 device, UInt32 scope, bool unknown) {
    if (@available(macOS 14.2, *)) {
        @autoreleasepool {
            NSData *list = ids(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList, global);
            if (!list) return unknown;
            UInt32 key = scope == input ? kAudioProcessPropertyIsRunningInput
                                        : kAudioProcessPropertyIsRunningOutput;
            const UInt32 *processes = list.bytes;
            for (NSUInteger i = 0; i < list.length / sizeof(UInt32); i++) {
                UInt32 running;
                if (!readProperty(processes[i], key, global, 0, &running, sizeof(running))) return unknown;
                if (!running) continue;
                // A silent standby IOProc must not count as someone playing music.
                if (scope == output && number(processes[i], kAudioProcessPropertyPID) == (UInt32)getpid())
                    continue;
                NSData *devices = ids(processes[i], kAudioProcessPropertyDevices, scope);
                if (!devices) return unknown;
                const UInt32 *values = devices.bytes;
                for (NSUInteger j = 0; j < devices.length / sizeof(UInt32); j++)
                    if (values[j] == device) return true;
            }
            return false;
        }
    }
    return unknown;
}

bool tm_mic_busy(UInt32 mic, UInt32 speaker) {
    if (mic == speaker) return clients(mic, input, true);
    UInt32 running;
    return !readProperty(mic, kAudioDevicePropertyDeviceIsRunningSomewhere, global, 0,
                         &running, sizeof(running)) || running != 0;
}

bool tm_music_playing(UInt32 mic, UInt32 speaker) {
    if (!tm_headset_running(speaker)) return false;
    return clients(speaker, output, mic != speaker);
}

UInt32 tm_profile(UInt32 speaker) {
    return number(speaker, 'avcp');
}

bool tm_set_stereo(UInt32 speaker, bool enable) {
    @autoreleasepool {
        NSDictionary *format = @{@"kBluetoothAudioDevicePropertyFormat": @(enable ? 1 : 0)};
        CFDictionaryRef value = (__bridge CFDictionaryRef)format;
        AudioObjectPropertyAddress address = {'btfo', global, 0};
        return AudioObjectSetPropertyData(speaker, &address, 0, NULL, sizeof(value), &value) == noErr;
    }
}

bool tm_stereo_channel(UInt32 speaker, UInt32 channel, float *volume, bool write) {
    AudioObjectPropertyAddress address = {kAudioDevicePropertyVolumeScalar, output, channel};
    if (write)
        return AudioObjectSetPropertyData(speaker, &address, 0, NULL, sizeof(float), volume) == noErr;
    return readProperty(speaker, address.mSelector, output, channel, volume, sizeof(float));
}

static OSStatus standby(AudioObjectID device, const AudioTimeStamp *now,
                        const AudioBufferList *in, const AudioTimeStamp *inputTime,
                        AudioBufferList *out, const AudioTimeStamp *outputTime, void *context) {
    // Core Audio requires the full callback signature even with all streams off.
    (void)device;
    (void)now;
    (void)in;
    (void)inputTime;
    (void)out;
    (void)outputTime;
    (void)context;
    return noErr;
}

// Disable every stream before starting. This holds the Bluetooth link open
// without receiving microphone samples or rendering audio.
static bool disableStreams(UInt32 device, AudioDeviceIOProcID proc, UInt32 scope) {
    NSData *streams = ids(device, kAudioDevicePropertyStreams, scope);
    if (!streams) return false;
    if (!streams.length) return scope == output;
    UInt32 size = offsetof(AudioHardwareIOProcStreamUsage, mStreamIsOn) + streams.length;
    NSMutableData *storage = [NSMutableData dataWithLength:size];
    AudioHardwareIOProcStreamUsage *usage = storage.mutableBytes;
    usage->mIOProc = proc;
    usage->mNumberStreams = streams.length / sizeof(AudioStreamID);
    AudioObjectPropertyAddress address = {kAudioDevicePropertyIOProcStreamUsage, scope, 0};
    return AudioObjectSetPropertyData(device, &address, 0, NULL, size, usage) == noErr;
}

AudioDeviceIOProcID tm_hold_input(UInt32 mic) {
    @autoreleasepool {
        AudioDeviceIOProcID proc = NULL;
        if (AudioDeviceCreateIOProcID(mic, standby, NULL, &proc) != noErr || !proc) return NULL;
        if (disableStreams(mic, proc, input) && disableStreams(mic, proc, output) &&
            AudioDeviceStart(mic, proc) == noErr) return proc;
        AudioDeviceDestroyIOProcID(mic, proc);
        return NULL;
    }
}

void tm_release_input(UInt32 mic, AudioDeviceIOProcID proc) {
    AudioDeviceStop(mic, proc);
    AudioDeviceDestroyIOProcID(mic, proc);
}
