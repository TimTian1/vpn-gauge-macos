// Compile the production probe with only its destination redirected to our
// loopback HTTP server. Its original pre-request callback still gates uploads.
#include <curl/curl.h>
#include <stdlib.h>

static CURLcode performOnFixture(CURL *handle) {
    const char *url = getenv("VPN_GAUGE_TEST_URL");
    if (!url) return CURLE_URL_MALFORMAT;
    curl_easy_setopt(handle, CURLOPT_PROXY, "");
    curl_easy_setopt(handle, CURLOPT_URL, url);
    return curl_easy_perform(handle);
}

#define curl_easy_perform(handle) performOnFixture(handle)
#include "../Native/Probe.c"
