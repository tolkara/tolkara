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
}
