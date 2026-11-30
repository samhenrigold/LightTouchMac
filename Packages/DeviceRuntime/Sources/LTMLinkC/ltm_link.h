// C glue for the app <-> LightTouchDevice link:
// atomics on the shared status block (Swift cannot put an atomic at an arbitrary
// address), the Mach rendezvous that moves IOSurface ports, and posix_spawn with
// the link socket as fd 3 (Foundation's Process cannot pass an extra descriptor).
#ifndef LTM_LINK_H
#define LTM_LINK_H

#include <stddef.h>
#include <stdint.h>

static inline uint64_t ltm_load(const volatile uint64_t *p) { return __atomic_load_n(p, __ATOMIC_ACQUIRE); }
static inline void ltm_store(volatile uint64_t *p, uint64_t v) { __atomic_store_n(p, v, __ATOMIC_RELEASE); }
// Seq-cst pair for the frame handshake (writer: store serial, load held; reader:
// store held, load serial). Acquire/release alone would let both sides miss.
static inline uint64_t ltm_load_seq(const volatile uint64_t *p) { return __atomic_load_n(p, __ATOMIC_SEQ_CST); }
static inline void ltm_store_seq(volatile uint64_t *p, uint64_t v) { __atomic_store_n(p, v, __ATOMIC_SEQ_CST); }
static inline uint64_t ltm_add(volatile uint64_t *p, uint64_t v) { return __atomic_add_fetch(p, v, __ATOMIC_RELEASE); }

#ifdef __APPLE__

#include <mach/mach.h>
#include <sys/types.h>

#define LTM_MAX_PORTS 4 // status block + 3-surface frame ring
#define LTM_HELLO_ID 0x4C544D48 // 'LTMH'

typedef struct {
    char token[64]; // the one-time token from argv, NUL-terminated
    uint32_t protocol_version;
    uint64_t generation; // ring generation; 0 = status block only
    int nports; // -1: malformed message (ports already destroyed)
    mach_port_t ports[LTM_MAX_PORTS];
    audit_token_t audit; // the sender, from the kernel's audit trailer
    pid_t pid; // the audit token's pid
} ltm_hello;

// App: check the per-process name in with launchd. (A dynamic NSXPCListener is refused.)
kern_return_t ltm_check_in(const char *name, mach_port_t *rx);
// Helper: look the name up and send the token + surface ports (IOSurfaceCreateMachPort; moved).
kern_return_t ltm_send_hello(const char *name, const char *token, uint32_t protocol_version, uint64_t generation,
                             const mach_port_t *ports, int n);
// App: receive one hello; timeout_ms < 0 waits forever.
kern_return_t ltm_recv_hello(mach_port_t rx, int timeout_ms, ltm_hello *out);
// Spawn with stdin in_fd (/dev/null when < 0), stdout+stderr on out_fd, the link socket on fd 3, a sandboxed
// helper's USB bridge socket on fd 4 (bridge_fd >= 0) and nothing else inherited (POSIX_SPAWN_CLOEXEC_DEFAULT),
// default signal dispositions. Returns the pid, or -errno.
pid_t ltm_spawn(const char *path, char *const argv[], char *const envp[], int in_fd, int out_fd, int link_fd,
                int bridge_fd);
// One byte and, when fd >= 0, the descriptor (SCM_RIGHTS) on the Unix socket `sock`. 0, or -errno.
int ltm_send_fd(int sock, char byte, int fd);
// The byte and the descriptor ltm_send_fd sent (*fd -1 without one). 1, 0 at end of file, or -errno.
int ltm_recv_fd(int sock, char *byte, int *fd);

#else
// Cross-platform file-backed shared memory for Linux and Windows helpers.
void *ltm_shm_map_file(const char *path, size_t size, int create, int readonly, void **out_handle);
void ltm_shm_unmap(void *ptr, size_t size, void *handle);
int32_t ltm_current_pid(void);
uint64_t ltm_monotonic_ns(void);
void ltm_set_stdio_binary(void);
int ltm_detach_link_stdout(void);
void ltm_set_env(const char *key, const char *value);
void *ltm_dlopen(const char *path);
void *ltm_dlsym(void *handle, const char *name);
const char *ltm_dlerror(void);
#endif
#endif
