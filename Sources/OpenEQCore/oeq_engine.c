//
//  oeq_engine.c
//  OpenEQ — real-time engine.
//
//  Real-time rules followed here: no malloc/free, no locks, no syscalls (except mach_absolute_time)
//  and no Objective-C / Swift on the audio thread. Everything is processed in double precision.
//

#include "OpenEQCore.h"
#include "oeq_spatial.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <pthread.h>
#include <mach/mach_time.h>
#if defined(__x86_64__)
#include <xmmintrin.h>
#endif

#define BLOCK      512          /* internal processing block */
#define TICK       32           /* parameter-smoothing granularity (samples) */
#define LIM_SIZE   4096         /* limiter delay / window storage, power of two */
#define LIM_MASK   (LIM_SIZE - 1)
#define RING_MASK  (OEQ_ANALYZER_SIZE - 1)

static inline double clampd(double x, double lo, double hi) { return x < lo ? lo : (x > hi ? hi : x); }
static inline double db2lin(double db) { return pow(10.0, db / 20.0); }

/* ------------------------------------------------------------------ EQ chain */

typedef struct {
    oeq_coefs c[OEQ_MAX_SECTIONS];
    double    z1[2][OEQ_MAX_SECTIONS];
    double    z2[2][OEQ_MAX_SECTIONS];
    int       nsec;
    int       type, order, channel, enabled;
    double    cur_lf, cur_g, cur_lq;   /* log2(freq), gain dB, ln(Q) */
    double    tgt_lf, tgt_g, tgt_lq;
    int       moving;
    int       active;
} band_state;

typedef struct {
    band_state b[OEQ_MAX_BANDS];
    int        count;
    int        design;
} eq_chain;

static int is_gain_type(int t) {
    return t == OEQ_FILTER_PEAK || t == OEQ_FILTER_LOW_SHELF || t == OEQ_FILTER_HIGH_SHELF;
}

static void band_zero_state(band_state *bs) {
    memset(bs->z1, 0, sizeof(bs->z1));
    memset(bs->z2, 0, sizeof(bs->z2));
}

static void band_design(band_state *bs, double sr, int design) {
    oeq_band tmp;
    tmp.type = bs->type;
    tmp.enabled = 1;
    tmp.order = bs->order;
    tmp.channel = bs->channel;
    tmp.freq = exp2(bs->cur_lf);
    tmp.gain_db = bs->cur_g;
    tmp.q = exp(bs->cur_lq);
    bs->nsec = oeq_design_band(&tmp, sr, design, bs->c);
    int was_active = bs->active;
    /* A bell / shelf at exactly 0 dB is an identity filter; its steady-state is all zeros,
       so it can be skipped without any discontinuity. */
    bs->active = bs->enabled && !(is_gain_type(bs->type) && !bs->moving && fabs(bs->cur_g) < 1e-9);
    if (!bs->active && was_active) band_zero_state(bs);
}

static int params_band_count(const oeq_params *p) {
    if (!p->eq_enabled) return 0;
    return p->band_count < 0 ? 0 : (p->band_count > OEQ_MAX_BANDS ? OEQ_MAX_BANDS : p->band_count);
}

static void band_targets_from(band_state *bs, const oeq_band *src) {
    bs->tgt_lf = log2(clampd(src->freq, 1.0, 200000.0));
    bs->tgt_g  = clampd(src->gain_db, -60.0, 60.0);
    bs->tgt_lq = log(clampd(src->q, 0.025, 200.0));
}

/* Structural load: used for (re)configuration and for crossfaded structural changes. */
static void chain_load(eq_chain *ch, const oeq_params *p, double sr, const eq_chain *warm) {
    int n = params_band_count(p);
    ch->count = n;
    ch->design = p->design;
    for (int i = 0; i < n; i++) {
        band_state *bs = &ch->b[i];
        const oeq_band *src = &p->bands[i];
        bs->type = src->type;
        bs->order = src->order < 1 ? 1 : (src->order > 8 ? 8 : src->order);
        bs->channel = src->channel;
        bs->enabled = src->enabled ? 1 : 0;
        band_targets_from(bs, src);
        bs->cur_lf = bs->tgt_lf; bs->cur_g = bs->tgt_g; bs->cur_lq = bs->tgt_lq;
        bs->moving = 0;
        bs->active = 0;
        band_zero_state(bs);
        if (warm && i < warm->count) {
            const band_state *w = &warm->b[i];
            if (w->type == bs->type && w->order == bs->order && w->channel == bs->channel && w->active) {
                memcpy(bs->z1, w->z1, sizeof(bs->z1));
                memcpy(bs->z2, w->z2, sizeof(bs->z2));
                bs->active = 1; /* so band_design keeps (or zeroes) the warm state consistently */
            }
        }
        band_design(bs, sr, ch->design);
    }
}

static int chain_matches(const eq_chain *ch, const oeq_params *p) {
    int n = params_band_count(p);
    if (n != ch->count || p->design != ch->design) return 0;
    for (int i = 0; i < n; i++) {
        const band_state *bs = &ch->b[i];
        const oeq_band *src = &p->bands[i];
        int order = src->order < 1 ? 1 : (src->order > 8 ? 8 : src->order);
        if (bs->type != src->type || bs->channel != src->channel || bs->enabled != (src->enabled ? 1 : 0)) return 0;
        if ((bs->type == OEQ_FILTER_LOW_PASS || bs->type == OEQ_FILTER_HIGH_PASS) && bs->order != order) return 0;
    }
    return 1;
}

static void chain_set_targets(eq_chain *ch, const oeq_params *p) {
    for (int i = 0; i < ch->count; i++) {
        band_state *bs = &ch->b[i];
        band_targets_from(bs, &p->bands[i]);
        if (bs->tgt_lf != bs->cur_lf || bs->tgt_g != bs->cur_g || bs->tgt_lq != bs->cur_lq) bs->moving = 1;
    }
}

static void chain_tick(eq_chain *ch, double alpha, double sr) {
    for (int i = 0; i < ch->count; i++) {
        band_state *bs = &ch->b[i];
        if (!bs->moving) continue;
        double dlf = bs->tgt_lf - bs->cur_lf, dg = bs->tgt_g - bs->cur_g, dlq = bs->tgt_lq - bs->cur_lq;
        if (fabs(dlf) < 1e-5 && fabs(dg) < 1e-4 && fabs(dlq) < 1e-5) {
            bs->cur_lf = bs->tgt_lf; bs->cur_g = bs->tgt_g; bs->cur_lq = bs->tgt_lq;
            bs->moving = 0;
        } else {
            bs->cur_lf += dlf * alpha; bs->cur_g += dg * alpha; bs->cur_lq += dlq * alpha;
        }
        if (bs->enabled) {
            if (!bs->active && bs->moving) bs->active = 1;
            band_design(bs, sr, ch->design);
        }
    }
}

static inline void biquad_run(const oeq_coefs *c, double *z1p, double *z2p, double *x, int n) {
    const double b0 = c->b0, b1 = c->b1, b2 = c->b2, a1 = c->a1, a2 = c->a2;
    double z1 = *z1p, z2 = *z2p;
    for (int i = 0; i < n; i++) {
        const double in = x[i];
        const double out = b0 * in + z1;     /* transposed direct form II */
        z1 = b1 * in - a1 * out + z2;
        z2 = b2 * in - a2 * out;
        x[i] = out;
    }
    *z1p = z1; *z2p = z2;
}

static void chain_run(eq_chain *ch, double *L, double *R, int n) {
    for (int i = 0; i < ch->count; i++) {
        band_state *bs = &ch->b[i];
        if (!bs->active) continue;
        for (int s = 0; s < bs->nsec; s++) {
            if (bs->channel != OEQ_CHANNEL_RIGHT) biquad_run(&bs->c[s], &bs->z1[0][s], &bs->z2[0][s], L, n);
            if (bs->channel != OEQ_CHANNEL_LEFT)  biquad_run(&bs->c[s], &bs->z1[1][s], &bs->z2[1][s], R, n);
        }
    }
}

/* ------------------------------------------------------------------ crossfeed (BS2B principle) */

typedef struct {
    double a0_lo, b1_lo, a0_hi, a1_hi, b1_hi, gain;
    double lo[2], hi[2], asis[2];
    double fc, feed, sr;
} xfeed_t;

static void xfeed_setup(xfeed_t *x, double fc, double feed_db, double sr) {
    fc = clampd(fc, 200.0, 2000.0);
    feed_db = clampd(feed_db, 1.0, 15.0);
    x->fc = fc; x->feed = feed_db; x->sr = sr;
    double GB_lo = feed_db * -5.0 / 6.0 - 3.0;
    double GB_hi = feed_db / 6.0 - 3.0;
    double G_lo = pow(10.0, GB_lo / 20.0);
    double G_hi = 1.0 - pow(10.0, GB_hi / 20.0);
    double Fc_hi = fc * pow(2.0, (GB_lo - 20.0 * log10(G_hi)) / 12.0);
    double k = exp(-2.0 * M_PI * fc / sr);
    x->b1_lo = k;
    x->a0_lo = G_lo * (1.0 - k);
    k = exp(-2.0 * M_PI * Fc_hi / sr);
    x->b1_hi = k;
    x->a0_hi = 1.0 - G_hi * (1.0 - k);
    x->a1_hi = -k;
    x->gain = 1.0 / (1.0 - G_hi + G_lo);
}

static void xfeed_clear(xfeed_t *x) {
    x->lo[0] = x->lo[1] = x->hi[0] = x->hi[1] = x->asis[0] = x->asis[1] = 0.0;
}

/* ------------------------------------------------------------------ look-ahead limiter */

typedef struct {
    int     L;                 /* look-ahead (samples) == latency */
    int     W;                 /* window length = L + 1 */
    double  dl[2][LIM_SIZE];
    int     dpos;
    double  dqv[LIM_SIZE];
    int64_t dqi[LIM_SIZE];
    uint32_t dqh, dqt;
    int64_t t;
    double  env;
    double  box[LIM_SIZE];
    int     bpos;
    double  bsum;
    double  rel_coef;
    double  ceil;
    double  release_ms;
} limiter_t;

static void limiter_setup(limiter_t *l, double sr) {
    int L = (int)lround(0.0015 * sr);
    if (L < 1) L = 1;
    if (L > LIM_SIZE / 2) L = LIM_SIZE / 2;
    memset(l->dl, 0, sizeof(l->dl));
    l->L = L; l->W = L + 1;
    l->dpos = 0;
    l->dqh = l->dqt = 0;
    l->t = 0;
    l->env = 1.0;
    for (int i = 0; i < LIM_SIZE; i++) l->box[i] = 1.0;
    l->bpos = 0;
    l->bsum = (double)l->W;
    l->rel_coef = exp(-1.0 / (clampd(l->release_ms, 5.0, 2000.0) * 0.001 * sr));
}

/* returns min gain of the block */
static double limiter_run(limiter_t *l, double *Lx, double *Rx, int n) {
    double gmin = 1.0;
    const double ceil = l->ceil;
    const int W = l->W, L = l->L;
    const double invW = 1.0 / (double)W;
    for (int i = 0; i < n; i++) {
        double xl = Lx[i], xr = Rx[i];
        double al = fabs(xl), ar = fabs(xr);
        double pk = al > ar ? al : ar;
        double greq = pk > ceil ? ceil / pk : 1.0;

        /* sliding minimum over the last W required gains (monotonic deque) */
        while (l->dqt != l->dqh && l->dqv[(l->dqt - 1) & LIM_MASK] >= greq) l->dqt--;
        l->dqv[l->dqt & LIM_MASK] = greq;
        l->dqi[l->dqt & LIM_MASK] = l->t;
        l->dqt++;
        while (l->dqi[l->dqh & LIM_MASK] <= l->t - W) l->dqh++;
        double mn = l->dqv[l->dqh & LIM_MASK];

        /* instant attack (already smoothed by the box filter), exponential release */
        double env = l->env;
        if (mn <= env) env = mn;
        else {
            env = mn + (env - mn) * l->rel_coef;
            if (mn - env < 1e-12) env = mn;
        }
        l->env = env;

        /* moving average of length W: ramps the gain down over the look-ahead window */
        l->bsum += env - l->box[l->bpos];
        l->box[l->bpos] = env;
        if (++l->bpos >= W) {
            l->bpos = 0;
            double s = 0.0;
            for (int k = 0; k < W; k++) s += l->box[k];
            l->bsum = s;
        }
        double g = l->bsum * invW;
        if (g > 1.0) g = 1.0;

        /* delay line */
        l->dl[0][l->dpos] = xl;
        l->dl[1][l->dpos] = xr;
        int rp = (l->dpos - L) & LIM_MASK;
        double yl = l->dl[0][rp], yr = l->dl[1][rp];
        l->dpos = (l->dpos + 1) & LIM_MASK;
        if (g < 1.0) {
            yl *= g; yr *= g;
            /* numerical safety net, never engaged in practice */
            if (yl > ceil) yl = ceil; else if (yl < -ceil) yl = -ceil;
            if (yr > ceil) yr = ceil; else if (yr < -ceil) yr = -ceil;
            if (g < gmin) gmin = g;
        }
        Lx[i] = yl; Rx[i] = yr;
        l->t++;
    }
    return gmin;
}

/* ------------------------------------------------------------------ engine */

struct oeq_engine {
    /* parameter triple buffer */
    oeq_params       tb[3];
    _Atomic int      tb_middle;   /* slot index | 4 when fresh */
    int              tb_write;
    int              tb_read;
    pthread_mutex_t  tb_lock;
    const oeq_params *p;          /* parameters in use by the RT thread */
    int              pending;

    /* io configuration */
    double  sr;
    int     configured;
    int     input_count;
    int     input_buf[OEQ_MAX_INPUTS];
    _Atomic float input_gain[OEQ_MAX_INPUTS];
    int     st_l, st_r;

    /* eq */
    eq_chain chains[2];
    int      active;
    int      fading;
    int      fade_pos, fade_len;
    double   tick_alpha;

    /* smoothed scalars */
    double k_smooth;
    double pre, pre_t;
    double out, out_t;
    double mat[4], mat_t[4];
    double xf_mix, xf_t;
    double byp, byp_t;
    double mute_g, mute_t, mute_up;
    double ramp_step;

    xfeed_t   xf;
    limiter_t lim;

    /* 3D audio */
    oeq_spatial   sp;
    _Atomic float head[3];

    /* scratch */
    double L[BLOCK], R[BLOCK], dryL[BLOCK], dryR[BLOCK], L2[BLOCK], R2[BLOCK];

    /* meters */
    _Atomic float    m_in[2], m_out[2], m_gr;
    _Atomic uint32_t m_clip, m_cb;
    _Atomic float    m_load;
    double           load_avg;
    double           ticks_to_ns;

    /* analyzer */
    float              ring_pre[OEQ_ANALYZER_SIZE];
    float              ring_post[OEQ_ANALYZER_SIZE];
    _Atomic uint64_t   ring_w;
};

static void meter_max(_Atomic float *m, float v) {
    float cur = atomic_load_explicit(m, memory_order_relaxed);
    if (v > cur) atomic_store_explicit(m, v, memory_order_relaxed);
}

static void meter_min(_Atomic float *m, float v) {
    float cur = atomic_load_explicit(m, memory_order_relaxed);
    if (v < cur) atomic_store_explicit(m, v, memory_order_relaxed);
}

static void compute_matrix(const oeq_params *p, double m[4]) {
    /* swap -> width (M/S) -> balance & polarity; result maps (l, r) -> (l', r') */
    double s00 = 1, s01 = 0, s10 = 0, s11 = 1;
    if (p->swap_channels) { s00 = 0; s01 = 1; s10 = 1; s11 = 0; }
    double w = p->mono ? 0.0 : clampd(p->width, 0.0, 2.0);
    double wa = 0.5 * (1.0 + w), wb = 0.5 * (1.0 - w);
    /* W * S */
    double w00 = wa * s00 + wb * s10, w01 = wa * s01 + wb * s11;
    double w10 = wb * s00 + wa * s10, w11 = wb * s01 + wa * s11;
    double bal = clampd(p->balance, -1.0, 1.0);
    double gl = bal > 0.0 ? 1.0 - bal : 1.0;
    double gr = bal < 0.0 ? 1.0 + bal : 1.0;
    if (p->invert_left) gl = -gl;
    if (p->invert_right) gr = -gr;
    m[0] = gl * w00; m[1] = gl * w01;
    m[2] = gr * w10; m[3] = gr * w11;
}

static void apply_scalar_params(oeq_engine *e, const oeq_params *p) {
    e->pre_t = db2lin(clampd(p->preamp_db, -60.0, 30.0));
    e->out_t = db2lin(clampd(p->output_gain_db, -144.0, 30.0));
    compute_matrix(p, e->mat_t);
    /* 3D audio already includes natural crossfeed, so the BS2B crossfeed steps aside */
    e->xf_t = (p->crossfeed_enabled && p->spatial_mode == OEQ_SPATIAL_OFF) ? 1.0 : 0.0;
    oeq_spatial_set(&e->sp, p);
    if (p->crossfeed_cutoff_hz != e->xf.fc || p->crossfeed_feed_db != e->xf.feed || e->xf.sr != e->sr)
        xfeed_setup(&e->xf, p->crossfeed_cutoff_hz, p->crossfeed_feed_db, e->sr);
    e->lim.ceil = p->limiter_enabled ? db2lin(clampd(p->limiter_ceiling_db, -24.0, 0.0)) : 1e300;
    if (p->limiter_release_ms != e->lim.release_ms) {
        e->lim.release_ms = p->limiter_release_ms;
        e->lim.rel_coef = exp(-1.0 / (clampd(p->limiter_release_ms, 5.0, 2000.0) * 0.001 * e->sr));
    }
    e->byp_t = p->bypass ? 1.0 : 0.0;
    e->mute_t = p->mute ? 0.0 : 1.0;
}

/* Called on the RT thread at block start. */
static void rt_fetch_params(oeq_engine *e) {
    if (atomic_load_explicit(&e->tb_middle, memory_order_acquire) & 4) {
        e->tb_read = atomic_exchange_explicit(&e->tb_middle, e->tb_read, memory_order_acq_rel) & 3;
        e->p = &e->tb[e->tb_read];
        e->pending = 1;
    }
    if (!e->pending) return;
    const oeq_params *p = e->p;
    apply_scalar_params(e, p);
    eq_chain *target = e->fading ? &e->chains[1 - e->active] : &e->chains[e->active];
    if (chain_matches(target, p)) {
        chain_set_targets(target, p);
        e->pending = 0;
    } else if (!e->fading) {
        eq_chain *incoming = &e->chains[1 - e->active];
        chain_load(incoming, p, e->sr, &e->chains[e->active]);
        e->fading = 1;
        e->fade_pos = 0;
        e->pending = 0;
    }
    /* else: a structural change arrived during a crossfade; it is applied when the fade ends */
}

static inline double smooth(double v, double t, double k) {
    double d = v - t;
    if (fabs(d) < 1e-12) return t;
    return t + d * k;
}

static void process_block(oeq_engine *e, double *L, double *R, int n) {
    rt_fetch_params(e);

    /* input metering + analyzer (pre) + dry copy */
    double pkl = 0, pkr = 0;
    for (int i = 0; i < n; i++) {
        double al = fabs(L[i]), ar = fabs(R[i]);
        if (al > pkl) pkl = al;
        if (ar > pkr) pkr = ar;
        e->dryL[i] = L[i];
        e->dryR[i] = R[i];
    }
    meter_max(&e->m_in[0], (float)pkl);
    meter_max(&e->m_in[1], (float)pkr);
    uint64_t w = atomic_load_explicit(&e->ring_w, memory_order_relaxed);
    for (int i = 0; i < n; i++) e->ring_pre[(w + i) & RING_MASK] = (float)(0.5 * (L[i] + R[i]));

    const double k = e->k_smooth;

    /* preamp + stereo matrix */
    {
        double pre = e->pre, m0 = e->mat[0], m1 = e->mat[1], m2 = e->mat[2], m3 = e->mat[3];
        const double pt = e->pre_t, t0 = e->mat_t[0], t1 = e->mat_t[1], t2 = e->mat_t[2], t3 = e->mat_t[3];
        for (int i = 0; i < n; i++) {
            pre = smooth(pre, pt, k);
            m0 = smooth(m0, t0, k); m1 = smooth(m1, t1, k);
            m2 = smooth(m2, t2, k); m3 = smooth(m3, t3, k);
            double l = L[i] * pre, r = R[i] * pre;
            L[i] = m0 * l + m1 * r;
            R[i] = m2 * l + m3 * r;
        }
        e->pre = pre; e->mat[0] = m0; e->mat[1] = m1; e->mat[2] = m2; e->mat[3] = m3;
    }

    /* 3D audio */
    if (oeq_spatial_active(&e->sp)) {
        const double orient[3] = {
            atomic_load_explicit(&e->head[0], memory_order_relaxed),
            atomic_load_explicit(&e->head[1], memory_order_relaxed),
            atomic_load_explicit(&e->head[2], memory_order_relaxed),
        };
        oeq_spatial_run(&e->sp, L, R, e->L2, e->R2, n, orient, e->ramp_step);
    }

    /* crossfeed */
    if (e->xf_mix > 0.0 || e->xf_t > 0.0) {
        xfeed_t *x = &e->xf;
        double mix = e->xf_mix;
        const double step = e->ramp_step;
        for (int i = 0; i < n; i++) {
            if (mix < e->xf_t) { mix += step; if (mix > e->xf_t) mix = e->xf_t; }
            else if (mix > e->xf_t) { mix -= step; if (mix < e->xf_t) mix = e->xf_t; }
            double l = L[i], r = R[i];
            x->lo[0] = x->a0_lo * l + x->b1_lo * x->lo[0];
            x->lo[1] = x->a0_lo * r + x->b1_lo * x->lo[1];
            x->hi[0] = x->a0_hi * l + x->a1_hi * x->asis[0] + x->b1_hi * x->hi[0];
            x->hi[1] = x->a0_hi * r + x->a1_hi * x->asis[1] + x->b1_hi * x->hi[1];
            x->asis[0] = l; x->asis[1] = r;
            double cl = (x->hi[0] + x->lo[1]) * x->gain;
            double cr = (x->hi[1] + x->lo[0]) * x->gain;
            L[i] = l + (cl - l) * mix;
            R[i] = r + (cr - r) * mix;
        }
        e->xf_mix = mix;
        if (mix == 0.0 && e->xf_t == 0.0) xfeed_clear(x);
    }

    /* EQ (with click-free crossfade for structural changes) */
    eq_chain *a = &e->chains[e->active];
    if (e->fading) {
        eq_chain *b = &e->chains[1 - e->active];
        memcpy(e->L2, L, sizeof(double) * n);
        memcpy(e->R2, R, sizeof(double) * n);
        for (int off = 0; off < n; off += TICK) {
            int m = n - off < TICK ? n - off : TICK;
            chain_tick(a, e->tick_alpha, e->sr);
            chain_tick(b, e->tick_alpha, e->sr);
            chain_run(a, L + off, R + off, m);
            chain_run(b, e->L2 + off, e->R2 + off, m);
        }
        const double inv = 1.0 / (double)e->fade_len;
        int i = 0;
        for (; i < n && e->fade_pos < e->fade_len; i++) {
            double t = (double)e->fade_pos++ * inv;
            L[i] += (e->L2[i] - L[i]) * t;
            R[i] += (e->R2[i] - R[i]) * t;
        }
        for (; i < n; i++) { L[i] = e->L2[i]; R[i] = e->R2[i]; }
        if (e->fade_pos >= e->fade_len) {
            e->active = 1 - e->active;
            e->fading = 0;
        }
    } else {
        for (int off = 0; off < n; off += TICK) {
            int m = n - off < TICK ? n - off : TICK;
            chain_tick(a, e->tick_alpha, e->sr);
            chain_run(a, L + off, R + off, m);
        }
    }

    /* output gain + clip detection */
    {
        double og = e->out;
        const double ot = e->out_t;
        uint32_t clips = 0;
        for (int i = 0; i < n; i++) {
            og = smooth(og, ot, k);
            L[i] *= og; R[i] *= og;
            if (fabs(L[i]) > 1.0 || fabs(R[i]) > 1.0) clips++;
        }
        e->out = og;
        if (clips) atomic_fetch_add_explicit(&e->m_clip, clips, memory_order_relaxed);
    }

    /* limiter (constant latency whether engaged or not) */
    double gmin = limiter_run(&e->lim, L, R, n);
    if (gmin < 1.0) meter_min(&e->m_gr, (float)(20.0 * log10(gmin)));

    /* bypass crossfade (exact dry signal when fully bypassed) */
    if (e->byp > 0.0 || e->byp_t > 0.0) {
        double b = e->byp;
        const double step = e->ramp_step;
        for (int i = 0; i < n; i++) {
            if (b < e->byp_t) { b += step; if (b > e->byp_t) b = e->byp_t; }
            else if (b > e->byp_t) { b -= step; if (b < e->byp_t) b = e->byp_t; }
            if (b >= 1.0) { L[i] = e->dryL[i]; R[i] = e->dryR[i]; }
            else if (b > 0.0) {
                L[i] += (e->dryL[i] - L[i]) * b;
                R[i] += (e->dryR[i] - R[i]) * b;
            }
        }
        e->byp = b;
    }

    /* output hold: quick fade to silence, gentle fade back in (gain^2 for a smooth onset) */
    if (e->mute_g < 1.0 || e->mute_t < 1.0) {
        double g = e->mute_g;
        for (int i = 0; i < n; i++) {
            if (g > e->mute_t) { g -= e->ramp_step; if (g < e->mute_t) g = e->mute_t; }
            else if (g < e->mute_t) { g += e->mute_up; if (g > e->mute_t) g = e->mute_t; }
            const double gg = g * g;
            L[i] *= gg;
            R[i] *= gg;
        }
        e->mute_g = g;
    }

    /* output metering + analyzer (post) */
    pkl = pkr = 0;
    for (int i = 0; i < n; i++) {
        double al = fabs(L[i]), ar = fabs(R[i]);
        if (al > pkl) pkl = al;
        if (ar > pkr) pkr = ar;
        e->ring_post[(w + i) & RING_MASK] = (float)(0.5 * (L[i] + R[i]));
    }
    atomic_store_explicit(&e->ring_w, w + (uint64_t)n, memory_order_release);
    meter_max(&e->m_out[0], (float)pkl);
    meter_max(&e->m_out[1], (float)pkr);
}

/* ------------------------------------------------------------------ public API */

static void engine_init_state(oeq_engine *e) {
    const oeq_params *p = e->p;
    e->k_smooth = exp(-1.0 / (0.010 * e->sr));
    e->tick_alpha = 1.0 - exp(-(double)TICK / (0.025 * e->sr));
    e->fade_len = (int)lround(0.030 * e->sr);
    if (e->fade_len < 64) e->fade_len = 64;
    e->ramp_step = 1.0 / (double)e->fade_len;
    e->mute_up = 1.0 / (0.300 * e->sr);
    e->fading = 0;
    e->fade_pos = 0;
    e->active = 0;
    e->lim.release_ms = p->limiter_release_ms;
    limiter_setup(&e->lim, e->sr);
    e->xf.fc = -1.0;
    apply_scalar_params(e, p);
    xfeed_clear(&e->xf);
    oeq_spatial_reset(&e->sp);
    chain_load(&e->chains[0], p, e->sr, NULL);
    e->chains[1].count = 0;
    e->pre = e->pre_t;
    e->out = e->out_t;
    memcpy(e->mat, e->mat_t, sizeof(e->mat));
    e->xf_mix = e->xf_t;
    e->byp = e->byp_t;
    e->mute_g = e->mute_t;
    e->pending = 0;
}

oeq_engine *oeq_engine_create(void) {
    oeq_engine *e = (oeq_engine *)calloc(1, sizeof(oeq_engine));
    if (!e) return NULL;
    pthread_mutex_init(&e->tb_lock, NULL);
    for (int i = 0; i < 3; i++) oeq_params_init(&e->tb[i]);
    e->tb_write = 0;
    atomic_store(&e->tb_middle, 1);
    e->tb_read = 2;
    e->p = &e->tb[e->tb_read];
    for (int i = 0; i < OEQ_MAX_INPUTS; i++) atomic_store(&e->input_gain[i], 1.0f);
    atomic_store(&e->m_gr, 0.0f);
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    e->ticks_to_ns = (double)tb.numer / (double)tb.denom;
    int32_t idx = 0;
    oeq_engine_configure(e, 48000.0, 1, &idx, 0, 1);
    return e;
}

void oeq_engine_destroy(oeq_engine *e) {
    if (!e) return;
    pthread_mutex_destroy(&e->tb_lock);
    oeq_spatial_free(&e->sp);
    free(e);
}

void oeq_engine_set_params(oeq_engine *e, const oeq_params *p) {
    pthread_mutex_lock(&e->tb_lock);
    e->tb[e->tb_write] = *p;
    e->tb_write = atomic_exchange_explicit(&e->tb_middle, e->tb_write | 4, memory_order_acq_rel) & 3;
    pthread_mutex_unlock(&e->tb_lock);
}

void oeq_engine_configure(oeq_engine *e, double sample_rate, int32_t input_count,
                          const int32_t *input_buffer_index, int32_t stereo_left, int32_t stereo_right) {
    e->configured = 0;
    e->sr = (sample_rate > 1000.0 && sample_rate < 1.6e6) ? sample_rate : 48000.0;
    if (input_count < 0) input_count = 0;
    if (input_count > OEQ_MAX_INPUTS) input_count = OEQ_MAX_INPUTS;
    e->input_count = input_count;
    for (int i = 0; i < input_count; i++) e->input_buf[i] = input_buffer_index[i];
    e->st_l = stereo_left < 0 ? 0 : stereo_left;
    e->st_r = stereo_right < 0 ? 0 : stereo_right;
    if (!e->sp.ok || e->sp.sr != e->sr) oeq_spatial_alloc(&e->sp, e->sr);
    /* adopt the newest parameters (we act as the reader here; the IOProc is not running) */
    if (atomic_load(&e->tb_middle) & 4) {
        e->tb_read = atomic_exchange(&e->tb_middle, e->tb_read) & 3;
        e->p = &e->tb[e->tb_read];
    }
    engine_init_state(e);
    e->configured = 1;
}

void oeq_engine_set_head_orientation(oeq_engine *e, float yaw, float pitch, float roll) {
    atomic_store_explicit(&e->head[0], yaw, memory_order_relaxed);
    atomic_store_explicit(&e->head[1], pitch, memory_order_relaxed);
    atomic_store_explicit(&e->head[2], roll, memory_order_relaxed);
}

void oeq_engine_set_input_gain(oeq_engine *e, int32_t input, float gain) {
    if (input < 0 || input >= OEQ_MAX_INPUTS) return;
    atomic_store_explicit(&e->input_gain[input], gain, memory_order_relaxed);
}

void oeq_engine_reset(oeq_engine *e) {
    if (atomic_load(&e->tb_middle) & 4) {
        e->tb_read = atomic_exchange(&e->tb_middle, e->tb_read) & 3;
        e->p = &e->tb[e->tb_read];
    }
    engine_init_state(e);
}

void oeq_engine_process(oeq_engine *e, const float *in_l, const float *in_r,
                        float *out_l, float *out_r, int32_t frames) {
    int off = 0;
    while (off < frames) {
        int n = frames - off > BLOCK ? BLOCK : frames - off;
        for (int i = 0; i < n; i++) { e->L[i] = in_l[off + i]; e->R[i] = in_r[off + i]; }
        process_block(e, e->L, e->R, n);
        for (int i = 0; i < n; i++) { out_l[off + i] = (float)e->L[i]; out_r[off + i] = (float)e->R[i]; }
        off += n;
    }
}

static inline void enable_flush_to_zero(void) {
#if defined(__x86_64__)
    _mm_setcsr(_mm_getcsr() | 0x8040);
#elif defined(__aarch64__)
    uint64_t fpcr;
    __asm__ __volatile__("mrs %0, fpcr" : "=r"(fpcr));
    fpcr |= (1ull << 24);
    __asm__ __volatile__("msr fpcr, %0" : : "r"(fpcr));
#endif
}

OSStatus oeq_engine_ioproc(AudioObjectID inDevice,
                           const AudioTimeStamp *inNow,
                           const AudioBufferList *inInputData,
                           const AudioTimeStamp *inInputTime,
                           AudioBufferList *outOutputData,
                           const AudioTimeStamp *inOutputTime,
                           void *inClientData) {
    (void)inDevice; (void)inNow; (void)inInputTime; (void)inOutputTime;
    oeq_engine *e = (oeq_engine *)inClientData;
    if (!e || !outOutputData || outOutputData->mNumberBuffers == 0) return noErr;
    uint64_t t0 = mach_absolute_time();
    enable_flush_to_zero();

    /* output geometry */
    uint32_t frames = 0;
    int total_out = 0;
    for (UInt32 b = 0; b < outOutputData->mNumberBuffers; b++) {
        AudioBuffer *ob = &outOutputData->mBuffers[b];
        if (ob->mNumberChannels && ob->mData) {
            uint32_t f = ob->mDataByteSize / (uint32_t)(sizeof(float) * ob->mNumberChannels);
            if (f > frames) frames = f;
        }
        total_out += (int)ob->mNumberChannels;
    }
    if (!e->configured) {
        for (UInt32 b = 0; b < outOutputData->mNumberBuffers; b++)
            if (outOutputData->mBuffers[b].mData) memset(outOutputData->mBuffers[b].mData, 0, outOutputData->mBuffers[b].mDataByteSize);
        return noErr;
    }
    const int stl = e->st_l < total_out ? e->st_l : 0;
    const int str = e->st_r < total_out ? e->st_r : (total_out > 1 ? 1 : 0);

    /* cache input descriptors */
    const float *src[OEQ_MAX_INPUTS];
    int src_ch[OEQ_MAX_INPUTS], src_frames[OEQ_MAX_INPUTS], src_l[OEQ_MAX_INPUTS], src_r[OEQ_MAX_INPUTS];
    float gain[OEQ_MAX_INPUTS];
    int nin = 0;
    for (int i = 0; i < e->input_count; i++) {
        int idx = e->input_buf[i];
        if (!inInputData || idx < 0 || (UInt32)idx >= inInputData->mNumberBuffers) continue;
        const AudioBuffer *ib = &inInputData->mBuffers[idx];
        if (!ib->mData || ib->mNumberChannels == 0) continue;
        float g = atomic_load_explicit(&e->input_gain[i], memory_order_relaxed);
        src[nin] = (const float *)ib->mData;
        src_ch[nin] = (int)ib->mNumberChannels;
        src_frames[nin] = (int)(ib->mDataByteSize / (sizeof(float) * ib->mNumberChannels));
        if (src_ch[nin] == total_out) { src_l[nin] = stl; src_r[nin] = str; }   /* same layout as the device */
        else { src_l[nin] = 0; src_r[nin] = src_ch[nin] > 1 ? 1 : 0; }          /* stereo / mono mixdown */
        gain[nin] = g;
        nin++;
    }

    uint32_t off = 0;
    while (off < frames) {
        int n = (int)(frames - off > BLOCK ? BLOCK : frames - off);
        double *L = e->L, *R = e->R;
        memset(L, 0, sizeof(double) * n);
        memset(R, 0, sizeof(double) * n);
        for (int s = 0; s < nin; s++) {
            const float g = gain[s];
            if (g == 0.0f) continue;
            const float *x = src[s];
            const int ch = src_ch[s], cl = src_l[s], cr = src_r[s];
            int avail = src_frames[s] - (int)off;
            if (avail > n) avail = n;
            for (int i = 0; i < avail; i++) {
                const float *fr = x + (size_t)(off + i) * ch;
                L[i] += (double)g * fr[cl];
                R[i] += (double)g * fr[cr];
            }
        }

        process_block(e, L, R, n);

        int base = 0;
        for (UInt32 b = 0; b < outOutputData->mNumberBuffers; b++) {
            AudioBuffer *ob = &outOutputData->mBuffers[b];
            const int nch = (int)ob->mNumberChannels;
            float *dst = (float *)ob->mData;
            if (!dst || nch == 0) { base += nch; continue; }
            for (int c = 0; c < nch; c++) {
                const int gc = base + c;
                float *d = dst + (size_t)off * nch + c;
                if (gc == stl && gc == str) {
                    for (int i = 0; i < n; i++) d[(size_t)i * nch] = (float)(0.5 * (L[i] + R[i]));
                } else if (gc == stl) {
                    for (int i = 0; i < n; i++) d[(size_t)i * nch] = (float)L[i];
                } else if (gc == str) {
                    for (int i = 0; i < n; i++) d[(size_t)i * nch] = (float)R[i];
                } else {
                    /* other channels (surround etc.) pass straight through */
                    for (int i = 0; i < n; i++) {
                        double acc = 0.0;
                        for (int s = 0; s < nin; s++) {
                            if (src_ch[s] != total_out || gain[s] == 0.0f) continue;
                            if ((int)off + i < src_frames[s]) acc += (double)gain[s] * src[s][(size_t)(off + i) * src_ch[s] + gc];
                        }
                        d[(size_t)i * nch] = (float)acc;
                    }
                }
            }
            base += nch;
        }
        off += (uint32_t)n;
    }

    atomic_fetch_add_explicit(&e->m_cb, 1u, memory_order_relaxed);
    if (frames > 0) {
        double ns = (double)(mach_absolute_time() - t0) * e->ticks_to_ns;
        double budget = (double)frames / e->sr * 1e9;
        double load = ns / budget;
        e->load_avg = e->load_avg * 0.9 + load * 0.1;
        atomic_store_explicit(&e->m_load, (float)e->load_avg, memory_order_relaxed);
    }
    return noErr;
}

void oeq_engine_read_meters(oeq_engine *e, oeq_meters *out) {
    out->input_peak[0] = atomic_exchange(&e->m_in[0], 0.0f);
    out->input_peak[1] = atomic_exchange(&e->m_in[1], 0.0f);
    out->output_peak[0] = atomic_exchange(&e->m_out[0], 0.0f);
    out->output_peak[1] = atomic_exchange(&e->m_out[1], 0.0f);
    out->limiter_gain_db = atomic_exchange(&e->m_gr, 0.0f);
    out->clip_count = atomic_exchange(&e->m_clip, 0u);
    out->callbacks = atomic_exchange(&e->m_cb, 0u);
    out->dsp_load = atomic_load(&e->m_load);
    out->sample_rate = e->sr;
    out->latency_frames = e->lim.L;
}

int32_t oeq_engine_latency_frames(const oeq_engine *e) { return e->lim.L; }

double oeq_engine_sample_rate(const oeq_engine *e) { return e->sr; }

uint64_t oeq_engine_read_analyzer(oeq_engine *e, int32_t which, float *dst, int32_t count) {
    if (count > OEQ_ANALYZER_SIZE) count = OEQ_ANALYZER_SIZE;
    if (count < 0) count = 0;
    uint64_t w = atomic_load_explicit(&e->ring_w, memory_order_acquire);
    const float *ring = which == 0 ? e->ring_pre : e->ring_post;
    uint64_t start = w - (uint64_t)count;
    for (int i = 0; i < count; i++) dst[i] = ring[(start + (uint64_t)i) & RING_MASK];
    return w;
}
