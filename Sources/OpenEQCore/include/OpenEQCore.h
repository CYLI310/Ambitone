//
//  OpenEQCore.h
//  OpenEQ — real-time DSP engine.
//
//  Everything in the audio path runs in 64-bit floating point. The engine is lock-free on the
//  real-time thread: parameters are handed over through a triple buffer, meters and the analyzer
//  ring buffer use C11 atomics. No allocation, locking or Objective-C/Swift runtime calls happen
//  inside the IOProc.
//
//  Signal flow (per stereo pair):
//    input mix (system tap + per-app taps with individual gains)
//      -> preamp -> stereo matrix (swap / width / mono / balance / polarity)
//      -> crossfeed (Bauer BS2B style) -> parametric EQ cascade (up to 64 bands, 8th order max)
//      -> output gain (volume boost) -> look-ahead brickwall limiter -> bypass crossfade -> device
//

#ifndef OPENEQ_CORE_H
#define OPENEQ_CORE_H

#include <stdint.h>
#include <CoreAudio/CoreAudio.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"

#ifdef __cplusplus
extern "C" {
#endif

#define OEQ_MAX_BANDS        64
#define OEQ_MAX_SECTIONS     4     /* 4 biquads per band -> up to 8th order (48 dB/oct) */
#define OEQ_MAX_INPUTS       32    /* system tap + per-app taps */
#define OEQ_ANALYZER_SIZE    32768 /* power of two */

/* Filter types */
enum {
    OEQ_FILTER_PEAK       = 0,
    OEQ_FILTER_LOW_SHELF  = 1,
    OEQ_FILTER_HIGH_SHELF = 2,
    OEQ_FILTER_LOW_PASS   = 3,
    OEQ_FILTER_HIGH_PASS  = 4,
    OEQ_FILTER_BAND_PASS  = 5,
    OEQ_FILTER_NOTCH      = 6,
    OEQ_FILTER_ALL_PASS   = 7,
};

/* Filter design methods */
enum {
    /* Magnitude-matched to the analog prototype (Vicanek 2016 style): no frequency cramping
       near Nyquist, so a 16 kHz bell looks the same at 44.1 kHz as it does at 384 kHz. */
    OEQ_DESIGN_MATCHED  = 0,
    /* Classic bilinear transform (RBJ Audio EQ Cookbook). Identical to Equalizer APO / AutoEQ. */
    OEQ_DESIGN_BILINEAR = 1,
};

/* 3D audio modes */
enum {
    OEQ_SPATIAL_OFF        = 0,
    OEQ_SPATIAL_HEADPHONES = 1,   /* binaural rendering of virtual speakers + room */
    OEQ_SPATIAL_SPEAKERS   = 2,   /* real speakers stay the direct sound; only the room is added */
};

/* Channel routing for a band */
enum {
    OEQ_CHANNEL_BOTH  = 0,
    OEQ_CHANNEL_LEFT  = 1,
    OEQ_CHANNEL_RIGHT = 2,
};

typedef struct {
    double b0, b1, b2, a1, a2;   /* normalized (a0 == 1) */
} oeq_coefs;

typedef struct {
    int32_t type;      /* OEQ_FILTER_* */
    int32_t enabled;
    int32_t order;     /* low/high pass: 1...8 (6 dB/oct per order). Ignored otherwise. */
    int32_t channel;   /* OEQ_CHANNEL_* */
    double  freq;      /* Hz */
    double  gain_db;   /* peak / shelf gain */
    double  q;
} oeq_band;

typedef struct {
    int32_t band_count;
    int32_t design;             /* OEQ_DESIGN_* */
    int32_t eq_enabled;
    int32_t bypass;             /* global bypass: output is the untouched input (bit-exact) */
    int32_t mute;               /* hold the output silent (device-switch guard). Applied after
                                   bypass; fades out in 30 ms and back in over 300 ms. */

    double  preamp_db;
    double  output_gain_db;     /* volume boost, post EQ */

    double  balance;            /* -1 (left) ... +1 (right) */
    double  width;              /* 0 = mono, 1 = normal, 2 = extra wide */
    int32_t mono;
    int32_t swap_channels;
    int32_t invert_left;
    int32_t invert_right;

    int32_t crossfeed_enabled;
    double  crossfeed_cutoff_hz;   /* 300 ... 2000 */
    double  crossfeed_feed_db;     /* 1 ... 15 */

    int32_t limiter_enabled;
    double  limiter_ceiling_db;    /* e.g. -0.3 */
    double  limiter_release_ms;

    /* 3D audio: the left/right channels become two virtual speakers in a simulated room. */
    int32_t spatial_mode;            /* OEQ_SPATIAL_* */
    int32_t spatial_head_tracking;   /* follow oeq_engine_set_head_orientation() */
    double  spatial_azimuth_deg;     /* speaker angle from straight ahead, 0...90 (stereo triangle: 30) */
    double  spatial_elevation_deg;   /* -40...60 */
    double  spatial_distance_m;      /* 0.3...20 */
    double  spatial_room_size;       /* 0 (small room) ... 1 (concert hall) */
    double  spatial_room_amount;     /* 0 (anechoic) ... 1 (very reverberant) */
    double  spatial_damping;         /* 0 (bright, hard walls) ... 1 (dark, absorbent) */

    oeq_band bands[OEQ_MAX_BANDS];
} oeq_params;

typedef struct {
    float    input_peak[2];     /* linear, peak since last read */
    float    output_peak[2];
    float    limiter_gain_db;   /* most negative gain applied since last read (<= 0) */
    float    dsp_load;          /* 0...1 of the real-time budget */
    uint32_t clip_count;        /* samples that would have clipped without the limiter, since last read */
    uint32_t callbacks;         /* number of IO cycles since last read */
    double   sample_rate;
    int32_t  latency_frames;
} oeq_meters;

typedef struct oeq_engine oeq_engine;

/* ---- Parameters ---- */
void    oeq_params_init(oeq_params *p);

/* ---- Filter design / analysis (thread-safe, pure functions) ---- */
int32_t oeq_design_band(const oeq_band *band, double sample_rate, int32_t design, oeq_coefs *out_sections);
double  oeq_sections_response_db(const oeq_coefs *sections, int32_t count, double freq, double sample_rate);
double  oeq_band_response_db(const oeq_band *band, double sample_rate, int32_t design, double freq);
/* Sum of all enabled bands for one channel (OEQ_CHANNEL_LEFT or OEQ_CHANNEL_RIGHT; BOTH == LEFT).
   Preamp is not included. */
void    oeq_params_response_db(const oeq_params *p, double sample_rate, int32_t channel,
                               const double *freqs, double *out_db, int32_t count);

/* ---- Engine lifecycle ---- */
oeq_engine *oeq_engine_create(void);
void        oeq_engine_destroy(oeq_engine *e);

/* Publish new parameters. Safe to call from any non-real-time thread at any time. */
void        oeq_engine_set_params(oeq_engine *e, const oeq_params *p);

/* Configure the IO layout. Must only be called while the IOProc is NOT running.
   input_buffer_index[i] is the AudioBufferList index of input i (input 0 = system tap).
   stereo_left/right are the zero-based device channels that carry the stereo pair. */
void        oeq_engine_configure(oeq_engine *e, double sample_rate, int32_t input_count,
                                 const int32_t *input_buffer_index, int32_t stereo_left, int32_t stereo_right);

/* Listener head orientation for 3D audio head tracking, in radians: yaw > 0 = head turned
   right, pitch > 0 = looking up, roll > 0 = right ear down. Lock-free, any thread, any rate;
   the engine glides to new orientations smoothly. */
void        oeq_engine_set_head_orientation(oeq_engine *e, float yaw, float pitch, float roll);

/* Per-input gain (linear). Lock-free, can be called at any time. */
void        oeq_engine_set_input_gain(oeq_engine *e, int32_t input, float gain);

/* Clear all filter / delay states. Only while not running. */
void        oeq_engine_reset(oeq_engine *e);

/* Offline / test processing of one stereo pair (same code path as the IOProc). */
void        oeq_engine_process(oeq_engine *e, const float *in_l, const float *in_r,
                               float *out_l, float *out_r, int32_t frames);

/* Core Audio IOProc. Pass the engine as inClientData. */
OSStatus    oeq_engine_ioproc(AudioObjectID inDevice,
                              const AudioTimeStamp * _Nonnull inNow,
                              const AudioBufferList * _Nonnull inInputData,
                              const AudioTimeStamp * _Nonnull inInputTime,
                              AudioBufferList * _Nonnull outOutputData,
                              const AudioTimeStamp * _Nonnull inOutputTime,
                              void * _Nullable inClientData);

/* ---- Monitoring (any thread) ---- */
void        oeq_engine_read_meters(oeq_engine *e, oeq_meters *out);
int32_t     oeq_engine_latency_frames(const oeq_engine *e);
double      oeq_engine_sample_rate(const oeq_engine *e);
/* Copies the most recent `count` mono samples (count <= OEQ_ANALYZER_SIZE).
   which: 0 = pre-processing, 1 = post-processing. Returns the total number of samples written so far. */
uint64_t    oeq_engine_read_analyzer(oeq_engine *e, int32_t which, float *dst, int32_t count);

#ifdef __cplusplus
}
#endif

#pragma clang diagnostic pop

#endif /* OPENEQ_CORE_H */
