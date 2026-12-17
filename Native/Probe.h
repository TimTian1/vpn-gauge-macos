#pragma once
#include <stdint.h>

// mode 0: warm HTTPS response latency, 1: download, 2: upload.
// The gate executes after TLS and before any test request is sent.
typedef int (*RouteGate)(void *context, int localPort);
typedef struct { int state; double value; } ProbeResult;
ProbeResult measurePath(int mode, const char *proxy, RouteGate gate, void *context);
