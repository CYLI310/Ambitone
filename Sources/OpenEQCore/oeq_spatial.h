//
//  oeq_spatial.h
//  OpenEQ — 3D audio renderer (internal to the engine).
//
//  Places the left and right channels as two virtual speakers in a simulated room and renders
//  them for headphones (binaural) or adds just the room for speakers.
//
//  Headphones: each speaker -> ear path uses the Brown & Duda (1998) structural HRTF model of a
//  spherical head: interaural time difference (Woodworth), a one-pole/one-zero head-shadow
//  filter and five pinna echoes that carry elevation cues. Early reflections come from the six
//  first-order image sources of a shoebox room; the late reverb is an 8-line feedback delay
//  network with frequency-dependent decay. With head tracking, the scene is counter-rotated by
//  the listener's head orientation so the speakers stay put when the head turns.
//
//  Real-time safe: buffers are allocated by oeq_spatial_alloc() (non-RT), everything else runs
//  without allocation or locks. Delays glide sample by sample, so head motion never clicks.
//

#ifndef OEQ_SPATIAL_H
#define OEQ_SPATIAL_H

#include "OpenEQCore.h"

#define SP_FDN   8
#define SP_REFL  6

typedef struct {
    double d, d_t;          /* delay in samples (current, target) */
    double alpha, alpha_t;  /* head-shadow high-frequency gain */
    double pd[5], pd_t[5];  /* pinna echo delays relative to d */
    double b0, b1, a1;      /* head-shadow filter */
    double x1, y1;
} sp_path;

typedef struct {
    double d, d_t;          /* delay in samples */
    double g, g_t;          /* gain */
} sp_tap;

typedef struct {
    double   sr;
    int      ok;                     /* buffers allocated */

    /* source histories (one per virtual speaker) */
    double  *src[2];
    int64_t  src_mask;
    int64_t  src_n;                  /* samples written */

    /* late reverb */
    double  *line[SP_FDN];
    int64_t  line_mask;
    int64_t  line_n;
    double   fd[SP_FDN], fd_t[SP_FDN];
    double   fg[SP_FDN], fg_t[SP_FDN];
    double   flp[SP_FDN];
    double   fdamp, fdamp_t;
    double   fnorm, fnorm_t;
    double   predelay, predelay_t;

    sp_path  path[2][2];             /* [speaker][ear] */
    sp_tap   tap[2][SP_REFL][2];     /* [speaker][reflection][ear] */
    double   er_lp[2], er_c, er_c_t;
    double   air_lp[2], air_c, air_c_t;

    double   g_dir, g_dir_t, g_er, g_er_t, g_rev, g_rev_t;

    /* settings (from oeq_params) */
    int      want;                   /* requested mode: 0 off, 1 headphones, 2 speakers */
    int      mode;                   /* mode being rendered (0 while idle) */
    double   az, el, dist, room, amount, damping;
    int      tracking;

    /* state */
    double   mix;                    /* wet/dry crossfade 0...1 */
    int      dirty;                  /* settings changed: recompute targets */
    double   last_orient[3];
    int64_t  clear_pos;              /* incremental buffer clearing after use, -1 = clean */
    double   k_tick;
} oeq_spatial;

/* Allocate buffers for a sample rate (non-RT). Returns 0 on failure (spatial then stays off). */
int  oeq_spatial_alloc(oeq_spatial *s, double sample_rate);
void oeq_spatial_free(oeq_spatial *s);
/* Clear all state and snap to the current settings (non-RT, or RT while idle). */
void oeq_spatial_reset(oeq_spatial *s);
/* Take new settings (RT-safe, called at block start). */
void oeq_spatial_set(oeq_spatial *s, const oeq_params *p);
/* Process a block in place. scratch_l/r must hold n samples. orient = head yaw, pitch, roll
   (radians; yaw > 0 = turned right, pitch > 0 = looking up, roll > 0 = right ear down).
   ramp_step is the per-sample crossfade increment. */
void oeq_spatial_run(oeq_spatial *s, double *L, double *R, double *scratch_l, double *scratch_r,
                     int n, const double orient[3], double ramp_step);
/* True while the renderer produces output (so callers can skip it otherwise). */
int  oeq_spatial_active(const oeq_spatial *s);

#endif /* OEQ_SPATIAL_H */
