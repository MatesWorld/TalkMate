#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <Foundation/Foundation.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>

static bool property(AudioObjectID object, AudioObjectPropertySelector selector,
                     AudioObjectPropertyScope scope, void *data, UInt32 size, bool write) {
    AudioObjectPropertyAddress address = {selector, scope, kAudioObjectPropertyElementMain};
    if (write)
        return AudioObjectSetPropertyData(object, &address, 0, NULL, size, data) == noErr;
    return AudioObjectGetPropertyData(object, &address, 0, NULL, &size, data) == noErr;
}

AudioDeviceID tm_output(void) {
    AudioDeviceID output = kAudioObjectUnknown;
    property(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice,
             kAudioObjectPropertyScopeGlobal, &output, sizeof(output), false);
    return output;
}

bool tm_mute(AudioDeviceID device, UInt32 *value, bool write) {
    return property(device, kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput,
                    value, sizeof(*value), write);
}

bool tm_volume(AudioDeviceID device, float *value, bool write) {
    // Virtual main volume also covers devices with individual channel controls.
    return property(device, 'vmvc', kAudioDevicePropertyScopeOutput, value, sizeof(*value), write);
}

double tm_rate(AudioDeviceID device) {
    double rate = 0;
    property(device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
             &rate, sizeof(rate), false);
    return rate;
}

typedef struct {
    AudioObjectID tap;
    AudioDeviceID aggregate;
    AudioDeviceIOProcID callback;
    void *filter;
    UInt32 inputIndex;
    atomic_bool restoring;
    atomic_bool receiving;
    atomic_bool invalidFormat;
} Muffle;

extern void tm_filter(void *filter, float *samples, UInt32 count, UInt32 channels, bool restoring);

// Core Audio appends the tap after any physical input streams. Only that
// stream is routed to the output. No allocation or locks on the audio thread.
static OSStatus render(AudioObjectID device, const AudioTimeStamp *now,
                       const AudioBufferList *in, const AudioTimeStamp *inputTime,
                       AudioBufferList *out, const AudioTimeStamp *outputTime, void *context) {
    Muffle *m = context;
    if (!m->filter) return noErr; // Permission request. Ignore all audio.
    if (!in || !out || in->mNumberBuffers != m->inputIndex + 1 || out->mNumberBuffers != 1) {
        atomic_store(&m->invalidFormat, true);
        return noErr;
    }
    const AudioBuffer *src = &in->mBuffers[m->inputIndex];
    AudioBuffer *dst = &out->mBuffers[0];
    if (!src->mData || !dst->mData || src->mDataByteSize != dst->mDataByteSize ||
        src->mNumberChannels != dst->mNumberChannels || dst->mNumberChannels < 1 ||
        dst->mNumberChannels > 2) {
        atomic_store(&m->invalidFormat, true);
        return noErr;
    }

    memcpy(dst->mData, src->mData, dst->mDataByteSize);
    UInt32 count = dst->mDataByteSize / sizeof(float);
    const float *samples = dst->mData;
    if (!atomic_load(&m->receiving)) {
        for (UInt32 i = 0; i < count; ++i) {
            if (samples[i] != 0) {
                atomic_store(&m->receiving, true);
                break;
            }
        }
    }
    tm_filter(m->filter, dst->mData, count, dst->mNumberChannels, atomic_load(&m->restoring));
    return noErr;
}

bool tm_muffle_active(Muffle *m) {
    // A denied tap may deliver only silence. Give the original route back.
    return atomic_load(&m->receiving) && !atomic_load(&m->invalidFormat);
}

void tm_stop_muffle(Muffle *m) {
    if (m->callback) {
        if (m->filter && tm_muffle_active(m)) {
            atomic_store(&m->restoring, true);
            usleep(125000);
        }
        AudioDeviceStop(m->aggregate, m->callback);
        AudioDeviceDestroyIOProcID(m->aggregate, m->callback);
    }
    if (m->aggregate) AudioHardwareDestroyAggregateDevice(m->aggregate);
    if (@available(macOS 14.2, *)) {
        if (m->tap) AudioHardwareDestroyProcessTap(m->tap);
    }
    free(m);
}

// Reject unsupported layouts before the tap can silence normal playback.
static bool supportsOutput(AudioDeviceID output) {
    AudioObjectPropertyAddress streams = {kAudioDevicePropertyStreams,
        kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain};
    UInt32 bytes = 0;
    AudioStreamID stream = 0;
    if (AudioObjectGetPropertyDataSize(output, &streams, 0, NULL, &bytes) != noErr ||
        bytes != sizeof(stream) ||
        AudioObjectGetPropertyData(output, &streams, 0, NULL, &bytes, &stream) != noErr)
        return false;
    AudioStreamBasicDescription format = {0};
    return property(stream, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal,
                    &format, sizeof(format), false) &&
           format.mFormatID == kAudioFormatLinearPCM &&
           (format.mFormatFlags & kAudioFormatFlagIsFloat) &&
           format.mBitsPerChannel == 32 &&
           (format.mChannelsPerFrame == 1 || format.mChannelsPerFrame == 2);
}

static bool connectTap(Muffle *m, AudioDeviceID output) API_AVAILABLE(macos(14.2)) {
    UInt32 transport = 0;
    if (!property(output, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal,
                  &transport, sizeof(transport), false) ||
        transport == kAudioDeviceTransportTypeVirtual ||
        transport == kAudioDeviceTransportTypeAggregate || !supportsOutput(output)) return false;

    AudioObjectPropertyAddress inputs = {kAudioDevicePropertyStreams,
        kAudioDevicePropertyScopeInput, kAudioObjectPropertyElementMain};
    UInt32 bytes = 0;
    if (AudioObjectGetPropertyDataSize(output, &inputs, 0, NULL, &bytes) != noErr) return false;
    m->inputIndex = bytes / sizeof(AudioStreamID);

    CFStringRef uid = NULL;
    if (!property(output, kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal,
                  &uid, sizeof(uid), false) || !uid) return false;
    NSString *outputUID = CFBridgingRelease(uid);
    // TalkMate may not have an audio process yet when the user is in
    // Settings. Only the playback path needs to exclude itself for feedback.
    NSArray<NSNumber *> *excluded = @[];
    if (m->filter) {
        pid_t pid = getpid();
        AudioObjectID own = 0;
        UInt32 size = sizeof(own);
        AudioObjectPropertyAddress lookup = {kAudioHardwarePropertyTranslatePIDToProcessObject,
            kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &lookup, sizeof(pid), &pid,
                                       &size, &own) != noErr || !own) return false;
        excluded = @[@(own)];
    }
    CATapDescription *spec = [[CATapDescription alloc] initWithProcesses:excluded
                                                           andDeviceUID:outputUID withStream:0];
    if (!spec) return false;
    [spec setExclusive:YES];
    [spec setPrivate:YES];
    spec.name = @"TalkMate Muffle";
    spec.muteBehavior = m->filter ? CATapMutedWhenTapped : CATapUnmuted;
    if (AudioHardwareCreateProcessTap(spec, &m->tap) != noErr) return false;
    NSMutableDictionary *config = [@{
        @kAudioAggregateDeviceNameKey: @"TalkMate Muffle",
        @kAudioAggregateDeviceUIDKey: NSUUID.UUID.UUIDString,
        @kAudioAggregateDeviceIsPrivateKey: @YES,
        @kAudioAggregateDeviceTapAutoStartKey: @YES,
        @kAudioAggregateDeviceTapListKey: @[@{
            @kAudioSubTapUIDKey: spec.UUID.UUIDString,
            @kAudioSubTapDriftCompensationKey: @YES
        }]
    } mutableCopy];
    if (m->filter) {
        config[@kAudioAggregateDeviceMainSubDeviceKey] = outputUID;
        config[@kAudioAggregateDeviceSubDeviceListKey] = @[@{ @kAudioSubDeviceUIDKey: outputUID }];
    }
    if (AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)config, &m->aggregate) != noErr)
        return false;
    if (AudioDeviceCreateIOProcID(m->aggregate, render, m, &m->callback) != noErr) return false;
    return AudioDeviceStart(m->aggregate, m->callback) == noErr;
}

Muffle *tm_start_muffle(AudioDeviceID output, void *filter) {
    if (@available(macOS 14.2, *)) {
        @autoreleasepool {
            Muffle *m = calloc(1, sizeof(Muffle));
            if (!m) return NULL;
            m->filter = filter;
            if (connectTap(m, output)) return m;
            tm_stop_muffle(m);
        }
    }
    return NULL;
}

// Starting a private input-only tap triggers macOS's system audio prompt.
// Leave playback untouched and discard the tap immediately.
void tm_request_muffle_access(void) {
    Muffle *probe = tm_start_muffle(tm_output(), NULL);
    if (probe) tm_stop_muffle(probe);
}
