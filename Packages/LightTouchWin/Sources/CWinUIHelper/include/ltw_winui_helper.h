#ifndef LTW_WINUI_HELPER_H
#define LTW_WINUI_HELPER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Copy BGRA pixels directly into a WinRT Windows.Storage.Streams.IBuffer via IBufferByteAccess. */
int ltw_ibuffer_copy_bgra(void *ibuffer_iunknown, const uint8_t *src, uint32_t byte_count);

#ifdef __cplusplus
}
#endif

#endif
