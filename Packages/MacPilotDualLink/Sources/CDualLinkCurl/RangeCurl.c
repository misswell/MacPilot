#include "RangeCurl.h"

#include <curl/curl.h>
#include <inttypes.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    CURL *easy;
} RCHandle;

typedef struct {
    uint8_t *body;
    size_t capacity;
    size_t received;
    char *headers;
    size_t headerCapacity;
    size_t headerLength;
    int status;
    int headersComplete;
    int stoppedForStatus;
    void *context;
    RCProgress progress;
} RCTransfer;

static pthread_once_t rcGlobalOnce = PTHREAD_ONCE_INIT;
static CURLcode rcGlobalResult = CURLE_FAILED_INIT;

static void rc_global_init_once(void) {
    rcGlobalResult = curl_global_init(CURL_GLOBAL_DEFAULT);
}

void *rc_open(void) {
    if (pthread_once(&rcGlobalOnce, rc_global_init_once) != 0 || rcGlobalResult != CURLE_OK) return NULL;
    RCHandle *handle = (RCHandle *)calloc(1, sizeof(*handle));
    if (!handle) return NULL;
    handle->easy = curl_easy_init();
    if (!handle->easy) {
        free(handle);
        return NULL;
    }
    return handle;
}

void rc_close(void *opaque) {
    RCHandle *handle = (RCHandle *)opaque;
    if (!handle) return;
    curl_easy_cleanup(handle->easy);
    free(handle);
}

static int rc_valid_url(const char *url) {
    if (!url || strncmp(url, "https://", 8) != 0) return 0;
    const char *authority = url + 8;
    const char *p = authority;
    while (*p && *p != '/' && *p != '?' && *p != '#') {
        unsigned char c = (unsigned char)*p++;
        if (c <= 0x20 || c == 0x7f || c == '@' || c == '\\') return 0;
    }
    if (p == authority) return 0;
    for (; *p; ++p) {
        unsigned char c = (unsigned char)*p;
        if (c <= 0x20 || c == 0x7f || c == '\\') return 0;
    }
    return 1;
}

static int rc_valid_etag(const char *tag) {
    if (!tag || !*tag) return 1;
    size_t length = strlen(tag);
    if (length < 2 || tag[0] != '"' || tag[length - 1] != '"') return 0;
    for (size_t i = 1; i + 1 < length; ++i) {
        unsigned char c = (unsigned char)tag[i];
        if (c < 0x21 || c == '"' || c == 0x7f) return 0;
    }
    return 1;
}

static size_t rc_header(char *data, size_t size, size_t count, void *opaque) {
    RCTransfer *transfer = (RCTransfer *)opaque;
    if (size && count > SIZE_MAX / size) return 0;
    size_t length = size * count;
    if (memchr(data, '\0', length)) return 0;
    if (length >= 5 && memcmp(data, "HTTP/", 5) == 0) {
        const char *space = (const char *)memchr(data, ' ', length);
        if (!space || (size_t)(data + length - space) < 4 ||
            space[1] < '1' || space[1] > '9' ||
            space[2] < '0' || space[2] > '9' ||
            space[3] < '0' || space[3] > '9') return 0;
        transfer->status = (space[1] - '0') * 100 + (space[2] - '0') * 10 + space[3] - '0';
        transfer->headerLength = 0;
        transfer->headersComplete = 0;
        transfer->headers[0] = '\0';
    } else if (transfer->headersComplete) {
        /* Trailers are not part of the final response header block. */
        return length;
    }
    if (length >= transfer->headerCapacity - transfer->headerLength) return 0;
    memcpy(transfer->headers + transfer->headerLength, data, length);
    transfer->headerLength += length;
    transfer->headers[transfer->headerLength] = '\0';
    if ((length == 2 && data[0] == '\r' && data[1] == '\n') ||
        (length == 1 && data[0] == '\n')) {
        transfer->headersComplete = 1;
        if (transfer->status != 206 && (transfer->status >= 200 || transfer->status == 101)) {
            transfer->stoppedForStatus = 1;
            return 0;
        }
    }
    return length;
}

static size_t rc_body(char *data, size_t size, size_t count, void *opaque) {
    RCTransfer *transfer = (RCTransfer *)opaque;
    if (size && count > SIZE_MAX / size) return 0;
    size_t length = size * count;
    if (transfer->status != 206 && length) {
        transfer->stoppedForStatus = transfer->status >= 100;
        return 0;
    }
    if (length > transfer->capacity - transfer->received) return 0;
    if (length) memcpy(transfer->body + transfer->received, data, length);
    transfer->received += length;
    return length;
}

static int rc_progress(void *opaque, curl_off_t total, curl_off_t now,
                       curl_off_t uploadTotal, curl_off_t uploadNow) {
    RCTransfer *transfer = (RCTransfer *)opaque;
    (void)total; (void)uploadTotal; (void)uploadNow;
    if (!transfer->progress) return 0;
    int64_t received = now > INT64_MAX ? INT64_MAX : (now < 0 ? 0 : (int64_t)now);
    return transfer->progress(transfer->context, received) != 0;
}

int rc_get(void *opaque, const char *url, uint16_t proxyPort,
           int64_t start, int64_t endInclusive, const char *ifMatch,
           uint8_t *body, size_t capacity, char *headers, size_t headerCapacity,
           void *context, RCProgress progress) {
    if (headers && headerCapacity) headers[0] = '\0';
    if (!opaque || !rc_valid_url(url) || !proxyPort || start < 0 || endInclusive < start ||
        !headers || !headerCapacity || !rc_valid_etag(ifMatch) ||
        (capacity && !body) || (uint64_t)endInclusive - (uint64_t)start + 1 != (uint64_t)capacity) {
        return -(int)CURLE_BAD_FUNCTION_ARGUMENT;
    }
    RCHandle *handle = (RCHandle *)opaque;
    CURL *easy = handle->easy;
    RCTransfer transfer = {
        .body = body, .capacity = capacity, .headers = headers,
        .headerCapacity = headerCapacity, .context = context, .progress = progress
    };
    struct curl_slist *requestHeaders = NULL;
    char *ifMatchHeader = NULL;
    CURLcode code = CURLE_OK;
    long status = 0;
    char range[64];
    (void)snprintf(range, sizeof(range), "%" PRId64 "-%" PRId64, start, endInclusive);
    curl_easy_reset(easy);

    requestHeaders = curl_slist_append(NULL, "Accept-Encoding: identity");
    if (!requestHeaders) { code = CURLE_OUT_OF_MEMORY; goto done; }
    if (ifMatch && *ifMatch) {
        size_t length = strlen(ifMatch);
        if (length > SIZE_MAX - sizeof("If-Match: ")) { code = CURLE_OUT_OF_MEMORY; goto done; }
        ifMatchHeader = (char *)malloc(sizeof("If-Match: ") + length);
        if (!ifMatchHeader) { code = CURLE_OUT_OF_MEMORY; goto done; }
        memcpy(ifMatchHeader, "If-Match: ", sizeof("If-Match: ") - 1);
        memcpy(ifMatchHeader + sizeof("If-Match: ") - 1, ifMatch, length + 1);
        struct curl_slist *next = curl_slist_append(requestHeaders, ifMatchHeader);
        if (!next) { code = CURLE_OUT_OF_MEMORY; goto done; }
        requestHeaders = next;
    }
#define RC_SET(option, value) do { code = curl_easy_setopt(easy, option, value); if (code != CURLE_OK) goto done; } while (0)
    RC_SET(CURLOPT_URL, url);
    RC_SET(CURLOPT_HTTPGET, 1L);
    RC_SET(CURLOPT_USERAGENT, "MacPilot-DualLink/1");
    RC_SET(CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_1_1);
    RC_SET(CURLOPT_PROXY, "http://127.0.0.1");
    RC_SET(CURLOPT_PROXYPORT, (long)proxyPort);
    RC_SET(CURLOPT_PROXYTYPE, (long)CURLPROXY_HTTP);
    RC_SET(CURLOPT_HTTPPROXYTUNNEL, 1L);
    RC_SET(CURLOPT_NOPROXY, "");
    RC_SET(CURLOPT_HEADEROPT, (long)CURLHEADER_SEPARATE);
    RC_SET(CURLOPT_SUPPRESS_CONNECT_HEADERS, 1L);
    RC_SET(CURLOPT_FOLLOWLOCATION, 0L);
    RC_SET(CURLOPT_NETRC, (long)CURL_NETRC_IGNORED);
    RC_SET(CURLOPT_HTTPAUTH, (long)CURLAUTH_NONE);
    RC_SET(CURLOPT_PROXYAUTH, (long)CURLAUTH_NONE);
    RC_SET(CURLOPT_SSL_VERIFYPEER, 1L);
    RC_SET(CURLOPT_SSL_VERIFYHOST, 2L);
    RC_SET(CURLOPT_HTTP_CONTENT_DECODING, 0L);
    RC_SET(CURLOPT_HTTPHEADER, requestHeaders);
    RC_SET(CURLOPT_RANGE, range);
    RC_SET(CURLOPT_NOSIGNAL, 1L);
    RC_SET(CURLOPT_CONNECTTIMEOUT, 7L);
    RC_SET(CURLOPT_TIMEOUT, 60L);
    RC_SET(CURLOPT_LOW_SPEED_LIMIT, 4096L);
    RC_SET(CURLOPT_LOW_SPEED_TIME, 8L);
    RC_SET(CURLOPT_WRITEFUNCTION, rc_body);
    RC_SET(CURLOPT_WRITEDATA, &transfer);
    RC_SET(CURLOPT_HEADERFUNCTION, rc_header);
    RC_SET(CURLOPT_HEADERDATA, &transfer);
    RC_SET(CURLOPT_NOPROGRESS, 0L);
    RC_SET(CURLOPT_XFERINFOFUNCTION, rc_progress);
    RC_SET(CURLOPT_XFERINFODATA, &transfer);
    code = curl_easy_perform(easy);
    if (code == CURLE_WRITE_ERROR && transfer.stoppedForStatus) {
        status = transfer.status;
        code = CURLE_OK;
    } else if (code == CURLE_OK) {
        code = curl_easy_getinfo(easy, CURLINFO_RESPONSE_CODE, &status);
    }
    if (code == CURLE_OK && status < 100) code = CURLE_WEIRD_SERVER_REPLY;
    if (code == CURLE_OK && status == 206 && transfer.received != capacity) code = CURLE_PARTIAL_FILE;
done:
    /* The slist is borrowed by libcurl; detach it before releasing it. */
    (void)curl_easy_setopt(easy, CURLOPT_HTTPHEADER, NULL);
    curl_slist_free_all(requestHeaders);
    free(ifMatchHeader);
#undef RC_SET
    return code == CURLE_OK ? (int)status : -(int)code;
}
