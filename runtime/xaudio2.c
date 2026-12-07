/* XAudio2 2.5 (DirectX SDK August 2009) and XAPOFX 1.3 on CoreAudio.
 *
 * Classes (CoCreateInstance, ole32.c):
 *   CLSID_XAudio2 2.5            {4C9B6DDE-6809-46E6-A278-9B6A97588670}  IXAudio2 (call Initialize first)
 *   CLSID_AudioReverb 2.5        {D06DF0D0-8518-441E-822F-5451D5C595B8}  reverb effect (xreverb.c)
 *   CLSID_AudioVolumeMeter 2.5   {2139E6DA-C341-4774-9AC3-B4E026347F64}  volume meter effect
 * XAPOFX 1.3: CreateFX(REFCLSID, IUnknown **) (cdecl) makes FXEQ and FXEcho.
 *
 * Processing. The engine runs one processing pass for each quantum of 10 ms at the rate of the mastering voice,
 * on an audio thread of its own:
 *   1. OnProcessingPassStart for each engine callback, then OnVoiceProcessingPassStart(BytesRequired) for each
 *      started source voice that has a callback.
 *   2. Under the engine lock: source voices read their queued buffers (play region, loop region and count),
 *      convert the sample rate (4-point Hermite interpolation at rate * frequency ratio), then each voice runs
 *      its filter (state-variable filter, XAUDIO2_VOICE_USEFILTER), its effect chain, its volume and channel
 *      volumes, and adds its output through the output matrix (and the send filter, XAUDIO2_SEND_USEFILTER)
 *      A low-pass filter at XAUDIO2_MAX_FILTER_FREQUENCY with OneOverQ 1.0 does not change the signal: the
 *      XAudio2 documentation of XAUDIO2_FILTER_PARAMETERS states that these values are acoustically
 *      equivalent to no filter.
 *      into each destination voice. Each voice processes rate / 100 frames in each pass; the output of a
 *      source voice is at the rate of its destinations, and a submix voice whose destinations have another
 *      rate converts its output to that rate (4-point Hermite interpolation with an exact integer phase).
 *      Submix voices run in the order of their processing stage. The mastering
 *      voice output goes to the device: down-mixed to the channels of the device, then to a CoreAudio output
 *      unit through a ring buffer. The audio thread keeps the I/O buffer of the device plus 2 quanta queued
 *      (at least 3 quanta), so that a device with a large buffer (for example Bluetooth headphones) does not
 *      run out of audio. The audio thread has the user-interactive quality of service, and an underrun of
 *      the device writes a log line (at most one line in 5 s).
 *   3. Without the lock, the buffer and stream events of the pass are delivered (OnBufferStart, OnBufferEnd,
 *      OnLoopEnd, OnStreamEnd), then OnVoiceProcessingPassEnd and OnProcessingPassEnd.
 * The audio thread holds the pass lock for the whole pass. DestroyVoice and the last Release of the engine take
 * the pass lock, so they wait until the current pass and its callbacks are complete.
 *
 * Operation sets: a method that gets an OperationSet other than XAUDIO2_COMMIT_NOW keeps the change until
 * CommitChanges(OperationSet) or CommitChanges(XAUDIO2_COMMIT_ALL). Committed changes apply between passes.
 *
 * Limits of this implementation (each gives an explicit error and a log line):
 *   - at most 8 channels for a voice (XAudio2 permits 64);
 *   - source formats: PCM (8, 16, 24, 32 bit) and IEEE float (32 bit), as WAVEFORMATEX or
 *     WAVEFORMATEXTENSIBLE; xWMA and other formats give XAUDIO2_E_INVALID_CALL;
 *   - submix and mastering voices: a sample rate that is a multiple of 100 Hz (a whole number of frames in
 *     each 10 ms quantum);
 *   - effects: the reverb and the volume meter of XAudio2, and FXEQ and FXEcho of XAPOFX; an effect that the
 *     game implements itself (its own XAPO) gives XAUDIO2_E_INVALID_CALL;
 *   - one mastering voice for each engine.
 * Headless runs (SING_HEADLESS=1) use a null device: one device, "Headless null output", stereo; the passes
 * run at real time and the output is discarded.
 * Every structure is #pragma pack(1) in xaudio2.h; with 32-bit pointers that is also the natural layout. */
#include "com32.h"
#include "com.h"
#include <math.h>
#include <time.h>
#include <pthread/qos.h>
#include <dispatch/dispatch.h>
#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>

#define XAUDIO2_E_INVALID_CALL 0x88960001u
#define XAUDIO2_E_DEVICE_INVALIDATED 0x88960004u
#define CLASS_E_CLASSNOTAVAILABLE 0x80040111u

#define XAUDIO2_COMMIT_NOW 0u
#define XAUDIO2_DEBUG_ENGINE 0x1u
#define XAUDIO2_VOICE_NOPITCH 0x2u
#define XAUDIO2_VOICE_NOSRC 0x4u
#define XAUDIO2_VOICE_USEFILTER 0x8u
#define XAUDIO2_VOICE_MUSIC 0x10u
#define XAUDIO2_PLAY_TAILS 0x20u
#define XAUDIO2_END_OF_STREAM 0x40u
#define XAUDIO2_SEND_USEFILTER 0x80u
#define XAUDIO2_LOOP_INFINITE 255u
#define XAUDIO2_MAX_LOOP_COUNT 254u
#define XAUDIO2_MAX_QUEUED_BUFFERS 64
#define XAUDIO2_MAX_BUFFER_BYTES 0x80000000u
#define XAUDIO2_MIN_SAMPLE_RATE 1000u
#define XAUDIO2_MAX_SAMPLE_RATE 200000u
#define XAUDIO2_MAX_VOLUME_LEVEL 16777216.0f
#define XAUDIO2_MIN_FREQ_RATIO (1.0f / 1024.0f)
#define XAUDIO2_MAX_FREQ_RATIO 1024.0f
#define XAUDIO2_MAX_FILTER_ONEOVERQ 1.5f
#define XAUDIO2_MAX_FILTER_FREQUENCY 1.0f
#define XAUDIO2_MAX_PROCESSING_STAGE 0xFFFFFFFFu

#define IID_IXAUDIO2_25 "{8BCF1F58-9FE7-4583-8AC6-E2ADC465C8BB}"
#define CLSID_XAUDIO2_25 "{4C9B6DDE-6809-46E6-A278-9B6A97588670}"
#define CLSID_REVERB_25 "{D06DF0D0-8518-441E-822F-5451D5C595B8}"
#define CLSID_METER_25 "{2139E6DA-C341-4774-9AC3-B4E026347F64}"
#define CLSID_FXEQ_13 "{A90BC001-E897-E897-7439-435500000000}"
#define CLSID_FXLIMITER_13 "{A90BC001-E897-E897-7439-435500000001}"
#define CLSID_FXREVERB_13 "{A90BC001-E897-E897-7439-435500000002}"
#define CLSID_FXECHO_13 "{A90BC001-E897-E897-7439-435500000003}"

#define MAXCH 8
#define MAXSEND 16
#define MAXFX 8
#define MAXVOICES 1024
#define MAXOPS 65536
#define MAXCB 64
#define QMAX (XAUDIO2_MAX_SAMPLE_RATE / 100)   /* frames in the longest quantum */
#define MIX_RATE 48000u                        /* the rate in the device details */

/* xreverb.c */
typedef struct XReverb XReverb;
XReverb *xreverb_new(float rate);
void xreverb_set(XReverb *r, const void *params);
void xreverb_get(const XReverb *r, void *params);
void xreverb_process(XReverb *r, const float *in, int in_ch, float *out, int out_ch, int n);
void xreverb_free(XReverb *r);

extern bool rt_headless;

/* ------------------------------------------------------------------ effects */
enum { FX_REVERB = 1, FX_METER, FX_EQ, FX_ECHO };
typedef struct Fx { ComObj base; int kind; struct Voice *owner; } Fx;   /* owner: the voice whose chain has it */

typedef struct { float f[12]; } EqParams;              /* FXEQ_PARAMETERS: (FrequencyCenter, Gain, Bandwidth) x 4 */
typedef struct { float wet, feedback, delay; } EchoParams;   /* FXECHO_PARAMETERS */
typedef struct { double b0, b1, b2, a1, a2; } Biquad;
typedef struct { EqParams p; Biquad bq[4]; double z[4][MAXCH][2]; } EqState;
typedef struct { EchoParams p; float *line; uint32_t len, pos, delay; } EchoState;
typedef struct { float peak[MAXCH], rms[MAXCH]; } MeterState;
#define ECHO_MAX_MS 2000.0f

typedef struct {
    Fx *fx;
    int enabled;
    uint32_t in_ch, out_ch, rate;
    union { XReverb *reverb; EqState *eq; EchoState *echo; MeterState *meter; void *any; } s;
} Slot;

/* ------------------------------------------------------------------ voices */
typedef struct { uint32_t type; float freq, oneoverq; } FiltP;   /* XAUDIO2_FILTER_PARAMETERS */
typedef struct { float low[MAXCH], band[MAXCH]; } Svf;
typedef struct Voice Voice;
typedef struct {
    Voice *dst;
    uint32_t flags;
    float mat[MAXCH * MAXCH];   /* [destination channel][source channel] */
    FiltP filt;
    Svf st;
} Send;
typedef struct { uint32_t flags, data, play_begin, play_end, loop_begin, loop_end, loop_count, ctx; } Buf;
enum { V_SOURCE, V_SUBMIX, V_MASTER };
typedef struct Engine Engine;
struct Voice {
    ComObj base;
    Engine *e;
    int kind;
    uint32_t flags, in_ch, rate, stage, out_ch;
    FiltP filt; Svf fst;
    Slot fx[MAXFX]; int nfx;
    float volume, chvol[MAXCH];
    Send send[MAXSEND]; int nsend;
    float *bus;                       /* submix and mastering voices: in_ch x frames */
    uint32_t frames;                  /* submix and mastering voices: rate / 100 */
    float rtail[4][MAXCH]; uint64_t rphase;   /* submix voices: output rate conversion */
    /* source voices */
    uint32_t tag, bits, align, is_float;
    float ratio, max_ratio;
    uint32_t callback;
    int started, tails;
    Buf q[XAUDIO2_MAX_QUEUED_BUFFERS]; int nq;
    int cur_started; uint32_t cur, loops_left;
    uint32_t *flushed; int nflushed, capflushed;   /* contexts for OnBufferEnd in the next pass */
    uint64_t played;
    float hist[4][MAXCH]; double frac; int primed;
};

/* ------------------------------------------------------------------ operation sets */
enum { OP_START, OP_STOP, OP_VOLUME, OP_CHVOL, OP_MATRIX, OP_FILTER, OP_OFILTER, OP_FXENABLE, OP_FXDISABLE,
       OP_FXPARAMS, OP_RATIO, OP_EXITLOOP };
typedef struct { uint32_t set; int kind; Voice *v, *dst; const void *fx; uint32_t a; float f; void *data; uint32_t size; } Op;

typedef struct { uint32_t cb; int kind; uint32_t arg; } Ev;   /* kind: callback vtable slot */
enum { CB_PASS_START = 0, CB_PASS_END = 1, CB_STREAM_END = 2, CB_BUFFER_START = 3, CB_BUFFER_END = 4, CB_LOOP_END = 5 };

/* ------------------------------------------------------------------ the engine */
typedef struct { char uid[256], name[256]; AudioDeviceID id; uint32_t channels; } Dev;
struct Engine {
    ComObj base;
    pthread_mutex_t mu;       /* voices, queues, parameters, operations */
    pthread_mutex_t pass_mu;  /* held by the audio thread for a whole pass */
    int initialized, running;
    Voice *voices[MAXVOICES]; int nvoices;
    Voice *master;
    uint32_t cbs[MAXCB]; int ncbs;
    Op *ops; int nops, capops;
    Ev *ev; int nev, capev;
    uint32_t rate, quantum;
    /* audio thread */
    pthread_t th; int th_live; _Atomic int quit;
    /* device */
    int null_dev;
    AudioComponentInstance unit;
    uint32_t dev_ch;
    float *ring; uint32_t ring_cap;      /* the queue of the device: ring_cap frames of storage */
    uint32_t ring_frames;                /* the queue limit of the audio thread (audio thread; at most ring_cap) */
    _Atomic uint32_t cb_frames;          /* the largest number of frames that the device asked for in one call */
    uint32_t io_frames;                  /* the I/O buffer of the device, in frames at e->rate */
    _Atomic uint64_t ring_w, ring_r;
    _Atomic uint32_t glitches;
    dispatch_semaphore_t space;
    /* performance data */
    uint64_t audio_ns, total_ns, last_query_ns; uint32_t min_ns, max_ns;
    /* work buffers (audio thread) */
    float w0[MAXCH * QMAX], w1[MAXCH * QMAX], w2[MAXCH * QMAX], w3[MAXCH * (QMAX + 4)];
};

/* ------------------------------------------------------------------ helpers */
static float clampf(float v, float lo, float hi) { return v < lo ? lo : v > hi ? hi : v; }
static int finitef(float v) { return isfinite(v); }
static Voice *as_voice(Engine *e, uint32_t g) {
    ComObj *o = com_host(g);
    if (!o) return NULL;
    for (int i = 0; i < e->nvoices; i++) if (&e->voices[i]->base == o) return e->voices[i];
    return NULL;
}
/* the rate of the output of a voice: the rate of its destinations */
static uint32_t out_rate(const Voice *v) { return v->nsend ? v->send[0].dst->rate : v->rate; }
static void default_matrix(uint32_t sc, uint32_t dc, float *m) {
    memset(m, 0, sizeof(float) * MAXCH * MAXCH);
    if (sc == dc) { for (uint32_t i = 0; i < sc; i++) m[i * sc + i] = 1.0f; return; }
    if (dc == 1) { for (uint32_t s = 0; s < sc; s++) m[s] = 1.0f / (float)sc; return; }
    if (sc == 1) { m[0] = 1.0f; m[1] = 1.0f; return; }   /* mono to front left and front right */
    if (dc == 2 && sc >= 6) {   /* 5.1 / 7.1 to stereo: center and surround at -3 dB, LFE left out */
        m[0 * sc + 0] = 1.0f; m[1 * sc + 1] = 1.0f;
        m[0 * sc + 2] = m[1 * sc + 2] = 0.7071f;
        m[0 * sc + 4] = 0.7071f; m[1 * sc + 5] = 0.7071f;
        if (sc == 8) { m[0 * sc + 6] = 0.7071f; m[1 * sc + 7] = 0.7071f; }
        return;
    }
    for (uint32_t i = 0; i < sc && i < dc; i++) m[i * sc + i] = 1.0f;
}
static void passthru(const float *in, uint32_t ic, float *out, uint32_t oc, int n) {
    float m[MAXCH * MAXCH];
    default_matrix(ic, oc, m);
    for (int i = 0; i < n; i++)
        for (uint32_t o = 0; o < oc; o++) {
            float acc = 0;
            for (uint32_t s = 0; s < ic; s++) acc += in[i * (int)ic + (int)s] * m[o * ic + s];
            out[i * (int)oc + (int)o] = acc;
        }
}
/* the state-variable filter of XAudio2 */
static int filter_bypassed(const FiltP *p) {
    return p->type == 0 && p->freq >= XAUDIO2_MAX_FILTER_FREQUENCY && p->oneoverq == 1.0f;
}
static void svf_run(Svf *s, const FiltP *p, float *buf, uint32_t ch, int n) {
    if (filter_bypassed(p)) { memset(s, 0, sizeof *s); return; }
    for (int i = 0; i < n; i++)
        for (uint32_t c = 0; c < ch; c++) {
            float x = buf[i * (int)ch + (int)c];
            s->low[c] += p->freq * s->band[c];
            float high = x - s->low[c] - p->oneoverq * s->band[c];
            s->band[c] += p->freq * high;
            float y;
            switch (p->type) {
            case 0: y = s->low[c]; break;
            case 1: y = s->band[c]; break;
            case 2: y = high; break;
            default: y = high + s->low[c]; break;
            }
            if (fabsf(s->low[c]) < 1e-20f) s->low[c] = 0;
            if (fabsf(s->band[c]) < 1e-20f) s->band[c] = 0;
            buf[i * (int)ch + (int)c] = y;
        }
}
static int filter_valid(const FiltP *p) {
    return p->type <= 3 && finitef(p->freq) && p->freq >= 0 && p->freq <= XAUDIO2_MAX_FILTER_FREQUENCY &&
           finitef(p->oneoverq) && p->oneoverq > 0 && p->oneoverq <= XAUDIO2_MAX_FILTER_ONEOVERQ;
}
static FiltP default_filter(void) { return (FiltP){0, XAUDIO2_MAX_FILTER_FREQUENCY, 1.0f}; }

/* ------------------------------------------------------------------ effect DSP */
static const EqParams eq_defaults = {{100, 1, 1, 800, 1, 1, 2000, 1, 1, 10000, 1, 1}};
static const EchoParams echo_defaults = {0.5f, 0.5f, 500.0f};
static int eq_valid(const EqParams *p) {
    for (int b = 0; b < 4; b++) {
        float f = p->f[3 * b], g = p->f[3 * b + 1], w = p->f[3 * b + 2];
        if (!finitef(f) || !finitef(g) || !finitef(w)) return 0;
        if (f < 20.0f || f > 20000.0f || g < 0.126f || g > 7.94f || w < 0.1f || w > 2.0f) return 0;
    }
    return 1;
}
static int echo_valid(const EchoParams *p) {
    return finitef(p->wet) && finitef(p->feedback) && finitef(p->delay) && p->wet >= 0 && p->wet <= 1 &&
           p->feedback >= 0 && p->feedback <= 1 && p->delay >= 1 && p->delay <= ECHO_MAX_MS;
}
/* a peaking filter (RBJ audio EQ cookbook); the bandwidth is in octaves, the gain is linear amplitude */
static void eq_set(EqState *s, const EqParams *p, uint32_t rate) {
    s->p = *p;
    for (int b = 0; b < 4; b++) {
        double f0 = p->f[3 * b], A = sqrt((double)p->f[3 * b + 1]), bw = p->f[3 * b + 2];
        if (f0 > 0.49 * rate) f0 = 0.49 * rate;   /* below the Nyquist frequency at low rates */
        double w0 = 2 * M_PI * f0 / rate, sn = sin(w0), cs = cos(w0);
        double alpha = sn * sinh(M_LN2 / 2 * bw * w0 / sn);
        double a0 = 1 + alpha / A;
        s->bq[b] = (Biquad){(1 + alpha * A) / a0, -2 * cs / a0, (1 - alpha * A) / a0, -2 * cs / a0, (1 - alpha / A) / a0};
    }
}
static void eq_run(EqState *s, const float *in, float *out, uint32_t ch, int n) {
    for (int i = 0; i < n; i++)
        for (uint32_t c = 0; c < ch; c++) {
            double x = in[i * (int)ch + (int)c];
            for (int b = 0; b < 4; b++) {   /* transposed direct form II */
                const Biquad *q = &s->bq[b];
                double *z = s->z[b][c];
                double y = q->b0 * x + z[0];
                z[0] = q->b1 * x - q->a1 * y + z[1];
                z[1] = q->b2 * x - q->a2 * y;
                x = y;
            }
            out[i * (int)ch + (int)c] = (float)x;
        }
}
static void echo_set(EchoState *s, const EchoParams *p, uint32_t rate) {
    s->p = *p;
    uint32_t d = (uint32_t)lrintf(p->delay * (float)rate / 1000.0f);
    s->delay = d < 1 ? 1 : d >= s->len ? s->len - 1 : d;
}
static void echo_run(EchoState *s, const float *in, float *out, uint32_t ch, int n) {
    for (int i = 0; i < n; i++) {
        uint32_t rd = (s->pos + s->len - s->delay) % s->len;
        for (uint32_t c = 0; c < ch; c++) {
            float x = in[i * (int)ch + (int)c], y = s->line[rd * ch + c];
            float w = x + y * s->p.feedback;
            s->line[s->pos * ch + c] = fabsf(w) < 1e-20f ? 0 : w;
            out[i * (int)ch + (int)c] = x * (1 - s->p.wet) + y * s->p.wet;
        }
        if (++s->pos == s->len) s->pos = 0;
    }
}
static void meter_run(MeterState *s, const float *in, float *out, uint32_t ch, int n) {
    for (uint32_t c = 0; c < ch; c++) {
        float pk = 0; double sq = 0;
        for (int i = 0; i < n; i++) { float x = in[i * (int)ch + (int)c]; if (fabsf(x) > pk) pk = fabsf(x); sq += (double)x * x; }
        s->peak[c] = pk; s->rms[c] = n ? (float)sqrt(sq / n) : 0;
    }
    if (out != in) memcpy(out, in, sizeof(float) * (size_t)n * ch);
}
static void slot_free(Slot *s) {
    switch (s->fx ? s->fx->kind : 0) {
    case FX_REVERB: xreverb_free(s->s.reverb); break;
    case FX_ECHO: if (s->s.echo) free(s->s.echo->line); free(s->s.echo); break;
    default: free(s->s.any); break;
    }
    s->s.any = NULL;
}
/* create the DSP state of an effect for a voice; returns an HRESULT */
static uint32_t slot_init(Slot *s, uint32_t rate) {
    const char *nm = "";
    switch (s->fx->kind) {
    case FX_REVERB:
        nm = "reverb";
        if ((s->in_ch != 1 && s->in_ch != 2) || (s->out_ch != 1 && s->out_ch != 2 && s->out_ch != 6 && s->out_ch != 8)) break;
        if (rate < 20000 || rate > 48000) break;
        if (!(s->s.reverb = xreverb_new((float)rate))) rt_fatal("[xaudio2] out of host memory");
        return S_OK;
    case FX_METER:
        nm = "volume meter";
        if (s->in_ch != s->out_ch) break;
        if (!(s->s.meter = calloc(1, sizeof *s->s.meter))) rt_fatal("[xaudio2] out of host memory");
        return S_OK;
    case FX_EQ:
        nm = "FXEQ";
        if (s->in_ch != s->out_ch || rate < 22000 || rate > 48000) break;
        if (!(s->s.eq = calloc(1, sizeof *s->s.eq))) rt_fatal("[xaudio2] out of host memory");
        eq_set(s->s.eq, &eq_defaults, rate);
        return S_OK;
    case FX_ECHO: {
        nm = "FXEcho";
        if (s->in_ch != s->out_ch || rate < 22000 || rate > 48000) break;
        EchoState *st = calloc(1, sizeof *st);
        if (!st) rt_fatal("[xaudio2] out of host memory");
        st->len = (uint32_t)(ECHO_MAX_MS * (float)rate / 1000.0f) + 2;
        if (!(st->line = calloc((size_t)st->len * s->in_ch, sizeof(float)))) rt_fatal("[xaudio2] out of host memory");
        echo_set(st, &echo_defaults, rate);
        s->s.echo = st;
        return S_OK;
    }
    }
    rt_log("[xaudio2] the %s effect does not support %u input channels, %u output channels at %u Hz", nm, s->in_ch, s->out_ch, rate);
    return XAUDIO2_E_INVALID_CALL;
}
static void slot_process(Slot *s, const float *in, float *out, int n) {
    if (!s->enabled) { passthru(in, s->in_ch, out, s->out_ch, n); return; }
    switch (s->fx->kind) {
    case FX_REVERB: xreverb_process(s->s.reverb, in, (int)s->in_ch, out, (int)s->out_ch, n); break;
    case FX_METER: meter_run(s->s.meter, in, out, s->in_ch, n); break;
    case FX_EQ: eq_run(s->s.eq, in, out, s->in_ch, n); break;
    case FX_ECHO: echo_run(s->s.echo, in, out, s->in_ch, n); break;
    }
}
/* SetEffectParameters: check the block; returns an HRESULT */
static uint32_t fx_check_params(const Slot *s, const void *p, uint32_t size) {
    switch (s->fx->kind) {
    case FX_REVERB: return size == 52 ? S_OK : E_INVALIDARG;
    case FX_EQ: return size == sizeof(EqParams) && eq_valid(p) ? S_OK : E_INVALIDARG;
    case FX_ECHO: return size == sizeof(EchoParams) && echo_valid(p) ? S_OK : E_INVALIDARG;
    case FX_METER: return XAUDIO2_E_INVALID_CALL;   /* the volume meter has no parameters to set */
    }
    return E_INVALIDARG;
}
static void fx_apply_params(Slot *s, const void *p, uint32_t rate) {
    switch (s->fx->kind) {
    case FX_REVERB: xreverb_set(s->s.reverb, p); break;
    case FX_EQ: { EqParams q; memcpy(&q, p, sizeof q); eq_set(s->s.eq, &q, rate); break; }
    case FX_ECHO: { EchoParams q; memcpy(&q, p, sizeof q); echo_set(s->s.echo, &q, rate); break; }
    }
}

/* ------------------------------------------------------------------ effect objects (IUnknown) */
static uint32_t fx_QueryInterface(CPU *c, ComObj *s, const ComMethod *m) {
    if (!M(2)) return E_POINTER;
    if (!guid_equals(M(1), IID_IUNKNOWN)) { wr32(M(2), 0); return E_NOINTERFACE; }
    com_addref(s); wr32(M(2), s->guest);
    return S_OK;
}
static void fx_destroy(ComObj *o) { free(o); }
static const ComMethod fx_m[] = { {"QueryInterface", 3, fx_QueryInterface, 0, 0, 0}, {"AddRef", 1, com_AddRef, 0, 0, 0},
                                  {"Release", 1, com_Release, 0, 0, 0} };
static ComClass fx_cls = {"XAPO", 3, fx_m, 0, fx_destroy};
static uint32_t fx_new(int kind, uint32_t out) {
    Fx *f = calloc(1, sizeof *f);
    if (!f) return E_OUTOFMEMORY;
    f->kind = kind;
    wr32(out, com_wrap(&f->base, &fx_cls));
    return S_OK;
}
static Fx *as_fx(uint32_t g) {
    ComObj *o = com_host(g);
    return o && o->cls == &fx_cls ? (Fx *)o : NULL;
}

/* ------------------------------------------------------------------ chains and sends */
/* XAUDIO2_EFFECT_CHAIN {EffectCount, pEffectDescriptors}; XAUDIO2_EFFECT_DESCRIPTOR {pEffect, InitialState, OutputChannels} */
static uint32_t build_chain(Voice *v, uint32_t chain, uint32_t in_ch, uint32_t rate, Slot *out, int *nout, uint32_t *out_ch) {
    *nout = 0; *out_ch = in_ch;
    if (!chain) return S_OK;
    uint32_t n = rd32(chain), d = rd32(chain + 4);
    if (n > MAXFX) { rt_log("[xaudio2] an effect chain has %u effects (at most %d)", n, MAXFX); return XAUDIO2_E_INVALID_CALL; }
    if (n && !d) return E_INVALIDARG;
    uint32_t ch = in_ch;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t ed = d + 12 * i;
        Fx *f = as_fx(rd32(ed));
        if (!f) {
            rt_log("[xaudio2] effect %u of a chain is not an effect of this runtime (a game XAPO is not supported)", i);
            for (int k = 0; k < *nout; k++) slot_free(&out[k]);
            *nout = 0;
            return XAUDIO2_E_INVALID_CALL;
        }
        if (f->owner && f->owner != v) { rt_log("[xaudio2] an effect is already in the chain of another voice"); goto bad; }
        for (int k = 0; k < *nout; k++) if (out[k].fx == f) { rt_log("[xaudio2] an effect is twice in one chain"); goto bad; }
        uint32_t oc = rd32(ed + 8);
        if (oc < 1 || oc > MAXCH) { rt_log("[xaudio2] an effect has %u output channels", oc); goto bad; }
        Slot *s = &out[*nout];
        memset(s, 0, sizeof *s);
        s->fx = f; s->enabled = rd32(ed + 4) != 0; s->in_ch = ch; s->out_ch = oc; s->rate = rate;
        uint32_t hr = slot_init(s, rate);
        if (hr != S_OK) { s->fx = NULL; for (int k = 0; k < *nout; k++) slot_free(&out[k]); *nout = 0; return hr; }
        (*nout)++;
        ch = oc;
    }
    *out_ch = ch;
    return S_OK;
bad:
    for (int k = 0; k < *nout; k++) slot_free(&out[k]);
    *nout = 0;
    return XAUDIO2_E_INVALID_CALL;
}
static void chain_attach(Voice *v, Slot *s, int n) {
    for (int i = 0; i < v->nfx; i++) {   /* the old chain */
        Fx *f = v->fx[i].fx;
        slot_free(&v->fx[i]);
        int kept = 0;
        for (int k = 0; k < n; k++) if (s[k].fx == f) kept = 1;
        if (!kept) { f->owner = NULL; com_release(&f->base); }
    }
    for (int k = 0; k < n; k++) {
        int had = 0;
        for (int i = 0; i < v->nfx; i++) if (v->fx[i].fx == s[k].fx) had = 1;
        if (!had) { com_addref(&s[k].fx->base); s[k].fx->owner = v; }
        v->fx[k] = s[k];
    }
    v->nfx = n;
}
/* XAUDIO2_VOICE_SENDS {SendCount, pSends}; XAUDIO2_SEND_DESCRIPTOR {Flags, pOutputVoice}. NULL: the mastering voice. */
static uint32_t parse_sends(Engine *e, Voice *v, uint32_t list, Send *out, int *nout) {
    *nout = 0;
    if (!list) {
        out[0] = (Send){.dst = e->master, .flags = 0};
        *nout = 1;
        return S_OK;
    }
    uint32_t n = rd32(list), d = rd32(list + 4);
    if (n > MAXSEND) { rt_log("[xaudio2] %u sends (at most %d)", n, MAXSEND); return XAUDIO2_E_INVALID_CALL; }
    if (n && !d) return E_INVALIDARG;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t fl = rd32(d + 8 * i);
        Voice *dst = as_voice(e, rd32(d + 8 * i + 4));
        if (!dst || dst == v || dst->kind == V_SOURCE || (fl & ~XAUDIO2_SEND_USEFILTER)) return E_INVALIDARG;
        if (v->kind == V_SUBMIX && dst->kind == V_SUBMIX && dst->stage <= v->stage) {
            rt_log("[xaudio2] a submix voice of stage %u sends to a submix voice of stage %u", v->stage, dst->stage);
            return XAUDIO2_E_INVALID_CALL;
        }
        for (int k = 0; k < *nout; k++) if (out[k].dst == dst) return E_INVALIDARG;
        if (*nout && out[0].dst->rate != dst->rate) {
            rt_log("[xaudio2] the destinations of a voice have different sample rates (%u Hz, %u Hz)", out[0].dst->rate, dst->rate);
            return XAUDIO2_E_INVALID_CALL;
        }
        memset(&out[*nout], 0, sizeof out[*nout]);
        out[*nout].dst = dst; out[*nout].flags = fl;
        (*nout)++;
    }
    return S_OK;
}
static void sends_reset(Voice *v) {
    for (int i = 0; i < v->nsend; i++) {
        Send *s = &v->send[i];
        default_matrix(v->out_ch, s->dst->in_ch, s->mat);
        s->filt = default_filter();
        memset(&s->st, 0, sizeof s->st);
    }
}
static int send_find(Voice *v, uint32_t dest_guest) {
    if (!dest_guest) return v->nsend == 1 ? 0 : -1;
    ComObj *o = com_host(dest_guest);
    for (int i = 0; i < v->nsend; i++) if (&v->send[i].dst->base == o) return i;
    return -1;
}
static int is_target(Engine *e, Voice *v) {
    for (int i = 0; i < e->nvoices; i++) for (int k = 0; k < e->voices[i]->nsend; k++) if (e->voices[i]->send[k].dst == v) return 1;
    return 0;
}

/* ------------------------------------------------------------------ operations */
static void op_apply(Op *o) {
    Voice *v = o->v;
    switch (o->kind) {
    case OP_START: v->started = 1; v->tails = 0; break;
    case OP_STOP: v->started = 0; v->tails = (o->a & XAUDIO2_PLAY_TAILS) != 0; break;
    case OP_VOLUME: v->volume = o->f; break;
    case OP_CHVOL: memcpy(v->chvol, o->data, sizeof(float) * o->a); break;
    case OP_MATRIX: {
        for (int i = 0; i < v->nsend; i++) if (v->send[i].dst == o->dst) memcpy(v->send[i].mat, o->data, o->size);
        break;
    }
    case OP_FILTER: memcpy(&v->filt, o->data, sizeof v->filt); break;
    case OP_OFILTER:
        for (int i = 0; i < v->nsend; i++) if (v->send[i].dst == o->dst) memcpy(&v->send[i].filt, o->data, sizeof(FiltP));
        break;
    case OP_FXENABLE: if (o->a < (uint32_t)v->nfx) v->fx[o->a].enabled = 1; break;
    case OP_FXDISABLE: if (o->a < (uint32_t)v->nfx) v->fx[o->a].enabled = 0; break;
    case OP_FXPARAMS:
        if (o->a < (uint32_t)v->nfx && v->fx[o->a].fx == o->fx) fx_apply_params(&v->fx[o->a], o->data, v->fx[o->a].rate);
        break;
    case OP_RATIO: v->ratio = o->f; break;
    case OP_EXITLOOP: v->loops_left = 0; break;
    }
}
/* apply now (set 0) or keep for CommitChanges; the engine lock is held; data is copied */
static uint32_t op_submit(Engine *e, uint32_t set, Op o, const void *data, uint32_t size) {
    o.set = set;
    if (set == XAUDIO2_COMMIT_NOW) {
        o.data = (void *)data; o.size = size;
        op_apply(&o);
        return S_OK;
    }
    if (e->nops == e->capops) {
        if (e->capops >= MAXOPS) { rt_log("[xaudio2] more than %d deferred operations", MAXOPS); return E_OUTOFMEMORY; }
        int cap = e->capops ? e->capops * 2 : 256;
        Op *n = realloc(e->ops, sizeof *n * (size_t)cap);
        if (!n) return E_OUTOFMEMORY;
        e->ops = n; e->capops = cap;
    }
    o.data = NULL; o.size = size;
    if (size) {
        if (!(o.data = malloc(size))) return E_OUTOFMEMORY;
        memcpy(o.data, data, size);
    }
    e->ops[e->nops++] = o;
    return S_OK;
}
static void ops_drop_voice(Engine *e, Voice *v) {
    int j = 0;
    for (int i = 0; i < e->nops; i++) {
        if (e->ops[i].v == v || e->ops[i].dst == v) { free(e->ops[i].data); continue; }
        e->ops[j++] = e->ops[i];
    }
    e->nops = j;
}

/* ------------------------------------------------------------------ events */
static void ev_push(Engine *e, uint32_t cb, int kind, uint32_t arg) {
    if (!cb) return;
    if (e->nev == e->capev) {
        int cap = e->capev ? e->capev * 2 : 1024;
        Ev *n = realloc(e->ev, sizeof *n * (size_t)cap);
        if (!n) rt_fatal("[xaudio2] out of host memory for voice events");
        e->ev = n; e->capev = cap;
    }
    e->ev[e->nev++] = (Ev){cb, kind, arg};
}
static void callback(CPU *c, uint32_t obj, int slot, int nargs, uint32_t a1) {
    uint32_t args[2] = {obj, a1};
    rt_invoke(c, rd32(rd32(obj) + 4u * (uint32_t)slot), nargs + 1, args);
}

/* ------------------------------------------------------------------ source voices: buffers and resampling */
static float sample(const Voice *v, uint32_t data, uint32_t frame, uint32_t ch) {
    const uint8_t *p = G(data + frame * v->align + ch * (v->bits / 8));
    if (v->is_float) { float f; memcpy(&f, p, 4); return f; }
    switch (v->bits) {
    case 8: return ((int)p[0] - 128) / 128.0f;
    case 16: { int16_t s; memcpy(&s, p, 2); return s / 32768.0f; }
    case 24: { int32_t s = (int32_t)((uint32_t)p[0] << 8 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 24); return (float)(s / 2147483648.0); }
    default: { int32_t s; memcpy(&s, p, 4); return (float)(s / 2147483648.0); }
    }
}
static void buffer_done(Engine *e, Voice *v) {
    Buf *b = &v->q[0];
    ev_push(e, v->callback, CB_BUFFER_END, b->ctx);
    if (b->flags & XAUDIO2_END_OF_STREAM) { ev_push(e, v->callback, CB_STREAM_END, 0); v->played = 0; }
    memmove(&v->q[0], &v->q[1], sizeof(Buf) * (size_t)(v->nq - 1));
    v->nq--; v->cur_started = 0;
}
/* the next input frame; 0 when the queue is empty */
static int fetch(Engine *e, Voice *v, float *f) {
    while (v->nq) {
        Buf *b = &v->q[0];
        if (!v->cur_started) {
            v->cur_started = 1; v->cur = b->play_begin; v->loops_left = b->loop_count;
            ev_push(e, v->callback, CB_BUFFER_START, b->ctx);
        }
        if (v->cur >= b->play_end) { buffer_done(e, v); continue; }
        for (uint32_t c = 0; c < v->in_ch; c++) f[c] = sample(v, b->data, v->cur, c);
        v->cur++; v->played++;
        if (b->loop_count && v->loops_left && v->cur == b->loop_end) {
            v->cur = b->loop_begin;
            if (v->loops_left != XAUDIO2_LOOP_INFINITE) v->loops_left--;
            ev_push(e, v->callback, CB_LOOP_END, b->ctx);
        } else if (v->cur >= b->play_end) buffer_done(e, v);
        return 1;
    }
    return 0;
}
static float hermite(float xm1, float x0, float x1, float x2, float t) {
    float c1 = 0.5f * (x1 - xm1), c2 = xm1 - 2.5f * x0 + 2.0f * x1 - 0.5f * x2, c3 = 0.5f * (x2 - xm1) + 1.5f * (x0 - x1);
    return ((c3 * t + c2) * t + c1) * t + x0;
}
static void render_source(Engine *e, Voice *v, float *out, int n) {
    uint32_t ch = v->in_ch;
    if (!v->started) { memset(out, 0, sizeof(float) * (size_t)n * ch); return; }
    double step = (double)v->rate * v->ratio / out_rate(v);
    if (!v->primed) {
        memset(v->hist, 0, sizeof v->hist);
        if (!fetch(e, v, v->hist[2])) memset(v->hist[2], 0, sizeof v->hist[2]);
        if (!fetch(e, v, v->hist[3])) memset(v->hist[3], 0, sizeof v->hist[3]);
        v->frac = 0; v->primed = 1;
    }
    for (int i = 0; i < n; i++) {
        float t = (float)v->frac;
        for (uint32_t c = 0; c < ch; c++) out[i * (int)ch + (int)c] = hermite(v->hist[0][c], v->hist[1][c], v->hist[2][c], v->hist[3][c], t);
        v->frac += step;
        while (v->frac >= 1.0) {
            v->frac -= 1.0;
            memmove(v->hist[0], v->hist[1], sizeof v->hist[0] * 3);
            if (!fetch(e, v, v->hist[3])) memset(v->hist[3], 0, sizeof v->hist[3]);
        }
    }
}
/* frames still queued (a loop that has no end counts as enough) */
static uint64_t frames_queued(const Voice *v) {
    uint64_t n = 0;
    for (int i = 0; i < v->nq; i++) {
        const Buf *b = &v->q[i];
        if (b->loop_count == XAUDIO2_LOOP_INFINITE) return UINT64_MAX;
        uint32_t pos = i == 0 && v->cur_started ? v->cur : b->play_begin;
        n += pos < b->play_end ? b->play_end - pos : 0;
        uint32_t loops = i == 0 && v->cur_started ? v->loops_left : b->loop_count;
        n += (uint64_t)loops * (b->loop_end - b->loop_begin);
    }
    return n;
}
static uint32_t bytes_required(Engine *e, Voice *v) {
    (void)e;
    double need = (double)v->rate * v->ratio / 100.0 + 2;
    uint64_t have = frames_queued(v);
    if (have >= need) return 0;
    uint64_t frames = (uint64_t)ceil(need - (double)have);
    return (uint32_t)(frames * v->align);
}

/* ------------------------------------------------------------------ mixing */
/* the output of a submix voice (cc channels, fi frames at rate r) at rate d (fo frames) */
static void rate_convert(Engine *e, Voice *v, const float *in, uint32_t cc, uint32_t fi, float *out, uint32_t fo, uint32_t r, uint32_t d) {
    float *t = e->w3;   /* the last 4 frames of the pass before, then this pass */
    for (int k = 0; k < 4; k++) memcpy(t + k * (int)cc, v->rtail[k], sizeof(float) * cc);
    memcpy(t + 4 * cc, in, sizeof(float) * (size_t)fi * cc);
    uint64_t ph = v->rphase;   /* the position of the next output frame, in 1/d input frames after t[1] */
    for (uint32_t j = 0; j < fo; j++, ph += r) {
        uint32_t idx = 1 + (uint32_t)(ph / d);
        float f = (float)(ph % d) / (float)d;
        for (uint32_t c = 0; c < cc; c++)
            out[j * cc + c] = hermite(t[(idx - 1) * cc + c], t[idx * cc + c], t[(idx + 1) * cc + c], t[(idx + 2) * cc + c], f);
    }
    v->rphase = ph - (uint64_t)fi * d;   /* fo * r == fi * d: the phase moves on by exactly fi frames */
    for (int k = 0; k < 4; k++) memcpy(v->rtail[k], t + (fi + (uint32_t)k) * cc, sizeof(float) * cc);
}
/* voice output: filter, effects, volume, sends. The input is in e->w0 (in_ch x n frames); returns the buffer
 * that holds the output of the voice before the sends (out_ch x n) */
static float *voice_output(Engine *e, Voice *v, int n) {
    float *cur = e->w0, *alt = e->w1;
    if (v->flags & XAUDIO2_VOICE_USEFILTER) svf_run(&v->fst, &v->filt, cur, v->in_ch, n);
    uint32_t cc = v->in_ch;
    for (int i = 0; i < v->nfx; i++) {
        slot_process(&v->fx[i], cur, alt, n);
        cc = v->fx[i].out_ch;
        float *t = cur; cur = alt; alt = t;
    }
    for (int i = 0; i < n; i++) for (uint32_t c = 0; c < cc; c++) cur[i * (int)cc + (int)c] *= v->volume * v->chvol[c];
    if (v->kind == V_MASTER) { memcpy(v->bus, cur, sizeof(float) * (size_t)n * cc); return cur; }
    if (!v->nsend) return cur;
    const float *src = cur;
    int no = n;
    uint32_t orate = out_rate(v);
    if (v->kind == V_SUBMIX && orate != v->rate) {
        no = (int)(orate / 100);
        rate_convert(e, v, cur, cc, (uint32_t)n, alt, (uint32_t)no, v->rate, orate);
        src = alt;
    }
    for (int k = 0; k < v->nsend; k++) {
        Send *s = &v->send[k];
        Voice *d = s->dst;
        uint32_t dc = d->in_ch;
        float *tmp = e->w2;
        for (int i = 0; i < no; i++) for (uint32_t o = 0; o < dc; o++) {
            float acc = 0;
            for (uint32_t sc = 0; sc < cc; sc++) acc += src[i * (int)cc + (int)sc] * s->mat[o * cc + sc];
            tmp[i * (int)dc + (int)o] = acc;
        }
        if (s->flags & XAUDIO2_SEND_USEFILTER) svf_run(&s->st, &s->filt, tmp, dc, no);
        for (int i = 0; i < no * (int)dc; i++) d->bus[i] += tmp[i];
    }
    return cur;
}
static int silent(const float *b, int n) { for (int i = 0; i < n; i++) if (fabsf(b[i]) > 1e-7f) return 0; return 1; }
static void mix_pass(Engine *e) {
    for (int i = 0; i < e->nvoices; i++) {
        Voice *v = e->voices[i];
        if (v->kind != V_SOURCE) memset(v->bus, 0, sizeof(float) * (size_t)v->frames * v->in_ch);
    }
    /* buffers removed by FlushSourceBuffers end in this pass */
    for (int i = 0; i < e->nvoices; i++) {
        Voice *v = e->voices[i];
        for (int k = 0; k < v->nflushed; k++) ev_push(e, v->callback, CB_BUFFER_END, v->flushed[k]);
        v->nflushed = 0;
    }
    for (int i = 0; i < e->nvoices; i++) {
        Voice *v = e->voices[i];
        if (v->kind != V_SOURCE) continue;
        if (!v->started && !v->tails) continue;
        int n = (int)(out_rate(v) / 100);
        render_source(e, v, e->w0, n);
        if (!v->started && !v->nfx && !(v->flags & XAUDIO2_VOICE_USEFILTER)) { v->tails = 0; continue; }
        float *out = voice_output(e, v, n);
        /* XAUDIO2_PLAY_TAILS: the filter and the effects of a stopped voice run on silence until they are silent */
        if (!v->started && silent(out, n * (int)v->out_ch)) v->tails = 0;
    }
    /* submix voices in processing-stage order (insertion sort on a copy of the list) */
    Voice *sub[MAXVOICES]; int ns = 0;
    for (int i = 0; i < e->nvoices; i++) if (e->voices[i]->kind == V_SUBMIX) {
        Voice *v = e->voices[i]; int k = ns++;
        while (k > 0 && sub[k - 1]->stage > v->stage) { sub[k] = sub[k - 1]; k--; }
        sub[k] = v;
    }
    for (int i = 0; i < ns; i++) {
        memcpy(e->w0, sub[i]->bus, sizeof(float) * (size_t)sub[i]->frames * sub[i]->in_ch);
        voice_output(e, sub[i], (int)sub[i]->frames);
    }
    if (e->master) {
        Voice *m = e->master;
        memcpy(e->w0, m->bus, sizeof(float) * (size_t)m->frames * m->in_ch);
        voice_output(e, m, (int)m->frames);   /* the result is in m->bus with m->out_ch channels */
    }
}

/* ------------------------------------------------------------------ devices */
static int dev_string(AudioDeviceID id, AudioObjectPropertySelector sel, char *out, size_t cap) {
    AudioObjectPropertyAddress a = {sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef s = NULL;
    UInt32 sz = sizeof s;
    if (AudioObjectGetPropertyData(id, &a, 0, NULL, &sz, &s) != noErr || !s) return 0;
    int ok = CFStringGetCString(s, out, (CFIndex)cap, kCFStringEncodingUTF8);
    CFRelease(s);
    return ok;
}
static uint32_t output_channels(AudioDeviceID id) {
    AudioObjectPropertyAddress a = {kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(id, &a, 0, NULL, &sz) != noErr || sz < sizeof(AudioBufferList)) return 0;
    AudioBufferList *l = malloc(sz);
    if (!l) rt_fatal("[xaudio2] out of host memory");
    uint32_t n = 0;
    if (AudioObjectGetPropertyData(id, &a, 0, NULL, &sz, l) == noErr)
        for (UInt32 i = 0; i < l->mNumberBuffers; i++) n += l->mBuffers[i].mNumberChannels;
    free(l);
    return n;
}
/* the channels in the device details: mono, 5.1 and 7.1 devices as they are, other devices as stereo */
static uint32_t mix_channels(uint32_t dev) { return dev == 1 || dev == 6 || dev == 8 ? dev : 2; }
/* the output devices, the default device first; returns the count */
#define MAX_DEV 32
static int list_outputs(Dev *d) {
    if (rt_headless) {
        snprintf(d[0].uid, sizeof d[0].uid, "null"); snprintf(d[0].name, sizeof d[0].name, "Headless null output");
        d[0].id = kAudioObjectUnknown; d[0].channels = 2;
        return 1;
    }
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 sz = 0;
    OSStatus st = AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, NULL, &sz);
    if (st != noErr) { rt_log("[xaudio2] the CoreAudio device list is not available (OSStatus %d)", (int)st); return 0; }
    uint32_t n = sz / sizeof(AudioDeviceID);
    if (!n) return 0;
    AudioDeviceID *ids = calloc(n, sizeof *ids);
    if (!ids) rt_fatal("[xaudio2] out of host memory");
    st = AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &sz, ids);
    if (st != noErr) { free(ids); rt_log("[xaudio2] the CoreAudio device list is not available (OSStatus %d)", (int)st); return 0; }
    n = sz / sizeof *ids;
    AudioDeviceID dflt = kAudioObjectUnknown;
    UInt32 dsz = sizeof dflt;
    AudioObjectPropertyAddress da = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &da, 0, NULL, &dsz, &dflt) != noErr) dflt = kAudioObjectUnknown;
    int k = 0;
    for (int pass = 0; pass < 2; pass++)
        for (uint32_t i = 0; i < n && k < MAX_DEV; i++) {
            if ((pass == 0) != (ids[i] == dflt)) continue;
            uint32_t ch = output_channels(ids[i]);
            if (!ch) continue;
            Dev *e = &d[k];
            if (!dev_string(ids[i], kAudioDevicePropertyDeviceUID, e->uid, sizeof e->uid)) continue;
            if (!dev_string(ids[i], kAudioObjectPropertyName, e->name, sizeof e->name)) snprintf(e->name, sizeof e->name, "%s", e->uid);
            e->id = ids[i]; e->channels = mix_channels(ch);
            k++;
        }
    free(ids);
    if (k && d[0].id != dflt) rt_log("[xaudio2] the default output device has no output channels");
    return k;
}
static OSStatus out_cb(void *ref, AudioUnitRenderActionFlags *fl, const AudioTimeStamp *ts, UInt32 bus, UInt32 n, AudioBufferList *io) {
    (void)fl; (void)ts; (void)bus;
    Engine *e = ref;
    float *o = io->mBuffers[0].mData;
    uint32_t ch = e->dev_ch;
    uint64_t r = e->ring_r, w = e->ring_w;
    int under = 0;
    for (UInt32 i = 0; i < n; i++) {
        if (r < w) { memcpy(o + (size_t)i * ch, e->ring + (r % e->ring_cap) * ch, sizeof(float) * ch); r++; }
        else { memset(o + (size_t)i * ch, 0, sizeof(float) * ch); under = 1; }
    }
    e->ring_r = r;
    if (n > e->cb_frames) e->cb_frames = n;   /* only this callback writes it */
    if (under && e->running) e->glitches++;
    dispatch_semaphore_signal(e->space);
    return noErr;
}
/* the I/O buffer size of the device of e->unit, converted to frames at e->rate */
static int device_io_frames(Engine *e) {
    AudioDeviceID id = 0; UInt32 sz = sizeof id, frames = 0; Float64 rate = 0;
    OSStatus st = AudioUnitGetProperty(e->unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, &sz);
    if (st != noErr) { rt_log("[xaudio2] cannot get the device of the output unit (OSStatus %d)", (int)st); return 0; }
    AudioObjectPropertyAddress a = {kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
    sz = sizeof frames;
    if ((st = AudioObjectGetPropertyData(id, &a, 0, NULL, &sz, &frames)) != noErr || !frames) {
        rt_log("[xaudio2] cannot get the I/O buffer size of the output device (OSStatus %d)", (int)st); return 0;
    }
    a.mSelector = kAudioDevicePropertyNominalSampleRate; sz = sizeof rate;
    if ((st = AudioObjectGetPropertyData(id, &a, 0, NULL, &sz, &rate)) != noErr || !(rate > 0)) {
        rt_log("[xaudio2] cannot get the sample rate of the output device (OSStatus %d)", (int)st); return 0;
    }
    double f = ceil((double)frames * e->rate / rate);
    if (f > 8.0 * e->rate) { rt_log("[xaudio2] the output device reports an I/O buffer of %u frames at %.0f Hz", frames, rate); return 0; }
    e->io_frames = (uint32_t)f;
    return 1;
}
static uint32_t device_open(Engine *e, const Dev *d, int index) {
    if (rt_headless) { e->null_dev = 1; e->dev_ch = 2; return S_OK; }
    AudioComponentDescription cd = {kAudioUnitType_Output, index == 0 ? kAudioUnitSubType_DefaultOutput : kAudioUnitSubType_HALOutput,
                                    kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent comp = AudioComponentFindNext(NULL, &cd);
    OSStatus st;
    if (!comp) { rt_log("[xaudio2] no CoreAudio output unit"); return XAUDIO2_E_DEVICE_INVALIDATED; }
    if ((st = AudioComponentInstanceNew(comp, &e->unit)) != noErr) { rt_log("[xaudio2] AudioComponentInstanceNew failed (OSStatus %d)", (int)st); e->unit = NULL; return XAUDIO2_E_DEVICE_INVALIDATED; }
    if (index != 0) {
        AudioDeviceID id = d->id;
        if ((st = AudioUnitSetProperty(e->unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, sizeof id)) != noErr) {
            rt_log("[xaudio2] cannot select the output device \"%s\" (OSStatus %d)", d->name, (int)st);
            goto fail;
        }
    }
    e->dev_ch = d->channels;
    AudioStreamBasicDescription f = {(Float64)e->rate, kAudioFormatLinearPCM, kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                     4 * e->dev_ch, 1, 4 * e->dev_ch, e->dev_ch, 32, 0};
    if ((st = AudioUnitSetProperty(e->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f)) != noErr) {
        rt_log("[xaudio2] the output unit does not accept %u channels at %u Hz (OSStatus %d)", e->dev_ch, e->rate, (int)st);
        goto fail;
    }
    AURenderCallbackStruct cb = {out_cb, e};
    if ((st = AudioUnitSetProperty(e->unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb)) != noErr) {
        rt_log("[xaudio2] cannot set the render callback (OSStatus %d)", (int)st);
        goto fail;
    }
    if ((st = AudioUnitInitialize(e->unit)) != noErr) { rt_log("[xaudio2] AudioUnitInitialize failed (OSStatus %d)", (int)st); goto fail; }
    /* the I/O buffer is known after AudioUnitInitialize; the render callback runs only after AudioOutputUnitStart */
    if (!device_io_frames(e)) { AudioUnitUninitialize(e->unit); goto fail; }
    uint32_t q = e->quantum, io = (e->io_frames + q - 1) / q * q;
    e->ring_frames = io + 2 * q > 3 * q ? io + 2 * q : 3 * q;
    /* storage for 1 second (100 quanta), so that the queue limit can go up when the device changes (queue_follow) */
    e->ring_cap = e->ring_frames > 100 * q ? e->ring_frames : 100 * q;
    e->cb_frames = 0;
    rt_log("[xaudio2] output \"%s\": device buffer %u frames, queue %u frames (%.1f ms)", d->name, e->io_frames,
           e->ring_frames, 1000.0 * e->ring_frames / e->rate);
    if (!(e->ring = calloc((size_t)e->ring_cap * e->dev_ch, sizeof(float)))) rt_fatal("[xaudio2] out of host memory");
    if ((st = AudioOutputUnitStart(e->unit)) != noErr) {
        rt_log("[xaudio2] AudioOutputUnitStart failed (OSStatus %d)", (int)st);
        AudioUnitUninitialize(e->unit);
        goto fail;
    }
    return S_OK;
fail:
    AudioComponentInstanceDispose(e->unit);
    e->unit = NULL;
    free(e->ring); e->ring = NULL;
    return XAUDIO2_E_DEVICE_INVALIDATED;
}
static void device_close(Engine *e) {
    if (e->unit) {
        AudioOutputUnitStop(e->unit);
        AudioUnitUninitialize(e->unit);
        AudioComponentInstanceDispose(e->unit);   /* no render callback runs after this */
        e->unit = NULL;
    }
    free(e->ring); e->ring = NULL;
}
/* the mastering voice output (m->out_ch channels) to the device channels */
static void device_write(Engine *e) {
    Voice *m = e->master;
    uint32_t n = e->quantum, mc = m->out_ch, dc = e->dev_ch;
    float mat[MAXCH * MAXCH];
    default_matrix(mc, dc, mat);
    for (uint32_t i = 0; i < n; i++, e->ring_w++) {
        float *o = e->ring + (e->ring_w % e->ring_cap) * dc;
        for (uint32_t d = 0; d < dc; d++) {
            float acc = 0;
            for (uint32_t s = 0; s < mc; s++) acc += m->bus[i * mc + s] * mat[d * mc + s];
            o[d] = acc > 1 ? 1 : acc < -1 ? -1 : acc;
        }
    }
}
static void device_silence(Engine *e) {
    for (uint32_t i = 0; i < e->quantum; i++, e->ring_w++) memset(e->ring + (e->ring_w % e->ring_cap) * e->dev_ch, 0, sizeof(float) * e->dev_ch);
}

/* ------------------------------------------------------------------ the audio thread */
static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
/* The queue limit follows the device (audio thread). The default output unit goes to another device when the player
 * selects another sound output in macOS, and that device can ask for more frames in one call than the device of the
 * open. A limit below that number gives an underrun in each call. cb: the largest number of frames that the device
 * asked for in one call. The limit goes up only (a smaller limit can give underruns), and not above the storage. */
static void queue_follow(Engine *e, uint32_t cb) {
    uint32_t q = e->quantum;
    uint64_t want = ((uint64_t)cb + q - 1) / q * q + 2ull * q;
    if (want <= e->ring_frames) return;
    if (want > e->ring_cap) {
        rt_log("[xaudio2] the output device asks for %u frames in one call; the queue holds at most %u frames", cb, e->ring_cap);
        want = e->ring_cap;
        if (want <= e->ring_frames) return;
    }
    rt_log("[xaudio2] the output device asks for %u frames in one call: queue limit %u -> %u frames (%.1f ms)", cb,
           e->ring_frames, (uint32_t)want, 1000.0 * (double)want / e->rate);
    e->ring_frames = (uint32_t)want;
}
static void *audio_main(void *arg) {
    Engine *e = arg;
    CPU *c = &rt_current()->cpu;
    uint64_t t0 = now_ns(), passes = 0;
    uint64_t qns = (uint64_t)e->quantum * 1000000000ull / e->rate;
    uint32_t *pcb = malloc(sizeof(uint32_t) * MAXVOICES * 2), *pneed = pcb ? pcb + MAXVOICES : NULL;
    if (!pcb) rt_fatal("[xaudio2] out of host memory");
    int qe = pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    if (qe) rt_log("[xaudio2] cannot set the quality of service of the audio thread (error %d)", qe);
    uint32_t glitches_logged = 0; uint64_t glitch_log_ns = 0;
    uint32_t cb_seen = 0;
    while (!e->quit) {
        uint32_t cb = e->cb_frames;
        if (cb != cb_seen) { cb_seen = cb; queue_follow(e, cb); }
        /* pace: the device keeps at most 3 quanta queued; the null device runs at real time */
        if (e->null_dev) {
            uint64_t due = t0 + passes * qns, t = now_ns();
            if (due > t) { struct timespec ts = {(time_t)((due - t) / 1000000000ull), (long)((due - t) % 1000000000ull)}; nanosleep(&ts, NULL); }
        } else {
            while (!e->quit && e->ring_w - e->ring_r > (uint64_t)(e->ring_frames - e->quantum))
                dispatch_semaphore_wait(e->space, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC));
            if (e->quit) break;
        }
        passes++;
        uint64_t start = now_ns();
        pthread_mutex_lock(&e->pass_mu);
        pthread_mutex_lock(&e->mu);
        if (!e->running || !e->master) {
            if (!e->null_dev) device_silence(e);
            pthread_mutex_unlock(&e->mu);
            pthread_mutex_unlock(&e->pass_mu);
            continue;
        }
        uint32_t ecb[MAXCB]; int necb = e->ncbs;
        memcpy(ecb, e->cbs, sizeof(uint32_t) * (size_t)necb);
        int np = 0;
        for (int i = 0; i < e->nvoices; i++) {
            Voice *v = e->voices[i];
            if (v->kind == V_SOURCE && v->callback && v->started) { pcb[np] = v->callback; pneed[np++] = bytes_required(e, v); }
        }
        pthread_mutex_unlock(&e->mu);
        for (int i = 0; i < necb; i++) callback(c, ecb[i], 0, 0, 0);                        /* OnProcessingPassStart */
        for (int i = 0; i < np; i++) callback(c, pcb[i], CB_PASS_START, 1, pneed[i]);       /* OnVoiceProcessingPassStart */
        pthread_mutex_lock(&e->mu);
        e->nev = 0;
        uint64_t mix0 = now_ns();
        mix_pass(e);
        if (!e->null_dev) device_write(e);
        uint64_t mix_ns = now_ns() - mix0;
        e->audio_ns += mix_ns;
        if (!e->min_ns || mix_ns < e->min_ns) e->min_ns = (uint32_t)mix_ns;
        if (mix_ns > e->max_ns) e->max_ns = (uint32_t)mix_ns;
        int nev = e->nev;
        pthread_mutex_unlock(&e->mu);
        /* e->ev is written only by this thread, in mix_pass */
        for (int i = 0; i < nev; i++)
            callback(c, e->ev[i].cb, e->ev[i].kind, e->ev[i].kind == CB_STREAM_END ? 0 : 1, e->ev[i].arg);
        for (int i = 0; i < np; i++) callback(c, pcb[i], CB_PASS_END, 0, 0);               /* OnVoiceProcessingPassEnd */
        for (int i = 0; i < necb; i++) callback(c, ecb[i], 1, 0, 0);                        /* OnProcessingPassEnd */
        pthread_mutex_lock(&e->mu);
        e->total_ns += now_ns() - start;
        pthread_mutex_unlock(&e->mu);
        pthread_mutex_unlock(&e->pass_mu);
        uint32_t g = e->glitches;
        if (g != glitches_logged && now_ns() - glitch_log_ns >= 5000000000ull) {
            rt_log("[xaudio2] %u output underruns in total: the device needed audio before the mixer had it ready "
                   "(queue %u frames, device buffer %u frames)", g, e->ring_frames, e->io_frames);
            glitches_logged = g; glitch_log_ns = now_ns();
        }
    }
    free(pcb);
    return NULL;
}
static int on_audio_thread(Engine *e) { return e->th_live && pthread_equal(pthread_self(), e->th); }
/* stop the audio thread and close the device; not on the audio thread, without the engine locks */
static void audio_stop(Engine *e) {
    if (e->th_live) {
        e->quit = 1;
        dispatch_semaphore_signal(e->space);
        pthread_join(e->th, NULL);
        e->th_live = 0;
        e->quit = 0;
    }
    device_close(e);
    e->null_dev = 0;
    e->ring_w = e->ring_r = 0;
    e->cb_frames = 0;
}

/* ------------------------------------------------------------------ voice methods */
#define V ((Voice *)s)
#define LOCK pthread_mutex_lock(&V->e->mu)
#define UNLOCK pthread_mutex_unlock(&V->e->mu)
/* GetVoiceDetails(XAUDIO2_VOICE_DETAILS *): {CreationFlags, InputChannels, InputSampleRate} */
static uint32_t v_GetVoiceDetails(CPU *c, ComObj *s, const ComMethod *m) {
    if (M(1)) { wr32(M(1), V->flags); wr32(M(1) + 4, V->in_ch); wr32(M(1) + 8, V->rate); }
    return 0;
}
static uint32_t v_SetOutputVoices(CPU *c, ComObj *s, const ComMethod *m) {
    if (V->kind == V_MASTER) return XAUDIO2_E_INVALID_CALL;
    Send ns[MAXSEND]; int n;
    LOCK;
    uint32_t hr = parse_sends(V->e, V, M(1), ns, &n);
    if (hr == S_OK && V->kind == V_SOURCE && V->nfx && (n ? ns[0].dst->rate : V->rate) != out_rate(V)) {
        rt_log("[xaudio2] SetOutputVoices: the new destinations change the rate of the effect chain of a source voice");
        hr = XAUDIO2_E_INVALID_CALL;
    }
    if (hr == S_OK && (V->flags & XAUDIO2_VOICE_NOSRC) && n && ns[0].dst->rate != V->rate) hr = XAUDIO2_E_INVALID_CALL;
    if (hr == S_OK) {
        memcpy(V->send, ns, sizeof(Send) * (size_t)n); V->nsend = n;
        sends_reset(V);
        memset(V->rtail, 0, sizeof V->rtail); V->rphase = 0;
        int j = 0;   /* deferred matrix and send-filter changes of removed sends no longer apply */
        for (int i = 0; i < V->e->nops; i++) {
            Op *o = &V->e->ops[i];
            if (o->v == V && (o->kind == OP_MATRIX || o->kind == OP_OFILTER)) { int keep = 0; for (int k = 0; k < n; k++) if (ns[k].dst == o->dst) keep = 1; if (!keep) { free(o->data); continue; } }
            V->e->ops[j++] = *o;
        }
        V->e->nops = j;
    }
    UNLOCK;
    return hr;
}
static uint32_t v_SetEffectChain(CPU *c, ComObj *s, const ComMethod *m) {
    Slot ns[MAXFX]; int n; uint32_t oc;
    LOCK;
    uint32_t hr = build_chain(V, M(1), V->in_ch, V->kind == V_SOURCE ? out_rate(V) : V->rate, ns, &n, &oc);
    if (hr == S_OK && V->kind == V_MASTER && oc != V->in_ch) {
        rt_log("[xaudio2] an effect chain on the mastering voice changes its channel count");
        for (int k = 0; k < n; k++) slot_free(&ns[k]);
        hr = XAUDIO2_E_INVALID_CALL;
    }
    if (hr == S_OK) {
        int j = 0;   /* deferred effect operations refer to the old chain */
        for (int i = 0; i < V->e->nops; i++) {
            Op *o = &V->e->ops[i];
            if (o->v == V && (o->kind == OP_FXENABLE || o->kind == OP_FXDISABLE || o->kind == OP_FXPARAMS)) { free(o->data); continue; }
            V->e->ops[j++] = *o;
        }
        V->e->nops = j;
        chain_attach(V, ns, n);
        if (oc != V->out_ch) {
            V->out_ch = oc;
            memset(V->rtail, 0, sizeof V->rtail); V->rphase = 0;
            for (uint32_t i = 0; i < MAXCH; i++) V->chvol[i] = 1;
            sends_reset(V);
        }
    }
    UNLOCK;
    return hr;
}
static uint32_t fx_enable(CPU *c, ComObj *s, const ComMethod *m, int kind) {
    LOCK;
    uint32_t hr = M(1) < (uint32_t)V->nfx ? op_submit(V->e, M(2), (Op){.kind = kind, .v = V, .a = M(1)}, NULL, 0) : E_INVALIDARG;
    UNLOCK;
    return hr;
}
static uint32_t v_EnableEffect(CPU *c, ComObj *s, const ComMethod *m) { return fx_enable(c, s, m, OP_FXENABLE); }
static uint32_t v_DisableEffect(CPU *c, ComObj *s, const ComMethod *m) { return fx_enable(c, s, m, OP_FXDISABLE); }
static uint32_t v_GetEffectState(CPU *c, ComObj *s, const ComMethod *m) {
    LOCK;
    if (M(2) && M(1) < (uint32_t)V->nfx) wr32(M(2), V->fx[M(1)].enabled ? 1 : 0);
    UNLOCK;
    return 0;
}
/* SetEffectParameters(EffectIndex, pParameters, ParametersByteSize, OperationSet) */
static uint32_t v_SetEffectParameters(CPU *c, ComObj *s, const ComMethod *m) {
    uint32_t idx = M(1), p = M(2), size = M(3);
    if (!p || size > 4096) return E_INVALIDARG;
    uint8_t buf[4096];
    memcpy(buf, G(p), size);
    LOCK;
    uint32_t hr = idx < (uint32_t)V->nfx ? fx_check_params(&V->fx[idx], buf, size) : E_INVALIDARG;
    if (hr == S_OK) hr = op_submit(V->e, M(4), (Op){.kind = OP_FXPARAMS, .v = V, .a = idx, .fx = V->fx[idx].fx}, buf, size);
    UNLOCK;
    if (hr != S_OK) rt_log("[xaudio2] SetEffectParameters(effect %u, %u bytes) -> 0x%08x", idx, size, hr);
    return hr;
}
/* GetEffectParameters(EffectIndex, pParameters, ParametersByteSize) */
static uint32_t v_GetEffectParameters(CPU *c, ComObj *s, const ComMethod *m) {
    uint32_t idx = M(1), p = M(2), size = M(3);
    uint32_t hr = S_OK;
    LOCK;
    if (idx >= (uint32_t)V->nfx || !p) hr = E_INVALIDARG;
    else {
        Slot *sl = &V->fx[idx];
        switch (sl->fx->kind) {
        case FX_REVERB: if (size != 52) hr = E_INVALIDARG; else xreverb_get(sl->s.reverb, G(p)); break;
        case FX_EQ: if (size != sizeof(EqParams)) hr = E_INVALIDARG; else memcpy(G(p), &sl->s.eq->p, size); break;
        case FX_ECHO: if (size != sizeof(EchoParams)) hr = E_INVALIDARG; else memcpy(G(p), &sl->s.echo->p, size); break;
        case FX_METER: {   /* XAUDIO2FX_VOLUMEMETER_LEVELS {pPeakLevels, pRMSLevels, ChannelCount} */
            if (size != 12 || rd32(p + 8) != sl->in_ch) { hr = E_INVALIDARG; break; }
            uint32_t pk = rd32(p), rms = rd32(p + 4);
            for (uint32_t ch = 0; ch < sl->in_ch; ch++) {
                if (pk) wrf(pk + 4 * ch, sl->s.meter->peak[ch]);
                if (rms) wrf(rms + 4 * ch, sl->s.meter->rms[ch]);
            }
            break;
        }
        }
    }
    UNLOCK;
    return hr;
}
static uint32_t v_SetFilterParameters(CPU *c, ComObj *s, const ComMethod *m) {
    if (!M(1)) return E_INVALIDARG;
    if (!(V->flags & XAUDIO2_VOICE_USEFILTER)) return XAUDIO2_E_INVALID_CALL;
    FiltP f; memcpy(&f, G(M(1)), sizeof f);
    if (!filter_valid(&f)) return E_INVALIDARG;
    LOCK;
    uint32_t hr = op_submit(V->e, M(2), (Op){.kind = OP_FILTER, .v = V}, &f, sizeof f);
    UNLOCK;
    return hr;
}
static uint32_t v_GetFilterParameters(CPU *c, ComObj *s, const ComMethod *m) {
    LOCK;
    if (M(1)) memcpy(G(M(1)), &V->filt, sizeof V->filt);
    UNLOCK;
    return 0;
}
/* SetOutputFilterParameters(pDestinationVoice, pParameters, OperationSet) */
static uint32_t v_SetOutputFilterParameters(CPU *c, ComObj *s, const ComMethod *m) {
    if (!M(2)) return E_INVALIDARG;
    FiltP f; memcpy(&f, G(M(2)), sizeof f);
    if (!filter_valid(&f)) return E_INVALIDARG;
    LOCK;
    int k = send_find(V, M(1));
    uint32_t hr;
    if (k < 0) hr = E_INVALIDARG;
    else if (!(V->send[k].flags & XAUDIO2_SEND_USEFILTER)) hr = XAUDIO2_E_INVALID_CALL;
    else hr = op_submit(V->e, M(3), (Op){.kind = OP_OFILTER, .v = V, .dst = V->send[k].dst}, &f, sizeof f);
    UNLOCK;
    return hr;
}
static uint32_t v_GetOutputFilterParameters(CPU *c, ComObj *s, const ComMethod *m) {
    LOCK;
    int k = send_find(V, M(1));
    if (k >= 0 && M(2)) memcpy(G(M(2)), &V->send[k].filt, sizeof(FiltP));
    UNLOCK;
    return 0;
}
static uint32_t v_SetVolume(CPU *c, ComObj *s, const ComMethod *m) {
    float vol = MF(1);
    if (!finitef(vol) || fabsf(vol) > XAUDIO2_MAX_VOLUME_LEVEL) return E_INVALIDARG;
    LOCK;
    uint32_t hr = op_submit(V->e, M(2), (Op){.kind = OP_VOLUME, .v = V, .f = vol}, NULL, 0);
    UNLOCK;
    return hr;
}
static uint32_t v_GetVolume(CPU *c, ComObj *s, const ComMethod *m) {
    LOCK;
    if (M(1)) wrf(M(1), V->volume);
    UNLOCK;
    return 0;
}
/* SetChannelVolumes(Channels, pVolumes, OperationSet) */
static uint32_t v_SetChannelVolumes(CPU *c, ComObj *s, const ComMethod *m) {
    uint32_t n = M(1);
    float vols[MAXCH];
    if (!M(2) || n != V->out_ch) return E_INVALIDARG;
    for (uint32_t i = 0; i < n; i++) { vols[i] = rdf(M(2) + 4 * i); if (!finitef(vols[i]) || fabsf(vols[i]) > XAUDIO2_MAX_VOLUME_LEVEL) return E_INVALIDARG; }
    LOCK;
    uint32_t hr = n == V->out_ch ? op_submit(V->e, M(3), (Op){.kind = OP_CHVOL, .v = V, .a = n}, vols, sizeof(float) * n) : E_INVALIDARG;
    UNLOCK;
    return hr;
}
static uint32_t v_GetChannelVolumes(CPU *c, ComObj *s, const ComMethod *m) {
    LOCK;
    if (M(2) && M(1) == V->out_ch) for (uint32_t i = 0; i < M(1); i++) wrf(M(2) + 4 * i, V->chvol[i]);
    UNLOCK;
    return 0;
}
/* SetOutputMatrix(pDestinationVoice, SourceChannels, DestinationChannels, pLevelMatrix, OperationSet) */
static uint32_t v_SetOutputMatrix(CPU *c, ComObj *s, const ComMethod *m) {
    uint32_t sc = M(2), dc = M(3), p = M(4);
    if (V->kind == V_MASTER) return XAUDIO2_E_INVALID_CALL;
    if (!p || sc < 1 || sc > MAXCH || dc < 1 || dc > MAXCH) return E_INVALIDARG;
    float mat[MAXCH * MAXCH];
    for (uint32_t i = 0; i < sc * dc; i++) {
        mat[i] = rdf(p + 4 * i);
        if (!finitef(mat[i]) || fabsf(mat[i]) > XAUDIO2_MAX_VOLUME_LEVEL) return E_INVALIDARG;
    }
    LOCK;
    int k = send_find(V, M(1));
    uint32_t hr;
    if (k < 0 || sc != V->out_ch || dc != V->send[k].dst->in_ch) hr = E_INVALIDARG;
    else hr = op_submit(V->e, M(5), (Op){.kind = OP_MATRIX, .v = V, .dst = V->send[k].dst}, mat, sizeof(float) * sc * dc);
    UNLOCK;
    return hr;
}
static uint32_t v_GetOutputMatrix(CPU *c, ComObj *s, const ComMethod *m) {
    uint32_t sc = M(2), dc = M(3), p = M(4);
    LOCK;
    int k = send_find(V, M(1));
    if (k >= 0 && p && sc == V->out_ch && dc == V->send[k].dst->in_ch)
        for (uint32_t i = 0; i < sc * dc; i++) wrf(p + 4 * i, V->send[k].mat[i]);
    UNLOCK;
    return 0;
}
static void voice_free(Voice *v) {
    for (int i = 0; i < v->nfx; i++) { slot_free(&v->fx[i]); v->fx[i].fx->owner = NULL; com_release(&v->fx[i].fx->base); }
    v->nfx = 0;
    free(v->bus);
    free(v->flushed);
    com_unwrap_free(&v->base);
    free(v);
}
static uint32_t v_DestroyVoice(CPU *c, ComObj *s, const ComMethod *m) {
    Voice *v = V;
    Engine *e = v->e;
    if (on_audio_thread(e)) { rt_log("[xaudio2] DestroyVoice called from an XAudio2 callback: the voice is not destroyed"); return 0; }
    pthread_mutex_lock(&e->pass_mu);
    pthread_mutex_lock(&e->mu);
    if (is_target(e, v)) {
        pthread_mutex_unlock(&e->mu);
        pthread_mutex_unlock(&e->pass_mu);
        rt_log("[xaudio2] DestroyVoice: another voice still sends to this voice; the voice is not destroyed");
        return 0;
    }
    for (int i = 0; i < e->nvoices; i++) if (e->voices[i] == v) { e->voices[i] = e->voices[--e->nvoices]; break; }
    if (e->master == v) e->master = NULL;
    ops_drop_voice(e, v);
    voice_free(v);
    pthread_mutex_unlock(&e->mu);
    pthread_mutex_unlock(&e->pass_mu);
    return 0;
}

/* source voices */
static uint32_t s_Start(CPU *c, ComObj *s, const ComMethod *m) {
    if (M(1)) return E_INVALIDARG;
    LOCK;
    uint32_t hr = op_submit(V->e, M(2), (Op){.kind = OP_START, .v = V}, NULL, 0);
    UNLOCK;
    return hr;
}
static uint32_t s_Stop(CPU *c, ComObj *s, const ComMethod *m) {
    if (M(1) & ~XAUDIO2_PLAY_TAILS) return E_INVALIDARG;
    LOCK;
    uint32_t hr = op_submit(V->e, M(2), (Op){.kind = OP_STOP, .v = V, .a = M(1)}, NULL, 0);
    UNLOCK;
    return hr;
}
/* SubmitSourceBuffer(const XAUDIO2_BUFFER *, const XAUDIO2_BUFFER_WMA *): XAUDIO2_BUFFER {Flags, AudioBytes,
 * pAudioData, PlayBegin, PlayLength, LoopBegin, LoopLength, LoopCount, pContext}. The second argument is for
 * xWMA voices; this runtime has none, so it is not read. */
static uint32_t s_SubmitSourceBuffer(CPU *c, ComObj *s, const ComMethod *m) {
    uint32_t b = M(1);
    if (!b) return E_INVALIDARG;
    uint32_t fl = rd32(b), bytes = rd32(b + 4), data = rd32(b + 8), pb = rd32(b + 12), pl = rd32(b + 16);
    uint32_t lb = rd32(b + 20), ll = rd32(b + 24), lc = rd32(b + 28), ctx = rd32(b + 32);
    Voice *v = V;
    if ((fl & ~XAUDIO2_END_OF_STREAM) || !data || !bytes || bytes > XAUDIO2_MAX_BUFFER_BYTES || bytes % v->align ||
        (uint64_t)data + bytes > 0x100000000ull)
        return XAUDIO2_E_INVALID_CALL;
    uint32_t frames = bytes / v->align;
    uint64_t pe = pl ? (uint64_t)pb + pl : frames;
    if (pb >= frames || pe > frames) return XAUDIO2_E_INVALID_CALL;
    uint64_t le = 0;
    if (lc) {
        if (lc > XAUDIO2_MAX_LOOP_COUNT && lc != XAUDIO2_LOOP_INFINITE) return XAUDIO2_E_INVALID_CALL;
        le = ll ? (uint64_t)lb + ll : pe;
        if (lb >= pe || le <= pb || le > pe || le <= lb) return XAUDIO2_E_INVALID_CALL;
    } else if (lb || ll) return XAUDIO2_E_INVALID_CALL;
    LOCK;
    if (v->nq >= XAUDIO2_MAX_QUEUED_BUFFERS) { UNLOCK; return XAUDIO2_E_INVALID_CALL; }
    v->q[v->nq++] = (Buf){fl, data, pb, (uint32_t)pe, lb, (uint32_t)le, lc, ctx};
    UNLOCK;
    return S_OK;
}
/* the queued buffers end (OnBufferEnd in the next pass); a started voice keeps the buffer it plays */
static uint32_t s_FlushSourceBuffers(CPU *c, ComObj *s, const ComMethod *m) {
    LOCK;
    Voice *v = V;
    int keep = v->started && v->cur_started ? 1 : 0;
    if (v->nflushed + v->nq > v->capflushed) {
        int cap = v->capflushed ? v->capflushed : XAUDIO2_MAX_QUEUED_BUFFERS;
        while (cap < v->nflushed + v->nq) cap *= 2;
        uint32_t *n = realloc(v->flushed, sizeof *n * (size_t)cap);
        if (!n) { UNLOCK; return E_OUTOFMEMORY; }
        v->flushed = n; v->capflushed = cap;
    }
    for (int i = keep; i < v->nq; i++) v->flushed[v->nflushed++] = v->q[i].ctx;
    v->nq = keep;
    if (!keep) v->cur_started = 0;
    UNLOCK;
    return S_OK;
}
/* the last queued buffer ends the stream */
static uint32_t s_Discontinuity(CPU *c, ComObj *s, const ComMethod *m) {
    LOCK;
    if (V->nq) V->q[V->nq - 1].flags |= XAUDIO2_END_OF_STREAM;
    UNLOCK;
    return S_OK;
}
static uint32_t s_ExitLoop(CPU *c, ComObj *s, const ComMethod *m) {
    LOCK;
    uint32_t hr = op_submit(V->e, M(1), (Op){.kind = OP_EXITLOOP, .v = V}, NULL, 0);
    UNLOCK;
    return hr;
}
/* GetState(XAUDIO2_VOICE_STATE *): {pCurrentBufferContext, BuffersQueued, SamplesPlayed (UINT64)} */
static uint32_t s_GetState(CPU *c, ComObj *s, const ComMethod *m) {
    if (!M(1)) return 0;
    LOCK;
    wr32(M(1), V->nq ? V->q[0].ctx : 0);
    wr32(M(1) + 4, (uint32_t)V->nq);
    wr64(M(1) + 8, V->played);
    UNLOCK;
    return 0;
}
/* the ratio is limited to [XAUDIO2_MIN_FREQ_RATIO, MaxFrequencyRatio of the voice], as the engine limits it */
static uint32_t s_SetFrequencyRatio(CPU *c, ComObj *s, const ComMethod *m) {
    float r = MF(1);
    if (!finitef(r) || r <= 0) return E_INVALIDARG;
    if (V->flags & (XAUDIO2_VOICE_NOPITCH | XAUDIO2_VOICE_NOSRC)) return XAUDIO2_E_INVALID_CALL;
    r = clampf(r, XAUDIO2_MIN_FREQ_RATIO, V->max_ratio);
    LOCK;
    uint32_t hr = op_submit(V->e, M(2), (Op){.kind = OP_RATIO, .v = V, .f = r}, NULL, 0);
    UNLOCK;
    return hr;
}
static uint32_t s_GetFrequencyRatio(CPU *c, ComObj *s, const ComMethod *m) {
    LOCK;
    if (M(1)) wrf(M(1), V->ratio);
    UNLOCK;
    return 0;
}
static uint32_t s_SetSourceSampleRate(CPU *c, ComObj *s, const ComMethod *m) {
    uint32_t r = M(1);
    if (r < XAUDIO2_MIN_SAMPLE_RATE || r > XAUDIO2_MAX_SAMPLE_RATE) return E_INVALIDARG;
    LOCK;
    uint32_t hr = S_OK;
    if (V->nq || ((V->flags & XAUDIO2_VOICE_NOSRC) && r != out_rate(V))) hr = XAUDIO2_E_INVALID_CALL;
    else { V->rate = r; V->primed = 0; }
    UNLOCK;
    return hr;
}

#define VOICE_METHODS \
    {"GetVoiceDetails", 2, v_GetVoiceDetails, 0, 0, 0}, {"SetOutputVoices", 2, v_SetOutputVoices, 0, 0, 0}, \
    {"SetEffectChain", 2, v_SetEffectChain, 0, 0, 0}, {"EnableEffect", 3, v_EnableEffect, 0, 0, 0}, \
    {"DisableEffect", 3, v_DisableEffect, 0, 0, 0}, {"GetEffectState", 3, v_GetEffectState, 0, 0, 0}, \
    {"SetEffectParameters", 5, v_SetEffectParameters, 0, 0, 0}, {"GetEffectParameters", 4, v_GetEffectParameters, 0, 0, 0}, \
    {"SetFilterParameters", 3, v_SetFilterParameters, 0, 0, 0}, {"GetFilterParameters", 2, v_GetFilterParameters, 0, 0, 0}, \
    {"SetOutputFilterParameters", 4, v_SetOutputFilterParameters, 0, 0, 0}, \
    {"GetOutputFilterParameters", 3, v_GetOutputFilterParameters, 0, 0, 0}, {"SetVolume", 3, v_SetVolume, 0, 0, 0}, \
    {"GetVolume", 2, v_GetVolume, 0, 0, 0}, {"SetChannelVolumes", 4, v_SetChannelVolumes, 0, 0, 0}, \
    {"GetChannelVolumes", 3, v_GetChannelVolumes, 0, 0, 0}, {"SetOutputMatrix", 6, v_SetOutputMatrix, 0, 0, 0}, \
    {"GetOutputMatrix", 5, v_GetOutputMatrix, 0, 0, 0}, {"DestroyVoice", 1, v_DestroyVoice, 0, 0, 0}
static const ComMethod source_m[] = { VOICE_METHODS,
    {"Start", 3, s_Start, 0, 0, 0}, {"Stop", 3, s_Stop, 0, 0, 0}, {"SubmitSourceBuffer", 3, s_SubmitSourceBuffer, 0, 0, 0},
    {"FlushSourceBuffers", 1, s_FlushSourceBuffers, 0, 0, 0}, {"Discontinuity", 1, s_Discontinuity, 0, 0, 0},
    {"ExitLoop", 2, s_ExitLoop, 0, 0, 0}, {"GetState", 2, s_GetState, 0, 0, 0},
    {"SetFrequencyRatio", 3, s_SetFrequencyRatio, 0, 0, 0}, {"GetFrequencyRatio", 2, s_GetFrequencyRatio, 0, 0, 0},
    {"SetSourceSampleRate", 2, s_SetSourceSampleRate, 0, 0, 0} };
static const ComMethod submix_m[] = { VOICE_METHODS };
static const ComMethod master_m[] = { VOICE_METHODS };
static ComClass source_cls = {"IXAudio2SourceVoice", sizeof source_m / sizeof *source_m, source_m, 0, NULL};
static ComClass submix_cls = {"IXAudio2SubmixVoice", sizeof submix_m / sizeof *submix_m, submix_m, 0, NULL};
static ComClass master_cls = {"IXAudio2MasteringVoice", sizeof master_m / sizeof *master_m, master_m, 0, NULL};

/* ------------------------------------------------------------------ IXAudio2 */
#define E ((Engine *)s)
static Voice *voice_alloc(Engine *e, int kind, uint32_t ch, uint32_t rate, uint32_t flags) {
    Voice *v = calloc(1, sizeof *v);
    if (!v) return NULL;
    v->e = e; v->kind = kind; v->in_ch = v->out_ch = ch; v->rate = rate; v->flags = flags;
    v->volume = 1; v->ratio = 1;
    for (int i = 0; i < MAXCH; i++) v->chvol[i] = 1;
    v->filt = default_filter();
    if (kind != V_SOURCE) {
        v->frames = rate / 100;
        if (!(v->bus = calloc((size_t)ch * v->frames, sizeof(float)))) { free(v); return NULL; }
    }
    return v;
}
/* a new voice: check the sends and the chain, then publish it; the engine lock is held */
static uint32_t voice_publish(Engine *e, Voice *v, uint32_t sends, uint32_t chain, const ComClass *cls, uint32_t out) {
    if (e->nvoices >= MAXVOICES) { rt_log("[xaudio2] more than %d voices", MAXVOICES); return XAUDIO2_E_INVALID_CALL; }
    if (v->kind != V_MASTER) {
        Send sn[MAXSEND]; int k;
        uint32_t hr = parse_sends(e, v, sends, sn, &k);
        if (hr != S_OK) return hr;
        memcpy(v->send, sn, sizeof(Send) * (size_t)k); v->nsend = k;
        if ((v->flags & XAUDIO2_VOICE_NOSRC) && out_rate(v) != v->rate) return XAUDIO2_E_INVALID_CALL;
    }
    Slot ns[MAXFX]; int n; uint32_t oc;
    uint32_t hr = build_chain(v, chain, v->in_ch, v->kind == V_SOURCE ? out_rate(v) : v->rate, ns, &n, &oc);
    if (hr != S_OK) return hr;
    if (v->kind == V_MASTER && oc != v->in_ch) { for (int k = 0; k < n; k++) slot_free(&ns[k]); return XAUDIO2_E_INVALID_CALL; }
    v->out_ch = oc;
    sends_reset(v);
    chain_attach(v, ns, n);
    e->voices[e->nvoices++] = v;
    wr32(out, com_wrap(&v->base, cls));
    return S_OK;
}
static uint32_t e_QueryInterface(CPU *c, ComObj *s, const ComMethod *m) {
    if (!M(2)) return E_POINTER;
    if (!guid_equals(M(1), IID_IUNKNOWN) && !guid_equals(M(1), IID_IXAUDIO2_25)) { wr32(M(2), 0); return E_NOINTERFACE; }
    com_addref(s); wr32(M(2), s->guest);
    return S_OK;
}
static uint32_t e_GetDeviceCount(CPU *c, ComObj *s, const ComMethod *m) {
    if (!M(1)) return E_INVALIDARG;
    if (!E->initialized) return XAUDIO2_E_INVALID_CALL;
    Dev d[MAX_DEV];
    wr32(M(1), (uint32_t)list_outputs(d));
    return S_OK;
}
/* GetDeviceDetails(Index, XAUDIO2_DEVICE_DETAILS *): DeviceID[256], DisplayName[256] (WCHAR), Role at 1024,
 * WAVEFORMATEXTENSIBLE at 1028 (40 bytes) */
static uint32_t e_GetDeviceDetails(CPU *c, ComObj *s, const ComMethod *m) {
    uint32_t idx = M(1), p = M(2);
    if (!p) return E_INVALIDARG;
    if (!E->initialized) return XAUDIO2_E_INVALID_CALL;
    Dev d[MAX_DEV];
    int n = list_outputs(d);
    if (idx >= (uint32_t)n) return E_INVALIDARG;
    memset(G(p), 0, 1068);
    utf8_to_gwcs(d[idx].uid, p, 256);
    utf8_to_gwcs(d[idx].name, p + 512, 256);
    wr32(p + 1024, idx == 0 ? 0xFu : 0u);   /* GlobalDefaultDevice / NotDefaultDevice */
    uint32_t f = p + 1028, ch = d[idx].channels;
    static const uint32_t mask[MAXCH + 1] = {0, 0x4, 0x3, 0x7, 0x33, 0x37, 0x3F, 0x13F, 0x63F};
    wr16(f, 0xFFFE); wr16(f + 2, (uint16_t)ch); wr32(f + 4, MIX_RATE); wr32(f + 8, MIX_RATE * 4 * ch);
    wr16(f + 12, (uint16_t)(4 * ch)); wr16(f + 14, 32); wr16(f + 16, 22); wr16(f + 18, 32); wr32(f + 20, mask[ch]);
    static const uint8_t float_guid[16] = {0x03, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71};
    memcpy(G(f + 24), float_guid, 16);
    return S_OK;
}
/* Initialize(Flags, XAudio2Processor) */
static uint32_t e_Initialize(CPU *c, ComObj *s, const ComMethod *m) {
    if (M(1) & ~XAUDIO2_DEBUG_ENGINE) return E_INVALIDARG;
    pthread_mutex_lock(&E->mu);
    uint32_t hr = E->initialized ? XAUDIO2_E_INVALID_CALL : S_OK;
    E->initialized = 1;
    pthread_mutex_unlock(&E->mu);
    return hr;
}
static uint32_t e_RegisterForCallbacks(CPU *c, ComObj *s, const ComMethod *m) {
    if (!M(1)) return E_INVALIDARG;
    pthread_mutex_lock(&E->mu);
    uint32_t hr = S_OK;
    int have = 0;
    for (int i = 0; i < E->ncbs; i++) if (E->cbs[i] == M(1)) have = 1;
    if (!have) { if (E->ncbs < MAXCB) E->cbs[E->ncbs++] = M(1); else hr = E_OUTOFMEMORY; }
    pthread_mutex_unlock(&E->mu);
    return hr;
}
static uint32_t e_UnregisterForCallbacks(CPU *c, ComObj *s, const ComMethod *m) {
    pthread_mutex_lock(&E->mu);
    for (int i = 0; i < E->ncbs; i++) if (E->cbs[i] == M(1)) { memmove(&E->cbs[i], &E->cbs[i + 1], sizeof(uint32_t) * (size_t)(E->ncbs - i - 1)); E->ncbs--; break; }
    pthread_mutex_unlock(&E->mu);
    return 0;
}
/* CreateSourceVoice(ppSourceVoice, pSourceFormat, Flags, MaxFrequencyRatio, pCallback, pSendList, pEffectChain) */
static uint32_t e_CreateSourceVoice(CPU *c, ComObj *s, const ComMethod *m) {
    uint32_t pp = M(1), fmt = M(2), flags = M(3), cb = M(5);
    float maxr = MF(4);
    if (!pp || !fmt) return E_INVALIDARG;
    wr32(pp, 0);
    if (flags & ~(XAUDIO2_VOICE_NOPITCH | XAUDIO2_VOICE_NOSRC | XAUDIO2_VOICE_USEFILTER | XAUDIO2_VOICE_MUSIC)) return E_INVALIDARG;
    uint32_t tag = rd16(fmt), ch = rd16(fmt + 2), rate = rd32(fmt + 4), align = rd16(fmt + 12), bits = rd16(fmt + 14);
    int is_float = 0;
    if (tag == 0xFFFE) {
        if (rd16(fmt + 16) < 22) return E_INVALIDARG;
        static const uint8_t ks_tail[12] = {0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71};
        uint32_t sub = rd32(fmt + 24);
        if (memcmp(G(fmt + 28), ks_tail, 12) != 0) sub = 0;
        tag = sub;
    }
    if (tag == 3) is_float = 1;
    if ((tag != 1 && tag != 3) || (is_float && bits != 32) || (!is_float && bits != 8 && bits != 16 && bits != 24 && bits != 32)) {
        rt_log("[xaudio2] CreateSourceVoice: format tag 0x%x with %u bits is not supported by this runtime", rd16(fmt), bits);
        return XAUDIO2_E_INVALID_CALL;
    }
    if (ch < 1 || ch > MAXCH) { rt_log("[xaudio2] CreateSourceVoice: %u channels (this runtime supports 1 to %d)", ch, MAXCH); return XAUDIO2_E_INVALID_CALL; }
    if (rate < XAUDIO2_MIN_SAMPLE_RATE || rate > XAUDIO2_MAX_SAMPLE_RATE || align != ch * bits / 8) return E_INVALIDARG;
    if (flags & (XAUDIO2_VOICE_NOPITCH | XAUDIO2_VOICE_NOSRC)) maxr = 1.0f;
    if (!finitef(maxr) || maxr < XAUDIO2_MIN_FREQ_RATIO || maxr > XAUDIO2_MAX_FREQ_RATIO) return E_INVALIDARG;
    pthread_mutex_lock(&E->mu);
    uint32_t hr = S_OK;
    Voice *v = NULL;
    if (!E->initialized || !E->master) hr = XAUDIO2_E_INVALID_CALL;
    else if (!(v = voice_alloc(E, V_SOURCE, ch, rate, flags))) hr = E_OUTOFMEMORY;
    if (hr == S_OK) {
        v->tag = tag; v->bits = bits; v->align = align; v->is_float = (uint32_t)is_float;
        v->max_ratio = maxr; v->callback = cb;
        hr = voice_publish(E, v, M(6), M(7), &source_cls, pp);
        if (hr != S_OK) { free(v); v = NULL; }
    }
    pthread_mutex_unlock(&E->mu);
    if (rt_verbose) rt_log("[xaudio2] CreateSourceVoice(%s %u ch %u Hz %u bits, flags 0x%x, max ratio %g%s) -> 0x%08x",
                           is_float ? "float" : "PCM", ch, rate, bits, flags, maxr, cb ? ", callback" : "", hr);
    return hr;
}
/* CreateSubmixVoice(ppSubmixVoice, InputChannels, InputSampleRate, Flags, ProcessingStage, pSendList, pEffectChain) */
static uint32_t e_CreateSubmixVoice(CPU *c, ComObj *s, const ComMethod *m) {
    uint32_t pp = M(1), ch = M(2), rate = M(3), flags = M(4), stage = M(5);
    if (!pp) return E_INVALIDARG;
    wr32(pp, 0);
    if (flags & ~XAUDIO2_VOICE_USEFILTER) return E_INVALIDARG;
    if (ch < 1 || ch > MAXCH) { rt_log("[xaudio2] CreateSubmixVoice: %u channels (this runtime supports 1 to %d)", ch, MAXCH); return XAUDIO2_E_INVALID_CALL; }
    if (rate < XAUDIO2_MIN_SAMPLE_RATE || rate > XAUDIO2_MAX_SAMPLE_RATE) return E_INVALIDARG;
    pthread_mutex_lock(&E->mu);
    uint32_t hr = S_OK;
    Voice *v = NULL;
    if (!E->initialized || !E->master) hr = XAUDIO2_E_INVALID_CALL;
    else if (rate % 100) { rt_log("[xaudio2] CreateSubmixVoice: %u Hz is not a multiple of 100 Hz", rate); hr = XAUDIO2_E_INVALID_CALL; }
    else if (!(v = voice_alloc(E, V_SUBMIX, ch, rate, flags))) hr = E_OUTOFMEMORY;
    if (hr == S_OK) {
        v->stage = stage;
        hr = voice_publish(E, v, M(6), M(7), &submix_cls, pp);
        if (hr != S_OK) { free(v->bus); free(v); }
    }
    pthread_mutex_unlock(&E->mu);
    if (rt_verbose) rt_log("[xaudio2] CreateSubmixVoice(%u ch %u Hz, stage %u) -> 0x%08x", ch, rate, stage, hr);
    return hr;
}
/* CreateMasteringVoice(ppMasteringVoice, InputChannels, InputSampleRate, Flags, DeviceIndex, pEffectChain) */
static uint32_t e_CreateMasteringVoice(CPU *c, ComObj *s, const ComMethod *m) {
    uint32_t pp = M(1), ch = M(2), rate = M(3), flags = M(4), idx = M(5);
    if (!pp) return E_INVALIDARG;
    wr32(pp, 0);
    if (flags) return E_INVALIDARG;
    Dev d[MAX_DEV];
    int n = list_outputs(d);
    if (idx >= (uint32_t)n) { rt_log("[xaudio2] CreateMasteringVoice: device %u of %d", idx, n); return XAUDIO2_E_INVALID_CALL; }
    if (!ch) ch = d[idx].channels;
    if (!rate) rate = MIX_RATE;
    if (ch > MAXCH) { rt_log("[xaudio2] CreateMasteringVoice: %u channels (this runtime supports 1 to %d)", ch, MAXCH); return XAUDIO2_E_INVALID_CALL; }
    if (rate < XAUDIO2_MIN_SAMPLE_RATE || rate > XAUDIO2_MAX_SAMPLE_RATE) return E_INVALIDARG;
    if (rate % 100) { rt_log("[xaudio2] CreateMasteringVoice: %u Hz is not a multiple of 100 Hz", rate); return XAUDIO2_E_INVALID_CALL; }
    if (on_audio_thread(E)) return XAUDIO2_E_INVALID_CALL;
    pthread_mutex_lock(&E->mu);
    int ok = E->initialized && !E->master;
    pthread_mutex_unlock(&E->mu);
    if (!ok) return XAUDIO2_E_INVALID_CALL;
    audio_stop(E);   /* the thread of an earlier mastering voice */
    pthread_mutex_lock(&E->pass_mu);
    pthread_mutex_lock(&E->mu);
    uint32_t hr = S_OK;
    Voice *v = NULL;
    if (E->master) hr = XAUDIO2_E_INVALID_CALL;
    else if (!(v = voice_alloc(E, V_MASTER, ch, rate, 0))) hr = E_OUTOFMEMORY;
    if (hr == S_OK) {
        E->rate = rate; E->quantum = rate / 100;
        hr = device_open(E, &d[idx], (int)idx);
        if (hr != S_OK) rt_log("[xaudio2] CreateMasteringVoice: the output device \"%s\" cannot be opened", d[idx].name);
        if (hr == S_OK) { hr = voice_publish(E, v, 0, M(6), &master_cls, pp); if (hr != S_OK) device_close(E); }
        if (hr == S_OK) E->master = v;
        else { free(v->bus); free(v); }
    }
    pthread_mutex_unlock(&E->mu);
    pthread_mutex_unlock(&E->pass_mu);
    if (hr == S_OK && !E->th_live) {
        pthread_attr_t a;
        pthread_attr_init(&a);
        pthread_attr_setstacksize(&a, 16u << 20);
        if (pthread_create(&E->th, &a, audio_main, E) != 0) rt_fatal("[xaudio2] cannot start the audio thread");
        pthread_attr_destroy(&a);
        E->th_live = 1;
    }
    rt_log("[xaudio2] CreateMasteringVoice(%u ch %u Hz, device %u \"%s\", %u device channels) -> 0x%08x", ch, rate, idx, d[idx].name, E->dev_ch, hr);
    return hr;
}
static uint32_t e_StartEngine(CPU *c, ComObj *s, const ComMethod *m) {
    pthread_mutex_lock(&E->mu); E->running = 1; pthread_mutex_unlock(&E->mu);
    return S_OK;
}
static uint32_t e_StopEngine(CPU *c, ComObj *s, const ComMethod *m) {
    pthread_mutex_lock(&E->mu); E->running = 0; pthread_mutex_unlock(&E->mu);
    return 0;
}
/* CommitChanges(OperationSet): XAUDIO2_COMMIT_ALL (0) applies every set */
static uint32_t e_CommitChanges(CPU *c, ComObj *s, const ComMethod *m) {
    uint32_t set = M(1);
    pthread_mutex_lock(&E->mu);
    int j = 0;
    for (int i = 0; i < E->nops; i++) {
        Op *o = &E->ops[i];
        if (set == 0 || o->set == set) { op_apply(o); free(o->data); continue; }
        E->ops[j++] = *o;
    }
    E->nops = j;
    pthread_mutex_unlock(&E->mu);
    return S_OK;
}
/* GetPerformanceData(XAUDIO2_PERFORMANCE_DATA *), 60 bytes: AudioCyclesSinceLastQuery and
 * TotalCyclesSinceLastQuery (UINT64; here in nanoseconds), Minimum/MaximumCyclesPerQuantum (nanoseconds),
 * MemoryUsageInBytes, CurrentLatencyInSamples, GlitchesSinceEngineStarted, Active/TotalSourceVoiceCount,
 * Active/TotalSubmixVoiceCount, ActiveXmaSourceVoices, ActiveXmaStreams */
static uint32_t e_GetPerformanceData(CPU *c, ComObj *s, const ComMethod *m) {
    uint32_t p = M(1);
    if (!p) return 0;
    pthread_mutex_lock(&E->mu);
    uint32_t src = 0, act = 0, sub = 0, mem = (uint32_t)sizeof(Engine);
    for (int i = 0; i < E->nvoices; i++) {
        Voice *v = E->voices[i];
        mem += (uint32_t)sizeof(Voice) + v->in_ch * v->frames * 4u;
        if (v->kind == V_SOURCE) { src++; if (v->started) act++; }
        else if (v->kind == V_SUBMIX) sub++;
    }
    wr64(p, E->audio_ns); wr64(p + 8, E->total_ns);
    wr32(p + 16, E->min_ns); wr32(p + 20, E->max_ns); wr32(p + 24, mem);
    wr32(p + 28, (uint32_t)(E->ring_w > E->ring_r ? E->ring_w - E->ring_r : 0) + E->quantum);
    wr32(p + 32, E->glitches); wr32(p + 36, act); wr32(p + 40, src); wr32(p + 44, sub); wr32(p + 48, sub);
    wr32(p + 52, 0); wr32(p + 56, 0);
    E->audio_ns = E->total_ns = 0; E->min_ns = E->max_ns = 0;
    pthread_mutex_unlock(&E->mu);
    return 0;
}
/* SetDebugConfiguration: the release engine writes no debug output, so the configuration has no effect */
static uint32_t e_SetDebugConfiguration(CPU *c, ComObj *s, const ComMethod *m) { return 0; }
static void engine_destroy(ComObj *o) {
    Engine *e = (Engine *)o;
    if (on_audio_thread(e)) rt_fatal("[xaudio2] the last Release of IXAudio2 from an XAudio2 callback");
    audio_stop(e);
    for (int i = 0; i < e->nvoices; i++) voice_free(e->voices[i]);   /* the last Release destroys every voice */
    e->nvoices = 0;
    for (int i = 0; i < e->nops; i++) free(e->ops[i].data);
    free(e->ops); free(e->ev);
    pthread_mutex_destroy(&e->mu);
    pthread_mutex_destroy(&e->pass_mu);
    dispatch_release(e->space);
    free(e);
}
static const ComMethod engine_m[] = {
    {"QueryInterface", 3, e_QueryInterface, 0, 0, 0}, {"AddRef", 1, com_AddRef, 0, 0, 0}, {"Release", 1, com_Release, 0, 0, 0},
    {"GetDeviceCount", 2, e_GetDeviceCount, 0, 0, 0}, {"GetDeviceDetails", 3, e_GetDeviceDetails, 0, 0, 0},
    {"Initialize", 3, e_Initialize, 0, 0, 0}, {"RegisterForCallbacks", 2, e_RegisterForCallbacks, 0, 0, 0},
    {"UnregisterForCallbacks", 2, e_UnregisterForCallbacks, 0, 0, 0}, {"CreateSourceVoice", 8, e_CreateSourceVoice, 0, 0, 0},
    {"CreateSubmixVoice", 8, e_CreateSubmixVoice, 0, 0, 0}, {"CreateMasteringVoice", 7, e_CreateMasteringVoice, 0, 0, 0},
    {"StartEngine", 1, e_StartEngine, 0, 0, 0}, {"StopEngine", 1, e_StopEngine, 0, 0, 0},
    {"CommitChanges", 2, e_CommitChanges, 0, 0, 0}, {"GetPerformanceData", 2, e_GetPerformanceData, 0, 0, 0},
    {"SetDebugConfiguration", 3, e_SetDebugConfiguration, 0, 0, 0},
};
static ComClass engine_cls = {"IXAudio2", sizeof engine_m / sizeof *engine_m, engine_m, 0, engine_destroy};

/* ------------------------------------------------------------------ class factories */
static uint32_t create_engine(CPU *c, uint32_t riid, uint32_t out) {
    if (!guid_equals(riid, IID_IUNKNOWN) && !guid_equals(riid, IID_IXAUDIO2_25)) return E_NOINTERFACE;
    Engine *e = calloc(1, sizeof *e);
    if (!e) return E_OUTOFMEMORY;
    pthread_mutex_init(&e->mu, NULL);
    pthread_mutex_init(&e->pass_mu, NULL);
    e->running = 1;
    if (!(e->space = dispatch_semaphore_create(0))) { free(e); return E_OUTOFMEMORY; }
    wr32(out, com_wrap(&e->base, &engine_cls));
    return S_OK;
}
static uint32_t create_reverb(CPU *c, uint32_t riid, uint32_t out) {
    if (!guid_equals(riid, IID_IUNKNOWN)) return E_NOINTERFACE;
    return fx_new(FX_REVERB, out);
}
static uint32_t create_meter(CPU *c, uint32_t riid, uint32_t out) {
    if (!guid_equals(riid, IID_IUNKNOWN)) return E_NOINTERFACE;
    return fx_new(FX_METER, out);
}
__attribute__((constructor)) static void xaudio2_register(void) {
    com_register_class(CLSID_XAUDIO2_25, "XAudio2 2.5", create_engine);
    com_register_class(CLSID_REVERB_25, "AudioReverb 2.5", create_reverb);
    com_register_class(CLSID_METER_25, "AudioVolumeMeter 2.5", create_meter);
}

/* HRESULT CreateFX(REFCLSID clsid, IUnknown **pEffect) (XAPOFX 1.3, cdecl) */
CDECL(xapofx1_3, CreateFX) {
    uint32_t clsid = ARG(0), out = ARG(1);
    if (!clsid || !out) return E_POINTER;
    wr32(out, 0);
    if (guid_equals(clsid, CLSID_FXEQ_13)) return fx_new(FX_EQ, out);
    if (guid_equals(clsid, CLSID_FXECHO_13)) return fx_new(FX_ECHO, out);
    char cs[39];
    guid_format(clsid, cs);
    rt_log("[xapofx] CreateFX(%s%s): this runtime implements FXEQ and FXEcho only", cs,
           guid_equals(clsid, CLSID_FXLIMITER_13) ? " FXMasteringLimiter" : guid_equals(clsid, CLSID_FXREVERB_13) ? " FXReverb" : "");
    return CLASS_E_CLASSNOTAVAILABLE;
}
