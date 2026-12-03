//
//  oeq_spatial.c
//  OpenEQ — 3D audio renderer. See oeq_spatial.h for the model.
//
//  Coordinates: x = right, y = up, z = forward, listener's head at the origin, metres.
//

#include "oeq_spatial.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define SP_TICK   32          /* geometry / smoothing update interval (samples) */
#define SP_C      343.0       /* speed of sound, m/s */
#define SP_A      0.0875      /* head radius, m */
#define SP_BASE   3.0         /* minimum delay (samples) so cubic interpolation never reads ahead */
#define SP_PINNA  0.5         /* pinna echo strength (1 = Brown & Duda's full values) */
#define SP_DEG    (M_PI / 180.0)

/* Brown & Duda pinna model: reflection coefficients and delay constants (samples at 44.1 kHz).
   The coefficients sum to zero, so the pinna never changes the level of low frequencies. */
static const double pin_rho[5] = { 0.5, -1.0, 0.5, -0.25, 0.25 };
static const double pin_A[5]   = { 1.0, 5.0, 5.0, 5.0, 5.0 };
static const double pin_B[5]   = { 2.0, 4.0, 7.0, 11.0, 13.0 };
static const double pin_D[5]   = { 1.0, 0.5, 0.5, 0.5, 0.5 };

/* Late reverb: mutually prime-ish delay lengths (ms at room scale 1) and orthogonal sign
   patterns for injecting the input and taking two decorrelated ear signals out. */
static const double fdn_ms[SP_FDN] = { 31.71, 37.11, 40.23, 44.79, 49.31, 53.83, 59.11, 63.73 };
static const double fdn_in[SP_FDN] = { 1, 1, -1, 1, -1, -1, 1, -1 };
static const double fdn_ol[SP_FDN] = { 1, -1, 1, -1, 1, -1, 1, -1 };
static const double fdn_or[SP_FDN] = { 1, 1, -1, -1, 1, 1, -1, -1 };

typedef struct { double x, y, z; } v3;

static inline double clampd(double x, double lo, double hi) { return x < lo ? lo : (x > hi ? hi : x); }

static int64_t pow2_at_least(double n) {
    int64_t p = 1;
    while ((double)p < n) p <<= 1;
    return p;
}

/* ------------------------------------------------------------------ buffers */

int oeq_spatial_alloc(oeq_spatial *s, double sample_rate) {
    oeq_spatial_free(s);
    s->sr = sample_rate;
    int64_t sl = pow2_at_least(0.32 * sample_rate + 64.0);        /* reflections up to ~300 ms */
    int64_t ll = pow2_at_least(0.064 * 2.0 * sample_rate + 64.0); /* longest reverb line */
    int fail = 0;
    for (int i = 0; i < 2; i++) if (!(s->src[i] = (double *)calloc((size_t)sl, sizeof(double)))) fail = 1;
    for (int i = 0; i < SP_FDN; i++) if (!(s->line[i] = (double *)calloc((size_t)ll, sizeof(double)))) fail = 1;
    if (fail) { oeq_spatial_free(s); return 0; }
    s->src_mask = sl - 1;
    s->line_mask = ll - 1;
    s->k_tick = 1.0 - exp(-(double)SP_TICK / (0.025 * sample_rate));
    s->clear_pos = -1;
    s->ok = 1;
    return 1;
}

void oeq_spatial_free(oeq_spatial *s) {
    for (int i = 0; i < 2; i++) { free(s->src[i]); s->src[i] = NULL; }
    for (int i = 0; i < SP_FDN; i++) { free(s->line[i]); s->line[i] = NULL; }
    s->ok = 0;
    s->mode = 0;
    s->mix = 0.0;
}

static void clear_small_state(oeq_spatial *s) {
    for (int k = 0; k < 2; k++)
        for (int e = 0; e < 2; e++) { s->path[k][e].x1 = 0.0; s->path[k][e].y1 = 0.0; }
    for (int q = 0; q < SP_FDN; q++) s->flp[q] = 0.0;
    s->er_lp[0] = s->er_lp[1] = 0.0;
    s->air_lp[0] = s->air_lp[1] = 0.0;
}

/* Clears the delay lines a chunk at a time (so the audio thread never stalls on a large memset).
   Returns 1 when everything is clean. */
static int clear_step(oeq_spatial *s, int64_t chunk) {
    const int64_t SL = s->src_mask + 1, LL = s->line_mask + 1, total = 2 * SL + SP_FDN * LL;
    while (s->clear_pos >= 0 && chunk > 0) {
        int64_t pos = s->clear_pos, off, len;
        double *buf;
        if (pos < 2 * SL) { buf = s->src[pos / SL]; off = pos % SL; len = SL - off; }
        else { int64_t q = pos - 2 * SL; buf = s->line[q / LL]; off = q % LL; len = LL - off; }
        if (len > chunk) len = chunk;
        memset(buf + off, 0, (size_t)len * sizeof(double));
        s->clear_pos += len;
        chunk -= len;
        if (s->clear_pos >= total) s->clear_pos = -1;
    }
    return s->clear_pos < 0;
}

/* ------------------------------------------------------------------ head model */

/* World direction -> head coordinates (undo yaw, then pitch, then roll). */
static v3 to_head(v3 d, const double o[3]) {
    const double cy = cos(o[0]), sy = sin(o[0]);
    v3 a = { cy * d.x - sy * d.z, d.y, sy * d.x + cy * d.z };
    const double cp = cos(o[1]), sp = sin(o[1]);
    v3 b = { a.x, cp * a.y - sp * a.z, sp * a.y + cp * a.z };
    const double cr = cos(o[2]), sr = sin(o[2]);
    v3 c = { cr * b.x - sr * b.y, sr * b.x + cr * b.y, b.z };
    return c;
}

/* Arrival delay at an ear (Woodworth / Brown & Duda), inc = angle between the source direction
   and the ear's outward axis. 0 when the source faces the ear, a/c*(1 + pi/2) when opposite. */
static double ear_delay(double inc, double sr) {
    double t = inc < M_PI_2 ? 1.0 - cos(inc) : 1.0 + (inc - M_PI_2);
    return t * (SP_A / SP_C) * sr;
}

/* Head-shadow high-frequency gain: x2 (+6 dB) facing the source, x0.1 (-20 dB) at 150 deg. */
static double shadow_alpha(double inc) {
    return 1.05 + 0.95 * cos(inc * (180.0 / 150.0));
}

/* One-pole / one-zero head-shadow filter H(s) = (1 + a s / 2w0) / (1 + s / 2w0), bilinear.
   beta = sr * a / c. Unity gain at DC, alpha at Nyquist. */
static void shadow_coefs(sp_path *P, double beta) {
    const double ab = P->alpha * beta, inv = 1.0 / (1.0 + beta);
    P->b0 = (1.0 + ab) * inv;
    P->b1 = (1.0 - ab) * inv;
    P->a1 = (1.0 - beta) * inv;
}

static double lp_coef(double fc, double sr) {
    if (fc >= 0.45 * sr) return 0.0;
    return exp(-2.0 * M_PI * fc / sr);
}

/* ------------------------------------------------------------------ geometry -> targets */

static void compute_targets(oeq_spatial *s, const double o[3]) {
    const double sr = s->sr;
    const int binaural = s->mode == 1;
    const double az = s->az * SP_DEG, el = s->el * SP_DEG, r = s->dist;
    const double smax = (double)(s->src_mask + 1) - 8.0;

    v3 pos[2];
    for (int k = 0; k < 2; k++) {
        const double a = k == 0 ? -az : az;
        pos[k] = (v3){ r * cos(el) * sin(a), r * sin(el), r * cos(el) * cos(a) };
    }
    const double dist_att = pow(1.0 / (r > 1.0 ? r : 1.0), 0.7);

    /* direct paths */
    for (int k = 0; k < 2; k++) {
        v3 d = { pos[k].x / r, pos[k].y / r, pos[k].z / r };
        v3 h = binaural ? to_head(d, o) : d;
        const double lat = asin(clampd(h.x, -1.0, 1.0));
        double pol = atan2(h.y, h.z) / SP_DEG;          /* 0 front, 90 above, +-180 behind */
        if (pol > 90.0) pol = 180.0 - pol;
        else if (pol < -90.0) pol = -180.0 - pol;
        for (int e = 0; e < 2; e++) {
            sp_path *P = &s->path[k][e];
            const double ex = e == 0 ? -1.0 : 1.0;
            const double inc = acos(clampd(h.x * ex, -1.0, 1.0));
            P->d_t = SP_BASE + ear_delay(inc, sr);
            P->alpha_t = shadow_alpha(inc);
            for (int j = 0; j < 5; j++)
                P->pd_t[j] = (pin_A[j] * cos(0.5 * lat) * sin(pin_D[j] * (90.0 - pol) * SP_DEG) + pin_B[j]) * sr / 44100.0;
        }
    }

    /* early reflections: first-order images in a shoebox room that always contains the speakers */
    const double s2 = s->room * s->room;
    const double W = 3.5 + 21.5 * s2, D = 4.5 + 27.5 * s2, H = 2.5 + 9.5 * s2;
    const double maxx = fmax(fabs(pos[0].x), fabs(pos[1].x));
    const double maxz = fmax(pos[0].z, pos[1].z);
    const double maxy = fmax(pos[0].y, pos[1].y), miny = fmin(pos[0].y, pos[1].y);
    const double xw = fmax(0.5 * W, maxx + 0.6);
    const double zf = fmax(0.4 * D, maxz + 0.6);
    const double zb = fmax(D - zf, 1.0);
    const double yf = fmin(-1.2, miny - 0.3);
    const double yc = fmax(H - 1.2, maxy + 0.5);
    const double rho = sqrt(1.0 - (0.12 + 0.55 * s->damping));
    double er_energy = 0.0;
    for (int k = 0; k < 2; k++) {
        const v3 S = pos[k];
        const v3 img[SP_REFL] = {
            { -2.0 * xw - S.x, S.y, S.z }, { 2.0 * xw - S.x, S.y, S.z },
            { S.x, S.y, 2.0 * zf - S.z },  { S.x, S.y, -2.0 * zb - S.z },
            { S.x, 2.0 * yf - S.y, S.z },  { S.x, 2.0 * yc - S.y, S.z },
        };
        const double wall[SP_REFL] = { rho, rho, rho, rho, 0.8 * rho, rho };
        for (int j = 0; j < SP_REFL; j++) {
            const v3 v = img[j];
            const double di = sqrt(v.x * v.x + v.y * v.y + v.z * v.z);
            const double extra = (di - r) / SP_C * sr;
            const double g = wall[j] * r / di * s->amount;
            er_energy += g * g;
            const v3 d = { v.x / di, v.y / di, v.z / di };
            if (binaural) {
                const v3 h = to_head(d, o);
                for (int e = 0; e < 2; e++) {
                    const double inc = acos(clampd(h.x * (e == 0 ? -1.0 : 1.0), -1.0, 1.0));
                    const double a = shadow_alpha(inc);
                    sp_tap *T = &s->tap[k][j][e];
                    T->d_t = fmin(SP_BASE + extra + ear_delay(inc, sr), smax);
                    T->g_t = g * sqrt(0.5 * (1.0 + a * a));
                }
            } else {
                const double p = (clampd(atan2(d.x, d.z), -M_PI_2, M_PI_2) + M_PI_2) / M_PI;
                s->tap[k][j][0].d_t = s->tap[k][j][1].d_t = fmin(SP_BASE + extra, smax);
                s->tap[k][j][0].g_t = g * cos(p * M_PI_2);
                s->tap[k][j][1].g_t = g * sin(p * M_PI_2);
            }
        }
    }
    er_energy *= 0.5;
    s->er_c_t = lp_coef(1000.0 + 13000.0 * (1.0 - 0.75 * s->damping), sr);
    s->air_c_t = binaural ? lp_coef(22000.0 / (1.0 + r / 6.0), sr) : 0.0;

    /* late reverb */
    const double scale = 0.35 + 1.65 * s->room;
    const double rt60 = (0.25 + 3.0 * pow(s->room, 1.5)) * (1.0 - 0.35 * s->damping);
    double g2 = 0.0;
    for (int q = 0; q < SP_FDN; q++) {
        s->fd_t[q] = fdn_ms[q] * scale * 1e-3 * sr;
        s->fg_t[q] = pow(10.0, -3.0 * s->fd_t[q] / (rt60 * sr));
        g2 += s->fg_t[q] * s->fg_t[q];
    }
    s->fnorm_t = sqrt((1.0 - g2 / SP_FDN) / SP_FDN);
    s->fdamp_t = lp_coef(1500.0 + 14000.0 * (1.0 - 0.85 * s->damping), sr);
    s->predelay_t = SP_BASE + (0.008 + 0.035 * s->room) * sr;

    /* levels: farther speakers are quieter relative to the room; the total is kept roughly
       constant so moving speakers or growing the room doesn't change the loudness much */
    const double rev = 0.32 * s->amount;
    const double total = dist_att * dist_att * (1.0 + er_energy) + rev * rev;
    const double makeup = fmin(3.0, 1.0 / sqrt(total));
    const double norm = binaural ? 0.5 : 1.0;   /* each speaker reaches both ears */
    s->g_dir_t = dist_att * makeup * norm;
    s->g_er_t = dist_att * makeup * norm;
    s->g_rev_t = rev * makeup;
}

static void snap_to_targets(oeq_spatial *s) {
    const double beta = s->sr * SP_A / SP_C;
    for (int k = 0; k < 2; k++)
        for (int e = 0; e < 2; e++) {
            sp_path *P = &s->path[k][e];
            P->d = P->d_t;
            P->alpha = P->alpha_t;
            memcpy(P->pd, P->pd_t, sizeof(P->pd));
            shadow_coefs(P, beta);
        }
    for (int k = 0; k < 2; k++)
        for (int j = 0; j < SP_REFL; j++)
            for (int e = 0; e < 2; e++) { sp_tap *T = &s->tap[k][j][e]; T->d = T->d_t; T->g = T->g_t; }
    for (int q = 0; q < SP_FDN; q++) { s->fd[q] = s->fd_t[q]; s->fg[q] = s->fg_t[q]; }
    s->fdamp = s->fdamp_t; s->fnorm = s->fnorm_t; s->predelay = s->predelay_t;
    s->er_c = s->er_c_t; s->air_c = s->air_c_t;
    s->g_dir = s->g_dir_t; s->g_er = s->g_er_t; s->g_rev = s->g_rev_t;
}

/* ------------------------------------------------------------------ settings */

void oeq_spatial_set(oeq_spatial *s, const oeq_params *p) {
    int want = p->spatial_mode;
    if (want < 0 || want > 2 || !s->ok) want = 0;
    const double az = clampd(p->spatial_azimuth_deg, 0.0, 90.0);
    const double el = clampd(p->spatial_elevation_deg, -40.0, 60.0);
    const double dist = clampd(p->spatial_distance_m, 0.3, 20.0);
    const double room = clampd(p->spatial_room_size, 0.0, 1.0);
    const double amount = clampd(p->spatial_room_amount, 0.0, 1.0);
    const double damping = clampd(p->spatial_damping, 0.0, 1.0);
    const int tracking = p->spatial_head_tracking ? 1 : 0;
    if (az != s->az || el != s->el || dist != s->dist || room != s->room || amount != s->amount ||
        damping != s->damping || tracking != s->tracking)
        s->dirty = 1;
    s->az = az; s->el = el; s->dist = dist; s->room = room; s->amount = amount; s->damping = damping;
    s->tracking = tracking;
    s->want = want;
}

void oeq_spatial_reset(oeq_spatial *s) {
    if (!s->ok) return;
    for (int i = 0; i < 2; i++) memset(s->src[i], 0, (size_t)(s->src_mask + 1) * sizeof(double));
    for (int i = 0; i < SP_FDN; i++) memset(s->line[i], 0, (size_t)(s->line_mask + 1) * sizeof(double));
    s->src_n = 0;
    s->line_n = 0;
    s->clear_pos = -1;
    clear_small_state(s);
    s->mode = s->want;
    s->mix = s->mode ? 1.0 : 0.0;
    memset(s->last_orient, 0, sizeof(s->last_orient));
    if (s->mode) {
        compute_targets(s, s->last_orient);
        snap_to_targets(s);
    }
    s->dirty = 0;
}

int oeq_spatial_active(const oeq_spatial *s) {
    return s->ok && (s->mode != 0 || s->want != 0 || s->mix > 0.0 || s->clear_pos >= 0);
}

/* ------------------------------------------------------------------ rendering */

static inline double rd_lin(const double *buf, int64_t mask, int64_t n, double d) {
    const double p = (double)n - d;
    const double fl = floor(p);
    const int64_t i = (int64_t)fl;
    const double f = p - fl;
    const double a = buf[i & mask], b = buf[(i + 1) & mask];
    return a + (b - a) * f;
}

static inline double rd_cub(const double *buf, int64_t mask, int64_t n, double d) {
    const double p = (double)n - d;
    const double fl = floor(p);
    const int64_t i = (int64_t)fl;
    const double f = p - fl;
    const double xm1 = buf[(i - 1) & mask], x0 = buf[i & mask], x1 = buf[(i + 1) & mask], x2 = buf[(i + 2) & mask];
    const double c1 = 0.5 * (x1 - xm1);
    const double c2 = xm1 - 2.5 * x0 + 2.0 * x1 - 0.5 * x2;
    const double c3 = 0.5 * (x2 - xm1) + 1.5 * (x0 - x1);
    return ((c3 * f + c2) * f + c1) * f + x0;
}

static inline void hadamard8(double *v) {
    for (int h = 1; h < SP_FDN; h <<= 1)
        for (int i = 0; i < SP_FDN; i += h << 1)
            for (int j = i; j < i + h; j++) {
                const double a = v[j], b = v[j + h];
                v[j] = a + b;
                v[j + h] = a - b;
            }
    for (int i = 0; i < SP_FDN; i++) v[i] *= 0.35355339059327373; /* 1/sqrt(8): orthonormal */
}

static void render(oeq_spatial *s, double *L, double *R, int m, const double o[3]) {
    if (s->dirty || o[0] != s->last_orient[0] || o[1] != s->last_orient[1] || o[2] != s->last_orient[2]) {
        compute_targets(s, o);
        memcpy(s->last_orient, o, sizeof(s->last_orient));
        s->dirty = 0;
    }

    /* advance the smoothed values one tick; delays additionally glide per sample */
    const double k = s->k_tick, inv_m = 1.0 / (double)m;
    const double beta = s->sr * SP_A / SP_C;
    double p0[2][2], ps[2][2];
    for (int a = 0; a < 2; a++)
        for (int e = 0; e < 2; e++) {
            sp_path *P = &s->path[a][e];
            p0[a][e] = P->d;
            P->d += (P->d_t - P->d) * k;
            ps[a][e] = (P->d - p0[a][e]) * inv_m;
            P->alpha += (P->alpha_t - P->alpha) * k;
            shadow_coefs(P, beta);
            for (int j = 0; j < 5; j++) P->pd[j] += (P->pd_t[j] - P->pd[j]) * k;
        }
    double t0[2][SP_REFL][2], ts[2][SP_REFL][2];
    for (int a = 0; a < 2; a++)
        for (int j = 0; j < SP_REFL; j++)
            for (int e = 0; e < 2; e++) {
                sp_tap *T = &s->tap[a][j][e];
                t0[a][j][e] = T->d;
                T->d += (T->d_t - T->d) * k;
                ts[a][j][e] = (T->d - t0[a][j][e]) * inv_m;
                T->g += (T->g_t - T->g) * k;
            }
    double f0[SP_FDN], fs[SP_FDN];
    for (int q = 0; q < SP_FDN; q++) {
        f0[q] = s->fd[q];
        s->fd[q] += (s->fd_t[q] - s->fd[q]) * k;
        fs[q] = (s->fd[q] - f0[q]) * inv_m;
        s->fg[q] += (s->fg_t[q] - s->fg[q]) * k;
    }
    const double pd0 = s->predelay;
    s->predelay += (s->predelay_t - s->predelay) * k;
    const double pds = (s->predelay - pd0) * inv_m;
    s->fdamp += (s->fdamp_t - s->fdamp) * k;
    s->fnorm += (s->fnorm_t - s->fnorm) * k;
    s->er_c += (s->er_c_t - s->er_c) * k;
    s->air_c += (s->air_c_t - s->air_c) * k;
    s->g_dir += (s->g_dir_t - s->g_dir) * k;
    s->g_er += (s->g_er_t - s->g_er) * k;
    s->g_rev += (s->g_rev_t - s->g_rev) * k;

    const int binaural = s->mode == 1;
    const int64_t smask = s->src_mask, lmask = s->line_mask;
    const double fdamp = s->fdamp, fnorm = s->fnorm, er_c = s->er_c, air_c = s->air_c;
    const double g_dir = s->g_dir, g_er = s->g_er, g_rev = s->g_rev;

    for (int i = 0; i < m; i++) {
        const double fi = (double)(i + 1);
        const double xl = L[i], xr = R[i];
        const int64_t n0 = s->src_n;
        s->src[0][n0 & smask] = xl;
        s->src[1][n0 & smask] = xr;
        s->src_n = n0 + 1;

        /* direct sound */
        double ear[2];
        if (binaural) {
            ear[0] = ear[1] = 0.0;
            for (int a = 0; a < 2; a++) {
                const double *buf = s->src[a];
                for (int e = 0; e < 2; e++) {
                    sp_path *P = &s->path[a][e];
                    const double d = p0[a][e] + ps[a][e] * fi;
                    double v = rd_cub(buf, smask, n0, d);
                    for (int j = 0; j < 5; j++) v += SP_PINNA * pin_rho[j] * rd_lin(buf, smask, n0, d + P->pd[j]);
                    const double y = P->b0 * v + P->b1 * P->x1 - P->a1 * P->y1;
                    P->x1 = v;
                    P->y1 = y;
                    ear[e] += y;
                }
            }
            for (int e = 0; e < 2; e++) {
                s->air_lp[e] = ear[e] + (s->air_lp[e] - ear[e]) * air_c;
                ear[e] = s->air_lp[e];
            }
        } else {
            ear[0] = xl;   /* speakers: the real speakers are the direct sound */
            ear[1] = xr;
        }

        /* early reflections */
        double er[2] = { 0.0, 0.0 };
        for (int a = 0; a < 2; a++) {
            const double *buf = s->src[a];
            for (int j = 0; j < SP_REFL; j++)
                for (int e = 0; e < 2; e++) {
                    const sp_tap *T = &s->tap[a][j][e];
                    er[e] += T->g * rd_lin(buf, smask, n0, t0[a][j][e] + ts[a][j][e] * fi);
                }
        }
        for (int e = 0; e < 2; e++) s->er_lp[e] = er[e] + (s->er_lp[e] - er[e]) * er_c;

        /* late reverb (feedback delay network) */
        const double pdl = pd0 + pds * fi;
        const double in_l = rd_lin(s->src[0], smask, n0, pdl), in_r = rd_lin(s->src[1], smask, n0, pdl);
        const int64_t ln = s->line_n;
        double out[SP_FDN], fb[SP_FDN];
        for (int q = 0; q < SP_FDN; q++) {
            const double d = f0[q] + fs[q] * fi;
            out[q] = rd_lin(s->line[q], lmask, ln - 1, d - 1.0);
            s->flp[q] = out[q] + (s->flp[q] - out[q]) * fdamp;
            fb[q] = s->fg[q] * s->flp[q];
        }
        hadamard8(fb);
        double rl = 0.0, rr = 0.0;
        for (int q = 0; q < SP_FDN; q++) {
            s->line[q][ln & lmask] = fb[q] + fdn_in[q] * ((q & 1) ? in_r : in_l);
            rl += fdn_ol[q] * out[q];
            rr += fdn_or[q] * out[q];
        }
        s->line_n = ln + 1;

        L[i] = g_dir * ear[0] + g_er * s->er_lp[0] + g_rev * fnorm * rl;
        R[i] = g_dir * ear[1] + g_er * s->er_lp[1] + g_rev * fnorm * rr;
    }
}

void oeq_spatial_run(oeq_spatial *s, double *L, double *R, double *dry_l, double *dry_r,
                     int n, const double orient[3], double ramp_step) {
    if (!s->ok) return;
    static const double still[3] = { 0.0, 0.0, 0.0 };

    /* mode changes go through silence: fade out, clear the room, fade the new mode in */
    if (s->mode != s->want && s->mix <= 0.0) {
        if (s->mode != 0) {
            s->mode = 0;
            s->clear_pos = 0;
            clear_small_state(s);
        }
        if (s->clear_pos >= 0 && !clear_step(s, 65536)) return;
        if (s->want == 0) return;
        s->mode = s->want;
        s->src_n = 0;
        s->line_n = 0;
        compute_targets(s, s->tracking && s->mode == 1 ? orient : still);
        memcpy(s->last_orient, s->tracking && s->mode == 1 ? orient : still, sizeof(s->last_orient));
        s->dirty = 0;
        snap_to_targets(s);
    }
    if (s->mode == 0) {
        if (s->clear_pos >= 0) clear_step(s, 65536);
        return;
    }

    const double target = s->mode == s->want ? 1.0 : 0.0;
    memcpy(dry_l, L, sizeof(double) * (size_t)n);
    memcpy(dry_r, R, sizeof(double) * (size_t)n);
    const double *o = s->tracking && s->mode == 1 ? orient : still;
    for (int off = 0; off < n; off += SP_TICK) {
        const int m = n - off < SP_TICK ? n - off : SP_TICK;
        render(s, L + off, R + off, m, o);
    }
    double mix = s->mix;
    for (int i = 0; i < n; i++) {
        if (mix < target) { mix += ramp_step; if (mix > target) mix = target; }
        else if (mix > target) { mix -= ramp_step; if (mix < target) mix = target; }
        if (mix < 1.0) {
            L[i] = dry_l[i] + (L[i] - dry_l[i]) * mix;
            R[i] = dry_r[i] + (R[i] - dry_r[i]) * mix;
        }
    }
    s->mix = mix;
}
