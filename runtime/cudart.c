/* cudart32_41_22.dll: the CUDA 4.1 runtime that PhysXCore.dll links, on a computer that has no NVIDIA
 * CUDA driver (nvcuda.dll). macOS on Apple silicon has no CUDA driver, so this runtime does what the
 * NVIDIA runtime does on a Windows computer without one:
 *   - The registration calls that the CUDA compiler puts in the static constructors of the DLL
 *     (__cudaRegisterFatBinary, __cudaRegisterFunction, __cudaRegisterVar, __cudaRegisterTexture,
 *     __cudaUnregisterFatBinary) do not use the driver. They record the module handle and succeed.
 *   - cudaCreateChannelDesc does not use the driver. It returns the channel descriptor.
 *   - Each other call needs a CUDA context. It returns cudaErrorInsufficientDriver (35) and records
 *     that error as the last error of the calling thread. cudaGetLastError returns that error and
 *     resets it to cudaSuccess.
 * PhysXDevice.dll finds no nvcuda.dll ("CUDA unavailable"), so PhysX simulates on the CPU and does not
 * call the device functions in normal operation.
 * All functions use __stdcall (CUDARTAPI on 32-bit Windows). */
#include "rt.h"
#include <pthread.h>

#define cudaSuccess 0u
#define cudaErrorInvalidValue 11u
#define cudaErrorInsufficientDriver 35u

static _Thread_local uint32_t last_error;   /* per thread, as in the CUDA runtime */
static uint32_t fail(uint32_t e) { last_error = e; return e; }
static uint32_t no_driver(void) { return fail(cudaErrorInsufficientDriver); }

/* fat-binary module handles: a guest word that holds the fatCubin pointer (void ** in the CUDA ABI) */
#define MAX_MODULES 64
static uint32_t modules[MAX_MODULES];
static pthread_mutex_t mod_mu = PTHREAD_MUTEX_INITIALIZER;

static bool module_known(uint32_t h) {
    if (!h) return false;
    pthread_mutex_lock(&mod_mu);
    bool ok = false;
    for (int i = 0; i < MAX_MODULES && !ok; i++) ok = modules[i] == h;
    pthread_mutex_unlock(&mod_mu);
    return ok;
}
static void check_module(uint32_t h, const char *fn) {
    if (!module_known(h)) rt_fatal("[cudart] %s: %08x is not a module handle from __cudaRegisterFatBinary", fn, h);
}

/* void ** __cudaRegisterFatBinary(void *fatCubin) */
STDCALL(cudart32_41_22, __cudaRegisterFatBinary, 1) {
    uint32_t fat = ARG(0);
    uint32_t h = gcalloc(4);
    if (!h) rt_fatal("[cudart] __cudaRegisterFatBinary: no guest memory for the module handle");
    wr32(h, fat);
    pthread_mutex_lock(&mod_mu);
    int k = -1;
    for (int i = 0; i < MAX_MODULES && k < 0; i++) if (!modules[i]) k = i;
    if (k >= 0) modules[k] = h;
    pthread_mutex_unlock(&mod_mu);
    if (k < 0) rt_fatal("[cudart] __cudaRegisterFatBinary: more than %d CUDA modules", MAX_MODULES);
    return h;
}
/* void __cudaUnregisterFatBinary(void **fatCubinHandle) */
STDCALL(cudart32_41_22, __cudaUnregisterFatBinary, 1) {
    uint32_t h = ARG(0);
    pthread_mutex_lock(&mod_mu);
    int k = -1;
    for (int i = 0; i < MAX_MODULES && k < 0; i++) if (h && modules[i] == h) k = i;
    if (k >= 0) modules[k] = 0;
    pthread_mutex_unlock(&mod_mu);
    if (k < 0) rt_fatal("[cudart] __cudaUnregisterFatBinary: %08x is not a module handle from __cudaRegisterFatBinary", h);
    gfree(h);
    return 0;
}
/* void __cudaRegisterFunction(void **handle, const char *hostFun, char *deviceFun, const char *deviceName,
 *                             int thread_limit, uint3 *tid, uint3 *bid, dim3 *bDim, dim3 *gDim, int *wSize) */
STDCALL(cudart32_41_22, __cudaRegisterFunction, 10) { check_module(ARG(0), "__cudaRegisterFunction"); return 0; }
/* void __cudaRegisterVar(void **handle, char *hostVar, char *deviceAddress, const char *deviceName,
 *                        int ext, int size, int constant, int global) */
STDCALL(cudart32_41_22, __cudaRegisterVar, 8) { check_module(ARG(0), "__cudaRegisterVar"); return 0; }
/* void __cudaRegisterTexture(void **handle, const struct textureReference *hostVar, const void **deviceAddress,
 *                            const char *deviceName, int dim, int norm, int ext) */
STDCALL(cudart32_41_22, __cudaRegisterTexture, 7) { check_module(ARG(0), "__cudaRegisterTexture"); return 0; }

/* struct cudaChannelFormatDesc cudaCreateChannelDesc(int x, int y, int z, int w, enum cudaChannelFormatKind f):
 * the 20-byte result goes to the hidden pointer (argument 0), which is also the return value */
STDCALL(cudart32_41_22, cudaCreateChannelDesc, 6) {
    uint32_t r = ARG(0);
    for (uint32_t i = 0; i < 5; i++) wr32(r + 4 * i, ARG(1 + i));
    return r;
}

/* cudaError_t cudaGetLastError(void) */
STDCALL(cudart32_41_22, cudaGetLastError, 0) { uint32_t e = last_error; last_error = cudaSuccess; return e; }

/* the calls that need a CUDA context */
STDCALL(cudart32_41_22, cudaGetDeviceProperties, 2) {        /* (struct cudaDeviceProp *prop, int device) */
    if (!ARG(0)) return fail(cudaErrorInvalidValue);
    return no_driver();
}
STDCALL(cudart32_41_22, cudaThreadSynchronize, 0) { return no_driver(); }
STDCALL(cudart32_41_22, cudaMalloc, 2) { return no_driver(); }               /* (void **devPtr, size_t size) */
STDCALL(cudart32_41_22, cudaMallocHost, 2) { return no_driver(); }           /* (void **ptr, size_t size) */
STDCALL(cudart32_41_22, cudaFree, 1) { return no_driver(); }                 /* (void *devPtr) */
STDCALL(cudart32_41_22, cudaFreeHost, 1) { return no_driver(); }             /* (void *ptr) */
STDCALL(cudart32_41_22, cudaMemcpy, 4) { return no_driver(); }               /* (dst, src, count, kind) */
STDCALL(cudart32_41_22, cudaMemcpyAsync, 5) { return no_driver(); }          /* (dst, src, count, kind, stream) */
STDCALL(cudart32_41_22, cudaMemcpyToSymbolAsync, 6) { return no_driver(); }  /* (symbol, src, count, offset, kind, stream) */
STDCALL(cudart32_41_22, cudaMemset, 3) { return no_driver(); }               /* (devPtr, value, count) */
STDCALL(cudart32_41_22, cudaEventCreate, 1) { return no_driver(); }          /* (cudaEvent_t *event) */
STDCALL(cudart32_41_22, cudaEventRecord, 2) { return no_driver(); }          /* (event, stream) */
STDCALL(cudart32_41_22, cudaEventQuery, 1) { return no_driver(); }           /* (event) */
STDCALL(cudart32_41_22, cudaEventSynchronize, 1) { return no_driver(); }     /* (event) */
STDCALL(cudart32_41_22, cudaEventElapsedTime, 3) { return no_driver(); }     /* (float *ms, start, end) */
STDCALL(cudart32_41_22, cudaBindTexture, 5) { return no_driver(); }          /* (offset, texref, devPtr, desc, size) */
STDCALL(cudart32_41_22, cudaUnbindTexture, 1) { return no_driver(); }        /* (texref) */
/* cudaConfigureCall(dim3 gridDim, dim3 blockDim, size_t sharedMem, cudaStream_t stream): dim3 is 12 bytes by value */
STDCALL(cudart32_41_22, cudaConfigureCall, 8) { return no_driver(); }
STDCALL(cudart32_41_22, cudaSetupArgument, 3) { return no_driver(); }        /* (arg, size, offset) */
STDCALL(cudart32_41_22, cudaLaunch, 1) { return no_driver(); }               /* (const char *entry) */
