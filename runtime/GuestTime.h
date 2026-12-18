#pragma once

// Private to NativeGuest.m and its standalone clock fixture. The caller supplies LOG.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdatomic.h>

// The application's steady clock stands still while the host app is in the
// background. A Mac application keeps running when it is hidden; here the
// system stops presenting frames and soon suspends the whole process, and the
// application wakes up to find that one frame "took" as long as the user was
// away. Path of Exile 2's own watchdog then ends the game ("Deadlock detected
// with timeout 15000ms; running graph nodes: Present"). Time spent in the
// background is taken out of the monotonic clocks the application reads;
// wall-clock time is left alone.
static _Atomic int64_t away_raw_ns, away_monotonic_ns;      // totals so far
static _Atomic int64_t left_raw_ns, left_monotonic_ns;      // when the app last left, 0 when in front
static int64_t away_now(clockid_t clock,_Atomic int64_t *total,_Atomic int64_t *left) {
    int64_t away=atomic_load(total), since=atomic_load(left);
    if (since) away+=(int64_t)clock_gettime_nsec_np(clock)-since;   // still away: this very moment counts too
    return away;
}
static void guest_time_install(void) {
    NSNotificationCenter *center=NSNotificationCenter.defaultCenter;
    [center addObserverForName:@"UIApplicationDidEnterBackgroundNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
        (void)note;
        atomic_store(&left_raw_ns,(int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
        atomic_store(&left_monotonic_ns,(int64_t)clock_gettime_nsec_np(CLOCK_MONOTONIC));
        LOG("[native] in the background: the application's steady clock stands still\n");
    }];
    [center addObserverForName:@"UIApplicationWillEnterForegroundNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
        (void)note;
        int64_t raw=atomic_exchange(&left_raw_ns,0), monotonic=atomic_exchange(&left_monotonic_ns,0);
        if (!raw) return;
        int64_t gone=(int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-raw;
        atomic_fetch_add(&away_raw_ns,gone);
        atomic_fetch_add(&away_monotonic_ns,(int64_t)clock_gettime_nsec_np(CLOCK_MONOTONIC)-monotonic);
        LOG("[native] back in front after %lld ms; that time is not on the application's steady clock\n",(long long)(gone/1000000));
    }];
}
// std::chrono::steady_clock::now(): a time_point of nanoseconds, returned as one integer.
static int64_t guest_steady_now(void) {
    static int64_t (*real)(void);
    if (!real) real=(int64_t (*)(void))dlsym(RTLD_DEFAULT,"_ZNSt3__16chrono12steady_clock3nowEv");
    int64_t now=real ? real() : (int64_t)clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    return now-away_now(CLOCK_UPTIME_RAW,&away_raw_ns,&left_raw_ns);
}
static int guest_clock_gettime(clockid_t clock,struct timespec *time) {
    int result=clock_gettime(clock,time);
    if (result || !time || clock==CLOCK_REALTIME || clock==CLOCK_PROCESS_CPUTIME_ID || clock==CLOCK_THREAD_CPUTIME_ID) return result;
    int64_t away=clock==CLOCK_MONOTONIC ? away_now(CLOCK_MONOTONIC,&away_monotonic_ns,&left_monotonic_ns)
                                        : away_now(CLOCK_UPTIME_RAW,&away_raw_ns,&left_raw_ns);
    int64_t ns=(int64_t)time->tv_sec*1000000000+time->tv_nsec-away;
    time->tv_sec=(time_t)(ns/1000000000); time->tv_nsec=(long)(ns%1000000000);
    return result;
}
