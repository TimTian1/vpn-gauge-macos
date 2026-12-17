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

struct Transfer {
    RouteGate gate;
    void *context;
    double start;
    int denied;
    size_t received;
};

static int checkPath(void *opaque, char *remote, char *local, int remotePort, int localPort) {
    (void)remote; (void)local; (void)remotePort;
    struct Transfer *t = opaque;
    if (!t->gate(t->context, localPort)) {
        t->denied = 1;
        return CURL_PREREQFUNC_ABORT;
    }
    t->start = now();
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

ProbeResult measurePath(int mode, const char *proxy, RouteGate gate, void *context) {
    ProbeResult result = {-1, 0};
    if (mode < 0 || mode > 2 || !gate || !proxy || !*proxy) return result;
    pthread_once(&once, initCurl);
    CURL *curl = curl_easy_init();
    if (!curl) return result;
    struct Transfer t = {gate, context, 0, 0, 0};
    char url[180];
    if (mode == 2) snprintf(url, sizeof(url), "https://speed.cloudflare.com/__up");
    else snprintf(url, sizeof(url), "https://speed.cloudflare.com/__down?bytes=%ld&nonce=%u",
                  mode == 0 ? 0L : downloadSize, arc4random());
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
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT_MS, 7000L);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, mode == 0 ? 12L : 55L);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, discard);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, &t);
    if (curl_easy_setopt(curl, CURLOPT_PREREQFUNCTION, checkPath) != CURLE_OK ||
        curl_easy_setopt(curl, CURLOPT_PREREQDATA, &t) != CURLE_OK) goto cleanup;
    if (mode == 2) {
        payload = malloc(uploadSize);
        if (!payload) goto cleanup;
        arc4random_buf(payload, uploadSize);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDS, payload);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE, uploadSize);
    }
    CURLcode code = curl_easy_perform(curl);
    double elapsed = now() - t.start;
    long status = 0;
    curl_off_t sent = 0;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    curl_easy_getinfo(curl, CURLINFO_SIZE_UPLOAD_T, &sent);
    if (t.denied) result.state = -2;
    else if (code == CURLE_OK && status >= 200 && status < 300 && t.start > 0 && elapsed > 0 &&
             (mode != 1 || t.received == (size_t)downloadSize) && (mode != 2 || sent == uploadSize)) {
        result.state = 0;
        result.value = mode == 0 ? elapsed * 1000 : (mode == 1 ? downloadSize : uploadSize) * 8 / elapsed / 1e6;
    }
cleanup:
    free(payload);
    curl_slist_free_all(headers);
    curl_easy_cleanup(curl);
    return result;
}
