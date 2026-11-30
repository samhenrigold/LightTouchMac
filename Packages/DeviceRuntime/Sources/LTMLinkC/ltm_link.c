#include "ltm_link.h"
#ifdef __APPLE__
#include <servers/bootstrap.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <signal.h>
#include <spawn.h>
#include <string.h>
#include <unistd.h>
#pragma clang diagnostic ignored "-Wdeprecated-declarations" // bootstrap_check_in

typedef struct {
    mach_msg_header_t h;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t ports[LTM_MAX_PORTS];
    uint32_t protocol_version;
    int32_t nports;
    uint64_t generation;
    char token[64];
} hello_msg;

typedef struct {
    hello_msg m;
    mach_msg_audit_trailer_t trailer;
} hello_rcv;

kern_return_t ltm_check_in(const char *name, mach_port_t *rx) { return bootstrap_check_in(bootstrap_port, name, rx); }

kern_return_t ltm_send_hello(const char *name, const char *token, uint32_t protocol_version, uint64_t generation,
                             const mach_port_t *ports, int n) {
    if (n < 0 || n > LTM_MAX_PORTS)
        return KERN_INVALID_ARGUMENT;
    mach_port_t dest;
    kern_return_t kr = bootstrap_look_up(bootstrap_port, name, &dest);
    if (kr)
        return kr;
    hello_msg m;
    memset(&m, 0, sizeof m);
    m.h.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0) | MACH_MSGH_BITS_COMPLEX;
    m.h.msgh_size = sizeof m;
    m.h.msgh_remote_port = dest;
    m.h.msgh_id = LTM_HELLO_ID;
    m.body.msgh_descriptor_count = LTM_MAX_PORTS;
    for (int i = 0; i < LTM_MAX_PORTS; i++) {
        m.ports[i].type = MACH_MSG_PORT_DESCRIPTOR;
        m.ports[i].name = i < n ? ports[i] : MACH_PORT_NULL;
        m.ports[i].disposition = MACH_MSG_TYPE_MOVE_SEND;
    }
    m.protocol_version = protocol_version;
    m.nports = n;
    m.generation = generation;
    strlcpy(m.token, token, sizeof m.token);
    kr = mach_msg(&m.h, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof m, 0, 0, 2000, 0);
    if (kr) { // the rights were not moved: release them here
        for (int i = 0; i < n; i++)
            if (ports[i])
                mach_port_deallocate(mach_task_self(), ports[i]);
    }
    mach_port_deallocate(mach_task_self(), dest);
    return kr;
}

kern_return_t ltm_recv_hello(mach_port_t rx, int timeout_ms, ltm_hello *out) {
    hello_rcv r;
    memset(&r, 0, sizeof r);
    memset(out, 0, sizeof *out);
    mach_msg_option_t opt = MACH_RCV_MSG | MACH_RCV_LARGE | MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
                            MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT);
    if (timeout_ms >= 0)
        opt |= MACH_RCV_TIMEOUT;
    kern_return_t kr = mach_msg(&r.m.h, opt, 0, sizeof r, rx, timeout_ms < 0 ? 0 : (mach_msg_timeout_t)timeout_ms, 0);
    if (kr == MACH_RCV_TOO_LARGE) {
        // Oversized junk from someone who looked the name up: drop it.
        mach_msg(&r.m.h, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, 0, rx, 0, 0);
        out->nports = -1;
        return KERN_SUCCESS;
    }
    if (kr)
        return kr;
    mach_msg_audit_trailer_t *t = (mach_msg_audit_trailer_t *)((uint8_t *)&r.m + r.m.h.msgh_size);
    out->audit = t->msgh_audit;
    out->pid = (pid_t)t->msgh_audit.val[5]; // audit_token_to_pid(), without linking libbsm
    if (!(r.m.h.msgh_bits & MACH_MSGH_BITS_COMPLEX) || r.m.h.msgh_size != sizeof(hello_msg) ||
        r.m.h.msgh_id != LTM_HELLO_ID || r.m.body.msgh_descriptor_count != LTM_MAX_PORTS || r.m.nports < 0 ||
        r.m.nports > LTM_MAX_PORTS) {
        mach_msg_destroy(&r.m.h);
        out->nports = -1;
        return KERN_SUCCESS;
    }
    out->nports = r.m.nports;
    for (int i = 0; i < LTM_MAX_PORTS; i++) {
        if (i < r.m.nports)
            out->ports[i] = r.m.ports[i].name;
        else if (r.m.ports[i].name)
            mach_port_deallocate(mach_task_self(), r.m.ports[i].name);
    }
    out->protocol_version = r.m.protocol_version;
    out->generation = r.m.generation;
    memcpy(out->token, r.m.token, sizeof out->token);
    out->token[63] = 0;
    return KERN_SUCCESS;
}

int ltm_send_fd(int sock, char byte, int fd) {
    struct iovec iov = {.iov_base = &byte, .iov_len = 1};
    union {
        struct cmsghdr header;
        char space[CMSG_SPACE(sizeof(int))];
    } control;
    struct msghdr msg = {.msg_iov = &iov, .msg_iovlen = 1};
    if (fd >= 0) {
        memset(&control, 0, sizeof control);
        msg.msg_control = control.space;
        msg.msg_controllen = sizeof control.space;
        struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_RIGHTS;
        c->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(c), &fd, sizeof(int));
    }
    ssize_t n;
    do {
        n = sendmsg(sock, &msg, 0);
    } while (n < 0 && errno == EINTR);
    return n == 1 ? 0 : -errno;
}

int ltm_recv_fd(int sock, char *byte, int *fd) {
    struct iovec iov = {.iov_base = byte, .iov_len = 1};
    union {
        struct cmsghdr header;
        char space[CMSG_SPACE(sizeof(int))];
    } control;
    struct msghdr msg = {
        .msg_iov = &iov, .msg_iovlen = 1, .msg_control = control.space, .msg_controllen = sizeof control.space};
    *fd = -1;
    ssize_t n;
    do {
        n = recvmsg(sock, &msg, 0);
    } while (n < 0 && errno == EINTR);
    if (n <= 0)
        return n == 0 ? 0 : -errno;
    for (struct cmsghdr *c = CMSG_FIRSTHDR(&msg); c; c = CMSG_NXTHDR(&msg, c)) {
        if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS && c->cmsg_len == CMSG_LEN(sizeof(int))) {
            memcpy(fd, CMSG_DATA(c), sizeof(int));
            fcntl(*fd, F_SETFD, FD_CLOEXEC);
        }
    }
    return 1;
}

pid_t ltm_spawn(const char *path, char *const argv[], char *const envp[], int in_fd, int out_fd, int link_fd,
                int bridge_fd) {
    posix_spawn_file_actions_t fa;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&fa);
    posix_spawnattr_init(&attr);
    if (in_fd >= 0)
        posix_spawn_file_actions_adddup2(&fa, in_fd, 0);
    else
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
    if (out_fd >= 0) {
        posix_spawn_file_actions_adddup2(&fa, out_fd, 1);
        posix_spawn_file_actions_adddup2(&fa, out_fd, 2);
    } else {
        posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0);
        posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0);
    }
    if (link_fd >= 0)
        posix_spawn_file_actions_adddup2(&fa, link_fd, 3);
    if (bridge_fd >= 0)
        posix_spawn_file_actions_adddup2(&fa, bridge_fd, 4);
    sigset_t all, none;
    sigfillset(&all);
    sigemptyset(&none);
    posix_spawnattr_setsigdefault(&attr, &all);
    posix_spawnattr_setsigmask(&attr, &none);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);
    pid_t pid = -1;
    int rc = posix_spawn(&pid, path, &fa, &attr, argv, envp);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    return rc ? -rc : pid;
}

#else
#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <fcntl.h>
#include <io.h>
#include <stdio.h>
#include <stdlib.h>
#include <windows.h>

void *ltm_shm_map_file(const char *path, size_t size, int create, int readonly, void **out_handle) {
    if (out_handle)
        *out_handle = NULL;
    if (!path || size == 0)
        return NULL;
    DWORD access = readonly ? GENERIC_READ : (GENERIC_READ | GENERIC_WRITE);
    DWORD share = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
    DWORD disp = create ? CREATE_ALWAYS : OPEN_EXISTING;
    HANDLE file = CreateFileA(path, access, share, NULL, disp, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE)
        return NULL;
    if (create && !readonly) {
        LARGE_INTEGER li;
        li.QuadPart = (LONGLONG)size;
        if (!SetFilePointerEx(file, li, NULL, FILE_BEGIN) || !SetEndOfFile(file)) {
            CloseHandle(file);
            return NULL;
        }
    }
    DWORD protect = readonly ? PAGE_READONLY : PAGE_READWRITE;
    HANDLE mapping = CreateFileMappingA(file, NULL, protect, (DWORD)(size >> 32), (DWORD)(size & 0xFFFFFFFFu), NULL);
    CloseHandle(file);
    if (!mapping)
        return NULL;
    DWORD view_access = readonly ? FILE_MAP_READ : FILE_MAP_ALL_ACCESS;
    void *ptr = MapViewOfFile(mapping, view_access, 0, 0, size);
    if (!ptr) {
        CloseHandle(mapping);
        return NULL;
    }
    if (out_handle)
        *out_handle = (void *)mapping;
    else
        CloseHandle(mapping);
    return ptr;
}

void ltm_shm_unmap(void *ptr, size_t size, void *handle) {
    (void)size;
    if (ptr)
        UnmapViewOfFile(ptr);
    if (handle)
        CloseHandle((HANDLE)handle);
}

int32_t ltm_current_pid(void) { return (int32_t)GetCurrentProcessId(); }

uint64_t ltm_monotonic_ns(void) {
    LARGE_INTEGER freq, now;
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&now);
    return (uint64_t)((double)now.QuadPart * 1e9 / (double)freq.QuadPart);
}

void ltm_set_stdio_binary(void) {
    _setmode(_fileno(stdin), _O_BINARY);
    _setmode(_fileno(stdout), _O_BINARY);
}

int ltm_detach_link_stdout(void) {
    int saved = _dup(1);
    if (saved >= 0) {
        _setmode(saved, _O_BINARY);
        _dup2(2, 1);
    }
    return saved;
}

void ltm_set_env(const char *key, const char *value) {
    if (key && value)
        _putenv_s(key, value);
}

void *ltm_dlopen(const char *path) {
    if (!path)
        return NULL;
    return (void *)LoadLibraryA(path);
}

void *ltm_dlsym(void *handle, const char *name) {
    if (!handle || !name)
        return NULL;
    return (void *)GetProcAddress((HMODULE)handle, name);
}

const char *ltm_dlerror(void) {
    static char buf[256];
    DWORD err = GetLastError();
    snprintf(buf, sizeof(buf), "Win32 error %lu", (unsigned long)err);
    return buf;
}
#else
#include <dlfcn.h>
#include <fcntl.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

void *ltm_shm_map_file(const char *path, size_t size, int create, int readonly, void **out_handle) {
    if (out_handle)
        *out_handle = NULL;
    if (!path || size == 0)
        return NULL;
    int flags = readonly ? O_RDONLY : (create ? (O_RDWR | O_CREAT | O_TRUNC) : O_RDWR);
    int fd = open(path, flags, 0600);
    if (fd < 0)
        return NULL;
    if (create && !readonly) {
        if (ftruncate(fd, (off_t)size) != 0) {
            close(fd);
            return NULL;
        }
    }
    int prot = readonly ? PROT_READ : (PROT_READ | PROT_WRITE);
    void *ptr = mmap(NULL, size, prot, MAP_SHARED, fd, 0);
    close(fd);
    if (ptr == MAP_FAILED)
        return NULL;
    return ptr;
}

void ltm_shm_unmap(void *ptr, size_t size, void *handle) {
    (void)handle;
    if (ptr && size > 0)
        munmap(ptr, size);
}

int32_t ltm_current_pid(void) { return (int32_t)getpid(); }

uint64_t ltm_monotonic_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

void ltm_set_stdio_binary(void) {}

int ltm_detach_link_stdout(void) {
    int saved = dup(1);
    if (saved >= 0) {
        dup2(2, 1);
    }
    return saved;
}

void ltm_set_env(const char *key, const char *value) {
    if (key && value)
        setenv(key, value, 1);
}

void *ltm_dlopen(const char *path) {
    if (!path)
        return NULL;
    return dlopen(path, RTLD_NOW | RTLD_LOCAL);
}

void *ltm_dlsym(void *handle, const char *name) {
    if (!handle || !name)
        return NULL;
    return dlsym(handle, name);
}

const char *ltm_dlerror(void) {
    const char *e = dlerror();
    return e ? e : "unknown dlerror";
}
#endif
#endif
