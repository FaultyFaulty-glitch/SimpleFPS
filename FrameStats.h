#ifndef SIMPLEFPS_FRAME_STATS_H
#define SIMPLEFPS_FRAME_STATS_H

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

// All timestamps are in seconds from the host clock. A stream belongs to
// one Metal layer or one GL context. Never add rates from separate layers.
enum { SFStreamCount = 8, SFHistory = 2048 };
typedef enum { SFNone, SFMetal, SFOpenGL, SFLink } SFSource;

typedef struct {
    double times[SFHistory];
    unsigned next, count;
} SFHistoryBuffer;

typedef struct {
    SFHistoryBuffer history;
    SFSource source;
    uintptr_t key;
    uint64_t pixels;
} SFStream;

typedef struct {
    double fps, milliseconds, low;
    bool ready, lowReady;
} SFStats;

static inline double sfAgo(const SFHistoryBuffer *h, unsigned index) {
    return h->times[(h->next + SFHistory - 1 - index) % SFHistory];
}

static inline double sfLast(const SFHistoryBuffer *h) {
    return h->count ? sfAgo(h, 0) : 0;
}

static inline void sfRecord(SFHistoryBuffer *h, double t) {
    // Metal returns zero for a dropped drawable. Ignore duplicates and
    // callbacks that reach us after a newer frame was already recorded.
    if (!isfinite(t) || t <= sfLast(h)) return;
    if (t - sfLast(h) > 1.0) h->next = h->count = 0;
    h->times[h->next] = t;
    h->next = (h->next + 1) % SFHistory;
    if (h->count < SFHistory) ++h->count;
}

static inline void sfSample(SFStream *streams, SFSource source, uintptr_t key,
                            uint64_t pixels, double t) {
    if (!isfinite(t) || t <= 0) return;
    SFStream *oldest = streams;
    for (unsigned i = 0; i < SFStreamCount; ++i) {
        SFStream *s = &streams[i];
        if (s->key == key && s->source == source) {
            s->pixels = pixels;
            sfRecord(&s->history, t);
            return;
        }
        if (sfLast(&s->history) < sfLast(&oldest->history)) oldest = s;
    }
    oldest->history.next = oldest->history.count = 0;
    oldest->source = source;
    oldest->key = key;
    oldest->pixels = pixels;
    sfRecord(&oldest->history, t);
}

// Prefer the largest active surface. Retain the last source when idle
// so a paused game cannot suddenly appear to run at the UI link rate.
static inline const SFStream *sfSelect(const SFStream *streams, double now) {
    const SFStream *best = NULL, *latest = NULL;
    for (unsigned i = 0; i < SFStreamCount; ++i) {
        const SFStream *s = &streams[i];
        if (!s->history.count) continue;
        double last = sfLast(&s->history);
        if (!latest || last > sfLast(&latest->history)) latest = s;
        if (now - last < 1.0 && (!best || s->pixels > best->pixels ||
            (s->pixels == best->pixels && s->history.count > best->history.count))) best = s;
    }
    return best ? best : latest;
}

static inline int sfCompare(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x < y) - (x > y);
}

static inline SFStats sfMeasure(const SFHistoryBuffer *h, double now, bool details) {
    SFStats result = {0};
    if (!h->count) return result;
    double last = sfLast(h);
    if (now - last >= 1.0) {
        result.ready = true;
        return result;
    }
    if (h->count < 2) return result;
    unsigned n = 1;
    while (n + 1 < h->count && now - sfAgo(h, n) < 1.0) ++n;
    double period = (last - sfAgo(h, n)) / n;
    // Include the wait for an overdue frame while a render loop stalls.
    double elapsed = fmax(last - sfAgo(h, n), now - sfAgo(h, n) - period);
    result.fps = n / elapsed;
    result.milliseconds = 1000.0 / result.fps;
    result.ready = true;
    if (details && h->count > 100) {
        double intervals[SFHistory];
        unsigned count = 0;
        for (unsigned i = 1; i < h->count && now - sfAgo(h, i) <= 10.000001; ++i) {
            intervals[count++] = sfAgo(h, i - 1) - sfAgo(h, i);
        }
        if (count >= 100) {
            qsort(intervals, count, sizeof(double), sfCompare);
            unsigned worst = (count + 99) / 100;
            double sum = 0;
            for (unsigned j = 0; j < worst; ++j) sum += intervals[j];
            result.low = worst / sum;
            result.lowReady = true;
        }
    }
    return result;
}
#endif
