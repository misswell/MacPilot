#ifndef MACPILOT_DUAL_LINK_RANGE_CURL_H
#define MACPILOT_DUAL_LINK_RANGE_CURL_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int (*RCProgress)(void *context, int64_t received);

/* One easy handle per connection. Calls on the same handle must be serial. */
void *rc_open(void);
void rc_close(void *handle);
int rc_get(void *handle, const char *url, uint16_t proxyPort,
           int64_t start, int64_t endInclusive, const char *ifMatch,
           uint8_t *body, size_t capacity, char *headers, size_t headerCapacity,
           void *context, RCProgress progress);

#ifdef __cplusplus
}
#endif
#endif
