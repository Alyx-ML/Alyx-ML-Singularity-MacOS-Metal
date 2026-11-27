/* winmm.dll: timeGetTime, timer resolution, and waveOut PCM playback on a CoreAudio AudioQueue.
 * waveOutWrite copies the buffer into the queue. When the buffer has played, its WAVEHDR gets WHDR_DONE
 * (WHDR_INQUEUE cleared) and the caller is told as it asked: CALLBACK_EVENT sets the event,
 * CALLBACK_FUNCTION calls its waveOutProc (on the queue's thread, which gets its own guest thread),
 * CALLBACK_WINDOW posts MM_WOM_* to the window, CALLBACK_THREAD posts it to the thread.
 * WAVEHDR (32-bit): lpData +0, dwBufferLength +4, dwBytesRecorded +8, dwUser +12, dwFlags +16, dwLoops +20,
 * lpNext +24, reserved +28. Ported from Recomp-Framework/runtime/system.c. */
#include "handles.h"
#include "user32.h"
#include <AudioToolbox/AudioToolbox.h>
#include <stdlib.h>
#include <string.h>

extern bool rt_headless;

STDCALL(winmm, timeGetTime, 0) { return rt_tick_ms(); }
/* the Mac's timers and sleeps already have sub-millisecond resolution; timeBeginPeriod only checks its argument */
STDCALL(winmm, timeBeginPeriod, 1) { return ARG(0) ? 0 : 97; }   /* TIMERR_NOERROR, TIMERR_NOCANDO */
STDCALL(winmm, timeEndPeriod, 1) { return ARG(0) ? 0 : 97; }

#define MMSYSERR_ERROR 1
#define MMSYSERR_INVALHANDLE 5
#define MMSYSERR_NODRIVER 6
#define MMSYSERR_NOMEM 7
#define MMSYSERR_INVALPARAM 11
#define WAVERR_BADFORMAT 32
#define WAVERR_STILLPLAYING 33
#define WAVERR_UNPREPARED 34
#define WHDR_DONE 1u
#define WHDR_PREPARED 2u
#define WHDR_INQUEUE 0x10u
#define WOM_OPEN 0x3BB
#define WOM_CLOSE 0x3BC
#define WOM_DONE 0x3BD
#define HWO_BASE 0x574F0000u
#define MAXWO 16

typedef struct WaveOut {
    AudioQueueRef aq; int started, paused;
    uint32_t handle, cbtype, cb, inst;
    pthread_mutex_t mu;
    uint32_t queued[512]; int nqueued;   /* headers in the queue */
} WaveOut;
static WaveOut *wos[MAXWO];
static pthread_mutex_t wmu = PTHREAD_MUTEX_INITIALIZER;

static WaveOut *wo_get(uint32_t h) {
    if (h < HWO_BASE || h >= HWO_BASE + MAXWO) return NULL;
    pthread_mutex_lock(&wmu); WaveOut *w = wos[h - HWO_BASE]; pthread_mutex_unlock(&wmu);
    return w;
}
static void wo_notify(WaveOut *w, uint32_t msg, uint32_t hdr) {
    switch (w->cbtype) {
    case 0x50000: {   /* CALLBACK_EVENT */
        Obj *o = h_get(w->cb, H_EVENT);
        if (o) { pthread_mutex_lock(&wait_lock); o->signaled = 1; wait_signal_all(); pthread_mutex_unlock(&wait_lock); }
        break;
    }
    case 0x30000:     /* CALLBACK_FUNCTION: waveOutProc(hwo, msg, instance, param1, param2) */
        if (w->cb) { uint32_t a[5] = { w->handle, msg, w->inst, hdr, 0 }; rt_invoke(rt_cpu(), w->cb, 5, a); }
        break;
    case 0x10000: if (w->cb) win_post(w->cb, msg, w->handle, hdr); break;          /* CALLBACK_WINDOW: MM_WOM_* = WOM_* */
    case 0x20000: if (w->cb) win_post_thread(w->cb, msg, w->handle, hdr); break;   /* CALLBACK_THREAD */
    }
}
static void wo_done(WaveOut *w, uint32_t hdr) {
    pthread_mutex_lock(&w->mu);
    int found = 0;
    for (int i = 0; i < w->nqueued; i++) if (w->queued[i] == hdr) { memmove(&w->queued[i], &w->queued[i + 1], sizeof(uint32_t) * (size_t)(w->nqueued - i - 1)); w->nqueued--; found = 1; break; }
    pthread_mutex_unlock(&w->mu);
    if (!found) return;   /* already finished by waveOutReset */
    wr32(hdr + 16, (rd32(hdr + 16) | WHDR_DONE) & ~WHDR_INQUEUE);
    wo_notify(w, WOM_DONE, hdr);
}
static void wo_callback(void *ud, AudioQueueRef aq, AudioQueueBufferRef b) {
    WaveOut *w = ud;
    uint32_t hdr = (uint32_t)(uintptr_t)b->mUserData;
    AudioQueueFreeBuffer(aq, b);
    wo_done(w, hdr);
}
static int wo_format(uint32_t f, AudioStreamBasicDescription *d) {   /* WAVEFORMATEX -> PCM description, 0 if unsupported */
    uint16_t tag = rd16(f), ch = rd16(f + 2), bits = rd16(f + 14);
    uint32_t rate = rd32(f + 4);
    if (tag == 0xFFFE && rd16(f + 16) >= 22) tag = rd16(f + 24) == 3 ? 3 : 1;   /* WAVEFORMATEXTENSIBLE: its SubFormat */
    if (!ch || ch > 8 || !rate || rate > 384000) return 0;
    memset(d, 0, sizeof *d);
    d->mFormatID = kAudioFormatLinearPCM; d->mSampleRate = rate; d->mChannelsPerFrame = ch; d->mFramesPerPacket = 1;
    d->mBitsPerChannel = bits; d->mBytesPerFrame = d->mBytesPerPacket = ch * bits / 8u;
    if (tag == 1 && bits == 8) d->mFormatFlags = kAudioFormatFlagIsPacked;   /* unsigned */
    else if (tag == 1 && bits == 16) d->mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    else if (tag == 3 && bits == 32) d->mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    else return 0;
    return 1;
}
/* waveOutOpen(phwo, uDeviceID, pwfx, dwCallback, dwInstance, fdwOpen) */
STDCALL(winmm, waveOutOpen, 6) {
    uint32_t out = ARG(0), dev = ARG(1), fmt = ARG(2), cb = ARG(3), inst = ARG(4), flags = ARG(5);
    if (dev != 0 && dev != 0xFFFFFFFFu) return 2;   /* MMSYSERR_BADDEVICEID: one device (WAVE_MAPPER or 0) */
    AudioStreamBasicDescription d;
    if (!fmt || !wo_format(fmt, &d)) return WAVERR_BADFORMAT;
    if (flags & 1) return 0;   /* WAVE_FORMAT_QUERY */
    if (rt_headless) { rt_log("[winmm] waveOutOpen: a headless run has no audio device"); return MMSYSERR_NODRIVER; }
    if (!out) return MMSYSERR_INVALPARAM;
    WaveOut *w = calloc(1, sizeof *w);
    if (!w) return MMSYSERR_NOMEM;
    w->cbtype = flags & 0x70000; w->cb = cb; w->inst = inst;
    pthread_mutex_init(&w->mu, NULL);
    if (AudioQueueNewOutput(&d, wo_callback, w, NULL, NULL, 0, &w->aq) != noErr) { pthread_mutex_destroy(&w->mu); free(w); return MMSYSERR_ERROR; }
    pthread_mutex_lock(&wmu);
    int slot = -1;
    for (int i = 0; i < MAXWO; i++) if (!wos[i]) { slot = i; wos[i] = w; break; }
    pthread_mutex_unlock(&wmu);
    if (slot < 0) { AudioQueueDispose(w->aq, true); pthread_mutex_destroy(&w->mu); free(w); return 4; }   /* MMSYSERR_ALLOCATED */
    w->handle = HWO_BASE + (uint32_t)slot;
    wr32(out, w->handle);
    rt_log("[winmm] waveOutOpen: %u channels, %u Hz, %u-bit%s", d.mChannelsPerFrame, (uint32_t)d.mSampleRate, d.mBitsPerChannel,
           (d.mFormatFlags & kAudioFormatFlagIsFloat) ? " float" : "");
    wo_notify(w, WOM_OPEN, 0);
    return 0;
}
STDCALL(winmm, waveOutPrepareHeader, 3) {
    if (!wo_get(ARG(0))) return MMSYSERR_INVALHANDLE;
    if (!ARG(1) || ARG(2) < 32) return MMSYSERR_INVALPARAM;
    wr32(ARG(1) + 16, rd32(ARG(1) + 16) | WHDR_PREPARED);
    return 0;
}
STDCALL(winmm, waveOutUnprepareHeader, 3) {
    if (!wo_get(ARG(0))) return MMSYSERR_INVALHANDLE;
    if (!ARG(1) || ARG(2) < 32) return MMSYSERR_INVALPARAM;
    if (rd32(ARG(1) + 16) & WHDR_INQUEUE) return WAVERR_STILLPLAYING;
    wr32(ARG(1) + 16, rd32(ARG(1) + 16) & ~WHDR_PREPARED);
    return 0;
}
/* waveOutWrite(hwo, pwh, cbwh); dwLoops is not supported (WHDR_BEGINLOOP 4 / WHDR_ENDLOOP 8) */
STDCALL(winmm, waveOutWrite, 3) {
    WaveOut *w = wo_get(ARG(0));
    uint32_t hdr = ARG(1);
    if (!w) return MMSYSERR_INVALHANDLE;
    if (!hdr || ARG(2) < 32) return MMSYSERR_INVALPARAM;
    uint32_t fl = rd32(hdr + 16);
    if (!(fl & WHDR_PREPARED)) return WAVERR_UNPREPARED;
    if (fl & WHDR_INQUEUE) return WAVERR_STILLPLAYING;
    if (fl & 0xC) { rt_log("[winmm] waveOutWrite: looped buffers are not supported"); return 8; }   /* MMSYSERR_NOTSUPPORTED */
    uint32_t n = rd32(hdr + 4), data = rd32(hdr);
    if (n && !rt_vm_committed(data, n)) return MMSYSERR_INVALPARAM;
    AudioQueueBufferRef b;
    if (AudioQueueAllocateBuffer(w->aq, n ? n : 1, &b) != noErr) return MMSYSERR_NOMEM;
    if (n) memcpy(b->mAudioData, G(data), n);
    b->mAudioDataByteSize = n; b->mUserData = (void *)(uintptr_t)hdr;
    pthread_mutex_lock(&w->mu);
    if (w->nqueued == 512) { pthread_mutex_unlock(&w->mu); AudioQueueFreeBuffer(w->aq, b); return MMSYSERR_NOMEM; }
    w->queued[w->nqueued++] = hdr;
    pthread_mutex_unlock(&w->mu);
    wr32(hdr + 16, (fl & ~WHDR_DONE) | WHDR_INQUEUE);
    OSStatus st = AudioQueueEnqueueBuffer(w->aq, b, 0, NULL);
    if (st != noErr) {
        pthread_mutex_lock(&w->mu); w->nqueued--; pthread_mutex_unlock(&w->mu);
        wr32(hdr + 16, fl);
        AudioQueueFreeBuffer(w->aq, b);
        rt_log("[winmm] AudioQueueEnqueueBuffer failed (%d)", (int)st);
        return MMSYSERR_ERROR;
    }
    if (!w->started && !w->paused) {
        st = AudioQueueStart(w->aq, NULL);
        if (st != noErr) { rt_log("[winmm] AudioQueueStart failed (%d)", (int)st); return MMSYSERR_ERROR; }
        w->started = 1;
    }
    return 0;
}
STDCALL(winmm, waveOutPause, 1) {
    WaveOut *w = wo_get(ARG(0));
    if (!w) return MMSYSERR_INVALHANDLE;
    w->paused = 1;
    return AudioQueuePause(w->aq) == noErr ? 0 : MMSYSERR_ERROR;
}
STDCALL(winmm, waveOutRestart, 1) {
    WaveOut *w = wo_get(ARG(0));
    if (!w) return MMSYSERR_INVALHANDLE;
    w->paused = 0;
    if (AudioQueueStart(w->aq, NULL) != noErr) return MMSYSERR_ERROR;
    w->started = 1;
    return 0;
}
/* waveOutReset: stop; every queued buffer is done */
STDCALL(winmm, waveOutReset, 1) {
    WaveOut *w = wo_get(ARG(0));
    if (!w) return MMSYSERR_INVALHANDLE;
    AudioQueueStop(w->aq, true);
    w->started = 0; w->paused = 0;
    for (;;) {
        pthread_mutex_lock(&w->mu);
        uint32_t hdr = w->nqueued ? w->queued[0] : 0;
        pthread_mutex_unlock(&w->mu);
        if (!hdr) break;
        wo_done(w, hdr);
    }
    return 0;
}
/* waveOutSetVolume(hwo, dwVolume): left in the low word, right in the high word; the queue has one gain */
STDCALL(winmm, waveOutSetVolume, 2) {
    WaveOut *w = wo_get(ARG(0));
    if (!w) return MMSYSERR_INVALHANDLE;
    uint32_t v = ARG(1);
    float g = (float)((v & 0xFFFF) + (v >> 16)) / (2.0f * 65535.0f);
    return AudioQueueSetParameter(w->aq, kAudioQueueParam_Volume, g) == noErr ? 0 : MMSYSERR_ERROR;
}
STDCALL(winmm, waveOutClose, 1) {
    WaveOut *w = wo_get(ARG(0));
    if (!w) return MMSYSERR_INVALHANDLE;
    pthread_mutex_lock(&w->mu); int busy = w->nqueued; pthread_mutex_unlock(&w->mu);
    if (busy) return WAVERR_STILLPLAYING;
    AudioQueueDispose(w->aq, true);   /* synchronous: no callback runs after this */
    pthread_mutex_lock(&wmu); wos[w->handle - HWO_BASE] = NULL; pthread_mutex_unlock(&wmu);
    wo_notify(w, WOM_CLOSE, 0);
    pthread_mutex_destroy(&w->mu);
    free(w);
    return 0;
}
