#include "ltw_winui_helper.h"
#include <objbase.h>
#include <string.h>

/* {905a0fef-bc53-11df-8c49-001e4fc686da} */
static const GUID IID_IBufferByteAccess = {
    0x905a0fef, 0xbc53, 0x11df, {0x8c, 0x49, 0x00, 0x1e, 0x4f, 0xc6, 0x86, 0xda}};

typedef struct LTW_IBufferByteAccessVtbl {
    HRESULT(STDMETHODCALLTYPE *QueryInterface)(void *This, REFIID riid, void **ppvObject);
    ULONG(STDMETHODCALLTYPE *AddRef)(void *This);
    ULONG(STDMETHODCALLTYPE *Release)(void *This);
    HRESULT(STDMETHODCALLTYPE *Buffer)(void *This, uint8_t **value);
} LTW_IBufferByteAccessVtbl;

typedef struct LTW_IBufferByteAccess {
    const LTW_IBufferByteAccessVtbl *lpVtbl;
} LTW_IBufferByteAccess;

int ltw_ibuffer_copy_bgra(void *ibuffer_iunknown, const uint8_t *src, uint32_t byte_count) {
    if (!ibuffer_iunknown || !src || byte_count == 0)
        return 0;
    IUnknown *unk = (IUnknown *)ibuffer_iunknown;
    LTW_IBufferByteAccess *access = NULL;
    HRESULT hr = unk->lpVtbl->QueryInterface(unk, &IID_IBufferByteAccess, (void **)&access);
    if (FAILED(hr) || !access)
        return 0;
    uint8_t *dst = NULL;
    hr = access->lpVtbl->Buffer(access, &dst);
    int ok = 0;
    if (SUCCEEDED(hr) && dst) {
        memcpy(dst, src, byte_count);
        for (uint32_t i = 3; i < byte_count; i += 4) {
            dst[i] = 0xFF;
        }
        ok = 1;
    }
    access->lpVtbl->Release(access);
    return ok;
}
