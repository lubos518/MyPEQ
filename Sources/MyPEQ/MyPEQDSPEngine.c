//  MyPEQDSPEngine.c
//  Real-time lock-free 64-bit double-precision RBJ biquad DSP + CoreAudio RemoteIO AudioUnit.
//  Zero Objective-C / Swift / malloc / locks on the audio render thread.

#include "MyPEQDSPEngine.h"

#include <AudioToolbox/AudioToolbox.h>
#include <dispatch/dispatch.h>
#include <math.h>
#include <os/log.h>
#include <stdatomic.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

extern uint32_t MyPEQReceiverReadPCM(float *outInterleavedStereo, uint32_t frameCount);

#define MYPEQ_MAX_RENDER_FRAMES 8192U
#define MYPEQ_HIBERNATE_SILENT_FRAMES 96000ULL
#define MYPEQ_LIMITER_THRESHOLD 0.9772372209558107 /* 10^(-0.2 / 20) */
#define MYPEQ_LIMITER_CEILING   0.999
#define MYPEQ_SLOT_NONE         0xFFFFFFFFU

typedef struct {
    double b0;
    double b1;
    double b2;
    double a1;
    double a2;
    bool active;
} MyPEQBiquadCoeffs;

typedef struct {
    double preampLinear;
    uint32_t bandCount;
    MyPEQBiquadCoeffs bands[MYPEQ_DSP_MAX_BANDS];
} MyPEQParamSlot;

typedef struct {
    double z1L;
    double z2L;
    double z1R;
    double z2R;
} MyPEQBiquadState;

static os_log_t gDSPLog = NULL;

static void MyPEQInitDSPLog(void *context) {
    (void)context;
    gDSPLog = os_log_create("cz.lubos.mypeq", "dsp-engine");
}

static os_log_t MyPEQDSPLog(void) {
    static dispatch_once_t onceToken;
    dispatch_once_f(&onceToken, NULL, MyPEQInitDSPLog);
    return gDSPLog;
}

// Triple-buffered lock-free parameter slots (producer writes main thread, consumer reads RT thread).
static MyPEQParamSlot gParamSlots[3];
static atomic_uint gActiveSlot = 0;
static atomic_uint gRenderSlot = MYPEQ_SLOT_NONE;

static atomic_bool gRunning = false;
static atomic_bool gMuted = false;
static atomic_bool gMasterEnabled = true;
static atomic_bool gLimiterEnabled = true;
static atomic_bool gHibernating = false;
static atomic_int gPendingHibernationEvent = 0; /* 1 = entered hibernation, 2 = exited hibernation */

static double gSampleRate = 48000.0;
static double gCurrentPreampLinear = 1.0;
static MyPEQBiquadState gFilterStates[MYPEQ_DSP_MAX_BANDS];
static float gScratchInterleaved[MYPEQ_MAX_RENDER_FRAMES * 2];
static uint64_t gSilentFrames = 0;

static AudioUnit gRemoteIOUnit = NULL;
static dispatch_source_t gHibernateSource = NULL;
static MyPEQHibernationCallback gHibernationCallback = NULL;

static double MyPEQClampDouble(double value, double lo, double hi) {
    if (!isfinite(value)) return lo;
    if (value < lo) return lo;
    if (value > hi) return hi;
    return value;
}

static void MyPEQComputeRBJBiquad(MyPEQBandSpec spec, double sampleRate, MyPEQBiquadCoeffs *out) {
    memset(out, 0, sizeof(*out));
    out->b0 = 1.0;

    if (!spec.enabled || fabs(spec.gainDB) < 1e-5) {
        out->active = false;
        return;
    }

    const double fs = sampleRate > 8000.0 ? sampleRate : 48000.0;
    const double fc = MyPEQClampDouble(spec.frequency, 1.0, fs * 0.495);
    const double gainDB = MyPEQClampDouble(spec.gainDB, -30.0, 30.0);
    const double q = MyPEQClampDouble(spec.q, 0.05, 30.0);

    const double omega0 = 2.0 * M_PI * fc / fs;
    const double cosW0 = cos(omega0);
    const double sinW0 = sin(omega0);
    const double alpha = sinW0 / (2.0 * q);
    const double aAmp = pow(10.0, gainDB / 40.0);

    double b0 = 1.0, b1 = 0.0, b2 = 0.0;
    double a0 = 1.0, a1 = 0.0, a2 = 0.0;

    switch (spec.kind) {
        case MYPEQ_FILTER_PK:
            b0 = 1.0 + alpha * aAmp;
            b1 = -2.0 * cosW0;
            b2 = 1.0 - alpha * aAmp;
            a0 = 1.0 + alpha / aAmp;
            a1 = -2.0 * cosW0;
            a2 = 1.0 - alpha / aAmp;
            break;

        case MYPEQ_FILTER_LS: {
            const double sqrtA2Alpha = 2.0 * sqrt(aAmp) * alpha;
            const double aPlus = aAmp + 1.0;
            const double aMinus = aAmp - 1.0;
            b0 = aAmp * (aPlus - aMinus * cosW0 + sqrtA2Alpha);
            b1 = 2.0 * aAmp * (aMinus - aPlus * cosW0);
            b2 = aAmp * (aPlus - aMinus * cosW0 - sqrtA2Alpha);
            a0 = aPlus + aMinus * cosW0 + sqrtA2Alpha;
            a1 = -2.0 * (aMinus + aPlus * cosW0);
            a2 = aPlus + aMinus * cosW0 - sqrtA2Alpha;
            break;
        }

        case MYPEQ_FILTER_HS: {
            const double sqrtA2Alpha = 2.0 * sqrt(aAmp) * alpha;
            const double aPlus = aAmp + 1.0;
            const double aMinus = aAmp - 1.0;
            b0 = aAmp * (aPlus + aMinus * cosW0 + sqrtA2Alpha);
            b1 = -2.0 * aAmp * (aMinus + aPlus * cosW0);
            b2 = aAmp * (aPlus + aMinus * cosW0 - sqrtA2Alpha);
            a0 = aPlus - aMinus * cosW0 + sqrtA2Alpha;
            a1 = 2.0 * (aMinus - aPlus * cosW0);
            a2 = aPlus - aMinus * cosW0 - sqrtA2Alpha;
            break;
        }
    }

    if (fabs(a0) < 1e-18) {
        out->active = false;
        return;
    }

    const double invA0 = 1.0 / a0;
    out->b0 = b0 * invA0;
    out->b1 = b1 * invA0;
    out->b2 = b2 * invA0;
    out->a1 = a1 * invA0;
    out->a2 = a2 * invA0;
    out->active = true;
}

static inline double MyPEQSoftLimit(double sample) {
    const double mag = fabs(sample);
    if (mag <= MYPEQ_LIMITER_THRESHOLD) {
        return sample;
    }
    const double headroom = MYPEQ_LIMITER_CEILING - MYPEQ_LIMITER_THRESHOLD;
    const double limited = MYPEQ_LIMITER_THRESHOLD + headroom * tanh((mag - MYPEQ_LIMITER_THRESHOLD) / headroom);
    return copysign(limited, sample);
}

static void MyPEQSignalHibernationEdge(bool hibernating) {
    atomic_store_explicit(&gPendingHibernationEvent, hibernating ? 1 : 2, memory_order_release);
    dispatch_source_t src = gHibernateSource;
    if (src != NULL) {
        dispatch_source_merge_data(src, 1);
    }
}

static OSStatus MyPEQRemoteIORenderCallback(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList *ioData
) {
    (void)inRefCon;
    (void)ioActionFlags;
    (void)inTimeStamp;
    (void)inBusNumber;

    if (ioData == NULL || ioData->mNumberBuffers == 0) {
        return noErr;
    }

    const UInt32 framesToRead = inNumberFrames <= MYPEQ_MAX_RENDER_FRAMES ? inNumberFrames : MYPEQ_MAX_RENDER_FRAMES;
    const bool muted = atomic_load_explicit(&gMuted, memory_order_acquire);

    UInt32 gotFrames = 0;
    if (!muted && framesToRead > 0) {
        gotFrames = MyPEQReceiverReadPCM(gScratchInterleaved, framesToRead);
    }

    // Zero DSP FLOPs when muted or receiver queue is empty
    if (muted || gotFrames == 0) {
        for (UInt32 b = 0; b < ioData->mNumberBuffers; b++) {
            void *ptr = ioData->mBuffers[b].mData;
            UInt32 channels = ioData->mBuffers[b].mNumberChannels;
            if (channels == 0) channels = 1;
            UInt32 bytes = inNumberFrames * channels * (UInt32)sizeof(float);
            if (ptr != NULL) {
                memset(ptr, 0, bytes);
            }
            ioData->mBuffers[b].mDataByteSize = bytes;
        }

        gSilentFrames += inNumberFrames;
        if (gSilentFrames >= MYPEQ_HIBERNATE_SILENT_FRAMES &&
            !atomic_load_explicit(&gHibernating, memory_order_relaxed)) {
            atomic_store_explicit(&gHibernating, true, memory_order_release);
            // Reset filter memory cleanly after 2 seconds of silence
            memset(gFilterStates, 0, sizeof(gFilterStates));
            MyPEQSignalHibernationEdge(true);
        }
        return noErr;
    }

    gSilentFrames = 0;
    if (atomic_load_explicit(&gHibernating, memory_order_relaxed)) {
        atomic_store_explicit(&gHibernating, false, memory_order_release);
        MyPEQSignalHibernationEdge(false);
    }

    const bool masterEnabled = atomic_load_explicit(&gMasterEnabled, memory_order_acquire);
    const bool limiterEnabled = atomic_load_explicit(&gLimiterEnabled, memory_order_acquire);

    uint32_t slotIdx = atomic_load_explicit(&gActiveSlot, memory_order_acquire);
    if (slotIdx >= 3U) slotIdx = 0U;
    atomic_store_explicit(&gRenderSlot, slotIdx, memory_order_release);

    const MyPEQParamSlot *slot = &gParamSlots[slotIdx];
    const uint32_t bandCount = masterEnabled ? (slot->bandCount <= MYPEQ_DSP_MAX_BANDS ? slot->bandCount : MYPEQ_DSP_MAX_BANDS) : 0U;
    const double targetPreamp = masterEnabled ? slot->preampLinear : 1.0;

    // Smooth preamp transitions over ~240 samples (5 ms at 48 kHz)
    double preamp = gCurrentPreampLinear;
    const double preampStep = (targetPreamp - preamp) / 240.0;
    const bool rampPreamp = fabs(targetPreamp - preamp) > 1e-6;

    const float *src = gScratchInterleaved;

    if (ioData->mNumberBuffers >= 2 &&
        ioData->mBuffers[0].mData != NULL &&
        ioData->mBuffers[1].mData != NULL) {
        float *outL = (float *)ioData->mBuffers[0].mData;
        float *outR = (float *)ioData->mBuffers[1].mData;

        for (UInt32 i = 0; i < gotFrames; i++) {
            if (rampPreamp) {
                preamp += preampStep;
                if ((preampStep > 0.0 && preamp >= targetPreamp) ||
                    (preampStep < 0.0 && preamp <= targetPreamp)) {
                    preamp = targetPreamp;
                }
            } else {
                preamp = targetPreamp;
            }

            double xL = (double)src[i * 2U] * preamp;
            double xR = (double)src[i * 2U + 1U] * preamp;

            for (uint32_t b = 0; b < bandCount; b++) {
                const MyPEQBiquadCoeffs *c = &slot->bands[b];
                if (!c->active) continue;

                MyPEQBiquadState *s = &gFilterStates[b];

                const double yL = c->b0 * xL + s->z1L;
                s->z1L = c->b1 * xL - c->a1 * yL + s->z2L;
                s->z2L = c->b2 * xL - c->a2 * yL;
                xL = yL;

                const double yR = c->b0 * xR + s->z1R;
                s->z1R = c->b1 * xR - c->a1 * yR + s->z2R;
                s->z2R = c->b2 * xR - c->a2 * yR;
                xR = yR;
            }

            if (limiterEnabled) {
                xL = MyPEQSoftLimit(xL);
                xR = MyPEQSoftLimit(xR);
            }

            outL[i] = (float)xL;
            outR[i] = (float)xR;
        }

        if (gotFrames < inNumberFrames) {
            UInt32 remBytes = (inNumberFrames - gotFrames) * (UInt32)sizeof(float);
            memset(outL + gotFrames, 0, remBytes);
            memset(outR + gotFrames, 0, remBytes);
        }
        ioData->mBuffers[0].mDataByteSize = inNumberFrames * (UInt32)sizeof(float);
        ioData->mBuffers[1].mDataByteSize = inNumberFrames * (UInt32)sizeof(float);
    } else if (ioData->mNumberBuffers == 1 && ioData->mBuffers[0].mData != NULL) {
        float *outMono = (float *)ioData->mBuffers[0].mData;
        for (UInt32 i = 0; i < gotFrames; i++) {
            double xL = (double)src[i * 2U] * targetPreamp;
            double xR = (double)src[i * 2U + 1U] * targetPreamp;
            for (uint32_t b = 0; b < bandCount; b++) {
                const MyPEQBiquadCoeffs *c = &slot->bands[b];
                if (!c->active) continue;
                MyPEQBiquadState *s = &gFilterStates[b];
                const double yL = c->b0 * xL + s->z1L;
                s->z1L = c->b1 * xL - c->a1 * yL + s->z2L;
                s->z2L = c->b2 * xL - c->a2 * yL;
                xL = yL;

                const double yR = c->b0 * xR + s->z1R;
                s->z1R = c->b1 * xR - c->a1 * yR + s->z2R;
                s->z2R = c->b2 * xR - c->a2 * yR;
                xR = yR;
            }
            double mono = 0.5 * (xL + xR);
            if (limiterEnabled) {
                mono = MyPEQSoftLimit(mono);
            }
            outMono[i] = (float)mono;
        }
        if (gotFrames < inNumberFrames) {
            memset(outMono + gotFrames, 0, (inNumberFrames - gotFrames) * sizeof(float));
        }
        ioData->mBuffers[0].mDataByteSize = inNumberFrames * (UInt32)sizeof(float);
    }

    gCurrentPreampLinear = preamp;
    atomic_store_explicit(&gRenderSlot, MYPEQ_SLOT_NONE, memory_order_release);
    return noErr;
}

static void MyPEQHibernateDispatchHandler(void *context) {
    (void)context;
    int ev = atomic_exchange_explicit(&gPendingHibernationEvent, 0, memory_order_acq_rel);
    if (ev != 0 && gHibernationCallback != NULL) {
        gHibernationCallback(ev == 1);
    }
}

bool MyPEQDSPStart(double sampleRate, MyPEQHibernationCallback _Nullable onHibernationChange) {
    if (atomic_load_explicit(&gRunning, memory_order_acquire) && gRemoteIOUnit != NULL) {
        gHibernationCallback = onHibernationChange;
        return true;
    }

    MyPEQDSPStop();

    gSampleRate = sampleRate > 8000.0 ? sampleRate : 48000.0;
    gHibernationCallback = onHibernationChange;
    gSilentFrames = 0;
    gCurrentPreampLinear = gParamSlots[atomic_load_explicit(&gActiveSlot, memory_order_acquire)].preampLinear;
    if (gCurrentPreampLinear <= 0.0 || !isfinite(gCurrentPreampLinear)) {
        gCurrentPreampLinear = 1.0;
    }
    atomic_store_explicit(&gHibernating, false, memory_order_release);
    memset(gFilterStates, 0, sizeof(gFilterStates));

    if (gHibernateSource == NULL) {
        gHibernateSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0, dispatch_get_main_queue());
        if (gHibernateSource != NULL) {
            dispatch_source_set_event_handler_f(gHibernateSource, MyPEQHibernateDispatchHandler);
            dispatch_resume(gHibernateSource);
        }
    }

    AudioComponentDescription desc = {0};
    desc.componentType = kAudioUnitType_Output;
    desc.componentSubType = kAudioUnitSubType_RemoteIO;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;

    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (comp == NULL) {
        os_log_error(MyPEQDSPLog(), "RemoteIO component not found");
        return false;
    }

    AudioUnit unit = NULL;
    OSStatus err = AudioComponentInstanceNew(comp, &unit);
    if (err != noErr || unit == NULL) {
        os_log_error(MyPEQDSPLog(), "AudioComponentInstanceNew failed: %d", (int)err);
        return false;
    }

    UInt32 enableOut = 1;
    err = AudioUnitSetProperty(unit,
                               kAudioOutputUnitProperty_EnableIO,
                               kAudioUnitScope_Output,
                               0,
                               &enableOut,
                               sizeof(enableOut));
    if (err != noErr) {
        os_log_error(MyPEQDSPLog(), "Enable output IO failed: %d", (int)err);
        AudioComponentInstanceDispose(unit);
        return false;
    }

    UInt32 disableIn = 0;
    AudioUnitSetProperty(unit,
                         kAudioOutputUnitProperty_EnableIO,
                         kAudioUnitScope_Input,
                         1,
                         &disableIn,
                         sizeof(disableIn));

    UInt32 maxFrames = MYPEQ_MAX_RENDER_FRAMES;
    err = AudioUnitSetProperty(unit,
                               kAudioUnitProperty_MaximumFramesPerSlice,
                               kAudioUnitScope_Global,
                               0,
                               &maxFrames,
                               sizeof(maxFrames));
    if (err != noErr) {
        os_log_error(MyPEQDSPLog(), "Set MaximumFramesPerSlice failed: %d", (int)err);
        AudioComponentInstanceDispose(unit);
        return false;
    }

    AudioStreamBasicDescription streamFormat = {0};
    streamFormat.mSampleRate = gSampleRate;
    streamFormat.mFormatID = kAudioFormatLinearPCM;
    streamFormat.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
    streamFormat.mBytesPerPacket = sizeof(float);
    streamFormat.mFramesPerPacket = 1;
    streamFormat.mBytesPerFrame = sizeof(float);
    streamFormat.mChannelsPerFrame = 2;
    streamFormat.mBitsPerChannel = 32;

    err = AudioUnitSetProperty(unit,
                               kAudioUnitProperty_StreamFormat,
                               kAudioUnitScope_Input,
                               0,
                               &streamFormat,
                               sizeof(streamFormat));
    if (err != noErr) {
        os_log_error(MyPEQDSPLog(), "Set StreamFormat failed: %d", (int)err);
        AudioComponentInstanceDispose(unit);
        return false;
    }

    AURenderCallbackStruct cb = {0};
    cb.inputProc = MyPEQRemoteIORenderCallback;
    cb.inputProcRefCon = NULL;
    err = AudioUnitSetProperty(unit,
                               kAudioUnitProperty_SetRenderCallback,
                               kAudioUnitScope_Input,
                               0,
                               &cb,
                               sizeof(cb));
    if (err != noErr) {
        os_log_error(MyPEQDSPLog(), "SetRenderCallback failed: %d", (int)err);
        AudioComponentInstanceDispose(unit);
        return false;
    }

    err = AudioUnitInitialize(unit);
    if (err != noErr) {
        os_log_error(MyPEQDSPLog(), "AudioUnitInitialize failed: %d", (int)err);
        AudioComponentInstanceDispose(unit);
        return false;
    }

    err = AudioOutputUnitStart(unit);
    if (err != noErr) {
        os_log_error(MyPEQDSPLog(), "AudioOutputUnitStart failed: %d", (int)err);
        AudioUnitUninitialize(unit);
        AudioComponentInstanceDispose(unit);
        return false;
    }

    gRemoteIOUnit = unit;
    atomic_store_explicit(&gRunning, true, memory_order_release);
    os_log_info(MyPEQDSPLog(), "RemoteIO 64-bit DSP started at %.0f Hz", gSampleRate);
    return true;
}

void MyPEQDSPStop(void) {
    atomic_store_explicit(&gRunning, false, memory_order_release);
    atomic_store_explicit(&gHibernating, false, memory_order_release);
    gSilentFrames = 0;

    if (gRemoteIOUnit != NULL) {
        AudioOutputUnitStop(gRemoteIOUnit);
        AudioUnitUninitialize(gRemoteIOUnit);
        AudioComponentInstanceDispose(gRemoteIOUnit);
        gRemoteIOUnit = NULL;
    }
    memset(gFilterStates, 0, sizeof(gFilterStates));
}

bool MyPEQDSPIsRunning(void) {
    return atomic_load_explicit(&gRunning, memory_order_acquire) && gRemoteIOUnit != NULL;
}

void MyPEQDSPSetMuted(bool muted) {
    atomic_store_explicit(&gMuted, muted, memory_order_release);
}

void MyPEQDSPSetMasterEnabled(bool enabled) {
    atomic_store_explicit(&gMasterEnabled, enabled, memory_order_release);
}

void MyPEQDSPSetLimiterEnabled(bool enabled) {
    atomic_store_explicit(&gLimiterEnabled, enabled, memory_order_release);
}

bool MyPEQDSPIsHibernating(void) {
    return atomic_load_explicit(&gHibernating, memory_order_acquire);
}

void MyPEQDSPUpdateBands(double preampDB, const MyPEQBandSpec * _Nullable bands, uint32_t bandCount) {
    const uint32_t activeIdx = atomic_load_explicit(&gActiveSlot, memory_order_acquire);
    const uint32_t renderIdx = atomic_load_explicit(&gRenderSlot, memory_order_acquire);

    uint32_t writeIdx = 0;
    for (uint32_t candidate = 0; candidate < 3U; candidate++) {
        if (candidate != activeIdx && candidate != renderIdx) {
            writeIdx = candidate;
            break;
        }
    }

    MyPEQParamSlot *slot = &gParamSlots[writeIdx];
    const double clampedPreamp = MyPEQClampDouble(preampDB, -24.0, 24.0);
    slot->preampLinear = pow(10.0, clampedPreamp / 20.0);

    const uint32_t count = (bands != NULL)
        ? (bandCount <= MYPEQ_DSP_MAX_BANDS ? bandCount : MYPEQ_DSP_MAX_BANDS)
        : 0U;
    slot->bandCount = count;

    for (uint32_t i = 0; i < count; i++) {
        MyPEQComputeRBJBiquad(bands[i], gSampleRate, &slot->bands[i]);
    }
    for (uint32_t i = count; i < MYPEQ_DSP_MAX_BANDS; i++) {
        memset(&slot->bands[i], 0, sizeof(slot->bands[i]));
    }

    atomic_store_explicit(&gActiveSlot, writeIdx, memory_order_release);
}
