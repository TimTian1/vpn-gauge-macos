#pragma once
#include <stdint.h>

// mode 0: warm HTTPS response latency, 1: download, 2: upload.
// The gate executes after TLS and before any test request is sent.
// Result: 0 success, -1 network/HTTP error, -2 route refused, -3 route
// changed, -4 deadline or no progress, -5 cancelled.
typedef int (*RouteGate)(void *context, int localPort);
typedef struct ProbeSession ProbeSession;
typedef int (*SessionRouteGate)(void *context, int localPort, int reusedVerified);
typedef int (*ProbeCancellation)(void *context);
typedef struct { int state; double value; } ProbeResult;
ProbeSession *createProbeSession(void);
void destroyProbeSession(ProbeSession *session);
ProbeResult measurePathSampleInSession(ProbeSession *session, int mode, const char *proxy,
                                      SessionRouteGate gate, void *context, long timeoutMs,
                                      ProbeCancellation isCancelled, long bytes);
ProbeResult measurePathSample(int mode, const char *proxy, RouteGate gate, void *context,
                              long timeoutMs, ProbeCancellation isCancelled, long bytes);
ProbeResult measurePathBounded(int mode, const char *proxy, RouteGate gate, void *context,
                               long timeoutMs, ProbeCancellation isCancelled);
ProbeResult measurePath(int mode, const char *proxy, RouteGate gate, void *context);
