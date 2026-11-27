/* dsound.dll: DirectSound audio capture. The game uses it for voice-chat microphone input (the Demonware online
 * subsystem opens the default capture device when the game starts). The port does not use the microphone: the two
 * functions give the results of a Windows computer that has no capture device.
 *   DirectSoundCaptureEnumerateW (ordinal 8): DS_OK; the callback is not called (no capture device).
 *   DirectSoundCaptureCreate8 (ordinal 12): DSERR_NODRIVER for each device (no capture device). */
#include "com32.h"
#include "com.h"

#define DS_OK 0u
#define DSERR_INVALIDPARAM 0x80070057u
#define DSERR_NODRIVER 0x88780078u
#define DSERR_NOAGGREGATION 0x80040110u

/* BOOL DirectSoundCaptureEnumerateW(LPDSENUMCALLBACKW cb, LPVOID ctx) */
STDCALL_AS(dsound, _8, "#8", 2) {
    uint32_t cb = ARG(0);
    if (!cb) return DSERR_INVALIDPARAM;
    return DS_OK;
}

/* HRESULT DirectSoundCaptureCreate8(LPCGUID device, LPDIRECTSOUNDCAPTURE8 *out, LPUNKNOWN outer) */
STDCALL_AS(dsound, _12, "#12", 3) {
    uint32_t out = ARG(1), outer = ARG(2);
    if (!out) return DSERR_INVALIDPARAM;
    wr32(out, 0);
    if (outer) return DSERR_NOAGGREGATION;
    return DSERR_NODRIVER;
}
