#ifndef LT_CZLIB_H
#define LT_CZLIB_H

#include <stdint.h>
#include <zlib.h>

#if !defined(__APPLE__)
typedef uint32_t copyfile_flags_t;
#define COPYFILE_CLONE ((uint32_t)0)
#define CLONE_NOFOLLOW ((uint32_t)0)
#define UF_IMMUTABLE ((uint32_t)0x2)
#define UF_COMPRESSED ((uint32_t)0x20)
#ifndef SEEK_DATA
#define SEEK_DATA 3
#endif
#ifndef SEEK_HOLE
#define SEEK_HOLE 4
#endif
#endif

#if defined(_WIN32)
#include <stddef.h>
#include <sys/types.h>
typedef ptrdiff_t ssize_t;
#define R_OK 4
#define W_OK 2
#define F_OK 0
#ifndef S_IFLNK
#define S_IFLNK ((uint16_t)0120000)
#endif
#define O_CLOEXEC 0
#define O_NOFOLLOW 0
#endif

#endif
