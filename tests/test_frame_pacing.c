#include "../translation/Metal/FramePacing.h"
#include <assert.h>

int main(void) {
    AKFramePacing p = {0};
    double a,b;
    AKGapPercentiles(&p,&a,&b);
    assert(a==0 && b==0);
    AKRecordGap(&p,0.075);
    for(int i=0;i<4;i++) AKRecordGap(&p,0.025);
    for(int i=0;i<95;i++) AKRecordGap(&p,1.0/60);
    AKGapPercentiles(&p,&a,&b);
    assert(fabs(a-1000.0/60)<0.001 && b==25 && p.late==5);
    for(int i=0;i<1100;i++) AKRecordGap(&p,0.020);
    assert(p.count==1000 && p.late==1105);
    AKGapPercentiles(&p,&a,&b);
    assert(a==20 && b==20);
    static AKGPUIntervals g;
    AKRecordGPU(&g,8,10);
    AKRecordGPU(&g,1,3);
    AKRecordGPU(&g,5,6);
    AKRecordGPU(&g,2,5);
    assert(g.count==2 && AKGPUCoverage(&g)==7);
    AKRecordGPU(&g,2,4);
    AKRecordGPU(&g,6,9);
    assert(g.count==1 && AKGPUCoverage(&g)==9);
    AKRecordGPU(&g,0,4);
    AKRecordGPU(&g,NAN,7);
    AKRecordGPU(&g,5,4);
    assert(g.dropped==3);
    for(int i=0;i<8192;i++) AKRecordGPU(&g,12+2*i,13+2*i);
    assert(g.count==8192 && g.dropped==4);
    AKRecordGPU(&g,10,12);
    assert(g.count==8191 && AKGPUCoverage(&g)==8202);
}
