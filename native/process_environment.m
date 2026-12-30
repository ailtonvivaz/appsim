// Per-process phone settings. The confstr approach follows simless
// (Apache-2.0, Copyright 2026 Abacus.AI, Inc.). See NOTICE.
#import <Foundation/Foundation.h>
#include <errno.h>
#include <string.h>
#include <unistd.h>

#define INTERPOSE(replacement, original) \
    __attribute__((used, section("__DATA,__interpose"))) \
    static const struct { const void *local, *system; } hook_##original = \
        {(const void *)(replacement), (const void *)(original)}

extern Boolean _AXSAutomationEnabled(void);
extern Boolean _AXSApplicationAccessibilityEnabled(void);
static Boolean automationEnabled(void) { return true; }
static Boolean accessibilityEnabled(void) { return true; }
INTERPOSE(automationEnabled, _AXSAutomationEnabled);
INTERPOSE(accessibilityEnabled, _AXSApplicationAccessibilityEnabled);

static pid_t denyFork(void) {
    errno = EPERM;
    return -1;
}
INTERPOSE(denyFork, fork);

static size_t localConfstr(int key, char *buffer, size_t length) {
    const char *temporary = getenv("APPSIM_TMP");
    if (!temporary || (key != _CS_DARWIN_USER_TEMP_DIR && key != _CS_DARWIN_USER_CACHE_DIR))
        return confstr(key, buffer, length);
    if (buffer && length) strlcpy(buffer, temporary, length);
    return strlen(temporary) + 1;
}
INTERPOSE(localConfstr, confstr);
