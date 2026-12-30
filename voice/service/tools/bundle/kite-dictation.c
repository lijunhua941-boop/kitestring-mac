// kite-dictation <service|whisper|asr2>: one process of Kitestring for Mac's local dictation
// (docs/DECISIONS.md 5.19), started by launchd from the App's own agents (Contents/Library/
// LaunchAgents, SMAppService). It finds the runtime around itself (…/Dictation/bin/kite-dictation)
// and the user's models and data in ~/Library/Application Support/Kitestring/Dictation, sends the
// output to ~/Library/Logs/Kitestring/dictation-<role>.log (started over past 5 MB), and then
// becomes that process (exec), so launchd watches and restarts the real one.
//
// The three processes, as on the Mac they come from (voice/service/README.md):
//   service  Node.js with service/dictate.mjs on 127.0.0.1:3005 (DICTATE_CONFIG: config.json in
//            the data folder, when the user keeps one; its data in data/)
//   whisper  whisper-server on 127.0.0.1:3008 with the large-v3-turbo model and its CoreML encoder
//   asr2     Python with asr2/server.py on 127.0.0.1:3010 (Qwen3-ASR)
// For tests: KITE_DICTATION_HOME (the data folder) and DICTATE_PORT, WHISPER_PORT, ASR2_PORT.
//
// Nothing of the three may write inside the runtime (build 109): it is part of the signed App, and
// one new file there (Python's __pycache__) breaks the App's seal, which stops Sparkle updates and
// can cost the App its Screen Recording / Accessibility grants. Python runs with -B (no bytecode
// written; -I ignores PYTHON* variables, so the flag is what counts) and a pycache prefix in the
// user's caches; Node's compile cache, should it ever be on, goes to the same caches; whisper-server
// and CoreML keep theirs in the user's caches by themselves. The working directory is the data
// folder. scripts/check_dictation_seal.sh proves it on a copy of the runtime.
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

static void die(const char *what) {
    fprintf(stderr, "kite-dictation: %s%s%s\n", what, errno ? ": " : "", errno ? strerror(errno) : "");
    exit(78);  // EX_CONFIG: launchd waits its throttle interval before the next try
}

static char *join(const char *a, const char *b) {
    char *s = NULL;
    if (asprintf(&s, "%s/%s", a, b) < 0) die("out of memory");
    return s;
}

static const char *env_or(const char *name, const char *fallback) {
    const char *v = getenv(name);
    return v && *v ? v : fallback;
}

static void mkdirs(const char *path) {
    char buf[PATH_MAX];
    if (strlcpy(buf, path, sizeof buf) >= sizeof buf) die("path too long");
    for (char *p = buf + 1; *p; p++) {
        if (*p != '/') continue;
        *p = 0;
        if (mkdir(buf, 0700) != 0 && errno != EEXIST) die(buf);
        *p = '/';
    }
    if (mkdir(buf, 0700) != 0 && errno != EEXIST) die(buf);
    errno = 0;
}

int main(int argc, char **argv) {
    if (argc != 2) { fprintf(stderr, "usage: kite-dictation service|whisper|asr2\n"); return 64; }
    const char *role = argv[1];
    if (strcmp(role, "service") && strcmp(role, "whisper") && strcmp(role, "asr2")) { fprintf(stderr, "kite-dictation: unknown role %s\n", role); return 64; }

    // The runtime: two levels up from this file, with links resolved.
    char self[PATH_MAX], real[PATH_MAX];
    uint32_t size = sizeof self;
    if (_NSGetExecutablePath(self, &size) != 0 || !realpath(self, real)) die("cannot find itself");
    char bin[PATH_MAX], runtime[PATH_MAX];
    strlcpy(bin, dirname(real), sizeof bin);
    strlcpy(runtime, dirname(bin), sizeof runtime);

    // launchd gives agents HOME, USER and LOGNAME; anything else that starts this gets them from the
    // account. Claude Code finds its login in the keychain by USER: without it, polish says
    // "Not logged in" although the user is.
    struct passwd *pw = getpwuid(getuid());
    const char *home = getenv("HOME");
    if (!home || !*home) { if (!pw) die("no home folder"); home = pw->pw_dir; setenv("HOME", home, 1); }
    if (pw) { setenv("USER", pw->pw_name, 0); setenv("LOGNAME", pw->pw_name, 0); }
    char *fallback = join(home, "Library/Application Support/Kitestring/Dictation");
    const char *data = env_or("KITE_DICTATION_HOME", fallback);
    char *models = join(data, "models");

    // Output: one log per process, private to the user, restarted when it has grown past 5 MB.
    char *logs = join(home, "Library/Logs/Kitestring");
    mkdirs(logs);
    char *log = NULL;
    if (asprintf(&log, "%s/dictation-%s.log", logs, role) < 0) die("out of memory");
    struct stat st;
    int flags = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC;
    if (stat(log, &st) == 0 && st.st_size > 5 * 1024 * 1024) flags |= O_TRUNC;
    int fd = open(log, flags, 0600);
    if (fd < 0) die(log);
    dup2(fd, STDOUT_FILENO);
    dup2(fd, STDERR_FILENO);
    int null = open("/dev/null", O_RDONLY);
    if (null >= 0) dup2(null, STDIN_FILENO);

    const char *service_port = env_or("DICTATE_PORT", "3005");
    const char *whisper_port = env_or("WHISPER_PORT", "3008");
    const char *asr2_port = env_or("ASR2_PORT", "3010");
    if (chdir(data) != 0) { mkdirs(data); if (chdir(data) != 0) die(data); }
    char *caches = join(home, "Library/Caches/Kitestring/Dictation");

    if (!strcmp(role, "service")) {
        char *node = join(runtime, "bin/node"), *script = join(runtime, "service/dictate.mjs");
        char *config = join(data, "config.json"), *store = join(data, "data"), *url = NULL;
        setenv("DICTATE_PORT", service_port, 1);
        setenv("DICTATE_CONFIG", config, 0);
        setenv("DICTATE_DATA_DIR", store, 0);
        if (asprintf(&url, "http://127.0.0.1:%s/inference", whisper_port) < 0) die("out of memory");
        setenv("WHISPER_URL", url, 0);
        if (asprintf(&url, "http://127.0.0.1:%s/inference", asr2_port) < 0) die("out of memory");
        setenv("ASR2_URL", url, 0);
        char *node_cache = join(caches, "node-compile-cache");
        setenv("NODE_COMPILE_CACHE", node_cache, 1);
        execl(node, "node", "--disable-warning=ExperimentalWarning", script, (char *)NULL);
        die(node);
    }
    if (!strcmp(role, "whisper")) {
        // Threads: the physical cores, at most 6 (the setting of the Mac it was tuned on).
        int cores = 0; size_t len = sizeof cores;
        if (sysctlbyname("hw.physicalcpu", &cores, &len, NULL, 0) != 0 || cores < 2) cores = 4;
        char threads[8];
        snprintf(threads, sizeof threads, "%d", cores > 6 ? 6 : cores);
        char *server = join(runtime, "bin/whisper-server"), *model = join(models, "ggml-large-v3-turbo.bin");
        execl(server, "whisper-server", "--host", "127.0.0.1", "--port", whisper_port, "-m", model, "-l", "zh", "-t", threads,
              "--carry-initial-prompt", "-bs", "5", "--suppress-nst", (char *)NULL);
        die(server);
    }
    char *python = join(runtime, "python/bin/python3.11"), *script = join(runtime, "asr2/server.py");
    setenv("ASR2_PORT", asr2_port, 1);
    setenv("ASR2_MODEL_DIR", models, 0);
    char *pycache = join(caches, "pycache"), *prefix = NULL;
    if (asprintf(&prefix, "pycache_prefix=%s", pycache) < 0) die("out of memory");
    setenv("PYTHONDONTWRITEBYTECODE", "1", 1);
    setenv("PYTHONPYCACHEPREFIX", pycache, 1);
    execl(python, "python3", "-I", "-B", "-X", prefix, script, (char *)NULL);
    die(python);
}
