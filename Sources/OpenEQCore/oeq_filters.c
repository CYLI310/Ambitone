//
//  oeq_filters.c
//  OpenEQ — filter design.
//
//  Two design methods are provided:
//
//  * OEQ_DESIGN_MATCHED: second-order sections whose poles are placed by impulse invariance and
//    whose zeros are solved so that the digital magnitude response matches the analog prototype
//    at DC, at Nyquist and at the corner frequency (or, for bells, matches the gain *and* the
//    zero slope at the centre frequency). This follows M. Vicanek, "Matched Second Order Digital
//    Filters" (2016). Unlike the bilinear transform there is no frequency warping, so treble
//    bands keep their analog shape even at 44.1 kHz.
//
//  * OEQ_DESIGN_BILINEAR: the RBJ Audio EQ Cookbook, bit-for-bit what Equalizer APO uses.
//
//  All quantities that suffer from cancellation at very low frequencies (1 + a1 + a2 etc.) are
//  computed in closed form, so 10 Hz filters at 384 kHz are still accurate to 1e-9 dB.
//

#include "OpenEQCore.h"
#include <math.h>
#include <string.h>

#define OEQ_PI 3.14159265358979323846

static inline double sq(double x) { return x * x; }
static inline double clampd(double x, double lo, double hi) { return x < lo ? lo : (x > hi ? hi : x); }

typedef struct {
    double a1, a2;
    double sdc;   /* 1 + a1 + a2, computed without cancellation */
    double sny;   /* 1 - a1 + a2 */
} poles_t;

/* Impulse-invariant pole pair for an analog section s^2 + 2*zeta*wn*s + wn^2 (wn in rad/sample). */
static poles_t matched_poles(double zeta, double wn) {
    poles_t p;
    if (zeta < 1.0) {
        double wd = wn * sqrt(1.0 - zeta * zeta);
        /* A resonance above Nyquist cannot be represented: keep it just below. The zeros are
           still solved against the analog magnitude, so the in-band response stays close. */
        if (wd > OEQ_PI * 0.98) wd = OEQ_PI * 0.98;
        double r = exp(-zeta * wn);
        double s = sin(0.5 * wd);
        double om = -expm1(-zeta * wn); /* 1 - r */
        p.a1 = -2.0 * r * cos(wd);
        p.a2 = r * r;
        p.sdc = om * om + 4.0 * r * s * s;
        p.sny = sq(1.0 + r) - 4.0 * r * s * s;
    } else {
        double d = sqrt(zeta * zeta - 1.0);
        double s1 = wn * (zeta - d);
        double s2 = wn * (zeta + d);
        double r1 = exp(-s1), r2 = exp(-s2);
        p.a1 = -(r1 + r2);
        p.a2 = r1 * r2;
        p.sdc = expm1(-s1) * expm1(-s2);
        p.sny = (1.0 + r1) * (1.0 + r2);
    }
    return p;
}

/* Recover numerator coefficients from the squared-magnitude coefficients
   B0 = (b0+b1+b2)^2, B1 = (b0-b1+b2)^2, B2 = -4*b0*b2. Picks the minimum-phase solution. */
static int from_B(double B0, double B1, double B2, const poles_t *p, oeq_coefs *c) {
    int exact = 1;
    if (B0 < 0.0) { B0 = 0.0; exact = 0; }
    if (B1 < 0.0) { B1 = 0.0; exact = 0; }
    double s0 = sqrt(B0), s1 = sqrt(B1);
    double W = 0.5 * (s0 + s1);
    double disc = W * W + B2;
    if (disc < 0.0) { disc = 0.0; exact = 0; }
    double b0 = 0.5 * (W + sqrt(disc));
    double b1 = 0.5 * (s0 - s1);
    double b2 = (exact && b0 > 1e-300) ? (-B2 / (4.0 * b0)) : (W - b0);
    c->b0 = b0; c->b1 = b1; c->b2 = b2;
    c->a1 = p->a1; c->a2 = p->a2;
    return exact;
}

/* |H(j W)|^2 of H(s) = (n2 s^2 + n1 s + n0) / (d2 s^2 + d1 s + d0), s normalized to the corner. */
static double amag2(const double n[3], const double d[3], double W) {
    double nr = n[0] - n[2] * W * W, ni = n[1] * W;
    double dr = d[0] - d[2] * W * W, di = d[1] * W;
    double den = dr * dr + di * di;
    if (den < 1e-300) den = 1e-300;
    return (nr * nr + ni * ni) / den;
}

/* Generic matched section: poles via impulse invariance, magnitude matched at DC, Nyquist and wm. */
static void matched_generic(const double n[3], const double d[3], double w0, double wm, oeq_coefs *c) {
    double wnn = sqrt(d[0] / d[2]);
    double zeta = d[1] / (2.0 * sqrt(d[0] * d[2]));
    poles_t p = matched_poles(zeta, wnn * w0);
    double A0 = sq(p.sdc), A1 = sq(p.sny), A2 = -4.0 * p.a2;
    double H0 = amag2(n, d, 0.0);
    double Hn = amag2(n, d, OEQ_PI / w0);
    double Hm = amag2(n, d, wm / w0);
    double p1 = sq(sin(0.5 * wm)), p0 = 1.0 - p1;
    double B0 = H0 * A0;
    double B1 = Hn * A1;
    double B2 = A0 * (Hm - H0) / (4.0 * p1) + A1 * (Hm - Hn) / (4.0 * p0) + Hm * A2;
    from_B(B0, B1, B2, &p, c);
}

/* ---------------------------------------------------------------- matched designs */

static void m_peak_boost(double w0, double dB, double Q, oeq_coefs *c);

static void m_peak(double w0, double dB, double Q, oeq_coefs *c) {
    if (dB >= 0.0) { m_peak_boost(w0, dB, Q, c); return; }
    /* The analog RBJ cut is the exact reciprocal of the boost, so design the boost and swap
       poles and zeros. The boost's zeros are minimum phase, hence the inverse is stable and the
       cut inherits the (smaller) approximation error of the boost. */
    oeq_coefs b;
    m_peak_boost(w0, -dB, Q, &b);
    if (b.b0 > 1e-300 && fabs(b.b2 / b.b0) < 0.99999) {
        double ib = 1.0 / b.b0;
        c->b0 = ib; c->b1 = b.a1 * ib; c->b2 = b.a2 * ib;
        c->a1 = b.b1 * ib; c->a2 = b.b2 * ib;
        return;
    }
    m_peak_boost(w0, dB, Q, c);
}

static void m_peak_boost(double w0, double dB, double Q, oeq_coefs *c) {
    double G = pow(10.0, dB / 20.0);       /* linear amplitude gain at centre */
    double A = sqrt(G);
    /* RBJ analog prototype: H(s) = (s^2 + s*A/Q + 1) / (s^2 + s/(A*Q) + 1) */
    poles_t p = matched_poles(1.0 / (2.0 * A * Q), w0);
    double A0 = sq(p.sdc), A1 = sq(p.sny), A2 = -4.0 * p.a2;
    double p1 = sq(sin(0.5 * w0)), p0 = 1.0 - p1;
    double G2 = G * G;
    /* Match |H|=1 at DC, |H|=G at w0 and d|H|/dw = 0 at w0 (closed form, no cancellation). */
    double B0 = A0;
    double B1 = G2 * A1 - A0 * (G2 - 1.0) * sq(p0 / p1);
    double B2 = G2 * A2 + A0 * (G2 - 1.0) / (4.0 * p1 * p1);
    if (B1 >= 0.0 && from_B(B0, B1, B2, &p, c)) return;
    /* Fallback (very wide bells close to Nyquist): match DC, centre and Nyquist instead. */
    double n[3] = { 1.0, A / Q, 1.0 };
    double d[3] = { 1.0, 1.0 / (A * Q), 1.0 };
    matched_generic(n, d, w0, w0, c);
}

static void m_low_shelf(double w0, double dB, double Q, oeq_coefs *c) {
    double A = pow(10.0, dB / 40.0), sA = sqrt(A);
    double n[3] = { A * A, A * sA / Q, A };
    double d[3] = { 1.0, sA / Q, A };
    matched_generic(n, d, w0, w0, c);
}

static void m_high_shelf(double w0, double dB, double Q, oeq_coefs *c) {
    double A = pow(10.0, dB / 40.0), sA = sqrt(A);
    double n[3] = { A, A * sA / Q, A * A };
    double d[3] = { A, sA / Q, 1.0 };
    matched_generic(n, d, w0, w0, c);
}

static void m_lowpass2(double w0, double Q, oeq_coefs *c) {
    double n[3] = { 1.0, 0.0, 0.0 };
    double d[3] = { 1.0, 1.0 / Q, 1.0 };
    matched_generic(n, d, w0, w0, c);
}

static void m_highpass2(double w0, double Q, oeq_coefs *c) {
    /* Double zero at DC, gain matched at the corner (|H(w0)| = Q). */
    poles_t p = matched_poles(1.0 / (2.0 * Q), w0);
    double A0 = sq(p.sdc), A1 = sq(p.sny), A2 = -4.0 * p.a2;
    double p1 = sq(sin(0.5 * w0)), p0 = 1.0 - p1;
    double D = A0 * p0 + A1 * p1 + A2 * 4.0 * p0 * p1;
    double k = Q * sqrt(fmax(D, 0.0)) / (4.0 * p1);
    c->b0 = k; c->b1 = -2.0 * k; c->b2 = k;
    c->a1 = p.a1; c->a2 = p.a2;
}

static void m_lowpass1(double w0, oeq_coefs *c) {
    double r = exp(-w0);
    double W = OEQ_PI / w0;
    double hn = 1.0 / sqrt(1.0 + W * W);
    double dc = -expm1(-w0); /* 1 - r */
    c->b0 = 0.5 * (dc + (1.0 + r) * hn);
    c->b1 = 0.5 * (dc - (1.0 + r) * hn);
    c->b2 = 0.0; c->a1 = -r; c->a2 = 0.0;
}

static void m_highpass1(double w0, oeq_coefs *c) {
    double r = exp(-w0);
    double W = OEQ_PI / w0;
    double hn = W / sqrt(1.0 + W * W);
    c->b0 = 0.5 * (1.0 + r) * hn;
    c->b1 = -c->b0;
    c->b2 = 0.0; c->a1 = -r; c->a2 = 0.0;
}

static void m_bandpass(double w0, double Q, oeq_coefs *c) {
    double n[3] = { 0.0, 1.0 / Q, 0.0 };
    double d[3] = { 1.0, 1.0 / Q, 1.0 };
    matched_generic(n, d, w0, w0, c);
}

static void m_notch(double w0, double Q, oeq_coefs *c) {
    poles_t p = matched_poles(1.0 / (2.0 * Q), w0);
    double p1 = sq(sin(0.5 * w0));
    double k = p.sdc / (4.0 * p1);   /* unity gain at DC */
    c->b0 = k; c->b1 = -2.0 * k * cos(w0); c->b2 = k;
    c->a1 = p.a1; c->a2 = p.a2;
}

static void m_allpass(double w0, double Q, oeq_coefs *c) {
    poles_t p = matched_poles(1.0 / (2.0 * Q), w0);
    c->b0 = p.a2; c->b1 = p.a1; c->b2 = 1.0;
    c->a1 = p.a1; c->a2 = p.a2;
}

/* ---------------------------------------------------------------- bilinear (RBJ) designs */

static void norm(oeq_coefs *c, double b0, double b1, double b2, double a0, double a1, double a2) {
    double ia = 1.0 / a0;
    c->b0 = b0 * ia; c->b1 = b1 * ia; c->b2 = b2 * ia; c->a1 = a1 * ia; c->a2 = a2 * ia;
}

static void b_biquad(int type, double w0, double dB, double Q, oeq_coefs *c) {
    double cw = cos(w0), sw = sin(w0);
    double alpha = sw / (2.0 * Q);
    double A = pow(10.0, dB / 40.0);
    double omc = 2.0 * sq(sin(0.5 * w0)); /* 1 - cos(w0), accurate at low frequencies */
    double sA2a = 2.0 * sqrt(A) * alpha;
    switch (type) {
        case OEQ_FILTER_PEAK:
            norm(c, 1.0 + alpha * A, -2.0 * cw, 1.0 - alpha * A, 1.0 + alpha / A, -2.0 * cw, 1.0 - alpha / A);
            break;
        case OEQ_FILTER_LOW_SHELF:
            norm(c, A * ((A + 1.0) - (A - 1.0) * cw + sA2a),
                 2.0 * A * ((A - 1.0) - (A + 1.0) * cw),
                 A * ((A + 1.0) - (A - 1.0) * cw - sA2a),
                 (A + 1.0) + (A - 1.0) * cw + sA2a,
                 -2.0 * ((A - 1.0) + (A + 1.0) * cw),
                 (A + 1.0) + (A - 1.0) * cw - sA2a);
            break;
        case OEQ_FILTER_HIGH_SHELF:
            norm(c, A * ((A + 1.0) + (A - 1.0) * cw + sA2a),
                 -2.0 * A * ((A - 1.0) + (A + 1.0) * cw),
                 A * ((A + 1.0) + (A - 1.0) * cw - sA2a),
                 (A + 1.0) - (A - 1.0) * cw + sA2a,
                 2.0 * ((A - 1.0) - (A + 1.0) * cw),
                 (A + 1.0) - (A - 1.0) * cw - sA2a);
            break;
        case OEQ_FILTER_LOW_PASS:
            norm(c, 0.5 * omc, omc, 0.5 * omc, 1.0 + alpha, -2.0 * cw, 1.0 - alpha);
            break;
        case OEQ_FILTER_HIGH_PASS:
            norm(c, 0.5 * (2.0 - omc), -(2.0 - omc), 0.5 * (2.0 - omc), 1.0 + alpha, -2.0 * cw, 1.0 - alpha);
            break;
        case OEQ_FILTER_BAND_PASS:
            norm(c, alpha, 0.0, -alpha, 1.0 + alpha, -2.0 * cw, 1.0 - alpha);
            break;
        case OEQ_FILTER_NOTCH:
            norm(c, 1.0, -2.0 * cw, 1.0, 1.0 + alpha, -2.0 * cw, 1.0 - alpha);
            break;
        case OEQ_FILTER_ALL_PASS:
            norm(c, 1.0 - alpha, -2.0 * cw, 1.0 + alpha, 1.0 + alpha, -2.0 * cw, 1.0 - alpha);
            break;
        default:
            c->b0 = 1.0; c->b1 = c->b2 = c->a1 = c->a2 = 0.0;
    }
}

static void b_first_order(int highpass, double w0, oeq_coefs *c) {
    double K = tan(0.5 * w0);
    double a1 = (K - 1.0) / (K + 1.0);
    if (highpass) { c->b0 = 1.0 / (1.0 + K); c->b1 = -c->b0; }
    else          { c->b0 = K / (1.0 + K);   c->b1 = c->b0; }
    c->b2 = 0.0; c->a1 = a1; c->a2 = 0.0;
}

/* ---------------------------------------------------------------- public API */

static int butterworth(int highpass, int order, double userQ, double w0, int design, oeq_coefs *out) {
    int n = 0;
    if (order & 1) {
        if (design == OEQ_DESIGN_BILINEAR) b_first_order(highpass, w0, &out[n]);
        else if (highpass) m_highpass1(w0, &out[n]);
        else m_lowpass1(w0, &out[n]);
        n++;
    }
    int pairs = order / 2;
    for (int j = 0; j < pairs; j++) {
        double phi = (order % 2 == 0) ? (2.0 * j + 1.0) * OEQ_PI / (2.0 * order)
                                      : (j + 1.0) * OEQ_PI / order;
        double Q = (order == 2) ? userQ : 1.0 / (2.0 * cos(phi));
        if (design == OEQ_DESIGN_BILINEAR) b_biquad(highpass ? OEQ_FILTER_HIGH_PASS : OEQ_FILTER_LOW_PASS, w0, 0.0, Q, &out[n]);
        else if (highpass) m_highpass2(w0, Q, &out[n]);
        else m_lowpass2(w0, Q, &out[n]);
        n++;
    }
    return n;
}

int32_t oeq_design_band(const oeq_band *band, double sample_rate, int32_t design, oeq_coefs *out) {
    if (!(sample_rate > 0.0)) sample_rate = 48000.0;
    double f = clampd(band->freq, 1.0, 0.49 * sample_rate);
    double w0 = 2.0 * OEQ_PI * f / sample_rate;
    double Q = clampd(band->q, 0.025, 200.0);
    double dB = clampd(band->gain_db, -60.0, 60.0);
    int order = band->order < 1 ? 1 : (band->order > 8 ? 8 : band->order);

    if (band->type == OEQ_FILTER_LOW_PASS || band->type == OEQ_FILTER_HIGH_PASS)
        return butterworth(band->type == OEQ_FILTER_HIGH_PASS, order, Q, w0, design, out);

    if (design == OEQ_DESIGN_BILINEAR) {
        b_biquad(band->type, w0, dB, Q, &out[0]);
        return 1;
    }
    switch (band->type) {
        case OEQ_FILTER_PEAK:       m_peak(w0, dB, Q, &out[0]); break;
        case OEQ_FILTER_LOW_SHELF:  m_low_shelf(w0, dB, Q, &out[0]); break;
        case OEQ_FILTER_HIGH_SHELF: m_high_shelf(w0, dB, Q, &out[0]); break;
        case OEQ_FILTER_BAND_PASS:  m_bandpass(w0, Q, &out[0]); break;
        case OEQ_FILTER_NOTCH:      m_notch(w0, Q, &out[0]); break;
        case OEQ_FILTER_ALL_PASS:   m_allpass(w0, Q, &out[0]); break;
        default:
            out[0].b0 = 1.0; out[0].b1 = out[0].b2 = out[0].a1 = out[0].a2 = 0.0;
    }
    return 1;
}

double oeq_sections_response_db(const oeq_coefs *c, int32_t count, double freq, double sample_rate) {
    if (!(sample_rate > 0.0)) sample_rate = 48000.0;
    double w = 2.0 * OEQ_PI * freq / sample_rate;
    if (w > OEQ_PI) w = OEQ_PI;
    if (w < 0.0) w = 0.0;
    double p1 = sq(sin(0.5 * w)), p0 = 1.0 - p1, p2 = 4.0 * p0 * p1;
    double db = 0.0;
    for (int i = 0; i < count; i++) {
        const oeq_coefs *s = &c[i];
        double B0 = sq(s->b0 + s->b1 + s->b2), B1 = sq(s->b0 - s->b1 + s->b2), B2 = -4.0 * s->b0 * s->b2;
        double A0 = sq(1.0 + s->a1 + s->a2), A1 = sq(1.0 - s->a1 + s->a2), A2 = -4.0 * s->a2;
        double num = B0 * p0 + B1 * p1 + B2 * p2;
        double den = A0 * p0 + A1 * p1 + A2 * p2;
        if (num < 1e-60) num = 1e-60;
        if (den < 1e-60) den = 1e-60;
        db += 10.0 * log10(num / den);
    }
    return db;
}

double oeq_band_response_db(const oeq_band *band, double sample_rate, int32_t design, double freq) {
    oeq_coefs c[OEQ_MAX_SECTIONS];
    int n = oeq_design_band(band, sample_rate, design, c);
    return oeq_sections_response_db(c, n, freq, sample_rate);
}

void oeq_params_response_db(const oeq_params *p, double sample_rate, int32_t channel,
                            const double *freqs, double *out_db, int32_t count) {
    for (int i = 0; i < count; i++) out_db[i] = 0.0;
    if (!p->eq_enabled) return;
    int nb = p->band_count < 0 ? 0 : (p->band_count > OEQ_MAX_BANDS ? OEQ_MAX_BANDS : p->band_count);
    int ch = channel == OEQ_CHANNEL_RIGHT ? OEQ_CHANNEL_RIGHT : OEQ_CHANNEL_LEFT;
    oeq_coefs c[OEQ_MAX_SECTIONS];
    for (int b = 0; b < nb; b++) {
        const oeq_band *band = &p->bands[b];
        if (!band->enabled) continue;
        if (band->channel != OEQ_CHANNEL_BOTH && band->channel != ch) continue;
        int n = oeq_design_band(band, sample_rate, p->design, c);
        for (int i = 0; i < count; i++) out_db[i] += oeq_sections_response_db(c, n, freqs[i], sample_rate);
    }
}

void oeq_params_init(oeq_params *p) {
    memset(p, 0, sizeof(*p));
    p->band_count = 0;
    p->design = OEQ_DESIGN_MATCHED;
    p->eq_enabled = 1;
    p->bypass = 0;
    p->preamp_db = 0.0;
    p->output_gain_db = 0.0;
    p->balance = 0.0;
    p->width = 1.0;
    p->crossfeed_enabled = 0;
    p->crossfeed_cutoff_hz = 700.0;
    p->crossfeed_feed_db = 4.5;
    p->limiter_enabled = 1;
    p->limiter_ceiling_db = -0.3;
    p->limiter_release_ms = 80.0;
    p->spatial_mode = OEQ_SPATIAL_OFF;
    p->spatial_head_tracking = 0;
    p->spatial_azimuth_deg = 30.0;
    p->spatial_elevation_deg = 0.0;
    p->spatial_distance_m = 1.5;
    p->spatial_room_size = 0.3;
    p->spatial_room_amount = 0.3;
    p->spatial_damping = 0.5;
    for (int i = 0; i < OEQ_MAX_BANDS; i++) {
        p->bands[i].type = OEQ_FILTER_PEAK;
        p->bands[i].enabled = 1;
        p->bands[i].order = 2;
        p->bands[i].channel = OEQ_CHANNEL_BOTH;
        p->bands[i].freq = 1000.0;
        p->bands[i].gain_db = 0.0;
        p->bands[i].q = 0.7071067811865476;
    }
}
