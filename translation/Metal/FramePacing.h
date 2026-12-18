#pragma once
#include <math.h>
#include <stddef.h>
#include <stdlib.h>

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
