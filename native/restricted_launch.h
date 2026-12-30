#pragma once

#include <limits.h>
#include <pwd.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

extern char **environ;
extern int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t *, int);

// The gated launcher adds the engine root, process and network restrictions
// and checks the parent's release deadlines again after installing the policy.
extern int apply_restrictions(const char *policy, uint64_t flags,
                              const char *const parameters[], char **error);

// Simulated permission responses never grant access to the corresponding
// host services. The agent and app share this process and the same sandbox.
static const char appsim_launch_policy[] =
    "(version 1)(allow default)"
    "(deny device-camera)(deny device-microphone)"
    "(deny mach-lookup (global-name-regex #\"^com\\.apple\\."
        "(tccd|contactsd|contacts\\.|AddressBook\\.|calaccessd|CalendarAgent|remindd|"
        "photos\\.service|photolibraryd|locationd|bluetoothd|server\\.bluetooth)\"))"
    "(deny mach-lookup (global-name-regex #\"^com\\.apple\\.(SecurityServer$|securityd|secd)\"))"

    // UIKit reads a small set of system preferences. Writes stay disabled.
    "(deny user-preference-write)(deny user-preference-read)"
    "(allow user-preference-read (preference-domain"
        " \"kCFPreferencesAnyApplication\" \"com.apple.accessibility\" \"com.apple.universalaccess\""
        " \"com.apple.mediaaccessibility\" \"com.apple.coregraphics\" \"com.apple.hitoolbox\""
        " \"com.apple.keyboard.preferences\" \"com.apple.cfnetwork\""
        " \"com.apple.speech.recognition.applespeechrecognition.prefs\"))"
    "(deny lsopen)(deny appleevent-send)(deny job-creation)"
    "(deny signal)(allow signal (target self))"
    "(deny process-exec*)(allow process-exec* (subpath (param \"APP\")))"

    // Allow writes inside the two persistent directories and Foundation's
    // temporary replacement prefix. Protect the directory entries themselves.
    "(deny file-write*)"
    "(allow file-write* (subpath (param \"DATA\")) (subpath (param \"STATE\"))"
        " (literal \"/dev/null\") (prefix (param \"SCRATCH\")))"
    "(deny file-write* (literal (param \"DATA\")) (literal (param \"STATE\")))"
    "(deny file-read-data (subpath (param \"HOME\")) (subpath \"/Users\") (subpath \"/Volumes\")"
        " (subpath \"/private/tmp\") (subpath \"/private/var/tmp\"))"
    "(allow file-read-data (subpath (param \"COPY\")) (literal (param \"AGENT\")))";

// The engine supplies a canonical instance root. Require every private
// object used in the policy to resolve exactly where the engine placed it.
static int appsim_launch_path(const char *base, const char *suffix, mode_t type,
                              char path[PATH_MAX]) {
    if (!base || base[0] != '/') return 0;
    int length = snprintf(path, PATH_MAX, "%s%s", base, suffix);
    if (length < 0 || length >= PATH_MAX) return 0;
    struct stat info;
    char resolved[PATH_MAX];
    return !lstat(path, &info) && (info.st_mode & S_IFMT) == type &&
           realpath(path, resolved) && !strcmp(path, resolved);
}

static int launch_restricted(int argc, char **argv) {
    // The launcher supplies font smoothing and optionally language and locale.
    // The app executable is a direct child of the bundle.
    if ((argc != 4 && argc != 8) || !argv || !argv[1] || argv[argc]) return 73;
    char copy[PATH_MAX], data[PATH_MAX], state[PATH_MAX], app[PATH_MAX], agent[PATH_MAX];
    const char *library = getenv("APPSIM_AGENT");
    if (!appsim_launch_path(getenv("APPSIM_DIR"), "", S_IFDIR, copy) ||
        !appsim_launch_path(copy, "/home", S_IFDIR, data) ||
        !appsim_launch_path(copy, "/state", S_IFDIR, state) ||
        !appsim_launch_path(copy, "/app.app", S_IFDIR, app) ||
        !appsim_launch_path(copy, "/bin/agent.dylib", S_IFREG, agent) ||
        !library || strcmp(library, agent)) return 73;

    const char *leaf = strrchr(argv[1], '/');
    char executable[PATH_MAX];
    if (!leaf || !leaf[1] || !appsim_launch_path(app, leaf, S_IFREG, executable) ||
        strcmp(argv[1], executable)) return 73;

    // HOME and TMPDIR already identify the copy. Resolve the host paths
    // independently so the policy still covers the real account.
    struct passwd *account = getpwuid(getuid());
    char home[PATH_MAX], temp[PATH_MAX], resolved[PATH_MAX], scratch[PATH_MAX];
    if (!account || !account->pw_dir || !realpath(account->pw_dir, home)) return 73;
    size_t size = confstr(_CS_DARWIN_USER_TEMP_DIR, temp, sizeof temp);
    if (!size || size > sizeof temp || !realpath(temp, resolved)) return 73;
    const char *name = getenv("APPSIM_REPLACEMENT_NAME");
    if (name && (!*name || strlen(name) > 200 || strpbrk(name, "/:") ||
                 !strcmp(name, ".") || !strcmp(name, ".."))) return 73;
    int length = snprintf(scratch, sizeof scratch, "%s/TemporaryItems/NSIRD_%s_",
                          resolved, name ? name : leaf + 1);
    if (name && unsetenv("APPSIM_REPLACEMENT_NAME")) return 73;
    if (length < 0 || (size_t)length >= sizeof scratch) return 73;

    const char *const parameters[] = {
        "HOME", home, "COPY", copy, "DATA", data, "STATE", state,
        "APP", app, "AGENT", agent, "SCRATCH", scratch, NULL
    };
    if (setenv("DYLD_INSERT_LIBRARIES", agent, 1)) return 73;

    // Keep the PID already published by the supervisor. Refuse to launch
    // if the new image could inherit the caller's privacy permissions.
    posix_spawnattr_t attributes;
    if (posix_spawnattr_init(&attributes)) return 71;
    if (posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETEXEC) ||
        responsibility_spawnattrs_setdisclaim(&attributes, 1)) {
        posix_spawnattr_destroy(&attributes);
        return 71;
    }
    char *error = NULL;
    if (apply_restrictions(appsim_launch_policy, 0, parameters, &error)) {
        posix_spawnattr_destroy(&attributes);
        return 73;
    }

    // With SETEXEC, successful replacement never returns to this launcher.
    pid_t child;
    (void)posix_spawn(&child, executable, NULL, &attributes, argv + 1, environ);
    posix_spawnattr_destroy(&attributes);
    return 72;
}
