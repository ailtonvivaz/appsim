#include "restricted_launch.h"

#include <fcntl.h>
#include "parent_guard.h"
#include <errno.h>

extern int sandbox_init_with_parameters(const char *, uint64_t, const char *const[], char **);

static AppsimPulse release;

int apply_restrictions(const char *policy, uint64_t flags, const char *const parameters[], char **error) {
    // The first profile supports a single app process. A forked helper could
    // retain a control descriptor after its owner has exited.
    // Cover custom state roots even outside the user's home directory.
    const char *extended[32];
    char root[PATH_MAX];
    const char *base = getenv("APPSIM_DIR");
    if (!base || !realpath(base,root)) return -1;
    char *id = strrchr(root,'/');
    if (!id || !id[1]) return -1;
    *id = 0;
    char *parent = strrchr(root,'/');
    if (!parent || parent == root || strcmp(parent,"/instances")) return -1;
    *parent = 0;
    size_t count = 0;
    while (parameters[count]) {
        if (count >= 28) return -1;
        extended[count] = parameters[count];
        ++count;
    }
    extended[count++] = "ENGINE";
    extended[count++] = root;
    extended[count] = NULL;
    const char *offline = getenv("APPSIM_OFFLINE");
    if (!offline || (strcmp(offline, "0") && strcmp(offline, "1"))) return -1;
    const char *port = getenv("APPSIM_LOOPBACK_PORT");
    if (!port) return -1;
    char loopback[96] = {0};
    if (*port) {
        if (*offline != '1' || strlen(port) > 5 || strspn(port, "0123456789") != strlen(port))
            return -1;
        long number = strtol(port, NULL, 10);
        if (number <= 0 || number > 65535) return -1;
        // Nothing supplied by a client is interpolated into the policy as text.
        snprintf(loopback, sizeof loopback,
                 "(allow network-outbound (remote tcp \"localhost:%ld\"))", number);
    }
    const char *network = *offline == '1'
        ? "(deny network*)"
          "(deny mach-lookup (global-name \"com.apple.nsurlsessiond\")"
          "(global-name \"com.apple.nsurlsessiond.background\"))"
        : "";
    unsetenv("APPSIM_OFFLINE");
    // The agent consumes the validated port before the app starts. WebKit
    // also needs a request policy in its separate network process.
    char *single_process = NULL;
    if (asprintf(&single_process, "%s%s%s(deny process-fork)"
        "(deny file-read-data (subpath (param \"ENGINE\")))"
        "(allow file-read-data (subpath (param \"COPY\")))", policy, network, loopback) < 0) return -1;
    int result = sandbox_init_with_parameters(single_process, flags, extended, error);
    free(single_process);
    if (result == 0) {
        // Restrictions may have taken time. Recheck the same inherited
        // socket before returning to the image replacement step.
        appsim_handoff_pause("before-exec");
        const char *guard = getenv("APPSIM_GUARD");
        if (!guard || !appsim_parent_present(atoi(guard), &release, 0) ||
            !appsim_launch_open(getenv("APPSIM_LAUNCH_UNTIL"))) _exit(74);
        // Carry the original deadlines across exec. The agent must not
        // restart the clock merely because the new image began executing.
        char deadlines[48];
        snprintf(deadlines, sizeof deadlines, "%llu:%llu", release.awake_until, release.owner_until);
        if (setenv("APPSIM_PULSE", deadlines, 1)) _exit(75);
    }
    return result;
}

static int pass_channel(int fd, const char *name) {
    int copy = fcntl(fd, F_DUPFD, 3);
    if (copy < 0) return -1;
    char number[16];
    snprintf(number, sizeof number, "%d", copy);
    return setenv(name, number, 1);
}

int main(int argc, char **argv) {
    if (argc != 2) return 64;
    // No app code runs until the engine commits this child's identity.
    struct pollfd gate = {.fd = STDIN_FILENO, .events = POLLIN};
    char permission;
    if (poll(&gate, 1, 5000) != 1 || gate.revents != POLLIN ||
        read(gate.fd, &permission, 1) != 1 || permission != 'G' ||
        !appsim_parent_present(gate.fd, &release, 0) ||
        !appsim_launch_open(getenv("APPSIM_LAUNCH_UNTIL")))
        return 74;
    // The engine has persisted the child identity. Never expose the
    // pre-publication file descriptor to an app.
    const char *interlock = getenv("APPSIM_INTERLOCK");
    if (!interlock || atoi(interlock) < 3 || close(atoi(interlock))) return 74;
    unsetenv("APPSIM_INTERLOCK");
    if (pass_channel(0, "APPSIM_GUARD") || pass_channel(1, "APPSIM_CONTROL") ||
        pass_channel(2, "APPSIM_VIDEO")) return 75;
    int null = open("/dev/null", O_RDWR | O_CLOEXEC);
    if (null < 0) return 75;
    for (int fd = 0; fd <= 2; ++fd) {
        if (dup2(null, fd) < 0) return 75;
    }
    close(null);
    // Disable desktop font thickening for this process only. Argument-domain
    // defaults do not change the host or persist across launches.
    const char *language = getenv("APPSIM_LANGUAGE");
    if (language && *language) {
        int brazil = strcmp(language, "pt-BR") == 0;
        if (!brazil && strcmp(language, "en-US")) return 64;
        char *localized[] = {argv[0], argv[1], "-AppleLanguages", brazil ? "(\"pt-BR\")" : "(\"en-US\")",
                             "-AppleLocale", brazil ? "pt_BR" : "en_US", "-AppleFontSmoothing", "0", NULL};
        return launch_restricted(8, localized);
    }
    char *phone[] = {argv[0], argv[1], "-AppleFontSmoothing", "0", NULL};
    return launch_restricted(4, phone);
}
