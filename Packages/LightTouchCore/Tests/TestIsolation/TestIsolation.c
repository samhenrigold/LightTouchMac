// Every LightTouchCore test process gets a private home and app state before anything reads them: Bundled,
// logEvent, the IPA library and the caches resolve through LTM_STATE_DIR and the user's home, so a test that forgets
// to isolate itself still never touches the real library (~/Library/Application Support, Logs, Caches).
#ifdef _WIN32
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "TestIsolation.h"

static char root[MAX_PATH];
static char home[MAX_PATH];

static void remove_tree(const char *path) {
    char pattern[MAX_PATH];
    snprintf(pattern, sizeof pattern, "%s\\*", path);
    WIN32_FIND_DATAA fd;
    HANDLE h = FindFirstFileA(pattern, &fd);
    if (h != INVALID_HANDLE_VALUE) {
        do {
            if (strcmp(fd.cFileName, ".") == 0 || strcmp(fd.cFileName, "..") == 0)
                continue;
            char child[MAX_PATH];
            snprintf(child, sizeof child, "%s\\%s", path, fd.cFileName);
            if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
                remove_tree(child);
            } else {
                SetFileAttributesA(child, FILE_ATTRIBUTE_NORMAL);
                DeleteFileA(child);
            }
        } while (FindNextFileA(h, &fd));
        FindClose(h);
    }
    RemoveDirectoryA(path);
}

static void cleanup(void) {
    if (root[0])
        remove_tree(root);
}

__attribute__((constructor)) static void isolate(void) {
    const char *existing = getenv("LTM_TEST_ROOT");
    if (existing && *existing) {
        const char *h = getenv("HOME");
        if (!h || !*h)
            h = getenv("USERPROFILE");
        snprintf(home, sizeof home, "%s", h ? h : "");
        return;
    }
    char tmp[MAX_PATH];
    DWORD n = GetTempPathA(MAX_PATH, tmp);
    if (n == 0 || n >= MAX_PATH)
        snprintf(tmp, sizeof tmp, ".");
    snprintf(root, sizeof root, "%sltm-tests-%lu-%llu", tmp, (unsigned long)GetCurrentProcessId(),
             (unsigned long long)GetTickCount64());
    CreateDirectoryA(root, NULL);
    char state[MAX_PATH], library[MAX_PATH];
    snprintf(home, sizeof home, "%s\\home", root);
    snprintf(library, sizeof library, "%s\\Library", home);
    snprintf(state, sizeof state, "%s\\state", root);
    CreateDirectoryA(home, NULL);
    CreateDirectoryA(library, NULL);
    _putenv_s("USERPROFILE", home);
    _putenv_s("HOME", home);
    _putenv_s("LTM_STATE_DIR", state);
    _putenv_s("LTM_TEST_ROOT", root);
    atexit(cleanup);
}

const char *ltm_test_home(void) { return home; }
#else
#ifndef _XOPEN_SOURCE
#define _XOPEN_SOURCE 700
#endif
#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE
#endif
#include <ftw.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include "TestIsolation.h"

static char root[PATH_MAX];
static char home[PATH_MAX];

static int remove_entry(const char *path, const struct stat *sb, int flag, struct FTW *ftw) {
    (void)sb;
    (void)flag;
    (void)ftw;
    return remove(path);
}

static void cleanup(void) {
    if (root[0])
        nftw(root, remove_entry, 16, FTW_DEPTH | FTW_PHYS);
}

__attribute__((constructor)) static void isolate(void) {
    // An exit test's child process (#expect(processExitsWith:)) inherits this environment and dies without atexit:
    // it uses its parent's root, which the parent removes.
    if (getenv("LTM_TEST_ROOT")) {
        snprintf(home, sizeof home, "%s", getenv("HOME"));
        return;
    }
    const char *tmp = getenv("TMPDIR");
    snprintf(root, sizeof root, "%s/ltm-tests-XXXXXX", tmp && *tmp ? tmp : "/tmp");
    if (!mkdtemp(root)) {
        perror("ltm tests: mkdtemp");
        abort();
    }
    char state[PATH_MAX], library[PATH_MAX];
    snprintf(home, sizeof home, "%s/home", root);
    snprintf(library, sizeof library, "%s/Library", home);
    snprintf(state, sizeof state, "%s/state", root);
    if (mkdir(home, 0700) || mkdir(library, 0700)) {
        perror("ltm tests: mkdir");
        abort();
    }
    setenv("CFFIXED_USER_HOME", home, 1);
    setenv("HOME", home, 1);
    setenv("LTM_STATE_DIR", state, 1);
    setenv("LTM_TEST_ROOT", root, 1);
    atexit(cleanup);
}

const char *ltm_test_home(void) { return home; }
#endif
