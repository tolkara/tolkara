// Exercise Tolkara's clock hooks without a guest or a running UIKit scene.
#import <Foundation/Foundation.h>
#include <assert.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <unistd.h>
#define LOG(...) fprintf(stderr, __VA_ARGS__)
#include "GuestTime.h"

static int64_t read_clock(clockid_t clock) {
    struct timespec value;
    assert(guest_clock_gettime(clock, &value) == 0);
    return (int64_t)value.tv_sec * 1000000000 + value.tv_nsec;
}

int main(void) {
    @autoreleasepool {
        guest_time_install();
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        for (int cycle = 0; cycle < 2; cycle++) {
            [center postNotificationName:@"UIApplicationDidEnterBackgroundNotification" object:nil];
            int64_t steady = guest_steady_now();
            int64_t monotonic = read_clock(CLOCK_MONOTONIC);
            int64_t wall = read_clock(CLOCK_REALTIME);
            usleep(100000);
            assert(read_clock(CLOCK_REALTIME) - wall >= 90000000);
            assert(llabs(guest_steady_now() - steady) < 5000000);
            assert(llabs(read_clock(CLOCK_MONOTONIC) - monotonic) < 5000000);
            [center postNotificationName:@"UIApplicationWillEnterForegroundNotification" object:nil];
            assert(llabs(guest_steady_now() - steady) < 10000000);
            assert(llabs(read_clock(CLOCK_MONOTONIC) - monotonic) < 10000000);
            usleep(30000);
            assert(guest_steady_now() - steady >= 25000000);
            assert(read_clock(CLOCK_MONOTONIC) - monotonic >= 25000000);
            int64_t before = clock_gettime_nsec_np(CLOCK_REALTIME);
            int64_t actual = read_clock(CLOCK_REALTIME);
            assert(before <= actual && actual <= (int64_t)clock_gettime_nsec_np(CLOCK_REALTIME));
        }
    }
    puts("PASS: steady and monotonic clocks pause and resume, realtime follows the host");
}
