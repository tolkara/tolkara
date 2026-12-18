#pragma once
#include <math.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

// Five seconds at up to 200 Hz. Count every gap even if the sample fills.
typedef struct {
    double gaps[1000];
    size_t count, late;
} AKFramePacing;

static inline void AKRecordGap(AKFramePacing *p, double seconds) {
    // Allow half a millisecond for presentation timestamp jitter.
    if (seconds > 1.0/60 + 0.0005) p->late++;
    if (p->count < sizeof p->gaps / sizeof p->gaps[0])
        p->gaps[p->count++] = seconds * 1000;
}

static inline int AKCompareGap(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static inline void AKGapPercentiles(AKFramePacing *p, double *p95, double *p99) {
    qsort(p->gaps, p->count, sizeof(double), AKCompareGap);
    *p95 = p->count ? p->gaps[(95*p->count-1)/100] : 0;
    *p99 = p->count ? p->gaps[(99*p->count-1)/100] : 0;
}

// Metal buffers can overlap and completion callbacks can arrive out of order.
// Keep sorted, disjoint ranges for the current batch of completions.
typedef struct { double start, end; } AKGPUInterval;
typedef struct {
    AKGPUInterval ranges[8192];
    size_t count, dropped;
} AKGPUIntervals;

static inline void AKRecordGPU(AKGPUIntervals *p, double start, double end) {
    if (!isfinite(start) || !isfinite(end) || start <= 0 || end <= start) {
        p->dropped++;
        return;
    }
    size_t after = p->count;
    while (after && p->ranges[after-1].start > end) after--;
    size_t first = after;
    while (first && p->ranges[first-1].end >= start) {
        AKGPUInterval range = p->ranges[--first];
        start = fmin(start, range.start);
        end = fmax(end, range.end);
    }
    if (first == after && p->count == sizeof p->ranges / sizeof p->ranges[0]) {
        p->dropped++;
        return;
    }
    if (after < p->count)
        memmove(p->ranges+first+1, p->ranges+after, (p->count-after)*sizeof p->ranges[0]);
    p->ranges[first] = (AKGPUInterval){start, end};
    p->count = first + 1 + (p->count-after);
}

static inline double AKGPUCoverage(const AKGPUIntervals *p) {
    double seconds = 0;
    for (size_t i=0; i<p->count; i++)
        seconds += p->ranges[i].end - p->ranges[i].start;
    return seconds;
}
