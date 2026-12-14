//  MyPEQDSPEngine.h
//  64-bit double-precision RBJ biquad DSP engine driving CoreAudio RemoteIO directly.

#ifndef MyPEQDSPEngine_h
#define MyPEQDSPEngine_h

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MYPEQ_DSP_MAX_BANDS 64

typedef enum {
    MYPEQ_FILTER_PK = 0,
    MYPEQ_FILTER_LS = 1,
    MYPEQ_FILTER_HS = 2
} MyPEQFilterKind;

typedef struct {
    double frequency;
    double gainDB;
    double q;
    MyPEQFilterKind kind;
    bool enabled;
} MyPEQBandSpec;

typedef void (*MyPEQHibernationCallback)(bool hibernating);

/// Starts the direct RemoteIO Output AudioUnit at `sampleRate` (e.g. 48000.0 Hz).
bool MyPEQDSPStart(double sampleRate, MyPEQHibernationCallback _Nullable onHibernationChange);

/// Stops and disposes the RemoteIO AudioUnit cleanly.
void MyPEQDSPStop(void);

/// Returns true while the RemoteIO AudioUnit is actively started.
bool MyPEQDSPIsRunning(void);

/// Mutes output (e.g. during loopback detection) with zero DSP work.
void MyPEQDSPSetMuted(bool muted);

/// Enables or bypasses EQ processing (when disabled, passes raw PCM with zero DSP work).
void MyPEQDSPSetMasterEnabled(bool enabled);

/// Enables or disables the transparent -0.2 dBFS soft-clipping limiter.
void MyPEQDSPSetLimiterEnabled(bool enabled);

/// Returns true while render callback is receiving silence (DSP hibernated).
bool MyPEQDSPIsHibernating(void);

/// Lock-free update of preamp (dB) and up to MYPEQ_DSP_MAX_BANDS RBJ biquad bands.
void MyPEQDSPUpdateBands(double preampDB, const MyPEQBandSpec * _Nullable bands, uint32_t bandCount);

#ifdef __cplusplus
}
#endif

#endif /* MyPEQDSPEngine_h */
