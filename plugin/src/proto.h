// Tiny helpers for the RV Safehouse money messages. No STL, no allocation: plain C so they can be unit-tested anywhere.
#pragma once
#include <stdio.h>
#include <string.h>

// Finds  "key": <integer>  in a flat JSON object. Returns 1 and sets *out, or 0 when it isn't there / isn't a whole number.
static inline int protoInt(const char* json, const char* key, long long* out) {
    if (!json || !key) return 0;
    char pat[64];
    int n = snprintf(pat, sizeof(pat), "\"%s\"", key);
    if (n <= 0 || n >= (int)sizeof(pat)) return 0;
    const char* p = strstr(json, pat);
    if (!p) return 0;
    p += n;
    while (*p == ' ' || *p == '\t') p++;
    if (*p != ':') return 0;
    p++;
    while (*p == ' ' || *p == '\t') p++;
    int neg = 0;
    if (*p == '-') { neg = 1; p++; }
    if (*p < '0' || *p > '9') return 0;
    long long v = 0;
    int digits = 0;
    while (*p >= '0' && *p <= '9') {
        if (++digits > 12) return 0;       // far above the game's cash limits: not a sane amount
        v = v * 10 + (*p - '0');
        p++;
    }
    if (*p == '.' || *p == 'e' || *p == 'E') return 0;   // 12.5 is not a whole dollar amount
    *out = neg ? -v : v;
    return 1;
}

// Is AMOUNT one the game's wallet transactions accept (1 to 999,999,999)?
static inline int protoAmountOk(long long amount) { return amount >= 1 && amount <= 999999999LL; }

static inline void protoBalance(char* buf, size_t cap, long long wallet) {
    snprintf(buf, cap, "{\"v\":1,\"wallet\":%lld}", wallet);
}
static inline void protoResult(char* buf, size_t cap, long long id, int ok, long long wallet) {
    snprintf(buf, cap, "{\"v\":1,\"id\":%lld,\"ok\":%s,\"wallet\":%lld}", id, ok ? "true" : "false", wallet);
}
