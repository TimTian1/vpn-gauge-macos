#include "Probe.h"
#include <curl/curl.h>
#include <stdlib.h>
#include <stdio.h>
#include <time.h>
#include <pthread.h>

static const long downloadSize = 8L * 1024 * 1024;
static const long uploadSize = 4L * 1024 * 1024;
static pthread_once_t once = PTHREAD_ONCE_INIT;
static void initCurl(void) { curl_global_init(CURL_GLOBAL_DEFAULT); }
static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

struct ProbeSession {
    CURL *curl;
    int verifiedPort;
};

ProbeSession *createProbeSession(void) {
    pthread_once(&once, initCurl);
    ProbeSession *session = calloc(1, sizeof(*session));
    if (!session) return NULL;
    session->curl = curl_easy_init();
    if (!session->curl) { free(session); return NULL; }
    return session;
}

void destroyProbeSession(ProbeSession *session) {
    if (!session) return;
    curl_easy_cleanup(session->curl);
    free(session);
}

// libcurl calls this whenever it creates a socket, before connecting it.
// A recycled local port therefore cannot inherit proof from a closed tunnel.
static int openedSocket(void *opaque, curl_socket_t fd, curlsocktype purpose) {
    (void)fd; (void)purpose;
    ((ProbeSession *)opaque)->verifiedPort = 0;
    return CURL_SOCKOPT_OK;
}

struct Transfer {
    RouteGate gate;
    SessionRouteGate sessionGate;
    ProbeSession *session;
    int checkedPort;
    void *context;
    double start;
    ProbeCancellation isCancelled;
    double deadline;
    double lastProgress;
    curl_off_t transferred;
    int failure;
    size_t received;
};

static int shouldStop(struct Transfer *t) {
    if (t->isCancelled && t->isCancelled(t->context)) t->failure = -5;
    else if (now() >= t->deadline) t->failure = -4;
    return t->failure != 0;
}

static int progress(void *opaque, curl_off_t dlTotal, curl_off_t dlNow,
                    curl_off_t ulTotal, curl_off_t ulNow) {
    (void)dlTotal; (void)ulTotal;
    struct Transfer *t = opaque;
    if (shouldStop(t)) return 1;
    // An upload to the local proxy can finish before the remote server has
    // received it. Wait for its HTTP response, within the same sample deadline.
    if (dlNow + ulNow != t->transferred) {
        t->transferred = dlNow + ulNow;
        t->lastProgress = now();
    }
    if (t->start && now() - t->lastProgress >= 5.0) {
        t->failure = -4;
        return 1;
    }
    return 0;
}

static int checkPath(void *opaque, char *remote, char *local, int remotePort, int localPort) {
    (void)remote; (void)local; (void)remotePort;
    struct Transfer *t = opaque;
    if (shouldStop(t)) return CURL_PREREQFUNC_ABORT;
    // If libcurl internally replays this request, start a new measured sample
    // instead. Its original accounting and pre-handshake snapshot are stale.
    if (t->checkedPort || localPort <= 0) {
        t->failure = -2;
        return CURL_PREREQFUNC_ABORT;
    }
    t->checkedPort = localPort;
    int accepted = t->sessionGate
        ? t->sessionGate(t->context, localPort, t->session->verifiedPort == localPort)
        : t->gate(t->context, localPort);
    if (shouldStop(t)) return CURL_PREREQFUNC_ABORT;
    if (!accepted) {
        t->failure = -2;
        return CURL_PREREQFUNC_ABORT;
    }
    t->lastProgress = t->start = now();
    return CURL_PREREQFUNC_OK;
}

static size_t discard(char *data, size_t size, size_t count, void *opaque) {
    (void)data;
    struct Transfer *t = opaque;
    size_t n = size * count;
    if (t->received + n > (size_t)downloadSize + 65536) return 0;
    t->received += n;
    return n;
}

static ProbeResult performSample(ProbeSession *session, int mode, const char *proxy, RouteGate gate,
                                 SessionRouteGate sessionGate, void *context, long timeoutMs,
                                 ProbeCancellation isCancelled, long bytes) {
    ProbeResult result = {-1, 0};
    if (!session || mode < 0 || mode > 2 || (!gate && !sessionGate) || !proxy || !*proxy) return result;
    if (timeoutMs <= 0) return (ProbeResult){-4, 0};
    if (isCancelled && isCancelled(context)) return (ProbeResult){-5, 0};
    if ((mode == 0 && bytes != 0) || (mode > 0 && (bytes <= 0 || bytes > (mode == 1 ? downloadSize : uploadSize)))) return result;
    double deadline = now() + timeoutMs / 1000.0;
    CURL *curl = session->curl;
    struct Transfer t = {.gate = gate, .sessionGate = sessionGate, .session = session, .context = context,
                         .isCancelled = isCancelled, .deadline = deadline};
    char url[180];
    if (mode == 2) snprintf(url, sizeof(url), "https://speed.cloudflare.com/__up");
    else snprintf(url, sizeof(url), "https://speed.cloudflare.com/__down?bytes=%ld&nonce=%u",
                  bytes, arc4random());
    char *payload = NULL;
    struct curl_slist *headers = curl_slist_append(NULL, "Expect:");
    headers = curl_slist_append(headers, "Cache-Control: no-cache");
    headers = curl_slist_append(headers, "Content-Type: application/octet-stream");
    curl_easy_setopt(curl, CURLOPT_URL, url);
    curl_easy_setopt(curl, CURLOPT_PROXY, proxy);
    curl_easy_setopt(curl, CURLOPT_NOPROXY, ""); // override even a user's NO_PROXY=*
    curl_easy_setopt(curl, CURLOPT_HTTPPROXYTUNNEL, 1L);
    curl_easy_setopt(curl, CURLOPT_HTTP_VERSION, CURL_HTTP_VERSION_1_1);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT_MS, timeoutMs < 4000 ? timeoutMs : 4000L);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, timeoutMs);
    curl_easy_setopt(curl, CURLOPT_NOPROGRESS, 0L);
    curl_easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, progress);
    curl_easy_setopt(curl, CURLOPT_XFERINFODATA, &t);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, discard);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, &t);
    if (curl_easy_setopt(curl, CURLOPT_MAXCONNECTS, 1L) != CURLE_OK ||
        // Newly opened tunnels need a full handshake for route attribution.
        curl_easy_setopt(curl, CURLOPT_SSL_SESSIONID_CACHE, 0L) != CURLE_OK ||
        curl_easy_setopt(curl, CURLOPT_FRESH_CONNECT, session->verifiedPort ? 0L : 1L) != CURLE_OK ||
        curl_easy_setopt(curl, CURLOPT_SOCKOPTFUNCTION, openedSocket) != CURLE_OK ||
        curl_easy_setopt(curl, CURLOPT_SOCKOPTDATA, session) != CURLE_OK ||
        curl_easy_setopt(curl, CURLOPT_PREREQFUNCTION, checkPath) != CURLE_OK ||
        curl_easy_setopt(curl, CURLOPT_PREREQDATA, &t) != CURLE_OK) goto cleanup;
    if (mode == 2) {
        payload = malloc((size_t)bytes);
        if (!payload) goto cleanup;
        arc4random_buf(payload, (size_t)bytes);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDS, payload);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE, bytes);
    }
    CURLcode code = curl_easy_perform(curl);
    double elapsed = now() - t.start;
    long status = 0;
    curl_off_t sent = 0;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    curl_easy_getinfo(curl, CURLINFO_SIZE_UPLOAD_T, &sent);
    if (shouldStop(&t)) result.state = t.failure;
    else if (code == CURLE_OPERATION_TIMEDOUT) result.state = -4;
    else if (code == CURLE_OK && status >= 200 && status < 300 && t.start > 0 && elapsed > 0 &&
             (mode != 1 || t.received == (size_t)bytes) && (mode != 2 || sent == bytes)) {
        result.state = 0;
        result.value = mode == 0 ? elapsed * 1000 : (double)bytes * 8 / elapsed / 1e6;
    }
cleanup:
    session->verifiedPort = result.state == 0 ? t.checkedPort : 0;
    curl_easy_reset(curl); // releases per-request options, retains the live connection cache
    free(payload);
    curl_slist_free_all(headers);
    return result;
}

ProbeResult measurePathSampleInSession(ProbeSession *session, int mode, const char *proxy,
                                      SessionRouteGate gate, void *context, long timeoutMs,
                                      ProbeCancellation isCancelled, long bytes) {
    return performSample(session, mode, proxy, NULL, gate, context, timeoutMs, isCancelled, bytes);
}

ProbeResult measurePathSample(int mode, const char *proxy, RouteGate gate, void *context,
                              long timeoutMs, ProbeCancellation isCancelled, long bytes) {
    ProbeSession *session = createProbeSession();
    ProbeResult result = performSample(session, mode, proxy, gate, NULL, context, timeoutMs, isCancelled, bytes);
    destroyProbeSession(session);
    return result;
}

ProbeResult measurePathBounded(int mode, const char *proxy, RouteGate gate, void *context,
                               long timeoutMs, ProbeCancellation isCancelled) {
    return measurePathSample(mode, proxy, gate, context, timeoutMs, isCancelled,
                             mode == 1 ? downloadSize : (mode == 2 ? uploadSize : 0L));
}

ProbeResult measurePath(int mode, const char *proxy, RouteGate gate, void *context) {
    return measurePathBounded(mode, proxy, gate, context, mode == 0 ? 6000L : 18000L, NULL);
}
