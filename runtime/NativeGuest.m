#import <Foundation/Foundation.h>
#include "NativeGuest.h"
#include "DebuggerArena.h"
#include "HostDiagnostics.h"
#include "NativeCodeMemory.h"
#if TOLKARA_INTEGRATED_AUTH
#import "LocalAuthorization.h"
static NativeCodeMemory local_quarantine;
#endif
#include "GuestFixups.h"
#include "GuestLink.h"
#include "GuestOperatorNew.h"
#include "GuestProcesses.h"
#include "GuestRemote.h"
#include "GuestPaths.h"
#include "GuestVMBudget.h"
#include "GuestSoftwareVM.h"
#include "NativeGuestPolicy.h"
#include <TargetConditionals.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#endif
#include "GuestStubs.h"
#include "GuestTLS.h"
#include "GuestWrap.h"
#include "GuestUnwind.h"
#include "HostExecutionProbe.h"
#include "GuestWait.h"
#include "GuestWaitTrace.h"
#include "ProcessEnd.h"
#include "SignedImage.h"
#include <dlfcn.h>
#include <execinfo.h>
#include <mach-o/loader.h>
#import <objc/objc-exception.h>
#import <objc/runtime.h>
#include <os/proc.h>
#include <dirent.h>
#include <errno.h>
#include <libkern/OSCacheControl.h>
#include <sys/mman.h>
#include <unistd.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <mach/arm/thread_status.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/uio.h>
#include <netinet/in.h>
#include <locale.h>
#include <xlocale.h>
#include <wchar.h>
#include <sys/un.h>
#include <sys/utsname.h>
#include <sys/ucontext.h>
#include <fcntl.h>
#include <os/lock.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <mach/mach_time.h>
static atomic_bool initialization_attempted;
static unsigned software_cpu_limit;
// ng_startup_step: a new step restarts its clock; counting within it does not.
static os_unfair_lock startup_lock=OS_UNFAIR_LOCK_INIT;
static NGStartupStep startup_step;
static void startup_begin(const char *step, unsigned long long total) {
    os_unfair_lock_lock(&startup_lock);
    startup_step=(NGStartupStep){step,0,total,mach_absolute_time()};
    os_unfair_lock_unlock(&startup_lock);
}
static void startup_count(unsigned long long done) {
    os_unfair_lock_lock(&startup_lock); startup_step.done=done; os_unfair_lock_unlock(&startup_lock);
}
NGStartupStep ng_startup_step(void) {
    os_unfair_lock_lock(&startup_lock); NGStartupStep step=startup_step; os_unfair_lock_unlock(&startup_lock);
    return step;
}
#if TOLKARA_INTEGRATED_AUTH
static atomic_bool use_local_authorization;
#endif
// Local signing: a page container signed with the user's own identity carries
// the guest's final (post-unpack) __TEXT. It is dlopened so dyld establishes
// kernel-validated executable pages; those pages are then vm_remap'd into the
// guest arena at their preferred addresses. No debugger or JIT is involved.
static char signed_container_path[1024];
static atomic_bool use_signed_image;
static bool refuse(char *error, size_t error_size, const char *reason) {
    if (error && error_size) snprintf(error,error_size,"%s",reason);
    return false;
}
bool ng_use_signed_image(const char *container_path, char *error, size_t error_size) {
    if (atomic_load(&initialization_attempted)) return refuse(error,error_size,"startup was already attempted; restart the app");
#if TOLKARA_INTEGRATED_AUTH
    if (atomic_load(&use_local_authorization)) return refuse(error,error_size,"Developer service is already selected");
#endif
    if (!container_path || !container_path[0]) return refuse(error,error_size,"no container path");
    if (strlen(container_path) >= sizeof signed_container_path) return refuse(error,error_size,"container path is too long");
    strcpy(signed_container_path, container_path);
    atomic_store(&use_signed_image,true);
    return true;
}
static struct {
    bool active, shadow;        // shadow: the rewritten range is still anonymous
    bool verified_write;        // a guest write into signed pages already matched
    void *handle;
    SIImage image;              // container's final __TEXT; arena offset 0 is guest.base
    uintptr_t shadow_size;      // leading __TEXT bytes held anonymously during unpack
} signed_image;
bool ng_use_local_authorization(void) {
#if TOLKARA_INTEGRATED_AUTH
    if(atomic_load(&initialization_attempted) || atomic_load(&use_signed_image)) return false;
    atomic_store(&use_local_authorization,true);return true;
#else
    return false;
#endif
}
#if !TOLKARA_INTEGRATED_AUTH
static atomic_bool use_external_authorization;
#endif
bool ng_use_external_authorization(void) {
#if TOLKARA_INTEGRATED_AUTH
    return false;
#else
    if(atomic_load(&initialization_attempted) || atomic_load(&use_signed_image)) return false;
    atomic_store(&use_external_authorization,true);return true;
#endif
}

static struct {
    GuestImage image;
    NativeCodeMemory arena;
    void *libraries[GI_MAX_DYLIBS];
    uint64_t base, slide;
    FILE *log;
    const char *path;
} guest;
// The libraries the application carries, for the life of the guest.
static GuestLinkSet carried;
// Several processes of a runtime in this one (docs/MULTIPROCESS.md): slot 0 is
// `carried`; each further slot holds its own placed copy of the runtime's
// libraries. ng_set_process_slots; one slot unless a profile asks for more.
static size_t process_slots=1;
static GuestLinkSet *slot_sets[GP_MAX_PROCESSES];
void ng_set_process_slots(size_t count) { process_slots=count<1?1:count>GP_MAX_PROCESSES?GP_MAX_PROCESSES:count; }
static GuestLinkSet *slot_set(size_t slot) { return slot<process_slots && slot_sets[slot]?slot_sets[slot]:&carried; }
// The placed library an address lies in, and its slot; NULL (slot 0) when none.
static const GuestLibrary *library_in_slots(uint64_t address, size_t *slot) {
    for (size_t i=0;i<process_slots;i++) {
        const GuestLibrary *library=gl_library_at(slot_set(i),address);
        if (library) { if (slot) *slot=i; return library; }
    }
    if (slot) *slot=0;
    return NULL;
}
// Which slot a call from a placed image comes from: the image's own, or, from
// the executable they share, the calling thread's.
static size_t caller_slot(const void *address) {
    if (process_slots<2) return 0;
    int slot=gp_slot_of_address((uintptr_t)address);
    return slot>0?(size_t)slot:gp_current_slot((uintptr_t)address);
}
static NativeCodeMemory external_quarantine;
// Prepared before the launch, while a debugger was there.
static NativeCodeMemory reserved_arena;
static NativeCodeMemory separate_code_pool, separate_pool_quarantine;
bool ng_arena_reserved(void) { return reserved_arena.published; }
bool ng_reserve_arena(FILE *log) {
    if (reserved_arena.published) return true;
    if (atomic_load(&initialization_attempted) || !da_debugger_present()) return false;
    // A script may refuse the largest; take what it gives, down to 64 MiB.
    size_t page=(size_t)getpagesize(), smallest=64u*1024u*1024u;
    for (size_t size=nc_arena_limit(); size; ) {
        if (da_request_arena(&reserved_arena,size,log) || size<=smallest) break;
        size=size/2<smallest?smallest:size/2; size-=size%page;
    }
    if (!reserved_arena.published) return false;
    (void)da_release_debugger(&reserved_arena,log);
    if (hd_is_executable(reserved_arena.executable)) return true;
    // Useless now, and there is no second chance to ask.
    if (log) fprintf(log,"[native] the reserved arena did not survive the detach\n");
    nc_destroy(&reserved_arena);
    return false;
}
#define LOG(...) do { fprintf(guest.log, __VA_ARGS__); fflush(guest.log); } while (0)
static void log_once(const char *format, ...) __attribute__((format(printf,1,2)));
static unsigned trace_tid(void);
__attribute__((noinline,used,visibility("default")))
void host_debugger_publish_arena(void *address, size_t size, volatile uint64_t *completion) {
    __asm__ volatile("" : : "r"(address), "r"(size), "r"(completion) : "memory");
}
static objc_exception_preprocessor previous_exception_preprocessor;
static _Thread_local bool logging_exception;
// Host allocation counters only: never read guest objects or mapped contents.
static void log_host_memory(const char *phase, bool heap_statistics) {
    task_vm_info_data_t vm={0};
    mach_msg_type_number_t count=TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&vm,&count)==KERN_SUCCESS &&
        count>=TASK_VM_INFO_REV1_COUNT)
        LOG("[host-memory] %s footprint=%llu resident=%llu virtual=%llu available=%zu\n",phase,
            (unsigned long long)vm.phys_footprint,(unsigned long long)vm.resident_size,
            (unsigned long long)vm.virtual_size,nc_available_memory());
    // Do not take allocator locks while reporting an allocator exception.
    if (heap_statistics) {
        malloc_statistics_t heap={0};
        malloc_zone_statistics(NULL,&heap);
        LOG("[host-memory] %s heap_in_use=%zu heap_allocated=%zu blocks=%u\n",phase,
            heap.size_in_use,heap.size_allocated,heap.blocks_in_use);
    }
}
static void schedule_host_memory(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
        log_host_memory("sample",true);
        schedule_host_memory();
    });
}
static id log_exception(id exception) {
    // An allocation failure must not create an NSArray/NSNumber stack trace or
    // a temporary UTF8String container while trying to report the failure.
    // Keep recursion bounded if Foundation itself throws during diagnostics.
    if (!logging_exception) {
        logging_exception=true;
        @try {
            if ([exception isKindOfClass:NSException.class]) {
                NSException *error=exception;
                char name[128]="<unavailable>", reason[1024]="<unavailable or too long>";
                if ([error.name isEqualToString:NSMallocException]) {
                    LOG("[native] Objective-C exception NSMallocException (allocation failed)\n");
                    log_host_memory("allocation-failure",false);
                } else {
                    if (![error.name getCString:name maxLength:sizeof name encoding:NSUTF8StringEncoding])
                        strcpy(name,"<unavailable or too long>");
                    if (![error.reason getCString:reason maxLength:sizeof reason encoding:NSUTF8StringEncoding])
                        strcpy(reason,"<unavailable or too long>");
                    LOG("[native] Objective-C exception %s: %s\n",name,reason);
                }
                void *frames[24];
                int count=backtrace(frames,24);
                for (int index=0; index<count; index++) {
                    uintptr_t address=(uintptr_t)frames[index];
                    uintptr_t base=(uintptr_t)guest.arena.executable;
                    BOOL isGuest=address>=base && address-base<guest.arena.size;
                    Dl_info symbol={0}; dladdr((void *)address,&symbol);
                    LOG("[native] exception frame %u native=%#lx preferred=%#llx symbol=%s\n",(unsigned)index,address,isGuest?address-guest.slide:0,symbol.dli_sname?:"unknown");
                }
            } else LOG("[native] Objective-C exception object class=%s\n",object_getClassName(exception));
        } @catch (id diagnostic_error) {
            (void)diagnostic_error;
            LOG("[native] exception diagnostic failed; preserving original exception\n");
        }
        logging_exception=false;
    }
    return previous_exception_preprocessor ? previous_exception_preprocessor(exception) : exception;
}
// Opt-in crash diagnostics use only a preopened fd and raw memory reads in the
// signal handler. Chain the client's handler unchanged after saving evidence.
static int signal_log_fd=-1;
static struct sigaction guest_signal_actions[NSIG];
static void signal_hex(const char *label, uintptr_t value) {
    char buffer[128]; size_t n=0; while(label[n] && n<96) { buffer[n]=label[n]; n++; }
    buffer[n++]='0'; buffer[n++]='x';
    for(int shift=60;shift>=0;shift-=4) buffer[n++]="0123456789abcdef"[(value>>shift)&15];
    buffer[n++]='\n'; (void)write(signal_log_fd,buffer,n);
}
static void signal_text(const char *label, const char *text) {
    char buffer[256]; size_t n=0;
    for(;*label && n<64;label++) buffer[n++]=*label;
    for(;text && *text && n<sizeof buffer-1;text++) buffer[n++]=*text;
    buffer[n++]='\n'; (void)write(signal_log_fd,buffer,n);
}
// Which image an address lies in: a placed one by its file and unslid
// address, anything else by what dladdr says (this handler is opt-in).
static void signal_where(const char *label, uintptr_t address) {
    signal_hex(label,address);
    const GuestLibrary *library=gl_library_at(&carried,address);
    uintptr_t base=(uintptr_t)guest.arena.executable;
    if(library) {
        const char *leaf=strrchr(library->path,'/');
        signal_text("  image=",leaf?leaf+1:library->path); signal_hex("  preferred=",address-library->slide);
    }
    else if(address>=base && address-base<guest.arena.size) signal_hex("  preferred=",address-guest.slide);
    else {
        Dl_info info={0};
        if(dladdr((void *)address,&info)) {
            const char *leaf=info.dli_fname?strrchr(info.dli_fname,'/'):NULL;
            signal_text("  image=",leaf?leaf+1:info.dli_fname); signal_text("  symbol=",info.dli_sname);
        }
    }
}
static void diagnostic_signal(int number,siginfo_t *info,void *context) {
    ucontext_t *uc=context;
    signal_hex("signal=",number); signal_hex("fault=",(uintptr_t)info->si_addr);
    arm_thread_state64_t state=uc->uc_mcontext->__ss;
    uintptr_t pc=arm_thread_state64_get_pc(state),fp=arm_thread_state64_get_fp(state);
    signal_where("pc=",pc); signal_where("lr=",arm_thread_state64_get_lr(state));
    for(unsigned i=0;i<32 && fp && !(fp&7);i++) {
        uintptr_t frame[2]; vm_size_t actual=0;
        if(vm_read_overwrite(mach_task_self(),fp,sizeof frame,(vm_address_t)frame,&actual)!=KERN_SUCCESS || actual!=sizeof frame) break;
        uintptr_t lr=frame[1]&0x0000ffffffffffffULL;
        signal_where("frame=",lr);
        if(frame[0]<=fp || frame[0]-fp>8*1024*1024) break; fp=frame[0];
    }
    struct sigaction action=guest_signal_actions[number];
    if(action.sa_flags&SA_SIGINFO) action.sa_sigaction(number,info,context);
    else action.sa_handler(number);
}
static int guest_sigaction(int number,const struct sigaction *action,struct sigaction *old) {
    if (gp_active()) return gp_sigaction(caller_slot(__builtin_return_address(0)),number,action,old);
    if (gsv_enabled() && (number==SIGSEGV || number==SIGBUS)) return gsv_sigaction(number,action,old);
    if(signal_log_fd<0 || number<=0 || number>=NSIG) return sigaction(number,action,old);
    struct sigaction installed={0},replacement;
    const struct sigaction *requested=action;
    if(action && (number==SIGABRT || number==SIGSEGV || number==SIGBUS || number==SIGILL || number==SIGTRAP) && action->sa_handler!=SIG_DFL && action->sa_handler!=SIG_IGN) {
        replacement=*action; replacement.sa_sigaction=diagnostic_signal; replacement.sa_flags|=SA_SIGINFO; requested=&replacement;
    }
    int result=sigaction(number,requested,&installed);
    if(result==0) {
        if(old) *old=installed.sa_sigaction==diagnostic_signal ? guest_signal_actions[number] : installed;
        if(action) guest_signal_actions[number]=*action;
    }
    return result;
}
// Nothing to publish: an enabler outside the app prepared this.
static NCPreparation prepare_externally(void *address, size_t size, void *context) {
    (void)context;
    LOG("[native] arena prepared outside this app address=%p size=%zu\n",address,size);
    return NC_PREPARED;
}
static bool publish(void *address, size_t size, void *context) {
    (void)context;
#if TARGET_OS_SIMULATOR
    // The simulator is a Mac process: memory it maps executes without a helper.
    LOG("[native] simulator: arena address=%p size=%zu needs no preparation\n", address, size);
    return true;
#endif
    volatile uint64_t completion = 0;
    LOG("[native] publish fresh zeroed arena address=%p size=%zu\n", address, size);
    host_debugger_publish_arena(address, size, &completion);
    return completion == 0x49504144434f4445ULL;
}
static bool arena_contains(const NativeCodeMemory *arena, const void *address, size_t size) {
    uintptr_t a=(uintptr_t)address, base=(uintptr_t)arena->executable;
    return arena->executable && a>=base && a-base<=arena->size && size<=arena->size-(a-base);
}
static bool inside(const void *address, size_t size) {
    return arena_contains(&guest.arena,address,size) || arena_contains(&separate_code_pool,address,size);
}
// Progress telemetry reads only runtime counters and kernel thread metadata.
// In particular, it does not sample registers, stacks or application memory.
static void schedule_memory_progress(unsigned tick, uint64_t previous) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC),dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
        if(!gsv_enabled()) return;
        uint64_t faults=gsv_fault_count();
        GMSparseStats stats=gsv_stats();
        GSVFetchStats fetches=gsv_fetch_stats();
        thread_act_array_t threads=NULL; mach_msg_type_number_t count=0;
        unsigned running=0,waiting=0,other=0;
        if(task_threads(mach_task_self(),&threads,&count)==KERN_SUCCESS) {
            for(mach_msg_type_number_t i=0;i<count;i++) {
                thread_basic_info_data_t info={0}; mach_msg_type_number_t length=THREAD_BASIC_INFO_COUNT;
                if(thread_info(threads[i],THREAD_BASIC_INFO,(thread_info_t)&info,&length)==KERN_SUCCESS) {
                    if(info.run_state==TH_STATE_RUNNING) running++;
                    else if(info.run_state==TH_STATE_WAITING) waiting++;
                    else other++;
                } else other++;
                mach_port_deallocate(mach_task_self(),threads[i]);
            }
            vm_deallocate(mach_task_self(),(vm_address_t)threads,count*sizeof(thread_act_t));
        }
        log_once("[software-vm] progress tick=%u faults=%llu delta=%llu backing_pages=%zu writes=%llu threads_running=%u waiting=%u other=%u\n",
            tick,(unsigned long long)faults,(unsigned long long)(faults-previous),stats.resident_pages,
            (unsigned long long)stats.write_operations,running,waiting,other);
        log_once("[software-vm] fetch paths tick=%u alias=%llu checked=%llu\n",tick,
            (unsigned long long)fetches.alias_fetches,(unsigned long long)fetches.checked_fetches);
        task_vm_info_data_t vm={0};mach_msg_type_number_t vm_count=TASK_VM_INFO_COUNT;
        if(task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&vm,&vm_count)==KERN_SUCCESS &&
           vm_count>=TASK_VM_INFO_REV1_COUNT)
            log_once("[software-vm] host memory tick=%u footprint=%llu resident=%llu virtual=%llu available=%zu\n",
                tick,(unsigned long long)vm.phys_footprint,(unsigned long long)vm.resident_size,
                (unsigned long long)vm.virtual_size,nc_available_memory());
        for(unsigned thread=1;thread<=GWT_THREAD_LIMIT;thread++) {
            GWWaitRecord wait;
            if(gwt_snapshot(thread,&wait))
                log_once("[software-vm] wait tick=%u t%u %s address=%p software=%d\n",tick,thread,
                    wait.operation,(void *)wait.address,gsv_address((void *)wait.address));
        }
        schedule_memory_progress(tick+1,faults);
    });
}
// Optional diagnostics after debugger detachment. Log our own threads'
// program counters and symbols only; never copy guest code or data, attach,
// suspend a thread, or modify guest registers/instructions.
static void describe_caller(const void *address, char *out, size_t size);
static void sample_all_threads(unsigned number) {
    thread_act_array_t threads=NULL; mach_msg_type_number_t count=0;
    if(task_threads(mach_task_self(),&threads,&count)!=KERN_SUCCESS) return;
    flockfile(guest.log);
    LOG("[native] threads sample %u count=%u\n",number,count);
    for(mach_msg_type_number_t i=0;i<count;i++) {
        arm_thread_state64_t state={0}; mach_msg_type_number_t stateCount=ARM_THREAD_STATE64_COUNT;
        kern_return_t kr=thread_get_state(threads[i],ARM_THREAD_STATE64,(thread_state_t)&state,&stateCount);
        uintptr_t pc=kr==KERN_SUCCESS?arm_thread_state64_get_pc(state):0;
        char where[512]; describe_caller((void *)pc,where,sizeof where);
        thread_extended_info_data_t extended={0}; mach_msg_type_number_t extendedCount=THREAD_EXTENDED_INFO_COUNT;
        if(thread_info(threads[i],THREAD_EXTENDED_INFO,(thread_info_t)&extended,&extendedCount)!=KERN_SUCCESS) extended.pth_name[0]=0;
        LOG("[native] thread %u pc=%#lx %s name=%s cpu=%d%% ran=%llu ms priority=%d\n",i,(unsigned long)pc,where,extended.pth_name,
            (int)(extended.pth_cpu_usage/10),(unsigned long long)((extended.pth_user_time+extended.pth_system_time)/1000000),(int)extended.pth_curpri);
        if(kr!=KERN_SUCCESS) { mach_port_deallocate(mach_task_self(),threads[i]); continue; }
        // Poor-man's stack: guest frames carry no frame pointers, so scan the
        // live stack and log only words that resolve to code, never the data.
        uintptr_t sp=arm_thread_state64_get_sp(state);
        uintptr_t lr=arm_thread_state64_get_lr(state)&0x0000ffffffffffffULL;
        describe_caller((void *)lr,where,sizeof where);
        LOG("[native] thread %u lr=%#lx %s\n",i,(unsigned long)lr,where);
        enum { SCAN=16384 };
        uintptr_t window[SCAN/8];
        vm_size_t got=0;
        if(sp && vm_read_overwrite(mach_task_self(),sp,SCAN,(vm_address_t)window,&got)==KERN_SUCCESS) {
            unsigned shown=0; uintptr_t previous=0;
            for(unsigned w=0;w<got/8 && shown<12;w++) {
                uintptr_t value=window[w]&0x0000ffffffffffffULL;
                if(value==previous || !(value&0xffff00000000ULL)) continue;
                Dl_info vinfo={0}; dladdr((void *)value,&vinfo);
                bool guestCode=inside((void *)value,1);
                if(!guestCode && !vinfo.dli_fname) continue;
                previous=value; shown++;
                describe_caller((void *)value,where,sizeof where);
                LOG("[native] thread %u stack %u %#lx %s\n",i,shown,(unsigned long)value,where);
            }
        }
        mach_port_deallocate(mach_task_self(),threads[i]);
    }
    funlockfile(guest.log);
    if(threads) vm_deallocate(mach_task_self(),(vm_address_t)threads,count*sizeof(thread_act_t));
}
static void schedule_native_sample(thread_t thread, unsigned number) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC),dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
        arm_thread_state64_t state={0}; mach_msg_type_number_t count=ARM_THREAD_STATE64_COUNT;
        kern_return_t kr=thread_get_state(thread,ARM_THREAD_STATE64,(thread_state_t)&state,&count);
        if(kr==KERN_SUCCESS) {
            uintptr_t pc=arm_thread_state64_get_pc(state), fp=arm_thread_state64_get_fp(state);
            flockfile(guest.log);
            LOG("[native] sample %u pc=%#lx preferred=%#llx\n",number,pc,inside((void *)pc,1)?pc-guest.slide:0);
            Dl_info info={0}; dladdr((void *)pc,&info);
            LOG("[native] sample symbol=%s image=%s\n",info.dli_sname?:"unknown",info.dli_fname?:"unknown");
            for(unsigned i=0;i<24 && fp && !(fp&7);i++) {
                uintptr_t frame[2]; vm_size_t actual=0;
                if(vm_read_overwrite(mach_task_self(),fp,sizeof frame,(vm_address_t)frame,&actual)!=KERN_SUCCESS || actual!=sizeof frame) break;
                uintptr_t lr=frame[1] & 0x0000ffffffffffffULL; info=(Dl_info){0}; dladdr((void *)lr,&info);
                LOG("[native] sample frame %u lr=%#lx preferred=%#llx symbol=%s image=%s\n",i,lr,inside((void *)lr,1)?lr-guest.slide:0,info.dli_sname?:"unknown",info.dli_fname?:"unknown");
                if(frame[0]<=fp || frame[0]-fp>8*1024*1024) break; fp=frame[0];
            }
            funlockfile(guest.log);
        } else LOG("[native] sample unavailable kr=%d\n",kr);
        sample_all_threads(number);
        if(number<360) schedule_native_sample(thread,number+1);
        else mach_port_deallocate(mach_task_self(),thread);
    });
}
// TOLKARA_PROFILE_MAIN=<seconds> (one launch, diagnostic): that long after the application's main
// starts, where its first thread's program counter is, read every half millisecond for eight
// seconds and counted by image and symbol (the application's own code as one line per image).
// Program counters and symbol names only, as for the samples above.
enum { PROFILE_KEYS=768 };
static struct { char name[112]; unsigned hits; } profile_keys[PROFILE_KEYS];
static void profile_count(const char *name) {
    for (unsigned i=0;i<PROFILE_KEYS;i++) {
        if (!profile_keys[i].name[0]) snprintf(profile_keys[i].name,sizeof profile_keys[i].name,"%s",name);
        if (!strcmp(profile_keys[i].name,name)) { profile_keys[i].hits++; return; }
    }
}
static void profile_main_thread(thread_t thread) {
    const char *wanted=getenv("TOLKARA_PROFILE_MAIN");
    if (!wanted || atoi(wanted)<1) return;
    int after=atoi(wanted);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)after*NSEC_PER_SEC),dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        unsigned total=0, running=0;
        for (unsigned n=0;n<16000;n++) {
            arm_thread_state64_t state={0}; mach_msg_type_number_t count=ARM_THREAD_STATE64_COUNT;
            if (thread_get_state(thread,ARM_THREAD_STATE64,(thread_state_t)&state,&count)==KERN_SUCCESS) {
                uintptr_t pc=arm_thread_state64_get_pc(state), lr=arm_thread_state64_get_lr(state)&0x0000ffffffffffffULL;
                char key[112]; size_t slot=0;
                const GuestLibrary *library=library_in_slots(pc,&slot);
                if (library || inside((void *)pc,1)) {
                    const char *path=library?library->path:guest.path, *leaf=strrchr(path,'/');
                    snprintf(key,sizeof key,"application code: %s",leaf?leaf+1:path);
                } else {
                    Dl_info info={0}; dladdr((void *)pc,&info);
                    const char *leaf=info.dli_fname?strrchr(info.dli_fname,'/'):NULL;
                    bool from_guest=library_in_slots(lr,&slot) || inside((void *)lr,1);
                    // Who is behind a system function: the first frame up the stack that is Tolkara's own or the application's.
                    char behind[48]="";
                    uintptr_t fp=arm_thread_state64_get_fp(state);
                    for (unsigned depth=0;!from_guest && depth<32 && fp && !(fp&7);depth++) {
                        uintptr_t frame[2]; vm_size_t actual=0;
                        if (vm_read_overwrite(mach_task_self(),fp,sizeof frame,(vm_address_t)frame,&actual)!=KERN_SUCCESS || actual!=sizeof frame) break;
                        uintptr_t caller=frame[1]&0x0000ffffffffffffULL;
                        if (library_in_slots(caller,&slot) || inside((void *)caller,1)) { snprintf(behind,sizeof behind," < the application"); break; }
                        Dl_info up={0};
                        if (dladdr((void *)caller,&up) && up.dli_fname && strstr(up.dli_fname,"Tolkara.app/") && (!info.dli_fname || strcmp(up.dli_fname,info.dli_fname))) {
                            snprintf(behind,sizeof behind," < %.40s",up.dli_sname?up.dli_sname:"Tolkara"); break;
                        }
                        if (frame[0]<=fp || frame[0]-fp>8*1024*1024) break;
                        fp=frame[0];
                    }
                    snprintf(key,sizeof key,"%s %.44s%s%s",leaf?leaf+1:"?",info.dli_sname?info.dli_sname:"?",from_guest?" (called by the application)":"",behind);
                }
                profile_count(key); total++;
                thread_basic_info_data_t basic={0}; mach_msg_type_number_t basicCount=THREAD_BASIC_INFO_COUNT;
                if (thread_info(thread,THREAD_BASIC_INFO,(thread_info_t)&basic,&basicCount)==KERN_SUCCESS && basic.run_state==TH_STATE_RUNNING) running++;
            }
            usleep(500);
        }
        flockfile(guest.log);
        LOG("[native] main thread profile: %u readings, running in %u (%u%%)\n",total,running,total?running*100/total:0);
        for (unsigned round=0;round<40;round++) {
            unsigned best=PROFILE_KEYS, most=0;
            for (unsigned i=0;i<PROFILE_KEYS && profile_keys[i].name[0];i++) if (profile_keys[i].hits>most) { most=profile_keys[i].hits; best=i; }
            if (best==PROFILE_KEYS || most*1000<total) break;
            LOG("[native] main thread profile: %5.1f%% %s\n",most*100.0/total,profile_keys[best].name);
            profile_keys[best].hits=0;
        }
        funlockfile(guest.log);
    });
}
static NSBundle *guest_bundle;
static CFBundleRef guest_cf_bundle;
static NSArray<NSString *> *guest_arguments;
// argv[1..] for a compatibility runtime (profile command line); see ng_set_arguments.
static char *launch_arguments[64];
static size_t launch_argument_count;
static NSString *native_profile_identifier;
void ng_set_profile_identifier(const char *identifier) {
    native_profile_identifier=identifier ? [NSString stringWithUTF8String:identifier] : nil;
}
void ng_set_arguments(const char *const *arguments, size_t count) {
    for (size_t i=0;i<launch_argument_count;i++) { free(launch_arguments[i]); launch_arguments[i]=NULL; }
    launch_argument_count=0;
    for (size_t i=0;i<count && i<64;i++) {
        if (!arguments[i] || strlen(arguments[i])>4096) break;
        launch_arguments[launch_argument_count++]=strdup(arguments[i]);
    }
}
// Libraries a profile names beside the executable's own list; see ng_set_libraries.
static char *launch_root, *launch_libraries[GL_MAX_LIBRARIES];
static size_t launch_library_count;
void ng_set_libraries(const char *root, const char *const *paths, size_t count) {
    free(launch_root); launch_root=NULL;
    for (size_t i=0;i<launch_library_count;i++) { free(launch_libraries[i]); launch_libraries[i]=NULL; }
    launch_library_count=0;
    if (root && strlen(root)<PATH_MAX) launch_root=strdup(root);
    for (size_t i=0;i<count && i<GL_MAX_LIBRARIES;i++) {
        if (!paths[i] || strlen(paths[i])>=PATH_MAX) break;
        launch_libraries[launch_library_count++]=strdup(paths[i]);
    }
}
// See ng_set_code_pool.
static size_t code_pool_size;
void ng_set_code_pool(size_t size) { code_pool_size=size; }
// ${CodePool} in the environment's values, now that the pool exists.
static void expand_code_pool(const char *executable, const char *writable, size_t size) {
    char replacement[64], value[4096];
    snprintf(replacement,sizeof replacement,"%#lx-%#lx@%#lx",(unsigned long)(uintptr_t)executable,
             (unsigned long)((uintptr_t)executable+size),(unsigned long)(uintptr_t)writable);
    extern char **environ;
    // Names first: setenv may reallocate environ.
    NSMutableArray<NSString *> *names=[NSMutableArray new];
    for (char **entry=environ;*entry;entry++) if (strstr(*entry,"${CodePool}")) {
        const char *equals=strchr(*entry,'=');
        if (equals) [names addObject:[[NSString alloc] initWithBytes:*entry length:(NSUInteger)(equals-*entry) encoding:NSUTF8StringEncoding]];
    }
    for (NSString *name in names) {
        const char *current=getenv(name.UTF8String);
        if (current && ng_expand(current,"${CodePool}",replacement,value,sizeof value)) {
            setenv(name.UTF8String,value,1);
            LOG("[native] environment %s: code pool %s\n",name.UTF8String,replacement);
        }
    }
}
static NSArray<NSString *> *(*original_arguments)(id,SEL);
static NSArray<NSString *> *guest_process_arguments(id receiver,SEL selector) {
    if(guest_arguments && inside(__builtin_return_address(0),1)) {
        static BOOL reported;
        if(!reported){reported=YES;LOG("[native] guest NSProcessInfo arguments count=%lu\n",(unsigned long)guest_arguments.count);}
        return guest_arguments;
    }
    return original_arguments(receiver,selector);
}
static NSBundle *(*original_main_bundle)(id,SEL);
static bool trace_guest;
static NSBundle *guest_main_bundle(id receiver, SEL selector) {
    if (guest_bundle && inside(__builtin_return_address(0),1)) {
        static _Atomic unsigned reports;
        if (trace_guest && atomic_fetch_add(&reports,1)<6) LOG("[native] +[NSBundle mainBundle] from the application: its own bundle\n");
        return guest_bundle;
    }
    return original_main_bundle(receiver,selector);
}
// The application's Info.plist, when it reaches the host app's bundle some
// other way than +mainBundle (a bundle it was handed, or looked up by class):
// what it reads there is its own information, as on a Mac, where the main
// bundle is the application's.
static id (*original_info_value)(id,SEL,NSString *);
static id guest_info_value(NSBundle *receiver, SEL selector, NSString *key) {
    if (guest_bundle && receiver!=guest_bundle && receiver==original_main_bundle(NSBundle.class,@selector(mainBundle)) &&
        inside(__builtin_return_address(0),1)) {
        log_once("[native] the application read %s from the host app's bundle; answered from its own\n",key.UTF8String?:"(null)");
        return original_info_value(guest_bundle,selector,key);
    }
    id value=original_info_value(receiver,selector,key);
    if (trace_guest && inside(__builtin_return_address(0),1)) {
        static _Atomic unsigned reports;
        if (atomic_fetch_add(&reports,1)<20) LOG("[native] Info.plist %s asked of %s bundle -> %s\n",key?key.UTF8String:"(nil key)",
            receiver==guest_bundle?"its own":"another",value?[[value description] UTF8String]:"(nothing)");
    }
    return value;
}
static NSDictionary *(*original_info_dictionary)(id,SEL);
static NSDictionary *guest_info_dictionary(NSBundle *receiver, SEL selector) {
    if (guest_bundle && receiver!=guest_bundle && receiver==original_main_bundle(NSBundle.class,@selector(mainBundle)) &&
        inside(__builtin_return_address(0),1)) {
        log_once("[native] the application read the host app's Info dictionary; answered from its own\n");
        return original_info_dictionary(guest_bundle,selector);
    }
    if (trace_guest && inside(__builtin_return_address(0),1)) {
        static _Atomic unsigned reports;
        if (atomic_fetch_add(&reports,1)<10) LOG("[native] Info dictionary asked of %s bundle\n",receiver==guest_bundle?"its own":"another");
    }
    return original_info_dictionary(receiver,selector);
}
// -[NSString stringByResolvingSymlinksInPath] has one answer per file on a Mac,
// where a home directory has no symbolic link in its path. An iPad app's
// container is under /var, a link to /private/var, and there the method turns
// "/var/x" into "/private/var/x" and "/private/var/x" back into "/var/x": two
// names of one folder never compare equal after it, which an application does
// to tell whether it runs from the place it installed itself to. For the
// application the answer is always the name without /private.
static NSString *guest_resolved_name(NSString *resolved) {
    for (NSString *prefix in @[@"/private/var/",@"/private/tmp/"])
        if ([resolved hasPrefix:prefix]) {
            static BOOL reported;
            if (!reported) { reported=YES; LOG("[native] resolved paths under /private/var and /private/tmp are given to the application without /private\n"); }
            return [resolved substringFromIndex:8];
        }
    return resolved;
}
// NSString's own method and those of its subclasses that have one (the path
// strings NSBundle and NSFileManager hand out are of such a class).
static void install_resolving_symlinks(void) {
    static BOOL installed; if (installed) return; installed=YES;
    SEL selector=@selector(stringByResolvingSymlinksInPath);
    for (NSString *name in @[@"NSString",@"NSPathStore2",@"__NSCFString",@"NSTaggedPointerString",@"__NSCFConstantString"]) {
        Class cls=NSClassFromString(name); if (!cls) continue;
        unsigned count=0; Method *methods=class_copyMethodList(cls,&count); Method found=NULL;
        for (unsigned i=0;i<count;i++) if (method_getName(methods[i])==selector) found=methods[i];
        free(methods);
        if (!found) continue;
        NSString *(*original)(id,SEL)=(void *)method_getImplementation(found);
        method_setImplementation(found,imp_implementationWithBlock(^NSString *(NSString *receiver) {
            NSString *resolved=original(receiver,selector);
            return inside(__builtin_return_address(0),1) ? guest_resolved_name(resolved) : resolved;
        }));
    }
}
// iPadOS's NSBundle does not look for a bundle's executable in Contents/MacOS:
// for the application's own bundle the answer is the file that was started.
static NSString *(*original_executable_path)(id,SEL);
static NSString *guest_bundle_executable_path(NSBundle *receiver, SEL selector) {
    if (receiver==guest_bundle && guest.path[0]) return @(guest.path);
    return original_executable_path(receiver,selector);
}
static NSURL *(*original_executable_url)(id,SEL);
static NSURL *guest_bundle_executable_url(NSBundle *receiver, SEL selector) {
    if (receiver==guest_bundle && guest.path[0]) return [NSURL fileURLWithPath:@(guest.path) isDirectory:NO];
    return original_executable_url(receiver,selector);
}
static CFBundleRef guest_cf_main_bundle(void) {
    if (guest_cf_bundle) return guest_cf_bundle;
    return CFBundleGetMainBundle();
}
// A guest write into signed __TEXT pages must reproduce the baked bytes
// exactly: the guest's unpacking initializer re-derives the same unpacked code
// every launch. Any mismatch proves non-determinism (or a stale container) and
// is logged with the exact address before the hook aborts.
static void explain_exec_mismatch(void) {
    if (signed_image.shadow_size || signed_image.verified_write) return;
    LOG("[signed-image] FATAL: the container holds this guest's on-disk __TEXT, but the guest rewrites its code at startup; "
        "build the container from a capture of the final pages\n");
}
static bool verify_exec_write(const void *destination, const void *source, size_t size) {
    const unsigned char *d=destination,*s=source;
    for (size_t i=0;i<size;i++) if (d[i]!=s[i]) {
        uintptr_t offset=(uintptr_t)destination-(uintptr_t)guest.arena.executable+i;
        LOG("[signed-image] FATAL: regenerated code mismatch at preferred=%#llx baked=%02x regenerated=%02x (write size=%zu)\n",
            (unsigned long long)(guest.base+offset),d[i],s[i],size);
        explain_exec_mismatch();
        return false;
    }
    if (size) signed_image.verified_write=true;
    return true;
}
static bool inside_exec(const void *address, size_t size) {
    if (!signed_image.active || !inside(address,size)) return false;
    uintptr_t offset=(uintptr_t)address-(uintptr_t)guest.arena.executable;
    return offset<signed_image.image.size && size<=signed_image.image.size-offset;
}
// The leading [0, shadow_size) __TEXT pages hold the packed bytes on writable
// anonymous memory while the unpacking initializer runs; the remaining pages
// are already the kernel-validated signed ones.
static bool inside_shadow(const void *address, size_t size) {
    if (!signed_image.shadow || !inside_exec(address,size)) return false;
    uintptr_t offset=(uintptr_t)address-(uintptr_t)guest.arena.executable;
    return offset<signed_image.shadow_size && size<=signed_image.shadow_size-offset;
}
// Leading bytes of a __TEXT write that land in the still-anonymous shadow.
static size_t shadow_part(const void *destination, size_t size) {
    uintptr_t offset=(uintptr_t)destination-(uintptr_t)guest.arena.executable;
    if (!signed_image.shadow || offset>=signed_image.shadow_size) return 0;
    return signed_image.shadow_size-offset<size ? signed_image.shadow_size-offset : size;
}
// Guest memcpy/memmove into __TEXT: shadow bytes are written, signed bytes must
// regenerate identically. The signed part is verified first, before the shadow
// write can overwrite its overlapping source; memmove handles overlap.
static bool final_image_write(void *destination, const void *source, size_t size) {
    size_t shadow=shadow_part(destination,size);
    if (shadow<size && !verify_exec_write((char *)destination+shadow,(const char *)source+shadow,size-shadow)) return false;
    if (shadow) memmove(destination,source,shadow);
    return true;
}
static bool final_image_memset(void *destination, int value, size_t size) {
    size_t shadow=shadow_part(destination,size);
    const unsigned char *d=destination;
    for (size_t i=shadow;i<size;i++) if (d[i]!=(unsigned char)value) {
        uintptr_t at=(uintptr_t)destination-(uintptr_t)guest.arena.executable+i;
        LOG("[signed-image] FATAL: memset verification mismatch at preferred=%#llx baked=%02x value=%02x\n",
            (unsigned long long)(guest.base+at),d[i],(unsigned)value&0xff);
        explain_exec_mismatch();
        return false;
    }
    if (shadow<size) signed_image.verified_write=true;
    if (shadow) memset(destination,value,shadow);
    return true;
}
static void *write_view(void *destination, size_t size) {
    // Local signing: the mem* hooks shadow or verify writes into __TEXT.
    if (signed_image.active) return destination;
    if (arena_contains(&guest.arena,destination,size))
        return (char *)guest.arena.writable + ((uintptr_t)destination - (uintptr_t)guest.arena.executable);
    if (arena_contains(&separate_code_pool,destination,size))
        return (char *)separate_code_pool.writable + ((uintptr_t)destination - (uintptr_t)separate_code_pool.executable);
    return destination;
}
static void *guest_memcpy(void *destination, const void *source, size_t size) {
    if (inside_exec(destination,size)) {
        if (!final_image_write(destination,source,size)) abort();
        return destination;
    }
    void *alias = write_view(destination, size);
    if (gsv_address(alias) || gsv_address(source)) {
        GMResult result=gsv_copy(alias,source,size);
        if (result!=GM_OK) { LOG("[software-vm] memcpy failed result=%d bytes=%zu\n",result,size); abort(); }
    } else memcpy(alias, source, size);
    if (alias != destination) { sys_dcache_flush(alias,size); sys_icache_invalidate(destination,size); }
    return destination;
}
static void *guest_memmove(void *destination, const void *source, size_t size) {
    if (inside_exec(destination,size)) {
        if (!final_image_write(destination,source,size)) abort();
        return destination;
    }
    void *alias = write_view(destination, size);
    // Use the same view for overlapping guest source and destination.
    if (alias != destination && inside(source,size)) source = write_view((void *)source,size);
    if (gsv_address(alias) || gsv_address(source)) {
        GMResult result=gsv_copy(alias,source,size);
        if (result!=GM_OK) { LOG("[software-vm] memmove failed result=%d bytes=%zu\n",result,size); abort(); }
    } else memmove(alias, source, size);
    if (alias != destination) { sys_dcache_flush(alias,size); sys_icache_invalidate(destination,size); }
    return destination;
}
static void *guest_memset(void *destination, int value, size_t size) {
    if (size>=64u<<20) {
        // Rare, and slow on fresh memory: name who asks (docs/MULTIPROCESS.md).
        char where[256]; describe_caller(__builtin_return_address(0),where,sizeof where);
        LOG("[native] memset(%p,%d,%zu MiB) from %s\n",destination,value,size>>20,where);
    }
    if (inside_exec(destination,size)) {
        if (!final_image_memset(destination,value,size)) abort();
        return destination;
    }
    void *alias = write_view(destination,size);
    if (gsv_address(alias)) {
        GMResult result=gsv_fill(alias,value,size);
        if (result!=GM_OK) { LOG("[software-vm] memset failed result=%d bytes=%zu\n",result,size); abort(); }
    } else memset(alias,value,size);
    if (alias != destination) { sys_dcache_flush(alias,size); sys_icache_invalidate(destination,size); }
    return destination;
}
static void guest_bzero(void *destination,size_t size) { guest_memset(destination,0,size); }
static void *guest_memcpy_chk(void *d,const void *s,size_t n,size_t bound) {
    if(n>bound) abort(); return guest_memcpy(d,s,n);
}
static void *guest_memmove_chk(void *d,const void *s,size_t n,size_t bound) {
    if(n>bound) abort(); return guest_memmove(d,s,n);
}
static void *guest_memset_chk(void *d,int c,size_t n,size_t bound) {
    if(n>bound) abort(); return guest_memset(d,c,n);
}
static int guest_dladdr(const void *address, Dl_info *info) {
    // Libraries find their own file and header this way, as they would with dyld.
    const GuestLibrary *library=gl_library_at(&carried,(uint64_t)(uintptr_t)address);
    if (library) {
        *info = (Dl_info){.dli_fname=library->path,.dli_fbase=(void *)(uintptr_t)(library->image.header_address+library->slide)};
        LOG("[native] dladdr(%p) -> %s base=%p\n",address,library->install_name,info->dli_fbase); return 1;
    }
    if (inside(address,1)) {
        *info = (Dl_info){.dli_fname=guest.path,.dli_fbase=guest.arena.executable};
        LOG("[native] dladdr(%p) -> original image base=%p\n",address,info->dli_fbase); return 1;
    }
    return dladdr(address,info);
}
// Experimental, opt-in (TOLKARA_VM_BUDGET_MB, off by default): the guest's
// large anonymous reservations fit a virtual-memory budget; see GuestVMBudget.h.
static GVBudget vm_budget;
static bool trace_memory_operations(void) {
    static dispatch_once_t once;
    static bool enabled;
    dispatch_once(&once, ^{
        const char *value=getenv("TOLKARA_TRACE_MEMORY");
        enabled=value && !strcmp(value,"1");
    });
    return enabled;
}
static int guest_madvise(void *address, size_t size, int advice) {
    return gsv_enabled()?gsv_advise(address,size,advice):gv_advise(&vm_budget,address,size,advice);
}
static int guest_mprotect(void *address, size_t size, int prot) {
    if(trace_memory_operations()) LOG("[native] mprotect(%p,%#zx,%d)\n",address,size,prot);
    // Local signing: shadow pages are plain writable anonymous memory; signed
    // pages already have their final protection by construction.
    if (inside_exec(address,size)) {
        if (inside_shadow(address,size)) return mprotect(address,size,PROT_READ|PROT_WRITE);
        return 0;
    }
    // Keep executable backing RX; imported stores/copies use its shared RW view.
    if (inside(address,size) && (prot & PROT_EXEC)) prot &= ~PROT_WRITE;
    int result = gsv_enabled()?gsv_protect(address,size,prot):gv_protect(&vm_budget,address,size,prot);
    if (result) {
        int saved_errno=errno;
        LOG("[native] mprotect(%p,%#zx,%d) failed errno=%d\n",address,size,prot,saved_errno);
        errno=saved_errno;
    }
    return result;
}
static int guest_munmap(void *address, size_t size) {
    gsv_forget_code_alias(address,size);
    if(trace_memory_operations()) LOG("[native] munmap(%p,%#zx)\n",address,size);
    // Local signing: keep validated pages; shadow pages stay mapped+writable.
    if (inside_exec(address,size)) {
        if (inside_shadow(address,size)) return mprotect(address,size,PROT_READ|PROT_WRITE);
        return 0;
    }
    // Reserve the runtime arena so a later fixed/hinted remap preserves the RX
    // backing established before guest execution. Inaccessible until remapped.
    if (inside(address,size)) return mprotect(address,size,PROT_NONE);
    return gsv_enabled()?gsv_unmap(address,size):gv_unmap(&vm_budget,address,size);
}
static void *guest_mmap(void *address, size_t size, int prot, int flags, int fd, off_t offset) {
    if(trace_memory_operations()) LOG("[native] mmap(%p,%#zx,%d,%#x,%d,%lld)\n",address,size,prot,flags,fd,(long long)offset);
    else if(size>=1u<<30) {
        char where[256]; describe_caller(__builtin_return_address(0),where,sizeof where);
        LOG("[native] mmap(%p,%zu MiB,%d,%#x) from %s\n",address,size>>20,prot,flags,where);
    }
    if (inside_exec(address,size) && (flags & MAP_ANON) && (flags & MAP_PRIVATE) &&
        fd == -1 && offset == 0 && !((uintptr_t)address % GM_PAGE_SIZE) && size && !(size % GM_PAGE_SIZE)) {
        if (inside_shadow(address,size)) {
            memset(address,0,size);
            return address;
        }
        // The unpacker's MAP_JIT re-map of a signed range is a no-op: the
        // signed pages already hold the final bytes and the following memcpy
        // verifies them.
        LOG("[signed-image] MAP_JIT remap of signed range satisfied in place\n");
        return address;
    }
    if (inside(address,size) && (flags & MAP_ANON) && (flags & MAP_PRIVATE) && fd == -1 && offset == 0 &&
        !((uintptr_t)address % GM_PAGE_SIZE) && size && !(size % GM_PAGE_SIZE)) {
        void *alias = write_view(address,size); memset(alias,0,size);
        if (guest_mprotect(address,size,prot)) return MAP_FAILED;
        sys_dcache_flush(alias,size); sys_icache_invalidate(address,size);
        return address;
    }
    void *result;
    static atomic_uint space_reports;
    if (gsv_enabled()) result=gsv_map(address,size,prot,flags,fd,offset);
    else if (gv_counts(&vm_budget,address,size,flags)) {
        size_t granted;
        result=gv_reserve(&vm_budget,size,prot,flags,fd,&granted);
        int code=errno;
        if (result!=MAP_FAILED && granted<size)
            log_once("[native] reservation of %zu MB downsized to %zu MB (TOLKARA_VM_BUDGET_MB)\n",size>>20,granted>>20);
        errno=code;
    } else result=gv_map(&vm_budget,address,size,prot,flags,fd,offset);
    if(trace_memory_operations()) LOG("[native] mmap -> %p errno=%d\n",result,result==MAP_FAILED?errno:0);
    else if(result==MAP_FAILED) {
        // What was asked, for the first failures: a bad descriptor here usually
        // means an open failed just before (the count of open files says why).
        int code=errno; static atomic_uint failures;
        if (atomic_fetch_add(&failures,1)<12) {
            int open_files=0; for (int f=0, limit=getdtablesize(); f<limit; f++) if (fcntl(f,F_GETFD)!=-1) open_files++;
            struct rlimit files={0}; getrlimit(RLIMIT_NOFILE,&files);
            char where[256]; describe_caller(__builtin_return_address(0),where,sizeof where);
            LOG("[native] mmap(%zu bytes, prot %d, flags %#x, fd %d) failed errno=%d from %s; open files %d of %llu\n",
                size,prot,flags,fd,code,where,open_files,(unsigned long long)files.rlim_cur);
        }
        errno=code;
    }
    // Out of address space: what the process has, for the first few (several
    // runtime processes share this one; docs/MULTIPROCESS.md).
    if (result==MAP_FAILED && errno==ENOMEM && atomic_fetch_add(&space_reports,1)<3) {
        int code=errno;
        task_vm_info_data_t info={0}; mach_msg_type_number_t count=TASK_VM_INFO_COUNT;
        vm_address_t at=0, previous_end=0, largest_start=0; vm_size_t largest=0, mapped=0;
        struct { vm_address_t start; vm_size_t size; int protection, maximum; } big[5]={{0}};
        if (task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&info,&count)==KERN_SUCCESS) {
            at=info.min_address; previous_end=info.min_address;
            for (;;) {
                vm_size_t region_size=0; vm_region_basic_info_data_64_t region; mach_port_t object=MACH_PORT_NULL;
                mach_msg_type_number_t region_count=VM_REGION_BASIC_INFO_COUNT_64;
                if (vm_region_64(mach_task_self(),&at,&region_size,VM_REGION_BASIC_INFO_64,(vm_region_info_t)&region,&region_count,&object)!=KERN_SUCCESS) break;
                if (at>previous_end && at-previous_end>largest) { largest=at-previous_end; largest_start=previous_end; }
                // The five largest regions, smallest last.
                for (int i=0;i<5;i++) if (region_size>big[i].size) {
                    memmove(&big[i+1],&big[i],(4-i)*sizeof big[0]);
                    big[i].start=at; big[i].size=region_size; big[i].protection=region.protection; big[i].maximum=region.max_protection;
                    break;
                }
                mapped+=region_size; previous_end=at+region_size; at+=region_size;
            }
            if (info.max_address>previous_end && info.max_address-previous_end>largest) { largest=info.max_address-previous_end; largest_start=previous_end; }
            LOG("[native] address space %#llx-%#llx: %llu MiB mapped, largest free %llu MiB at %#llx; %zu MiB asked\n",
                (unsigned long long)info.min_address,(unsigned long long)info.max_address,(unsigned long long)(mapped>>20),
                (unsigned long long)(largest>>20),(unsigned long long)largest_start,size>>20);
            for (int i=0;i<5 && big[i].size;i++)
                LOG("[native]   region %#lx %lu MiB protection %d/%d%s\n",(unsigned long)big[i].start,(unsigned long)(big[i].size>>20),
                    big[i].protection,big[i].maximum,inside((void *)big[i].start,1)?" (arena)":"");
        }
        errno=code;
    }
    return result;
}
static void guest_jit_protect(int enabled) { LOG("[native] jit write protection=%d (separate RW/RX views)\n",enabled); }
// compiler-rt's instruction cache flush, which iPadOS's libSystem does not
// export: after code is written, before it runs.
static void guest_clear_cache(char *start, char *end) { if (start && end>start) sys_icache_invalidate(start,(size_t)(end-start)); }
static void guest_unexpected_lazy_bind(void) {
    LOG("[native] unexpected lazy binder call after eager binding\n"); __builtin_trap();
}
__attribute__((noinline,used,visibility("default")))
void host_debugger_guest_complete(bool ok) { __asm__ volatile("" : : "r"(ok) : "memory"); }
extern void *guest_tlv_bootstrap(const uint64_t descriptor[3]);
// One registration per image, found by its descriptor range.
static GTImage guest_tls[1+GL_MAX_LIBRARIES*GP_MAX_PROCESSES];
static size_t guest_tls_count;
void *guest_tlv_address(const uint64_t descriptor[3]) {
    static dispatch_once_t once;
    dispatch_once(&once,^{ gt_short_path=getenv("TOLKARA_TLS_SLOW")==NULL; });
    const char *owner;
    void *value=gt_find(guest_tls,guest_tls_count,descriptor,&owner);
    if (value) return value;
    if (owner) LOG("[native] %s: no thread-local storage for descriptor %p\n",owner,descriptor);
    else LOG("[native] invalid TLS descriptor %p\n",descriptor);
    abort();
}
// The image's initial thread-local bytes and its descriptors.
static bool setup_tls(GuestImage *image, uint64_t slide, const char *name) {
    if (!image->has_tls) return true;
    if (image->tls_initializer_count) { LOG("[native] %s: TLS constructors unsupported\n",name); return false; }
    // No descriptors of its own: nothing to set up.
    if (!image->tls_descriptors_size) return true;
    if (guest_tls_count==sizeof guest_tls/sizeof *guest_tls) { LOG("[native] %s: too many images with TLS\n",name); return false; }
    GTImage *tls=&guest_tls[guest_tls_count];
    void *template=image->tls_size?malloc((size_t)image->tls_size):NULL;
    bool ready=(!image->tls_size ||
                (template && gm_read(&image->memory,image->tls_address,template,(size_t)image->tls_size)==GM_OK)) &&
        gt_register(tls,name,template,(size_t)image->tls_size,image->tls_alignment,
            (uintptr_t)(image->tls_descriptors+slide),(size_t)image->tls_descriptors_size);
    free(template);
    if (!ready) { LOG("[native] %s: TLS template setup failed\n",name); return false; }
    if (image->tls_size) LOG("[native] %s: TLS template size=%zu alignment=%zu descriptors=%zu\n",
        name,tls->tls.size,tls->tls.alignment,tls->descriptors_size/24);
    else LOG("[native] %s: %zu thread-local descriptors with no storage; refused where used\n",
        name,tls->descriptors_size/24);
    guest_tls_count++;
    return true;
}
// "Is this macOS at least version N?" (what @available(macOS N, *) compiles
// to). iPadOS is asked about a platform it is not and answers no to every
// version, so a Mac application takes the path it keeps for systems older than
// any it supports. The answer here is the Mac one: macOS and iPadOS carry the
// same version number since 26, and before that macOS was three behind
// (iPadOS 18 with macOS 15). Checks for other platforms go to the system.
typedef struct { uint32_t platform, version; } GuestBuildVersion;
static bool guest_availability_check(uint32_t count, GuestBuildVersion versions[]) {
    extern bool _availability_version_check(uint32_t, GuestBuildVersion[]);
    for (uint32_t i=0;i<count;i++) {
        if (versions[i].platform!=1) continue;   // PLATFORM_MACOS
        NSOperatingSystemVersion host=NSProcessInfo.processInfo.operatingSystemVersion;
        NSInteger major=host.majorVersion>=26?host.majorVersion:host.majorVersion-3;
        uint32_t mac=(uint32_t)((major<<16)|((host.minorVersion&0xff)<<8)|(host.patchVersion&0xff));
        static _Atomic unsigned reports;
        if (atomic_fetch_add(&reports,1)<12)
            LOG("[native] is macOS at least %u.%u.%u: %s (this is %ld.%ld.%ld)\n",versions[i].version>>16,(versions[i].version>>8)&0xff,
                versions[i].version&0xff,versions[i].version<=mac?"yes":"no",(long)major,(long)host.minorVersion,(long)host.patchVersion);
        return versions[i].version<=mac;
    }
    return _availability_version_check(count,versions);
}
static int guest_executable_path(char *buffer, uint32_t *size) {
    size_t required=strlen(guest.path)+1;
    if (!size) { errno=EINVAL; return -1; }
    if (!buffer || *size<required) { *size=(uint32_t)required; return -1; }
    memcpy(buffer,guest.path,required); return 0;
}
// Image 0 is the program itself: the application's header, not the host's.
// A program reads its own load commands there (its UUID, its segments).
static const struct mach_header *guest_image_header(uint32_t index) {
    extern const struct mach_header *_dyld_get_image_header(uint32_t);
    static _Atomic unsigned reports;
    if (trace_guest && atomic_fetch_add(&reports,1)<40) LOG("[native] [t%u] _dyld_get_image_header(%u)\n",trace_tid(),index);
    return index ? _dyld_get_image_header(index) : (const struct mach_header *)(guest.base+guest.slide);
}
// Diagnostic (--trace-guest): a digest of each of the application's segments as
// it stands in memory, to compare with the same bytes in its file. A program's
// code in memory is the file's, byte for byte, as on a Mac.
#include <CommonCrypto/CommonDigest.h>
static void trace_segment_digests(void) {
    const struct mach_header_64 *header=(const struct mach_header_64 *)(guest.base+guest.slide);
    const struct load_command *command=(const struct load_command *)(header+1);
    for (uint32_t i=0;i<header->ncmds;i++,command=(const struct load_command *)((const char *)command+command->cmdsize)) {
        if (command->cmd!=LC_SEGMENT_64) continue;
        const struct segment_command_64 *segment=(const struct segment_command_64 *)command;
        if (strcmp(segment->segname,"__TEXT")) continue;
        unsigned char digest[CC_SHA256_DIGEST_LENGTH]; char text[2*CC_SHA256_DIGEST_LENGTH+1];
        CC_SHA256((const void *)(segment->vmaddr+guest.slide),(CC_LONG)segment->filesize,digest);
        for (int j=0;j<CC_SHA256_DIGEST_LENGTH;j++) snprintf(text+2*j,3,"%02x",digest[j]);
        fprintf(stderr,"[native] segment %s in memory: fileoff=%llu filesize=%llu sha256=%s\n",segment->segname,
            (unsigned long long)segment->fileoff,(unsigned long long)segment->filesize,text);
        const struct section_64 *section=(const struct section_64 *)(segment+1);
        for (uint32_t k=0;k<segment->nsects;k++,section++) {
            CC_SHA256((const void *)(section->addr+guest.slide),(CC_LONG)section->size,digest);
            for (int j=0;j<8;j++) snprintf(text+2*j,3,"%02x",digest[j]);
            fprintf(stderr,"[native]   section %.16s offset=%u size=%llu sha256=%s\n",section->sectname,section->offset,(unsigned long long)section->size,text);
        }
    }
}
// Diagnostic (--trace-guest): the remaining calls by which a program can learn
// about its machine and itself, each logged when made, with the result.
// libproc is not in the iOS SDK; the functions are in libSystem.
extern int proc_pidinfo(int,int,uint64_t,void *,int);
extern int proc_listpidspath(uint32_t,uint32_t,const char *,uint32_t,void *,int);
extern int proc_pidfdinfo(int,int,int,void *,int);
#include <sys/xattr.h>
#include <sys/resource.h>
#include <sys/times.h>
#include <mach/mach_host.h>
// Text conversion in a UTF-8 locale. macOS has locale tables for every name a
// program is likely to ask for; an iPad has few or none, the request fails,
// the program stays in the "C" locale and mbstowcs then refuses every byte
// above 127. Path of Exile 2 parses names in packets that way: the first
// player with a non-ASCII name aborted it. When a UTF-8 locale was asked for
// and the system cannot provide one, the multibyte conversions are done here
// as UTF-8, which is what that locale means.
static _Atomic bool utf8_conversions;
static bool wants_utf8(const char *name) {
    if (!name) return false;
    if (!*name) return true;                      // "": the user's locale, UTF-8 on a Mac
    return strcasestr(name,"UTF-8") || strcasestr(name,"UTF8");
}
static bool system_converts_utf8(locale_t locale) {
    wchar_t wide[2]={0}; const char sample[]="\xc3\xa9";
    size_t n=locale ? mbstowcs_l(wide,sample,1,locale) : mbstowcs(wide,sample,1);
    return n==1 && wide[0]==0xe9;
}
static char *guest_setlocale(int category,const char *name) {
    char *result=setlocale(category,name);
    if (name && (category==LC_ALL || category==LC_CTYPE) && wants_utf8(name)) {
        if (!result) result=setlocale(LC_CTYPE,"en_US.UTF-8");
        if (!result) result=setlocale(LC_CTYPE,"UTF-8");
        bool converts=system_converts_utf8(NULL);
        if (!converts) atomic_store(&utf8_conversions,true);
        static _Atomic unsigned said;
        if (atomic_fetch_add(&said,1)<4) LOG("[native] setlocale(%d,\"%s\") -> %s; UTF-8 conversions by %s\n",category,name,result?result:"(refused)",converts?"the system":"Tolkara");
        if (!result) { static char granted[64]; snprintf(granted,sizeof granted,"%s",*name?name:"en_US.UTF-8"); result=granted; }
    }
    return result;
}
static locale_t guest_newlocale(int mask,const char *name,locale_t base) {
    locale_t result=newlocale(mask,name,base);
    if (name && (mask&LC_CTYPE_MASK) && wants_utf8(name)) {
        if (!result) result=newlocale(mask,"en_US.UTF-8",base);
        if (!result) result=newlocale(LC_CTYPE_MASK,"UTF-8",base);
        if (!result) result=newlocale(mask,"C",base);
        bool converts=result && system_converts_utf8(result);
        if (!converts) atomic_store(&utf8_conversions,true);
        static _Atomic unsigned said;
        if (atomic_fetch_add(&said,1)<4) LOG("[native] newlocale(%#x,\"%s\") -> %s; UTF-8 conversions by %s\n",mask,name,result?"a locale":"(refused)",converts?"the system":"Tolkara");
    }
    return result;
}
// One UTF-8 sequence to a code point; 0 length for a malformed or truncated one.
static size_t utf8_decode(const unsigned char *s,wchar_t *out) {
    if (s[0]<0x80) { *out=s[0]; return 1; }
    unsigned need=s[0]>=0xf0&&s[0]<0xf5?3:s[0]>=0xe0?2:s[0]>=0xc2?1:0; if (!need || s[0]>=0xf5) return 0;
    unsigned value=s[0]&(0x3f>>need);
    for (unsigned i=1;i<=need;i++) { if ((s[i]&0xc0)!=0x80) return 0; value=value<<6|(s[i]&0x3f); }
    static const unsigned least[]={0,0x80,0x800,0x10000};
    if (value<least[need] || value>0x10ffff || (value>=0xd800 && value<0xe000)) return 0;
    *out=(wchar_t)value; return need+1;
}
static size_t utf8_encode(wchar_t c,char *out) {
    unsigned v=(unsigned)c;
    if (v<0x80) { out[0]=(char)v; return 1; }
    if (v<0x800) { out[0]=(char)(0xc0|v>>6); out[1]=(char)(0x80|(v&0x3f)); return 2; }
    if (v<0x10000) { if (v>=0xd800 && v<0xe000) return 0; out[0]=(char)(0xe0|v>>12); out[1]=(char)(0x80|((v>>6)&0x3f)); out[2]=(char)(0x80|(v&0x3f)); return 3; }
    if (v>0x10ffff) return 0;
    out[0]=(char)(0xf0|v>>18); out[1]=(char)(0x80|((v>>12)&0x3f)); out[2]=(char)(0x80|((v>>6)&0x3f)); out[3]=(char)(0x80|(v&0x3f)); return 4;
}
static size_t utf8_mbstowcs(wchar_t *wide,const char *bytes,size_t count) {
    const unsigned char *s=(const unsigned char *)bytes; size_t done=0;
    for (;;) {
        if (wide && done==count) return done;
        wchar_t c; size_t used=utf8_decode(s,&c);
        if (!used) { errno=EILSEQ; return (size_t)-1; }
        if (!c) { if (wide) wide[done]=0; return done; }
        if (wide) wide[done]=c;
        done++; s+=used;
    }
}
static size_t utf8_wcstombs(char *bytes,const wchar_t *wide,size_t count) {
    size_t done=0;
    for (;;wide++) {
        char one[4]; size_t used=utf8_encode(*wide,one);
        if (!used) { errno=EILSEQ; return (size_t)-1; }
        if (!*wide) { if (bytes && done<count) bytes[done]=0; return done; }
        if (bytes) { if (done+used>count) return done; memcpy(bytes+done,one,used); }
        done+=used;
    }
}
static size_t guest_mbstowcs(wchar_t *w,const char *s,size_t n) { return atomic_load(&utf8_conversions)&&s ? utf8_mbstowcs(w,s,n) : mbstowcs(w,s,n); }
static size_t guest_mbstowcs_l(wchar_t *w,const char *s,size_t n,locale_t l) { return atomic_load(&utf8_conversions)&&s ? utf8_mbstowcs(w,s,n) : mbstowcs_l(w,s,n,l); }
static size_t guest_wcstombs(char *s,const wchar_t *w,size_t n) { return atomic_load(&utf8_conversions)&&w ? utf8_wcstombs(s,w,n) : wcstombs(s,w,n); }
static size_t guest_wcstombs_l(char *s,const wchar_t *w,size_t n,locale_t l) { return atomic_load(&utf8_conversions)&&w ? utf8_wcstombs(s,w,n) : wcstombs_l(s,w,n,l); }
static size_t guest_wcrtomb(char *s,wchar_t c,mbstate_t *state) {
    if (!atomic_load(&utf8_conversions)) return wcrtomb(s,c,state);
    char one[4]; if (!s) return 1;
    size_t used=utf8_encode(c,one); if (!used) { errno=EILSEQ; return (size_t)-1; }
    memcpy(s,one,used); return used;
}
// The application's last socket operations, kept in memory and printed only
// when the process is about to end on an uncaught exception: sizes, results
// and times, never the bytes.
typedef struct { uint64_t ms; int fd; char op; long asked, result; int code; unsigned thread, repeats; } NetEvent;
enum { NET_RING=256 };
static NetEvent net_ring[NET_RING]; static _Atomic unsigned net_next;
static NetEvent rare_ring[NET_RING]; static unsigned rare_next;   // everything but plain traffic, with its own room
static _Atomic signed char fd_kind[1024];   // 0 unknown, 1 socket, -1 not
static uint64_t net_ms(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC)/1000000; }
static bool is_socket(int fd) {
    if (fd<0 || fd>=1024) return false;
    signed char kind=atomic_load(&fd_kind[fd]);
    if (!kind) { struct stat st; kind=(!fstat(fd,&st) && S_ISSOCK(st.st_mode))?1:-1; atomic_store(&fd_kind[fd],kind); }
    return kind>0;
}
static os_unfair_lock net_lock=OS_UNFAIR_LOCK_INIT;
static int net_last[1024];   // ring slot + 1 of the descriptor's latest entry
static void net_note(char op,int fd,long asked,long result,int code) {
    os_unfair_lock_lock(&net_lock);
    bool traffic=(op=='V' || op=='s' || op=='r' || op=='R' || op=='W') && (result>=0 || code==EAGAIN);
    if (!traffic) {
        rare_ring[rare_next++%NET_RING]=(NetEvent){net_ms(),fd,op,asked,result,result<0?code:0,trace_tid(),0};
        os_unfair_lock_unlock(&net_lock); return;
    }
    // The same operation with the same sizes again on a descriptor (a heartbeat,
    // an empty poll) only counts up, so that it cannot push the rest out.
    if (fd>=0 && fd<1024 && net_last[fd]) {
        NetEvent *last=&net_ring[net_last[fd]-1];
        if (last->fd==fd && last->op==op && last->asked==asked && last->result==result && last->code==(result<0?code:0)) {
            last->repeats++; last->ms=net_ms(); os_unfair_lock_unlock(&net_lock); return;
        }
    }
    unsigned at=atomic_fetch_add(&net_next,1)%NET_RING;
    net_ring[at]=(NetEvent){net_ms(),fd,op,asked,result,result<0?code:0,trace_tid(),0};
    if (fd>=0 && fd<1024) net_last[fd]=(int)at+1;
    os_unfair_lock_unlock(&net_lock);
}
void ng_network_ring_dump(void) {
    { unsigned end=rare_next, count=end<NET_RING?end:NET_RING; uint64_t now=net_ms();
      fprintf(stderr,"[native] last %u other socket events (failures, shutdowns, connects, closes):\n",count);
      for (unsigned i=0;i<count;i++) { NetEvent *e=&rare_ring[(end-count+i)%NET_RING];
          fprintf(stderr,"[native] rare -%llu %c fd=%d asked=%ld result=%ld errno=%d t%u\n",(unsigned long long)(now-e->ms),e->op,e->fd,e->asked,e->result,e->code,e->thread); } }
    unsigned end=atomic_load(&net_next), count=end<NET_RING?end:NET_RING; uint64_t now=net_ms();
    fprintf(stderr,"[native] last %u socket operations (ms before now, op r=recv s=send R=read W=write V=readv c=close h=shutdown C=connect with port as asked; fd, asked, result, errno, thread, times repeated):\n",count);
    for (unsigned i=0;i<count;i++) { NetEvent *e=&net_ring[(end-count+i)%NET_RING];
        fprintf(stderr,"[native] net -%llu %c fd=%d asked=%ld result=%ld errno=%d t%u x%u\n",(unsigned long long)(now-e->ms),e->op,e->fd,e->asked,e->result,e->code,e->thread,e->repeats+1); }
}
static ssize_t ring_recv(int fd,void *buffer,size_t size,int flags) { ssize_t r=recv(fd,buffer,size,flags); int code=errno; net_note('r',fd,(long)size,(long)r,code); errno=code; return r; }
static ssize_t ring_send(int fd,const void *buffer,size_t size,int flags) { ssize_t r=send(fd,buffer,size,flags); int code=errno; net_note('s',fd,(long)size,(long)r,code); errno=code; return r; }
static ssize_t ring_read(int fd,void *buffer,size_t size) { ssize_t r=read(fd,buffer,size); if (is_socket(fd)) { int code=errno; net_note('R',fd,(long)size,(long)r,code); errno=code; } return r; }
static ssize_t ring_write(int fd,const void *buffer,size_t size) { ssize_t r=write(fd,buffer,size); if (is_socket(fd)) { int code=errno; net_note('W',fd,(long)size,(long)r,code); errno=code; } return r; }
static ssize_t ring_readv(int fd,const struct iovec *vectors,int count) { ssize_t r=readv(fd,vectors,count); if (is_socket(fd)) { int code=errno; long asked=0; for (int i=0;i<count;i++) asked+=(long)vectors[i].iov_len; net_note('V',fd,asked,(long)r,code); errno=code; } return r; }
static int ring_socket(int domain,int type,int protocol) { int fd=socket(domain,type,protocol), code=errno; if (fd>=0 && fd<1024) atomic_store(&fd_kind[fd],1); net_note('k',fd,type,fd,code); errno=code; return fd; }
static int ring_shutdown(int fd,int how) { int r=shutdown(fd,how), code=errno; net_note('h',fd,how,r,code); errno=code; return r; }
static int ring_connect(int fd,const struct sockaddr *address,socklen_t length) { int r=connect(fd,address,length), code=errno; long port=address && address->sa_family==AF_INET ? ntohs(((const struct sockaddr_in *)address)->sin_port) : 0; net_note('C',fd,port,r,code); errno=code; return r; }
static int ring_close(int fd) { if (fd>=0 && fd<1024) { if (atomic_load(&fd_kind[fd])>0) net_note('c',fd,0,0,0); atomic_store(&fd_kind[fd],0); } return close(fd); }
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
// "How much memory does this machine have?" On a Mac an application may use
// most of what it is told. Here the system ends an app at its own allowance,
// which on a phone is about half the physical memory: an application that
// sizes its caches from the physical figure runs into it (Path of Exile 2 was
// ended at 6.15 GB on a 12 GB phone, at its lowest settings). The answer is
// what this process may actually use: what it uses now plus what the system
// says is still available to it, measured once at start; never more than the
// physical memory.
// Whose heap it is (TOLKARA_HEAP_OWNERS=1, one launch): one malloc block in
// sixteen is followed from allocation to release and filed under the image
// that asked for it and under whoever stands behind that call (the
// application, a library it carries, Tolkara, or nobody of these). Counts
// sizes and return addresses only; it reads no block's contents.
extern void (*malloc_logger)(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result, uint32_t skip);
enum { HEAP_SLOTS=1<<20, HEAP_IMAGES=64, HEAP_BEHIND=4 };
typedef struct { uintptr_t block; uint32_t size, asked; uint8_t image, behind, sized; } HeapSample;
// By block size: the bytes asked for and the bytes the blocks take, for the waste in rounding.
enum { HEAP_SIZES=9 };
static const size_t heap_size_limits[HEAP_SIZES]={64,256,1008,4096,16384,32768,1<<20,16<<20,SIZE_MAX};
static const char *const heap_size_names[HEAP_SIZES]={"<=64","<=256","<=1008","<=4K","<=16K","<=32K","<=1M","<=16M",">16M"};
static int64_t heap_size_blocks[HEAP_SIZES], heap_size_bytes[HEAP_SIZES], heap_size_asked[HEAP_SIZES];
static HeapSample *heap_samples;
static os_unfair_lock heap_lock=OS_UNFAIR_LOCK_INIT;
static const char *heap_image_names[HEAP_IMAGES];
static int64_t heap_image_bytes[HEAP_IMAGES], heap_behind_bytes[HEAP_BEHIND], heap_untracked;
static const char *const heap_behind_names[HEAP_BEHIND]={"the application","its carried libraries","Tolkara","system only"};
// A pthread key, not a thread-local variable: the first use of one of those allocates.
static pthread_key_t heap_busy_key;
static bool heap_sampled(uintptr_t block) { return block && ((block>>4)*0x9E3779B97F4A7C15ull)>>60==0; }
static unsigned heap_image_slot(const char *name) {
    for (unsigned i=1;i<HEAP_IMAGES;i++) {
        if (heap_image_names[i]==name) return i;
        if (!heap_image_names[i]) { heap_image_names[i]=name; return i; }
    }
    return 0;   // more images than slots: "others"
}
// Without the lock: the loader is asked about addresses here, and it has locks of its own.
static void heap_classify(const char **image, uint8_t *behind) {
    void *frames[20]; int count=backtrace(frames,20);
    *image="others"; *behind=3;
    bool direct=false;
    for (int i=0;i<count;i++) {
        uintptr_t pc=(uintptr_t)frames[i];
        size_t slot=0;
        if (library_in_slots(pc,&slot)) { if (!direct) { *image="carried library"; direct=true; } *behind=1; return; }
        if (inside(frames[i],1)) { if (!direct) { *image="the application"; direct=true; } *behind=0; return; }
        Dl_info info;
        if (!dladdr(frames[i],&info) || !info.dli_fname) continue;
        const char *leaf=strrchr(info.dli_fname,'/'); leaf=leaf?leaf+1:info.dli_fname;
        // The allocator's own callers say nothing about the owner.
        if (!direct && (!strcmp(leaf,"libsystem_malloc.dylib") || !strcmp(leaf,"libc++abi.dylib") || !strcmp(leaf,"libc++.1.dylib") ||
                        !strcmp(leaf,"libsystem_c.dylib") || !strcmp(leaf,"libobjc.A.dylib") || !strcmp(leaf,"libsystem_blocks.dylib"))) continue;
        if (info.dli_sname && !strncmp(info.dli_sname,"heap_",5)) continue;   // this record itself
        bool ours=strstr(info.dli_fname,".app/")!=NULL;   // the host app, whatever its name; the system's images are not in one
        // Tolkara's own code is named by function: which of its doors the block came through.
        if (!direct) {
            const char *name=ours && info.dli_sname ? info.dli_sname : info.dli_fname;
            if (ours && !info.dli_sname) {
                // No symbol kept: the page of the image, for looking up on the Mac.
                static char pages[24][40]; static uintptr_t page_keys[24]; static unsigned page_count;
                static os_unfair_lock page_lock=OS_UNFAIR_LOCK_INIT;
                uintptr_t key=(pc-(uintptr_t)info.dli_fbase)&~(uintptr_t)0xfff; unsigned k=0;
                os_unfair_lock_lock(&page_lock);
                while (k<page_count && page_keys[k]!=key) k++;
                if (k==page_count && page_count<24) { page_keys[k]=key; snprintf(pages[k],sizeof pages[k],"%.20s+%#lx",leaf,(unsigned long)key); page_count++; }
                if (k<page_count) name=pages[k];
                os_unfair_lock_unlock(&page_lock);
            }
            *image=name; direct=true;
        }
        if (ours) { *behind=2; return; }
    }
}
static void heap_add(uintptr_t block, size_t asked) {
    size_t size=malloc_size((void *)block); if (asked>size) asked=size;
    uint8_t sized=0; while (sized<HEAP_SIZES-1 && size>heap_size_limits[sized]) sized++;
    const char *name; uint8_t behind; heap_classify(&name,&behind);
    os_unfair_lock_lock(&heap_lock);
    uint8_t image=(uint8_t)heap_image_slot(name);
    size_t at=(block>>4)*0x9E3779B97F4A7C15ull>>40 & (HEAP_SLOTS-1);
    for (unsigned probe=0;probe<64;probe++,at=(at+1)&(HEAP_SLOTS-1)) {
        if (heap_samples[at].block>1) continue;
        heap_samples[at]=(HeapSample){block,(uint32_t)MIN(size,UINT32_MAX),(uint32_t)MIN(asked,UINT32_MAX),image,behind,sized};
        heap_size_blocks[sized]++; heap_size_bytes[sized]+=(int64_t)size; heap_size_asked[sized]+=(int64_t)asked;
        heap_image_bytes[image]+=(int64_t)size; heap_behind_bytes[behind]+=(int64_t)size;
        os_unfair_lock_unlock(&heap_lock);
        return;
    }
    heap_untracked++;
    os_unfair_lock_unlock(&heap_lock);
}
static void heap_remove(uintptr_t block) {
    os_unfair_lock_lock(&heap_lock);
    size_t at=(block>>4)*0x9E3779B97F4A7C15ull>>40 & (HEAP_SLOTS-1);
    for (unsigned probe=0;probe<64;probe++,at=(at+1)&(HEAP_SLOTS-1)) {
        if (!heap_samples[at].block) break;
        if (heap_samples[at].block!=block) continue;
        heap_image_bytes[heap_samples[at].image]-=heap_samples[at].size; heap_behind_bytes[heap_samples[at].behind]-=heap_samples[at].size;
        heap_size_blocks[heap_samples[at].sized]--; heap_size_bytes[heap_samples[at].sized]-=heap_samples[at].size; heap_size_asked[heap_samples[at].sized]-=heap_samples[at].asked;
        heap_samples[at].block=1;   // passed over by later searches
        break;
    }
    os_unfair_lock_unlock(&heap_lock);
}
static void heap_logger(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result, uint32_t skip) {
    (void)skip; (void)arg1;
    if (pthread_getspecific(heap_busy_key)) return;
    bool allocates=type&2, releases=type&4;
    uintptr_t released=releases ? arg2 : 0, made=allocates ? result : 0;
    if (!heap_sampled(released) && !heap_sampled(made)) return;
    pthread_setspecific(heap_busy_key,(void *)1);
    if (heap_sampled(released)) heap_remove(released);
    // The size asked for: malloc and calloc carry it second, realloc (allocates and releases) third.
    if (heap_sampled(made)) heap_add(made,releases ? arg3 : arg2);
    pthread_setspecific(heap_busy_key,NULL);
}
// TOLKARA_FIND_SELECTOR=<name> (one launch, diagnostic): which Objective-C classes answer a
// selector, asked of the runtime 45 seconds after start, with the application delegate's class.
static void find_selector_later(void) {
    const char *wanted=getenv("TOLKARA_FIND_SELECTOR");
    if (!wanted || !*wanted) return;
    SEL selector=sel_registerName(wanted);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,45*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        unsigned count=0; Class *classes=objc_copyClassList(&count);
        for (unsigned i=0;i<count;i++) {
            unsigned methods=0; Method *list=class_copyMethodList(classes[i],&methods);
            for (unsigned m=0;m<methods;m++) if (method_getName(list[m])==selector)
                LOG("[native] selector %s: instances of %s answer it (%s)\n",wanted,class_getName(classes[i]),method_getTypeEncoding(list[m])?:"");
            free(list);
            list=class_copyMethodList(object_getClass(classes[i]),&methods);
            for (unsigned m=0;m<methods;m++) if (method_getName(list[m])==selector)
                LOG("[native] selector %s: the class %s answers it (%s)\n",wanted,class_getName(classes[i]),method_getTypeEncoding(list[m])?:"");
            free(list);
        }
        free(classes);
        Class application=NSClassFromString(@"NSApplication");
        id shared=[application respondsToSelector:@selector(sharedApplication)] ? [application performSelector:@selector(sharedApplication)] : nil;
        id delegate=[shared respondsToSelector:@selector(delegate)] ? [shared performSelector:@selector(delegate)] : nil;
        LOG("[native] selector %s: the application delegate is a %s\n",wanted,delegate?object_getClassName(delegate):"(none)");
    });
}
static void log_memory_kinds(void);
static void log_heap_owners(void);
static void log_heap_use(bool relieve);
// TOLKARA_PROBE_FILE_MEMORY=1 (one launch): what this system charges an app
// for 256 MB of written anonymous memory and for 256 MB of written pages of
// a shared file mapping. Tolkara's own scratch memory only.
static uint64_t probe_footprint(uint64_t *internal, uint64_t *external) {
    task_vm_info_data_t now={0}; mach_msg_type_number_t n=TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&now,&n)!=KERN_SUCCESS) return 0;
    *internal=now.internal; *external=now.external;
    return now.phys_footprint;
}
static void probe_file_memory(void) {
    const char *wanted=getenv("TOLKARA_PROBE_FILE_MEMORY");
    if (!wanted || strcmp(wanted,"1")) return;
    size_t size=256u<<20; uint64_t i0,e0,i1,e1;
    uint64_t before=probe_footprint(&i0,&e0);
    char *anonymous=mmap(NULL,size,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANON,-1,0);
    if (anonymous!=MAP_FAILED) { for (size_t at=0;at<size;at+=4096) anonymous[at]=(char)(at>>12|1); }
    uint64_t after=probe_footprint(&i1,&e1);
    LOG("[native] file memory probe: 256 MB anonymous written: footprint +%lld MB, internal +%lld MB, external +%lld MB\n",
        (long long)(after-before)>>20,(long long)(i1-i0)>>20,(long long)(e1-e0)>>20);
    if (anonymous!=MAP_FAILED) munmap(anonymous,size);
    char path[1024]; snprintf(path,sizeof path,"%s/tolkara-file-memory-probe",[NSTemporaryDirectory() stringByDeletingLastPathComponent].fileSystemRepresentation);
    snprintf(path,sizeof path,"%stolkara-file-memory-probe",NSTemporaryDirectory().fileSystemRepresentation);
    int fd=open(path,O_RDWR|O_CREAT|O_TRUNC,0600);
    if (fd<0 || ftruncate(fd,(off_t)size)) { LOG("[native] file memory probe: no scratch file (errno %d)\n",errno); if (fd>=0) close(fd); return; }
    unlink(path);
    before=probe_footprint(&i0,&e0);
    char *shared=mmap(NULL,size,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);
    if (shared==MAP_FAILED) { LOG("[native] file memory probe: mapping refused (errno %d)\n",errno); close(fd); return; }
    for (size_t at=0;at<size;at+=4096) shared[at]=(char)(at>>12|1);
    after=probe_footprint(&i1,&e1);
    LOG("[native] file memory probe: 256 MB of a shared file mapping written: footprint +%lld MB, internal +%lld MB, external +%lld MB\n",
        (long long)(after-before)>>20,(long long)(i1-i0)>>20,(long long)(e1-e0)>>20);
    munmap(shared,size); close(fd);
}
static void heap_owners_install(void) {
    probe_file_memory();
    const char *wanted=getenv("TOLKARA_HEAP_OWNERS");
    // "memory": the periodic memory lines alone, for a program whose stacks
    // cannot be walked (translated code).
    static bool started;
    bool lines_only=wanted && !strcmp(wanted,"memory");
    if (!wanted || (strcmp(wanted,"1") && !lines_only) || started) return;
    started=true;
    if (!lines_only) {
        heap_samples=mmap(NULL,HEAP_SLOTS*sizeof *heap_samples,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANON,-1,0);
        if (heap_samples==MAP_FAILED) { heap_samples=NULL; return; }
        if (pthread_key_create(&heap_busy_key,NULL)) { munmap(heap_samples,HEAP_SLOTS*sizeof *heap_samples); heap_samples=NULL; return; }
        heap_image_names[0]="others";
        malloc_logger=heap_logger;
        LOG("[native] heap owners: following one malloc block in sixteen from here on\n");
    }
    // Every fifteen seconds as well as at the memory lines, which only a
    // device with a limit below its memory writes.
    static dispatch_source_t timer;
    timer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,dispatch_get_global_queue(QOS_CLASS_UTILITY,0));
    dispatch_source_set_timer(timer,dispatch_time(DISPATCH_TIME_NOW,15*NSEC_PER_SEC),15*NSEC_PER_SEC,NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer,^{
        task_vm_info_data_t now={0}; mach_msg_type_number_t n=TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&now,&n)==KERN_SUCCESS)
            LOG("[native] memory now: %llu MB (anonymous %llu MB, compressed %llu MB, graphics %lld MB, mapped files %llu MB)\n",
                (unsigned long long)(now.phys_footprint>>20),(unsigned long long)(now.internal>>20),(unsigned long long)(now.compressed>>20),
                (long long)((now.ledger_tag_graphics_footprint+now.ledger_tag_graphics_footprint_compressed)>>20),(unsigned long long)(now.external>>20));
        log_memory_kinds(); log_heap_owners(); log_heap_use(false);
    });
    dispatch_resume(timer);
}
// How much of what the malloc zones hold is in use by blocks, and, when
// TOLKARA_HEAP_RELIEF is set, what handing the unused pages back gives.
static void log_heap_use(bool relieve) {
    malloc_statistics_t use={0}; malloc_zone_statistics(NULL,&use);
    LOG("[native] heap: %llu MB in blocks of %llu MB held by the malloc zones\n",
        (unsigned long long)(use.size_in_use>>20),(unsigned long long)(use.size_allocated>>20));
    static int wanted=-1; if (wanted<0) wanted=getenv("TOLKARA_HEAP_RELIEF")!=NULL;
    if (!relieve || !wanted) return;
    task_vm_info_data_t before={0}, after={0}; mach_msg_type_number_t n=TASK_VM_INFO_COUNT;
    task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&before,&n);
    size_t given=malloc_zone_pressure_relief(NULL,0);
    n=TASK_VM_INFO_COUNT; task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&after,&n);
    LOG("[native] heap relief: the zones report %zu MB handed back; the app's use went from %llu MB to %llu MB\n",
        given>>20,(unsigned long long)(before.phys_footprint>>20),(unsigned long long)(after.phys_footprint>>20));
}
static void log_heap_owners(void) {
    if (!heap_samples) return;
    char line[900]; size_t used=0;
    os_unfair_lock_lock(&heap_lock);
    for (unsigned k=0;k<HEAP_BEHIND;k++)
        used+=(size_t)snprintf(line+used,sizeof line-used," %s %lld MB;",heap_behind_names[k],(long long)(heap_behind_bytes[k]*16>>20));
    int64_t bytes[HEAP_IMAGES]; memcpy(bytes,heap_image_bytes,sizeof bytes);
    used+=(size_t)snprintf(line+used,sizeof line-used," asked for by:");
    for (int round=0;round<10 && used<sizeof line-120;round++) {
        unsigned best=HEAP_IMAGES; int64_t most=(8<<20)/16;
        for (unsigned i=0;i<HEAP_IMAGES;i++) if (bytes[i]>most) { most=bytes[i]; best=i; }
        if (best==HEAP_IMAGES) break;
        const char *name=heap_image_names[best]?:"?", *leaf=strrchr(name,'/');
        used+=(size_t)snprintf(line+used,sizeof line-used," %s %lld MB;",leaf?leaf+1:name,(long long)(most*16>>20));
        bytes[best]=0;
    }
    long long untracked=heap_untracked;
    char sizes[700]; size_t wrote=0;
    for (unsigned i=0;i<HEAP_SIZES;i++)
        wrote+=(size_t)snprintf(sizes+wrote,sizeof sizes-wrote," %s: %lld thousand blocks, asked %lld MB, take %lld MB;",heap_size_names[i],
                                (long long)(heap_size_blocks[i]*16/1000),(long long)(heap_size_asked[i]*16>>20),(long long)(heap_size_bytes[i]*16>>20));
    os_unfair_lock_unlock(&heap_lock);
    LOG("[native] heap by block size:%s\n",sizes);
    LOG("[native] heap since the start of following, behind the call:%s (%lld blocks not followed)\n",line,untracked);
}
// What the app's memory is, by the kind the system files each region under:
// dirty and compressed megabytes of the largest kinds. Reads region tables only.
// iOS's SDK withholds mach_vm.h; the call itself is in the system library.
extern kern_return_t mach_vm_region_recurse(vm_map_t, mach_vm_address_t *, mach_vm_size_t *, natural_t *, vm_region_recurse_info_t, mach_msg_type_number_t *);
static void log_memory_kinds(void) {
    enum { KINDS=256 };
    // Two timers call this; the tables below are shared.
    static os_unfair_lock walking=OS_UNFAIR_LOCK_INIT;
    if (!os_unfair_lock_trylock(&walking)) return;
    static uint64_t dirty[KINDS], swapped[KINDS], reserved[KINDS];
    memset(dirty,0,sizeof dirty); memset(swapped,0,sizeof swapped); memset(reserved,0,sizeof reserved);
    mach_vm_address_t address=0; mach_vm_size_t size=0; natural_t depth=0;
    for (;;) {
        vm_region_submap_info_data_64_t info; mach_msg_type_number_t count=VM_REGION_SUBMAP_INFO_COUNT_64;
        if (mach_vm_region_recurse(mach_task_self(),&address,&size,&depth,(vm_region_recurse_info_t)&info,&count)!=KERN_SUCCESS) break;
        if (info.is_submap) { depth++; continue; }
        unsigned kind=info.user_tag<KINDS ? info.user_tag : 0;
        dirty[kind]+=(uint64_t)info.pages_dirtied*vm_kernel_page_size;
        swapped[kind]+=(uint64_t)info.pages_swapped_out*vm_kernel_page_size;
        reserved[kind]+=size;
        address+=size;
    }
    char line[640]; size_t used=0;
    for (int round=0;round<8;round++) {
        unsigned best=KINDS; uint64_t most=64u<<20;
        for (unsigned k=0;k<KINDS;k++) if (dirty[k]+swapped[k]>most) { most=dirty[k]+swapped[k]; best=k; }
        if (best==KINDS) break;
        used+=(size_t)snprintf(line+used,sizeof line-used," kind %u: %llu+%llu MB of %llu;",best,
            (unsigned long long)(dirty[best]>>20),(unsigned long long)(swapped[best]>>20),(unsigned long long)(reserved[best]>>20));
        dirty[best]=swapped[best]=0;
        if (used>=sizeof line-80) break;
    }
    LOG("[native] memory kinds (dirty+compressed MB of reserved):%s\n",used ? line : " none past 64 MB");
    os_unfair_lock_unlock(&walking);
}
static uint64_t guest_memory_size(uint64_t physical) {
    static uint64_t allowance; static dispatch_once_t once;
    dispatch_once(&once, ^{
        task_vm_info_data_t vm={0}; mach_msg_type_number_t count=TASK_VM_INFO_COUNT;
        uint64_t used=task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&vm,&count)==KERN_SUCCESS ? vm.phys_footprint : 0;
        uint64_t available=nc_available_memory();
        allowance=available ? used+available : 0;
        LOG("[native] memory: physical %llu MB, this app's allowance %llu MB (uses %llu MB now)\n",
            (unsigned long long)(physical>>20),(unsigned long long)(allowance>>20),(unsigned long long)(used>>20));
        // Where the app's memory stood before the system ended it, if it does:
        // one line for each new 256 MB reached past half the allowance.
        if (allowance && allowance<physical) {
            static dispatch_source_t watch; static uint64_t reported;
            reported=allowance/2;
            watch=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,dispatch_get_global_queue(QOS_CLASS_UTILITY,0));
            dispatch_source_set_timer(watch,DISPATCH_TIME_NOW,NSEC_PER_SEC/2,NSEC_PER_SEC/10);
            dispatch_source_set_event_handler(watch,^{
                task_vm_info_data_t now={0}; mach_msg_type_number_t n=TASK_VM_INFO_COUNT;
                if (task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&now,&n)!=KERN_SUCCESS || now.phys_footprint<reported+(256u<<20)) return;
                reported=now.phys_footprint;
                LOG("[native] memory: the app uses %llu MB of its %llu MB allowance, %zu MB left (anonymous %llu MB, compressed %llu MB, graphics %lld MB, mapped files %llu MB)\n",
                    (unsigned long long)(now.phys_footprint>>20),(unsigned long long)(allowance>>20),nc_available_memory()>>20,
                    (unsigned long long)(now.internal>>20),(unsigned long long)(now.compressed>>20),
                    (long long)((now.ledger_tag_graphics_footprint+now.ledger_tag_graphics_footprint_compressed)>>20),(unsigned long long)(now.external>>20));
                log_memory_kinds();
                log_heap_owners();
                log_heap_use(true);
            });
            dispatch_resume(watch);
        }
    });
    // TOLKARA_GUEST_MEMORY_MB (a profile or one launch): the memory the
    // application is told, below its allowance, for one whose own use on top
    // of what it counts would pass the limit.
    static uint64_t told; static dispatch_once_t told_once;
    dispatch_once(&told_once, ^{
        const char *text=getenv("TOLKARA_GUEST_MEMORY_MB");
        uint64_t megabytes=text ? strtoull(text,NULL,10) : 0;
        uint64_t most=allowance && allowance<physical ? allowance : physical;
        if (megabytes>=1024 && (megabytes<<20)<most) {
            told=megabytes<<20;
            LOG("[native] memory: the application is told %llu MB (TOLKARA_GUEST_MEMORY_MB)\n",(unsigned long long)megabytes);
        }
    });
    if (told) return told;
    return allowance && allowance<physical ? allowance : physical;
}
// "Where is this process's executable?" has several doors on a Mac. Each one
// answers with the application's own executable, as _NSGetExecutablePath does
// here: a program that reads its own file (to check or fingerprint itself)
// must find itself, not the host. Seen: Path of Exile 2 opened the host's
// executable at its login screen and was then refused as an outdated client.
static int guest_proc_pidinfo(int pid,int flavor,uint64_t arg,void *buffer,int size) {
    int result=proc_pidinfo(pid,flavor,arg,buffer,size), code=errno;
    bool self=pid==getpid();
    if (self && flavor==11 /* PROC_PIDPATHINFO */ && buffer && size>0) {
        size_t length=strlen(guest.path);
        if ((size_t)size>length) {
            memset(buffer,0,(size_t)size); memcpy(buffer,guest.path,length);
            if (result<=0) result=size;
        }
        if (trace_guest) log_once("[native] [t%u] proc_pidinfo(self, path) -> the application's executable\n",trace_tid());
        errno=code; return result;
    }
    if (trace_guest) LOG("[native] [t%u] proc_pidinfo(pid %s,flavor %d) -> %d errno=%d\n",trace_tid(),self?"self":"other",flavor,result,result>0?0:code);
    errno=code; return result;
}
static int guest_proc_pidpath(int pid,void *buffer,uint32_t size) {
    extern int proc_pidpath(int,void *,uint32_t);
    if (pid!=getpid()) return proc_pidpath(pid,buffer,size);
    size_t length=strlen(guest.path);
    if (!buffer || size<=length) { errno=ENOMEM; return 0; }
    memcpy(buffer,guest.path,length+1);
    if (trace_guest) log_once("[native] [t%u] proc_pidpath(self) -> the application's executable\n",trace_tid());
    return (int)length;
}
static const char *guest_image_name(uint32_t index) {
    extern const char *_dyld_get_image_name(uint32_t);
    if (index) return _dyld_get_image_name(index);
    if (trace_guest) log_once("[native] [t%u] _dyld_get_image_name(0) -> the application's executable\n",trace_tid());
    return guest.path;
}
// "Which processes have this file open?" An iPad app may not ask about other
// processes and is refused outright, where a Mac lists at least the asker when
// it holds the file itself. Other processes cannot have an app's own files
// open here, so the truthful answer is this process alone, if it has the path
// (or, for a folder, something under it) open.
static int guest_proc_listpidspath(uint32_t type,uint32_t typeinfo,const char *path,uint32_t flags,void *buffer,int size) {
    int result=proc_listpidspath(type,typeinfo,path,flags,buffer,size), code=errno;
    if (result<=0 && path) {
        char wanted[PATH_MAX], held[PATH_MAX];
        if (!realpath(path,wanted)) snprintf(wanted,sizeof wanted,"%s",path);
        size_t length=strlen(wanted); bool mine=false;
        for (int fd=0, limit=getdtablesize(); fd<limit && !mine; fd++)
            if (fcntl(fd,F_GETPATH,held)==0 && !strncmp(held,wanted,length) && (!held[length] || held[length]=='/')) mine=true;
        if (trace_guest) log_once("[native] [t%u] proc_listpidspath(%s) refused (errno %d); answering %s\n",trace_tid(),strrchr(wanted,'/')?strrchr(wanted,'/')+1:wanted,code,mine?"this process":"none");
        if (!mine) { errno=0; return 0; }
        if (!buffer || size<(int)sizeof(int)) return (int)sizeof(int);
        *(int *)buffer=getpid();
        return (int)sizeof(int);
    }
    if (trace_guest) log_once("[native] [t%u] proc_listpidspath -> %d\n",trace_tid(),result);
    errno=code; return result;
}
static int trace_proc_pidfdinfo(int pid,int fd,int flavor,void *buffer,int size) {
    int result=proc_pidfdinfo(pid,fd,flavor,buffer,size);
    log_once("[native] [t%u] proc_pidfdinfo(flavor %d) -> %d errno=%d\n",trace_tid(),flavor,result,result>0?0:errno);
    return result;
}
static kern_return_t trace_host_statistics(host_t host,host_flavor_t flavor,host_info_t info,mach_msg_type_number_t *count) {
    kern_return_t result=host_statistics(host,flavor,info,count);
    log_once("[native] [t%u] host_statistics(flavor %d) -> %d\n",trace_tid(),(int)flavor,result);
    return result;
}
// TOLKARA_HOST_MEMORY_FROM_ALLOWANCE=1 (a profile or one launch): the machine's free memory, as
// host_statistics tells it, is what this app may still use. A phone's system has gigabytes free
// when the app is at its own limit; a program that watches the machine's free memory to trim its
// caches never sees the shortage otherwise. Active memory is the rest of the app's allowance.
static kern_return_t guest_host_statistics(host_t host,host_flavor_t flavor,host_info_t info,mach_msg_type_number_t *count) {
    kern_return_t result=host_statistics(host,flavor,info,count);
    static int wanted=-1; if (wanted<0) wanted=getenv("TOLKARA_HOST_MEMORY_FROM_ALLOWANCE")!=NULL;
    static _Atomic unsigned told;
    if (result==KERN_SUCCESS && wanted && flavor==HOST_VM_INFO && info && count && *count>=HOST_VM_INFO_REV0_COUNT) {
        task_vm_info_data_t now={0}; mach_msg_type_number_t n=TASK_VM_INFO_COUNT;
        uint64_t left=os_proc_available_memory();
        if (left && task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&now,&n)==KERN_SUCCESS) {
            vm_statistics_data_t *answer=(vm_statistics_data_t *)info;
            answer->free_count=(natural_t)(left/vm_kernel_page_size);
            answer->active_count=(natural_t)(now.phys_footprint/vm_kernel_page_size);
            answer->inactive_count=0; answer->wire_count=0;
            if (*count>=HOST_VM_INFO_REV1_COUNT) answer->purgeable_count=0;
            if (*count>=HOST_VM_INFO_REV2_COUNT) answer->speculative_count=0;
            if (atomic_fetch_add(&told,1)<3) LOG("[native] host_statistics: the application is told %llu MB free (its own allowance left)\n",(unsigned long long)(left>>20));
        }
    } else if (atomic_fetch_add(&told,1)<3) LOG("[native] host_statistics(flavor %d) -> %d\n",(int)flavor,result);
    return result;
}
static ssize_t trace_getxattr(const char *path,const char *name,void *value,size_t size,u_int32_t position,int options) {
    ssize_t result=getxattr(path,name,value,size,position,options);
    log_once("[native] [t%u] getxattr(%s) -> %zd errno=%d\n",trace_tid(),name?name:"(null)",result,result<0?errno:0);
    return result;
}
// A Mac lets a process raise its open-file limit to the per-process maximum.
// Report what the application asks and gets; if an iPad refuses the figure,
// grant the most it allows instead of leaving the low default.
static int guest_setrlimit(int resource,const struct rlimit *limit) {
    int result=setrlimit(resource,limit), code=errno;
    if (resource==RLIMIT_NOFILE && limit) {
        struct rlimit now={0};
        if (result) {
            getrlimit(RLIMIT_NOFILE,&now);
            struct rlimit most=now; int maximum=0; size_t length=sizeof maximum;
            if (!sysctlbyname("kern.maxfilesperproc",&maximum,&length,NULL,0) && maximum>0) most.rlim_cur=(rlim_t)maximum;
            if (most.rlim_cur>now.rlim_max) most.rlim_cur=now.rlim_max;
            if (limit->rlim_cur<most.rlim_cur) most.rlim_cur=limit->rlim_cur;
            if (most.rlim_cur>now.rlim_cur && !setrlimit(RLIMIT_NOFILE,&most)) result=0;
        }
        getrlimit(RLIMIT_NOFILE,&now);
        LOG("[native] open-file limit: asked %llu, now %llu (result %d errno=%d)\n",(unsigned long long)limit->rlim_cur,(unsigned long long)now.rlim_cur,result,result?code:0);
    }
    errno=code; return result;
}
static int trace_getrlimit(int resource,struct rlimit *limit) {
    int result=getrlimit(resource,limit);
    log_once("[native] [t%u] getrlimit(%d) -> %d\n",trace_tid(),resource,result);
    return result;
}
// wordexp runs a shell, which an iPad app has not: the answer is its "no shell" failure.
static int trace_wordexp(const char *words,void *expansion,int flags) {
    (void)expansion; (void)flags;
    LOG("[native] [t%u] wordexp(%zu characters): no shell on this system\n",trace_tid(),words?strlen(words):0);
    return 1;   // WRDE_BADCHAR-class failure
}
static int trace_getsockname(int fd,struct sockaddr *address,socklen_t *length) {
    int result=getsockname(fd,address,length);
    log_once("[native] [t%u] getsockname -> %d family=%d\n",trace_tid(),result,!result&&address?address->sa_family:-1);
    return result;
}
// Diagnostic (--trace-guest): which kinds of task information a program asks for.
static kern_return_t guest_task_info(task_name_t task, task_flavor_t flavor, task_info_t info, mach_msg_type_number_t *count) {
    static _Atomic unsigned reports;
    if (atomic_fetch_add(&reports,1)<40) LOG("[native] [t%u] task_info(flavor=%u)\n",trace_tid(),(unsigned)flavor);
    return task_info(task,flavor,info,count);
}
static void *guest_dlsym(void *, const char *);
static void *guest_dlopen(const char *, int);
static int guest_dlclose(void *);
static char *guest_dlerror(void);
static int guest_system(const char *);
static FILE *guest_popen(const char *, const char *);
static int guest_posix_spawn(pid_t *, const char *, const posix_spawn_file_actions_t *, const posix_spawnattr_t *,
                             char *const *, char *const *);
static NGExitObserver guest_exit_observer;
static void *guest_exit_context;
static atomic_bool guest_exit_notifying;
static void guest_exit(int) __attribute__((noreturn));
static void guest_quick_exit(int) __attribute__((noreturn));
static void guest_abort(void) __attribute__((noreturn));
// Opt-in tracing (--trace-guest): the guest's failed file access, the
// directories it creates and the environment variables it reads. Off by
// default, and then the guest binds straight to libc for these.
static int guest_open(const char *, int, ...);
static int guest_openat(int, const char *, int, ...);
static int guest_stat(const char *, struct stat *);
static int guest_fstatat(int, const char *, struct stat *, int);
static int guest_lstat(const char *, struct stat *);
static int guest_fstat(int, struct stat *);
static int guest_access(const char *, int);
static FILE *guest_fopen(const char *, const char *);
static FILE *guest_fopen_extsn(const char *, const char *);
static int guest_mkdir(const char *, mode_t);
static char *guest_getenv(const char *);
// Experimental, opt-in (--case-insensitive-files): a file lookup that fails
// with ENOENT or ENOTDIR is retried with each missing component matched
// ignoring case, as on macOS. Off by default; a profile's caseAliases covers
// known cases without it.
static bool case_insensitive_files;
static DIR *guest_opendir(const char *);
static struct dirent *guest_readdir(DIR *);
static int guest_socket(int, int, int);
static int guest_connect(int, const struct sockaddr *, socklen_t);
static int guest_getsockopt(int, int, int, void *, socklen_t *);
static int guest_setsockopt(int, int, int, const void *, socklen_t);
static int guest_shutdown(int, int);
static int guest_poll(struct pollfd *, nfds_t, int);
static ssize_t guest_sendto(int, const void *, size_t, int, const struct sockaddr *, socklen_t);
static ssize_t guest_recvfrom(int, void *, size_t, int, struct sockaddr *, socklen_t *);
static int guest_sysctlbyname(const char *, void *, size_t *, void *, size_t);
static int guest_sysctl(int *, u_int, void *, size_t *, void *, size_t);
static long guest_sysconf(int);
static int guest_uname(struct utsname *);
static int guest_gethostname(char *, size_t);
static char *guest_realpath(const char *, char *);
static char *guest_realpath_extsn(const char *, char *);
// Handles to the placed images a guest dlopen yields: the tag, the process
// slot, RTLD_FIRST, and the image in the low byte (0 the executable, n carried
// library n-1).
#define GUEST_HANDLE_TAG 0x7400000000000000ULL
#define GUEST_HANDLE_FIRST 0x100ULL
#define GUEST_HANDLE_SLOT_SHIFT 12
#define GUEST_HANDLE_SLOT_MASK (0xfULL<<GUEST_HANDLE_SLOT_SHIFT)
static bool guest_handle(const void *handle, size_t *slot, size_t *index, bool *first) {
    uintptr_t value=(uintptr_t)handle;
    if ((value&~(GUEST_HANDLE_FIRST|GUEST_HANDLE_SLOT_MASK|0xffULL))!=GUEST_HANDLE_TAG) return false;
    *slot=(value&GUEST_HANDLE_SLOT_MASK)>>GUEST_HANDLE_SLOT_SHIFT;
    if (*slot>=process_slots || (value&0xff)>slot_set(*slot)->count) return false;
    *index=value&0xff; *first=(value&GUEST_HANDLE_FIRST)!=0;
    return true;
}
static void *placed_symbol(size_t slot, size_t index, const char *name, bool first);
extern int __ulock_wait(uint32_t,void *,uint64_t,uint32_t);
static bool (*shader_wait_pending)(void);
static bool shader_pending(void) { return shader_wait_pending && shader_wait_pending(); }
static void pump_shader_wait(void) { CFRunLoopRunInMode(kCFRunLoopDefaultMode,.001,true); }
#define WAIT_TRACE_CALL(name,address,expression) \
    unsigned tid=(trace_guest && gsv_enabled())?trace_tid():0; \
    GWWaitRecord previous=gwt_begin(tid,name,address); \
    int result=(expression); int code=errno; gwt_end(tid,previous); errno=code; return result
static int guest_mutex_lock(pthread_mutex_t *mutex) {
    WAIT_TRACE_CALL("pthread_mutex_lock",mutex,pthread_mutex_lock(mutex));
}
static int guest_cond_wait(pthread_cond_t *condition,pthread_mutex_t *mutex) {
    WAIT_TRACE_CALL("pthread_cond_wait",condition,pthread_cond_wait(condition,mutex));
}
static int guest_cond_timedwait(pthread_cond_t *condition,pthread_mutex_t *mutex,const struct timespec *deadline) {
    WAIT_TRACE_CALL("pthread_cond_timedwait",condition,pthread_cond_timedwait(condition,mutex,deadline));
}
static int guest_cond_relativewait(pthread_cond_t *condition,pthread_mutex_t *mutex,const struct timespec *timeout) {
    WAIT_TRACE_CALL("pthread_cond_timedwait_relative_np",condition,pthread_cond_timedwait_relative_np(condition,mutex,timeout));
}
static int guest_rwlock_read(pthread_rwlock_t *lock) {
    WAIT_TRACE_CALL("pthread_rwlock_rdlock",lock,pthread_rwlock_rdlock(lock));
}
static int guest_rwlock_write(pthread_rwlock_t *lock) {
    WAIT_TRACE_CALL("pthread_rwlock_wrlock",lock,pthread_rwlock_wrlock(lock));
}
static kern_return_t guest_semaphore_wait(semaphore_t semaphore) {
    WAIT_TRACE_CALL("semaphore_wait",(void *)(uintptr_t)semaphore,semaphore_wait(semaphore));
}
#undef WAIT_TRACE_CALL
static long guest_dispatch_wait(dispatch_semaphore_t semaphore,dispatch_time_t timeout) {
    unsigned tid=(trace_guest && gsv_enabled())?trace_tid():0;
    GWWaitRecord previous=gwt_begin(tid,"dispatch_semaphore_wait",(__bridge void *)semaphore);
    long result=dispatch_semaphore_wait(semaphore,timeout);
    int code=errno;gwt_end(tid,previous);errno=code;return result;
}
static int guest_ulock_wait(uint32_t operation,void *address,uint64_t value,uint32_t timeout) {
    static _Thread_local bool pumping;
    if(pumping) return __ulock_wait(operation,address,value,timeout);
    pumping=true;
    unsigned tid=(trace_guest && gsv_enabled())?trace_tid():0;
    GWWaitRecord previous=gwt_begin(tid,"__ulock_wait",address);
    int result=gw_wait(__ulock_wait,operation,address,value,timeout,pthread_main_np()!=0,shader_pending,pump_shader_wait);
    int code=errno;gwt_end(tid,previous);errno=code;
    pumping=false; return result;
}
// Process slots: the environment and threads per slot.
static char *slot_getenv(const char *name) { return gp_getenv(caller_slot(__builtin_return_address(0)),name); }
static int slot_setenv(const char *name,const char *value,int overwrite) {
    return gp_setenv(caller_slot(__builtin_return_address(0)),name,value,overwrite);
}
static int slot_unsetenv(const char *name) { return gp_unsetenv(caller_slot(__builtin_return_address(0)),name); }
static int slot_putenv(char *entry) { return gp_putenv(caller_slot(__builtin_return_address(0)),entry); }
static char ***slot_environ(void) { return gp_environ(caller_slot(__builtin_return_address(0))); }
static int slot_pthread_create(pthread_t *thread,const pthread_attr_t *attributes,void *(*start)(void *),void *argument) {
    return gp_pthread_create(caller_slot(__builtin_return_address(0)),thread,attributes,start,argument);
}
static void (*dispatch_process_block)(size_t,unsigned,dispatch_queue_t,dispatch_time_t,dispatch_block_t);
static void slot_dispatch_async(dispatch_queue_t queue, dispatch_block_t block) {
    dispatch_process_block(caller_slot(__builtin_return_address(0)),0,queue,0,block);
}
static void slot_dispatch_sync(dispatch_queue_t queue, dispatch_block_t block) {
    dispatch_process_block(caller_slot(__builtin_return_address(0)),1,queue,0,block);
}
static void slot_dispatch_after(dispatch_time_t when, dispatch_queue_t queue, dispatch_block_t block) {
    dispatch_process_block(caller_slot(__builtin_return_address(0)),2,queue,when,block);
}
static size_t guest_process_slot(void) {
    return gp_current_slot((uintptr_t)__builtin_return_address(0));
}
// iPadOS has CoreFoundation's user notifications (a dialog with buttons and a
// progress bar, shown for the process) but refuses them to an app; a guest
// reads that as its dialog being cancelled. The AppKit adapter presents them
// (Alerts.m): CFUserNotificationCreate binds to its
// AKGuestUserNotificationCreate, and so on for each function it has. (Not
// "AKUserNotification…": iOS's AuthKit exports a function of that name, which
// a lookup by name finds first.)
static void *user_notification_hook(const char *name) {
    static const char prefix[]="CFUserNotification";
    if (strncmp(name,prefix,sizeof prefix-1)) return NULL;
    char adapter[96];
    if (snprintf(adapter,sizeof adapter,"AKGuestUserNotification%s",name+sizeof prefix-1)>=(int)sizeof adapter) return NULL;
    void *function=dlsym(RTLD_DEFAULT,adapter);
    LOG("[native] %s -> %s %s\n",name,adapter,function?"(AppKit adapter)":"is not loaded; the system's is used");
    return function;
}
static void *hook(const char *name) {
#define HOOK(n,f) if (!strcmp(name,n)) return (void *)&f
    void *notification=user_notification_hook(name);
    if (notification) return notification;
    HOOK("sigaction",guest_sigaction);
    if (gsv_enabled()) {
        HOOK("tolkara_software_reserve_aligned",gsv_reserve_aligned);
        HOOK("tolkara_software_address_end",gsv_address_end);
        HOOK("tolkara_software_address",gsv_address);
    }
    if (gp_active()) {
        if (dispatch_process_block) {
            HOOK("dispatch_async",slot_dispatch_async);
            HOOK("dispatch_sync",slot_dispatch_sync);
            HOOK("dispatch_after",slot_dispatch_after);
        }
        HOOK("tolkara_current_process_slot",guest_process_slot);
        HOOK("getenv",slot_getenv); HOOK("setenv",slot_setenv); HOOK("unsetenv",slot_unsetenv);
        HOOK("putenv",slot_putenv); HOOK("_NSGetEnviron",slot_environ); HOOK("pthread_create",slot_pthread_create);
    }
    HOOK("__ulock_wait",guest_ulock_wait);
    HOOK("CFBundleGetMainBundle",guest_cf_main_bundle);
    HOOK("_NSGetExecutablePath",guest_executable_path);
    HOOK("_availability_version_check",guest_availability_check);
    HOOK("_dyld_get_image_header",guest_image_header);
    HOOK("_tlv_bootstrap",guest_tlv_bootstrap);
    HOOK("dyld_stub_binder",guest_unexpected_lazy_bind);
    HOOK("dladdr",guest_dladdr); HOOK("dlsym",guest_dlsym);
    HOOK("dlopen",guest_dlopen); HOOK("dlclose",guest_dlclose); HOOK("dlerror",guest_dlerror);
    HOOK("system",guest_system); HOOK("popen",guest_popen); HOOK("posix_spawn",guest_posix_spawn);
    HOOK("exit",guest_exit); HOOK("_exit",guest_quick_exit); HOOK("_Exit",guest_quick_exit); HOOK("abort",guest_abort);
    // Always: an open of the host executable must reach the application's own
    // (own_executable), in every launch and not only a traced one.
    HOOK("open",guest_open); HOOK("fopen",guest_fopen); HOOK("fopen$DARWIN_EXTSN",guest_fopen_extsn);
    if (trace_guest || case_insensitive_files || gsv_enabled()) {
        HOOK("openat",guest_openat); HOOK("stat",guest_stat); HOOK("lstat",guest_lstat);
        HOOK("fstatat",guest_fstatat);
        HOOK("access",guest_access); HOOK("opendir",guest_opendir);
        HOOK("realpath",guest_realpath); HOOK("realpath$DARWIN_EXTSN",guest_realpath_extsn);
        if (trace_guest) HOOK("readdir",guest_readdir);
    }
    if (trace_guest) { HOOK("mkdir",guest_mkdir); HOOK("getenv",guest_getenv);
        HOOK("socket",guest_socket); HOOK("connect",guest_connect);
        HOOK("getsockopt",guest_getsockopt); HOOK("setsockopt",guest_setsockopt);
        HOOK("shutdown",guest_shutdown); HOOK("poll",guest_poll);
        HOOK("sendto",guest_sendto); HOOK("recvfrom",guest_recvfrom);
        HOOK("gethostname",guest_gethostname); HOOK("task_info",guest_task_info);
        HOOK("proc_pidfdinfo",trace_proc_pidfdinfo);
        HOOK("host_statistics",trace_host_statistics); HOOK("getxattr",trace_getxattr); HOOK("getrlimit",trace_getrlimit);
        HOOK("wordexp",trace_wordexp); HOOK("getsockname",trace_getsockname); }
    HOOK("host_statistics",guest_host_statistics);
    HOOK("uname",guest_uname);
    HOOK("setrlimit",guest_setrlimit);
    if (!gsv_enabled() && !gp_active()) { HOOK("_ZNSt3__16chrono12steady_clock3nowEv",guest_steady_now); HOOK("clock_gettime",guest_clock_gettime); }
    if (!gsv_enabled() && !trace_guest) { HOOK("recv",ring_recv); HOOK("send",ring_send); HOOK("read",ring_read); HOOK("write",ring_write); HOOK("close",ring_close); HOOK("readv",ring_readv); HOOK("shutdown",ring_shutdown); HOOK("connect",ring_connect); HOOK("socket",ring_socket); }
    HOOK("setlocale",guest_setlocale); HOOK("newlocale",guest_newlocale);
    HOOK("mbstowcs",guest_mbstowcs); HOOK("mbstowcs_l",guest_mbstowcs_l); HOOK("wcstombs",guest_wcstombs); HOOK("wcstombs_l",guest_wcstombs_l); HOOK("wcrtomb",guest_wcrtomb);
    HOOK("proc_pidinfo",guest_proc_pidinfo); HOOK("proc_pidpath",guest_proc_pidpath); HOOK("_dyld_get_image_name",guest_image_name);
    HOOK("proc_listpidspath",guest_proc_listpidspath);
    HOOK("mmap",guest_mmap); HOOK("mprotect",guest_mprotect); HOOK("munmap",guest_munmap);
    if (gv_enabled(&vm_budget) || gsv_enabled()) HOOK("madvise",guest_madvise);
    HOOK("memcpy",guest_memcpy); HOOK("memmove",guest_memmove); HOOK("memset",guest_memset);
    if (gsv_enabled()) {
        HOOK("fstat",guest_fstat);
        HOOK("bzero",guest_bzero);
        HOOK("__memcpy_chk",guest_memcpy_chk); HOOK("__memmove_chk",guest_memmove_chk); HOOK("__memset_chk",guest_memset_chk);
        HOOK("read",gsv_read); HOOK("pread",gsv_pread); HOOK("write",gsv_write); HOOK("pwrite",gsv_pwrite);
        HOOK("fread",gsv_fread); HOOK("fwrite",gsv_fwrite);
        HOOK("strlen",gsv_strlen); HOOK("strnlen",gsv_strnlen);
        HOOK("strcmp",gsv_strcmp); HOOK("strncmp",gsv_strncmp);
        HOOK("memcmp",gsv_memcmp); HOOK("memchr",gsv_memchr); HOOK("strchr",gsv_strchr);
        if(trace_guest) {
            HOOK("pthread_mutex_lock",guest_mutex_lock);
            HOOK("pthread_cond_wait",guest_cond_wait); HOOK("pthread_cond_timedwait",guest_cond_timedwait);
            HOOK("pthread_cond_timedwait_relative_np",guest_cond_relativewait);
            HOOK("pthread_rwlock_rdlock",guest_rwlock_read); HOOK("pthread_rwlock_wrlock",guest_rwlock_write);
            HOOK("semaphore_wait",guest_semaphore_wait); HOOK("dispatch_semaphore_wait",guest_dispatch_wait);
        }
    }
    HOOK("sysctlbyname",guest_sysctlbyname);
    HOOK("sysctl",guest_sysctl); HOOK("sysconf",guest_sysconf);
    HOOK("pthread_jit_write_protect_np",guest_jit_protect); HOOK("__clear_cache",guest_clear_cache);
#undef HOOK
    return NULL;
}
// What this loader refuses or does not find is reported once by the guest's
// dlerror, as dyld would; like dyld, each dlopen and dlsym starts without one.
static _Thread_local char guest_dl_error[512];
static void *guest_dlsym(void *handle, const char *name) {
    guest_dl_error[0]=0;
    void *value = name ? hook(name) : NULL;
    size_t slot, index; bool first;
    bool placed=guest_handle(handle,&slot,&index,&first);
    if (!value && placed) {
        value = placed_symbol(slot,index,name,first);
        (void)dlerror();   // a library it links lacking the name is not the guest's error
        if (!value) snprintf(guest_dl_error,sizeof guest_dl_error,"dlsym(%p, %s): symbol not found",handle,name?name:"(null)");
    }
    else if (!value && handle==RTLD_DEFAULT) {
        // Every loaded image in load order, as dyld searches: the placed ones
        // (the executable, then what it carries) come first.
        char symbol[1024]; uint64_t address=0;
        if (name && snprintf(symbol,sizeof symbol,"_%s",name)<(int)sizeof symbol &&
            gl_lookup(slot_set(caller_slot(__builtin_return_address(0))),&guest.image,guest.path,
                      BIND_SPECIAL_DYLIB_FLAT_LOOKUP,symbol,&address,NULL))
            value=(void *)(uintptr_t)address;
        else value=dlsym(handle,name);
    }
    else if (!value) value = dlsym(handle,name);
    // Tracing reaches through the application's own libraries: what a placed
    // image exports is wrapped so each call logs its arguments and result.
    if (trace_guest && placed && value && inside(value,4)) value=gw_wrap(name,value);
    LOG("[native] dlsym(%s) -> %p\n",name?name:"(null)",value); return value;
}
// Placed images stay for the life of the guest.
static int guest_dlclose(void *handle) {
    size_t slot, index; bool first;
    return guest_handle(handle,&slot,&index,&first) ? 0 : dlclose(handle);
}
static char *guest_dlerror(void) {
    static _Thread_local char reported[sizeof guest_dl_error];
    if (!guest_dl_error[0]) return dlerror();
    memcpy(reported,guest_dl_error,sizeof reported); guest_dl_error[0]=0;
    return reported;
}
// Logs leave the device: show app-container paths relative to the home
// directory, whose absolute form carries a per-install UUID.
static void home_relative(const char *text, char *out, size_t size) {
    NSString *home=NSHomeDirectory(), *value=text?[NSString stringWithUTF8String:text]:nil;
    if (value && home.length>1) {
        value=[value stringByReplacingOccurrencesOfString:[@"/private" stringByAppendingString:home] withString:@"~"];
        value=[value stringByReplacingOccurrencesOfString:home withString:@"~"];
    }
    snprintf(out,size,"%s",value?value.UTF8String:"(unavailable)");
}
static void loggable_path(const char *path, char *out, size_t size) {
    home_relative(path,out,size);
    const char *name=strrchr(path,'/');
    if (out[0]=='/') snprintf(out,size,".../%s",name?name+1:path);
}
// How the guest starts helper processes or gives up: logged, then the real
// call. iPadOS runs no helper processes, so these fail as on a Mac without
// the tool. system and popen are not declared for iOS; the macOS guest
// imports them, so they are found at run time.
static int guest_system(const char *command) {
    char shown[1024]; home_relative(command,shown,sizeof shown);
    LOG("[native] system(%s)\n",command?shown:"NULL");
    static int (*real_system)(const char *);
    if (!real_system) real_system=dlsym(RTLD_DEFAULT,"system");
    return real_system?real_system(command):-1;
}
static FILE *guest_popen(const char *command, const char *mode) {
    char shown[1024]; home_relative(command,shown,sizeof shown);
    LOG("[native] popen(%s)\n",command?shown:"NULL");
    static FILE *(*real_popen)(const char *, const char *);
    if (!real_popen) real_popen=dlsym(RTLD_DEFAULT,"popen");
    return real_popen?real_popen(command,mode):NULL;
}
// The runtime spawning its own executable, with process slots: a free slot
// runs it in this process instead (docs/MULTIPROCESS.md).
static bool names_executable(const char *path) {
    char resolved[PATH_MAX], own[PATH_MAX];
    return path && realpath(path,resolved) && realpath(guest.path,own) && !strcmp(resolved,own);
}
static int guest_posix_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                             const posix_spawnattr_t *attributes, char *const argv[], char *const envp[]) {
    char shown[1024]; if (path) loggable_path(path,shown,sizeof shown);
    if (gp_active() && names_executable(path)) {
        // One that needs an app of its own goes to the second app (GuestRemote.h).
        int result=gr_wants_remote(argv)?gr_hand_over(argv,envp):gp_spawn(argv,envp);
        if (!result && pid) *pid=getpid();
        LOG("[native] posix_spawn(%s) -> process slot, result %d\n",shown,result);
        return result;
    }
    int result=posix_spawn(pid,path,actions,attributes,argv,envp);
    LOG("[native] posix_spawn(%s) -> %d\n",path?shown:"NULL",result);
    return result;
}
// Where a placed image called from, as its file's own (unslid) address, for
// symbolizing on the Mac; host code is named by dladdr.
static void describe_caller(const void *address, char *out, size_t size) {
    uintptr_t at=(uintptr_t)address;
    size_t slot=0;
    const GuestLibrary *library=library_in_slots(at,&slot);
    const char *path=library?library->path:inside(address,1)?guest.path:NULL;
    if (library || !inside(address,1) || process_slots<2) {
        if (path) {
            const char *leaf=strrchr(path,'/');
            int length=snprintf(out,size,"%s preferred=%#lx",leaf?leaf+1:path,(unsigned long)(at-(library?library->slide:guest.slide)));
            if (slot && length>0 && (size_t)length<size) snprintf(out+length,size-length," (slot %zu)",slot);
            return;
        }
    }
    else {
        // The arena outside the placed images: a slot's share of the code pool.
        int owner=gp_slot_of_address(at);
        if (owner>=0) snprintf(out,size,"code pool (slot %d) %p",owner,address);
        else snprintf(out,size,"code pool %p",address);
        return;
    }
    Dl_info info={0};
    if (dladdr(address,&info) && info.dli_fname) snprintf(out,size,"%s+%#lx",info.dli_sname?:info.dli_fname,(unsigned long)(at-(uintptr_t)(info.dli_sname?info.dli_saddr:info.dli_fbase)));
    else snprintf(out,size,"%p",address);
}
void ng_set_exit_observer(NGExitObserver observer, void *context) {
    guest_exit_observer=observer; guest_exit_context=context;
}
static void notify_guest_exit(int code) {
    BOOL alreadyNotified=guest_exit_observer ? atomic_exchange(&guest_exit_notifying,true) : atomic_load(&guest_exit_notifying);
    LOG("[native] exit observer registered=%d already_notified=%d\n",guest_exit_observer!=NULL,alreadyNotified);
    if (guest_exit_observer && !alreadyNotified) guest_exit_observer(code,guest_exit_context);
}
static void guest_quick_exit(int code) {
    size_t slot=gp_active()?gp_current_slot((uintptr_t)__builtin_return_address(0)):0;
    if (slot) gp_slot_exit(slot,code);
    LOG("[native] _exit(%d) called\n",code);
    notify_guest_exit(code); _exit(code);
}
static void guest_exit(int code) {
    size_t slot=gp_active()?gp_current_slot((uintptr_t)__builtin_return_address(0)):0;
    if (slot) gp_slot_exit(slot,code);
    char caller[512]; describe_caller(__builtin_return_address(0),caller,sizeof caller);
    LOG("[native] exit(%d) called from %s\n",code,caller);
    ng_end_process(code);
}
// The observer may upload saves (its own limit is shorter than the 30 s
// here); the flush before it and the guest's exit handlers after it get 3 s
// each, far more than a healthy exit takes.
void ng_end_process(int code) {
    pe_deadline(code,3);
    // exit() would flush these anyway; flushing first lets the observer see
    // saves still buffered in stdio. atexit handlers still run afterwards.
    if (guest_exit_observer) fflush(NULL);
    pe_deadline(code,30);
    notify_guest_exit(code);
    pe_deadline(code,3);
    exit(code);
}
// This launch of the app has no room below 64 GiB for the arena and its code
// pool (where the system put its own mappings differs per launch). Nothing was
// prepared; a new launch of the app is the remedy.
static atomic_bool no_low_room;
bool ng_no_low_room(void) { return atomic_load(&no_low_room); }
static atomic_bool main_returned; static atomic_int main_result;
bool ng_main_returned(int *code) {
    if (!atomic_load(&main_returned)) return false;
    if (code) *code=atomic_load(&main_result);
    return true;
}
static void guest_abort(void) {
    size_t slot=gp_active()?gp_current_slot((uintptr_t)__builtin_return_address(0)):0;
    if (slot) gp_slot_exit(slot,134);
    char caller[512]; describe_caller(__builtin_return_address(0),caller,sizeof caller);
    LOG("[native] abort() called from %s\n",caller); abort();
}
// Each distinct line once: games probe the same missing files in loops. A
// full table stops the logging, never the guest.
static void log_once(const char *format, ...) {
    char line[1536]; va_list arguments;
    va_start(arguments,format); vsnprintf(line,sizeof line,format,arguments); va_end(arguments);
    uint64_t hash=14695981039346656037ULL;   // FNV-1a
    for (const char *c=line;*c;c++) hash=(hash^(unsigned char)*c)*1099511628211ULL;
    enum { SLOTS=1<<14, LIMIT=SLOTS*3/4 };
    static uint64_t seen[SLOTS]; static size_t used; static os_unfair_lock lock=OS_UNFAIR_LOCK_INIT;
    bool fresh=false; size_t count=0;
    if (!hash) hash=1;
    os_unfair_lock_lock(&lock);
    if (used<LIMIT) {
        size_t slot=hash&(SLOTS-1);
        while (seen[slot] && seen[slot]!=hash) slot=(slot+1)&(SLOTS-1);
        if (!seen[slot]) { seen[slot]=hash; fresh=true; count=++used; }
    }
    os_unfair_lock_unlock(&lock);
    if (fresh) LOG("%s",line);
    if (fresh && count==LIMIT) LOG("[native] %zu distinct trace lines logged; later ones are not\n",count);
}
// Trace lines carry a small per-thread number; the first tracer is the main
// thread, which starts the guest.
static unsigned trace_tid(void) {
    static _Thread_local unsigned mine;
    static atomic_uint handed_out;
    if (!mine) mine=atomic_fetch_add(&handed_out,1)+1;
    return mine;
}
// Logging must not change the errno the guest reads.
static void trace_failure(const char *call, const char *path) {
    if (!trace_guest) return;
    int code=errno;
    char shown[1024]; if (path) loggable_path(path,shown,sizeof shown);
    log_once("[native] %s(%s) failed errno=%d\n",call,path?shown:"NULL",code);
    errno=code;
}
// What the guest finds, not only what it misses: a depot built from a
// directory listing differs when a file is absent, added or truncated.
static void trace_success(const char *call, const char *path, long long size) {
    if (!trace_guest) return;
    char shown[1024]; if (path) loggable_path(path,shown,sizeof shown);
    log_once("[native] [t%u] %s(%s) ok size=%lld\n",trace_tid(),call,path?shown:"NULL",size);
}
static struct dirent *guest_readdir(DIR *directory) {
    struct dirent *entry=readdir(directory);
    if (trace_guest && entry) {
        char base[PATH_MAX];
        int fd=dirfd(directory);
        if (fd>=0 && fcntl(fd,F_GETPATH,base)==0) {
            char shown[1024]; loggable_path(base,shown,sizeof shown);
            log_once("[native] [t%u] readdir(%s) -> %s type=%d\n",trace_tid(),shown,entry->d_name,(int)entry->d_type);
        }
    }
    return entry;
}
// --case-insensitive-files: the lookup's variant to retry, if any. Never for
// creating files; Foundation's own file APIs are not covered.
static bool case_variant(const char *path, char *found, size_t size) {
    int code=errno;
    bool retry=case_insensitive_files && path && (code==ENOENT || code==ENOTDIR) && gp_case_insensitive(NULL,path,found,size);
    errno=code;
    return retry;
}
// Relative to a directory descriptor: resolved through its path.
static bool case_variant_at(int directory, const char *path, char *found, size_t size) {
    if (!path || path[0]=='/' || directory==AT_FDCWD) return case_variant(path,found,size);
    int code=errno;
    char base[PATH_MAX], joined[PATH_MAX];
    bool retry=case_insensitive_files && (code==ENOENT || code==ENOTDIR) && fcntl(directory,F_GETPATH,base)!=-1 &&
        snprintf(joined,sizeof joined,"%s/%s",base,path)<(int)sizeof joined && gp_case_insensitive(NULL,joined,found,size);
    errno=code;
    return retry;
}
// Once per directory spelled differently, with the profile entry that avoids the lookup.
static void case_found(const char *path, const char *found) {
    int code=errno;
    // Up to the last component that differs; a path made absolute is shown whole.
    size_t length=strlen(path), last=0;
    if (strlen(found)==length) {
        for (size_t i=0;i<length;i++) if (path[i]!=found[i]) last=i;
        while (last<length && path[last]!='/') last++;
    }
    char asked[PATH_MAX], actual[PATH_MAX], shown_asked[1024], shown_actual[1024];
    snprintf(asked,sizeof asked,"%.*s",(int)(last?last:length),path);
    snprintf(actual,sizeof actual,"%.*s",(int)(last?last:strlen(found)),found);
    loggable_path(asked,shown_asked,sizeof shown_asked); loggable_path(actual,shown_actual,sizeof shown_actual);
    log_once("[native] %s found as %s ignoring case (--case-insensitive-files); a caseAliases entry in the app's profile avoids the lookup\n",
        shown_asked,shown_actual);
    errno=code;
}
// A program that opens "its own executable" by a path it worked out for this
// process (there are more ways to work it out than can be answered one by
// one) reads the application's executable, never the host's. Read-only opens
// only; nothing may write to either file.
static const char *own_executable(const char *path, int flags, void *caller) {
    static char host[PATH_MAX]; static dispatch_once_t once;
    dispatch_once(&once, ^{
        extern int _NSGetExecutablePath(char *, uint32_t *);
        char raw[PATH_MAX]; uint32_t size=sizeof raw;
        if (_NSGetExecutablePath(raw,&size) || !realpath(raw,host)) host[0]=0;
    });
    if (!host[0] || !path || (flags&O_ACCMODE)!=O_RDONLY) return path;
    const char *name=strrchr(host,'/'), *asked=strrchr(path,'/');
    if (!name || strcmp(asked?asked+1:path, name+1)) return path;   // cheap test first
    char real[PATH_MAX];
    if (!realpath(path,real) || strcmp(real,host)) return path;
    if (trace_guest) { char where[512]; describe_caller(caller,where,sizeof where);
        log_once("[native] [t%u] open of the host executable from %s: the application's executable instead\n",trace_tid(),where); }
    else { static _Atomic bool said; if (!atomic_exchange(&said,true)) LOG("[native] open of the host executable: the application's executable instead\n"); }
    return guest.path;
}
static int guest_open(const char *path, int flags, ...) {
    char local_path[PATH_MAX]; path=gsv_string(path,local_path,sizeof local_path);
    if(!path) return -1;
    path=own_executable(path,flags,__builtin_return_address(0));
    int mode=0;
    if (flags&O_CREAT) { va_list arguments; va_start(arguments,flags); mode=va_arg(arguments,int); va_end(arguments); }
    int fd=open(path,flags,mode);
    char found[PATH_MAX];
    if (fd<0 && !(flags&O_CREAT) && case_variant(path,found,sizeof found) && (fd=open(found,flags,mode))>=0) case_found(path,found);
    if (fd<0) trace_failure("open",path);
    else if (trace_guest && !(flags&O_CREAT)) { struct stat s; trace_success("open",path,!fstat(fd,&s)?(long long)s.st_size:-1); }
    return fd;
}
static int guest_openat(int directory, const char *path, int flags, ...) {
    char local_path[PATH_MAX]; path=gsv_string(path,local_path,sizeof local_path);
    if(!path) return -1;
    int mode=0;
    if (flags&O_CREAT) { va_list arguments; va_start(arguments,flags); mode=va_arg(arguments,int); va_end(arguments); }
    int fd=openat(directory,path,flags,mode);
    char found[PATH_MAX];
    if (fd<0 && !(flags&O_CREAT) && case_variant_at(directory,path,found,sizeof found) &&
        (fd=openat(directory,found,flags,mode))>=0) case_found(path,found);
    if (fd<0) trace_failure("openat",path);
    else if (trace_guest && !(flags&O_CREAT)) { struct stat s; trace_success("openat",path,!fstat(fd,&s)?(long long)s.st_size:-1); }
    return fd;
}
static int guest_stat(const char *path, struct stat *buffer) {
    char local_path[PATH_MAX]; path=gsv_string(path,local_path,sizeof local_path);
    if(!path) return -1;
    struct stat local_stat, *output=buffer;
    if(gsv_address(buffer)) buffer=&local_stat;
    int result=stat(path,buffer);
    char found[PATH_MAX];
    if (result && case_variant(path,found,sizeof found) && !(result=stat(found,buffer))) case_found(path,found);
    if (result) trace_failure("stat",path);
    else trace_success("stat",path,(long long)buffer->st_size);
    if(!result && output!=buffer && gsv_copy(output,buffer,sizeof *buffer)!=GM_OK) { errno=EFAULT; return -1; }
    return result;
}
static int guest_fstatat(int directory, const char *path, struct stat *buffer, int flags) {
    int result=fstatat(directory,path,buffer,flags);
    char found[PATH_MAX];
    if (result && case_variant_at(directory,path,found,sizeof found) && !(result=fstatat(directory,found,buffer,flags)))
        case_found(path,found);
    if (result) trace_failure("fstatat",path);
    return result;
}
static int guest_lstat(const char *path, struct stat *buffer) {
    char local_path[PATH_MAX]; path=gsv_string(path,local_path,sizeof local_path);
    if(!path) return -1;
    struct stat local_stat, *output=buffer;
    if(gsv_address(buffer)) buffer=&local_stat;
    int result=lstat(path,buffer);
    char found[PATH_MAX];
    if (result && case_variant(path,found,sizeof found) && !(result=lstat(found,buffer))) case_found(path,found);
    if (result) trace_failure("lstat",path);
    else trace_success("lstat",path,(long long)buffer->st_size);
    if(!result && output!=buffer && gsv_copy(output,buffer,sizeof *buffer)!=GM_OK) { errno=EFAULT; return -1; }
    return result;
}
static int guest_fstat(int fd, struct stat *buffer) {
    if(!gsv_address(buffer)) return fstat(fd,buffer);
    struct stat local_stat;
    int result=fstat(fd,&local_stat);
    if(!result && gsv_copy(buffer,&local_stat,sizeof local_stat)!=GM_OK) { errno=EFAULT; return -1; }
    return result;
}
static int guest_access(const char *path, int mode) {
    char local_path[PATH_MAX]; path=gsv_string(path,local_path,sizeof local_path);
    if(!path) return -1;
    int result=access(path,mode);
    char found[PATH_MAX];
    if (result && case_variant(path,found,sizeof found) && !(result=access(found,mode))) case_found(path,found);
    if (result) trace_failure("access",path);
    else trace_success("access",path,-1);
    return result;
}
// A guest imports fopen and realpath plainly or as $DARWIN_EXTSN (the name
// iOS's headers give the plain call); each hook calls the variant imported.
extern FILE *plain_fopen(const char *, const char *) __asm("_fopen");
extern char *plain_realpath(const char *, char *) __asm("_realpath");
static FILE *traced_fopen(FILE *(*real)(const char *, const char *), const char *path, const char *mode) {
    char local_path[PATH_MAX],local_mode[32];
    path=gsv_string(path,local_path,sizeof local_path); mode=gsv_string(mode,local_mode,sizeof local_mode);
    if(!path || !mode) return NULL;
    FILE *file=real(path,mode);
    char found[PATH_MAX];
    bool creates=mode && (strchr(mode,'w') || strchr(mode,'a'));
    if (!file && !creates && case_variant(path,found,sizeof found) && (file=real(found,mode))) case_found(path,found);
    if (!file) trace_failure("fopen",path);
    else trace_success("fopen",path,-1);
    return file;
}
static int fopen_flags(const char *mode) { return mode && (strchr(mode,'w') || strchr(mode,'a') || strchr(mode,'+')) ? O_RDWR : O_RDONLY; }
static FILE *guest_fopen(const char *path, const char *mode) { return traced_fopen(plain_fopen,own_executable(path,fopen_flags(mode),__builtin_return_address(0)),mode); }
static FILE *guest_fopen_extsn(const char *path, const char *mode) { return traced_fopen(fopen,own_executable(path,fopen_flags(mode),__builtin_return_address(0)),mode); }
static DIR *guest_opendir(const char *path) {
    char local_path[PATH_MAX]; path=gsv_string(path,local_path,sizeof local_path);
    if(!path) return NULL;
    DIR *directory=opendir(path);
    char found[PATH_MAX];
    if (!directory && case_variant(path,found,sizeof found) && (directory=opendir(found))) case_found(path,found);
    if (!directory) trace_failure("opendir",path);
    else trace_success("opendir",path,-1);
    return directory;
}
static char *traced_realpath(char *(*real)(const char *, char *), const char *path, char *resolved) {
    char local_path[PATH_MAX],local_result[PATH_MAX];
    path=gsv_string(path,local_path,sizeof local_path);
    if(!path) return NULL;
    char *output=resolved;
    if(gsv_address(resolved)) resolved=local_result;
    char *result=real(path,resolved);
    char found[PATH_MAX];
    if (!result && case_variant(path,found,sizeof found) && (result=real(found,resolved))) case_found(path,found);
    if (!result) trace_failure("realpath",path);
    if(result && output!=resolved) {
        if(gsv_copy(output,result,strlen(result)+1)!=GM_OK) { errno=EFAULT; return NULL; }
        return output;
    }
    return result;
}
static char *guest_realpath(const char *path, char *resolved) { return traced_realpath(plain_realpath,path,resolved); }
static char *guest_realpath_extsn(const char *path, char *resolved) { return traced_realpath(realpath,path,resolved); }
// Trace lines carry a small per-thread number; the first tracer is the main
// thread, which starts the guest.
static unsigned trace_tid(void);
// Sockets, under --trace-guest: who the guest tries to talk to (a Galaxy
// client's local socket, an HTTPS endpoint) says what a failed sign-in needed.
static int guest_socket(int domain, int type, int protocol) {
    int fd=socket(domain,type,protocol);
    int code=errno;
    if (trace_guest) {
        const char *family=domain==AF_UNIX?"AF_UNIX":domain==AF_INET?"AF_INET":domain==AF_INET6?"AF_INET6":"?";
        log_once("[native] [t%u] socket(%s,%d) -> %d errno=%d\n",trace_tid(),family,type,fd,fd<0?code:0);
    }
    return fd;
}
static int guest_connect(int fd, const struct sockaddr *address, socklen_t size) {
    int result=connect(fd,address,size);
    int code=errno;
    if (trace_guest && address) {
        char shown[1024]="?";
        if (address->sa_family==AF_UNIX && size>=sizeof(sa_family_t)) {
            const struct sockaddr_un *un=(const struct sockaddr_un *)address;
            loggable_path(un->sun_path,shown,sizeof shown);
        } else if (address->sa_family==AF_INET && size>=sizeof(struct sockaddr_in)) {
            const struct sockaddr_in *in=(const struct sockaddr_in *)address;
            unsigned char *o=(unsigned char *)&in->sin_addr;
            snprintf(shown,sizeof shown,"%u.%u.%u.%u:%u",o[0],o[1],o[2],o[3],ntohs(in->sin_port));
        } else snprintf(shown,sizeof shown,"(family %d)",address->sa_family);
        log_once("[native] [t%u] connect(%s) -> %d errno=%d\n",trace_tid(),shown,result,result?code:0);
    }
    return result;
}
// What a non-blocking connect is followed by: polling and the error it ends in.
static int guest_getsockopt(int fd, int level, int option, void *value, socklen_t *size) {
    int result=getsockopt(fd,level,option,value,size);
    int code=errno;
    if (trace_guest)
        log_once("[native] [t%u] getsockopt(%d,%d,%d) -> %d errno=%d value=%d\n",trace_tid(),fd,level,option,result,result?code:0,
            value&&size&&*size>=sizeof(int)?*(int *)value:-1);
    return result;
}
static int guest_setsockopt(int fd, int level, int option, const void *value, socklen_t size) {
    int result=setsockopt(fd,level,option,value,size);
    int code=errno;
    if (trace_guest)
        log_once("[native] [t%u] setsockopt(%d,%d,%d) -> %d errno=%d\n",trace_tid(),fd,level,option,result,result?code:0);
    return result;
}
static int guest_shutdown(int fd, int how) {
    int result=shutdown(fd,how);
    int code=errno;
    if (trace_guest) log_once("[native] [t%u] shutdown(%d,%d) -> %d errno=%d\n",trace_tid(),fd,how,result,result?code:0);
    return result;
}
// macOS answers machdep.cpu.brand_string; the iPadOS sandbox denies it with
// EPERM. A guest that collects hardware info then holds a null where it never
// has one on a Mac. The chip is known from the model, which is not denied.
static const char *guest_chip_name(void) {
    static char chip[64];
    if (chip[0]) return chip;
    // TOLKARA_CHIP_NAME (one launch): another chip's name, to see what an application makes of it.
    const char *asked=getenv("TOLKARA_CHIP_NAME");
    if (asked && *asked) { snprintf(chip,sizeof chip,"%s",asked); return chip; }
    char model[64]={0}; size_t size=sizeof model;
    // An iPad names its model in hw.machine ("iPad17,2"); hw.model there is the
    // board ("J717AP"). A Mac and the simulator's host name it in hw.model.
    if (sysctlbyname("hw.machine",model,&size,NULL,0) || strncmp(model,"iP",2)) {
        size=sizeof model; memset(model,0,sizeof model);
        (void)sysctlbyname("hw.model",model,&size,NULL,0);
    }
    static const struct { const char *prefix; const char *name; } chips[]={
        {"iPad17,", "Apple M5"},
        {"iPad16,3", "Apple M4"}, {"iPad16,4", "Apple M4"},
        {"iPad16,5", "Apple M4"}, {"iPad16,6", "Apple M4"},
        {"iPad16,", "Apple A17 Pro"},
        {"iPhone19,", "Apple A20 Pro"}, {"iPhone18,", "Apple A19 Pro"}, {"iPhone17,", "Apple A18 Pro"},
    };
    const char *name=NULL;
    for (size_t i=0;i<sizeof chips/sizeof *chips;i++)
        if (!strncmp(model,chips[i].prefix,strlen(chips[i].prefix))) { name=chips[i].name; break; }
    snprintf(chip,sizeof chip,"%s",name?name:"Apple Silicon");
    return chip;
}
// What the guest learns about the machine: an answer the simulator's host
// passes through (a Mac model name) and the iPad does not have is invisible
// to every other hook.
static int guest_sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen) {
    int result=sysctlbyname(name,oldp,oldlenp,newp,newlen);
    int code=errno;
    if (!result && name && !strcmp(name,"hw.memsize") && oldp && oldlenp && *oldlenp==sizeof(uint64_t) && !newp) {
        uint64_t physical; memcpy(&physical,oldp,sizeof physical); physical=guest_memory_size(physical); memcpy(oldp,&physical,sizeof physical);
    }
    if(!result && gsv_enabled() && oldlenp && !newp && !newlen &&
       ng_limit_cpu_answer(name,oldp,*oldlenp,software_cpu_limit))
        log_once("[software-vm] guest CPU topology query %s capped at %u\n",name,software_cpu_limit);
    if (result && name && !strcmp(name,"machdep.cpu.brand_string") && oldp && oldlenp && !newp) {
        const char *chip=guest_chip_name();
        size_t need=strlen(chip)+1;
        if (*oldlenp>=need) {
            memcpy(oldp,chip,need); *oldlenp=need-1;
            result=0;
            if (trace_guest) log_once("[native] [t%u] sysctlbyname(%s) denied; answering \"%s\" from the model\n",trace_tid(),name,chip);
        } else {
            size_t room=*oldlenp; *oldlenp=need-1;
            if (room) { memcpy(oldp,chip,room-1); ((char *)oldp)[room-1]=0; }
            result=0;
            if (trace_guest) log_once("[native] [t%u] sysctlbyname(%s) denied; answering a truncated \"%s\"\n",trace_tid(),name,chip);
        }
        if (!result) return 0;
        errno=code;
    }
    // vm.swapusage is denied to an iPad app. An iPad has no swap file an
    // application could count on: the truthful answer is none, where a refusal
    // leaves an application's memory figures unset.
    if (result && name && !strcmp(name,"vm.swapusage") && oldp && oldlenp && !newp && *oldlenp>=sizeof(struct xsw_usage)) {
        struct xsw_usage none={0}; none.xsu_pagesize=(u_int32_t)getpagesize();
        memcpy(oldp,&none,sizeof none); *oldlenp=sizeof none;
        if (trace_guest) log_once("[native] [t%u] sysctlbyname(%s) denied; answering no swap\n",trace_tid(),name);
        return 0;
    }
    if (trace_guest && name) {
        char shown[280]="";
        if (!result && oldp && oldlenp) {
            size_t n=*oldlenp;
            const unsigned char *bytes=oldp;
            bool text=n && memchr(bytes,0,n)==bytes+n-1;
            for (size_t i=0;!result&&text&&i<n-1;i++) if (bytes[i]<32||bytes[i]>126) text=false;
            if (text) snprintf(shown,sizeof shown,"\"%s\"",bytes);
            else { for (size_t i=0;i<n&&i<32;i++) snprintf(shown+i*3,sizeof shown-i*3,"%02x ",bytes[i]); if (n>32) snprintf(shown+96,sizeof shown-96,"...(%zu)",n); }
        }
        log_once("[native] [t%u] sysctlbyname(%s) -> %d errno=%d %s\n",trace_tid(),name,result,result?code:0,shown);
    }
    return result;
}
static int guest_sysctl(int *name,u_int count,void *oldp,size_t *oldlenp,void *newp,size_t newlen) {
    int result=sysctl(name,count,oldp,oldlenp,newp,newlen), saved=errno;
    if (!result && name && count==2 && name[0]==CTL_HW && name[1]==HW_MEMSIZE && oldp && oldlenp && *oldlenp==sizeof(uint64_t) && !newp) {
        uint64_t physical; memcpy(&physical,oldp,sizeof physical); physical=guest_memory_size(physical); memcpy(oldp,&physical,sizeof physical);
    }
    const char *cpu=result ? NULL : ng_cpu_mib_name(name,count);
    if(!result && gsv_enabled() && oldlenp && !newp && !newlen &&
       ng_limit_cpu_answer(cpu,oldp,*oldlenp,software_cpu_limit))
        log_once("[software-vm] guest numeric CPU topology query %s capped at %u\n",cpu,software_cpu_limit);
    if(trace_guest && cpu) {
        int value=0;
        if(!result && oldp && oldlenp && *oldlenp==sizeof value) memcpy(&value,oldp,sizeof value);
        log_once("[native] [t%u] sysctl(%s) -> %d errno=%d value=%d\n",trace_tid(),cpu,result,result?saved:0,value);
    }
    else if(trace_guest) {
        // Any other numbered query, by its numbers: which ones an application makes and whether they are answered.
        char mib[96]=""; size_t used=0;
        for(u_int i=0;i<count && used<sizeof mib-12;i++) used+=(size_t)snprintf(mib+used,sizeof mib-used,"%s%d",i?".":"",name[i]);
        log_once("[native] [t%u] sysctl(mib %s) -> %d errno=%d size=%zu\n",trace_tid(),mib,result,result?saved:0,oldlenp?*oldlenp:0);
    }
    errno=saved;return result;
}
static long guest_sysconf(int name) {
    long value=sysconf(name);int saved=errno;
    if(gsv_enabled()) value=ng_limit_cpu_sysconf(name,value,software_cpu_limit);
    if(trace_guest && (name==_SC_NPROCESSORS_CONF || name==_SC_NPROCESSORS_ONLN))
        log_once("[native] [t%u] sysconf(%d) -> %ld\n",trace_tid(),name,value);
    errno=saved;return value;
}
static int guest_uname(struct utsname *u) {
    int result=uname(u);
    // A Mac with Apple silicon names its processor here; iOS gives the device
    // model ("iPad17,2"), which no macOS program expects.
    if (!result) strlcpy(u->machine,"arm64",sizeof u->machine);
    if (trace_guest && !result) log_once("[native] [t%u] uname() -> %s %s %s\n",trace_tid(),u->sysname,u->release,u->machine);
    return result;
}
static int guest_gethostname(char *name, size_t size) {
    int result=gethostname(name,size);
    if (trace_guest && !result) log_once("[native] [t%u] gethostname() -> %s\n",trace_tid(),name);
    return result;
}
static int guest_poll(struct pollfd *fds, nfds_t count, int timeout) {
    int result=poll(fds,count,timeout);
    int code=errno;
    if (trace_guest)
        log_once("[native] [t%u] poll(%d,%dms) -> %d errno=%d revents=%#x\n",trace_tid(),(int)count,timeout,result,result<0?code:0,
            result>0?fds[0].revents:0);
    return result;
}
static ssize_t guest_sendto(int fd, const void *bytes, size_t length, int flags, const struct sockaddr *to, socklen_t tosize) {
    ssize_t result=sendto(fd,bytes,length,flags,to,tosize);
    int code=errno;
    if (trace_guest) log_once("[native] [t%u] sendto(%d,%zu) -> %zd errno=%d\n",trace_tid(),fd,length,result,result<0?code:0);
    return result;
}
static ssize_t guest_recvfrom(int fd, void *bytes, size_t length, int flags, struct sockaddr *from, socklen_t *fromsize) {
    ssize_t result=recvfrom(fd,bytes,length,flags,from,fromsize);
    int code=errno;
    if (trace_guest) log_once("[native] [t%u] recvfrom(%d,%zu) -> %zd errno=%d\n",trace_tid(),fd,length,result,result<0?code:0);
    return result;
}
// A crash on the guest's own pages reports no registers; when tracing, log
// them before the system takes its report.
static void guest_crash_registers(int signal_number, siginfo_t *info, void *uap) {
    ucontext_t *context=uap;
    arm_thread_state64_t state=context->uc_mcontext->__ss;
    LOG("[native] guest fault signal=%d pc=%016llx address=%p\n",signal_number,
        (unsigned long long)arm_thread_state64_get_pc(state),info?info->si_addr:NULL);
    for (unsigned i=0;i+3<29;i+=4)
        LOG("[native] x%-2u=%016llx x%-2u=%016llx x%-2u=%016llx x%-2u=%016llx\n",
            i,(unsigned long long)state.__x[i],i+1,(unsigned long long)state.__x[i+1],
            i+2,(unsigned long long)state.__x[i+2],i+3,(unsigned long long)state.__x[i+3]);
    LOG("[native] x28=%016llx fp=%016llx lr=%016llx sp=%016llx\n",(unsigned long long)state.__x[28],
        (unsigned long long)arm_thread_state64_get_fp(state),(unsigned long long)arm_thread_state64_get_lr(state),
        (unsigned long long)arm_thread_state64_get_sp(state));
    signal(signal_number,SIG_DFL);
    raise(signal_number);
}
static int guest_mkdir(const char *path, mode_t mode) {
    int result=mkdir(path,mode);
    if (result) { trace_failure("mkdir",path); return result; }
    int code=errno;
    char shown[1024]; loggable_path(path,shown,sizeof shown);
    log_once("[native] mkdir(%s)\n",shown);
    errno=code;
    return result;
}
// A value is shown only inside the app's home, as ~/...; any other (a user
// name, another home folder, an identifier) only by its length.
static char *guest_getenv(const char *name) {
    int code=errno;
    char *value=getenv(name);
    char shown[1024];
    if (!value) snprintf(shown,sizeof shown,"(unset)");
    else {
        home_relative(value,shown,sizeof shown);
        if (shown[0]!='~') snprintf(shown,sizeof shown,"set, %zu bytes",strlen(value));
    }
    log_once("[native] getenv(%s) -> %s\n",name?name:"NULL",shown);
    errno=code;
    return value;
}
// dlopen the signed container (dyld validates its CodeDirectory and maps its
// pages), check its layout and bind it to this guest before anything is
// mapped, then reserve the guest arena anonymously. Pages after the rewritten
// range equal the original ones and are remapped from the container at once.
// The rewritten range is remapped only AFTER the unpacking initializer has
// re-derived its bytes on the anonymous pages (the shadow phase): an anonymous
// overwrite of validated pages is rejected by the kernel, while the reverse
// direction, validated pages over anonymous, is allowed.
static bool signed_image_prepare(uint64_t end, char *error, size_t error_size) {
    char shown[1024];
    loggable_path(signed_container_path, shown, sizeof shown);
    LOG("[signed-image] container %s\n", shown);
    void *handle = dlopen(signed_container_path, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        home_relative(dlerror(), shown, sizeof shown);
        snprintf(error, error_size, "container dlopen failed: %s", shown); return false;
    }
    size_t span = (size_t)(end - guest.base);
    void *arena = MAP_FAILED;
    SIImage image = {0};
    uint64_t shadow_size = 0;
    Dl_info info = {0};
    uintptr_t v1 = (uintptr_t)dlsym(handle, "tolkara_container_v1"), final = (uintptr_t)dlsym(handle, "tolkara_container_final");
    // No mapping changes and no guest code until the container matches.
    if (v1 && !dladdr((void *)v1, &info)) { snprintf(error, error_size, "container marker lies outside any loaded image"); goto fail; }
    if (!si_locate_image(info.dli_fbase, v1, final, &image, error, error_size) ||
        !si_match_guest(&image, &guest.image, error, error_size) ||
        !si_shadow_size(&image, &guest.image, &shadow_size, error, error_size)) goto fail;
    LOG("[signed-image] container matches the guest: %llu __TEXT pages, header and load commands identical\n",
        (unsigned long long)(image.size / GM_PAGE_SIZE));
    arena = mmap(NULL, span, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (arena == MAP_FAILED) { snprintf(error, error_size, "arena reservation failed errno=%d", errno); goto fail; }
    guest.arena = (NativeCodeMemory){ .executable = arena, .writable = arena, .size = span, .published = true };
    LOG("[signed-image] dlopen ok; shadow region %llu pages, signed suffix %llu pages\n",
        (unsigned long long)(shadow_size / GM_PAGE_SIZE),
        (unsigned long long)((image.size - shadow_size) / GM_PAGE_SIZE));
    if (shadow_size < image.size) {
        vm_address_t target = (vm_address_t)arena + shadow_size;
        vm_prot_t current = VM_PROT_READ | VM_PROT_EXECUTE, maximum = current;
        kern_return_t result = vm_remap_new(mach_task_self(), &target, image.size - shadow_size, 0,
            VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(), (vm_address_t)image.bytes + shadow_size, false,
            &current, &maximum, VM_INHERIT_NONE);
        LOG("[signed-image] signed suffix remap result=%d protection=%d\n", result, current);
        if (result != KERN_SUCCESS || target != (vm_address_t)arena + shadow_size ||
            !(current & VM_PROT_EXECUTE) || (current & VM_PROT_WRITE)) {
            snprintf(error, error_size, "signed suffix remap failed kr=%d", result); goto fail;
        }
    }
    signed_image = (typeof(signed_image)){ .active = true, .shadow = shadow_size != 0, .handle = handle,
        .image = image, .shadow_size = shadow_size };
    return true;
fail:
    if (arena != MAP_FAILED) munmap(arena, span);
    guest.arena = (NativeCodeMemory){0};
    dlclose(handle);
    return false;
}
// Adapters a generic build uses only for an application whose profile names
// them in TOLKARA_ADAPTERS (Guest/opt-in.json; translation/<Leaf>/opt-in):
// workarounds one application needs that would take something from others,
// such as GameController hiding every controller for Cyberpunk 2077.
static NSSet *opt_in_leaves;
static bool adapter_wanted(NSString *leaf) {
    if (![opt_in_leaves containsObject:leaf]) return true;
    const char *named=getenv("TOLKARA_ADAPTERS");
    NSArray *wanted=named?[@(named) componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@":, "]]:@[];
    return [wanted containsObject:leaf];
}
// Libraries a generic build presents as unavailable: the leaves its
// Guest/absent.json names (translation/<Leaf>/absent). One that is also
// opt-in is unavailable only to an application that names it (MetalFX, which
// Cyberpunk 2077 must not find and Path of Exile 2 uses). A build made for one
// executable says so in its map instead, with a target of "".
static NSSet *absent_leaves;
static bool leaf_absent(NSString *install_name) {
    NSString *leaf=install_name.lastPathComponent;
    leaf=[leaf hasSuffix:@".dylib"]?[leaf stringByDeletingPathExtension]:leaf;
    return [absent_leaves containsObject:leaf] && adapter_wanted(leaf);
}
// Our adapter for an install name's leaf, if this build has one (and, for an
// opt-in adapter, the application asks for it).
static NSString *adapter_path(NSString *install_name, const char *frameworks) {
    NSString *leaf=install_name.lastPathComponent;
    if (!adapter_wanted([leaf hasSuffix:@".dylib"]?[leaf stringByDeletingPathExtension]:leaf)) return nil;
    NSString *adapter=[@(frameworks) stringByAppendingPathComponent:
        [NSString stringWithFormat:@"ak%@.dylib",[leaf hasSuffix:@".dylib"]?[leaf stringByDeletingPathExtension]:leaf]];
    return [NSFileManager.defaultManager fileExistsAtPath:adapter] ? adapter : nil;
}
// No map: our adapter for the leaf name, else iOS; "" for an absent one.
static NSString *library_path(NSString *install_name, const char *frameworks) {
    if (leaf_absent(install_name)) return @"";
    NSString *leaf=install_name.lastPathComponent, *adapter=adapter_path(install_name,frameworks);
    if (adapter) return adapter;
    if ([leaf hasSuffix:@".dylib"]) return [@"/usr/lib" stringByAppendingPathComponent:leaf];
    return [NSString stringWithFormat:@"/System/Library/Frameworks/%@.framework/%@",leaf,leaf];
}
// No library map: a generic build, which stubs what nothing provides.
static bool guest_generic;
// What each carried library links against outside the application, per
// process slot (slot 0: carried_hosts).
static void *carried_hosts[GL_MAX_LIBRARIES][GI_MAX_DYLIBS];
static void *(*slot_hosts[GP_MAX_PROCESSES])[GI_MAX_DYLIBS]={carried_hosts};
static const char *const stub_kinds[]={"function","data","class","metaclass"};
// A map entry with an empty target: the library is absent on this platform
// (classify.py's 'absent' kind). It is never opened, and its imports never
// fall back to whatever else the process has loaded.
static char absent_marker;
#define ABSENT_LIBRARY ((void *)&absent_marker)
// Opens what an image links against, except the application's own libraries,
// which are placed, never opened. handles[i] answers the image's dylib i.
static void open_dependencies(const GuestLinkSet *set, const GuestImage *image, const char *image_path, NSDictionary *mapping,
                              const char *frameworks, void **handles) {
    for(size_t i=0;i<image->dylib_count;i++) {
        handles[i]=NULL;
        if (gl_carried(set,image,image_path,image->dylibs[i])) continue;
        NSString *original=@(image->dylibs[i]); NSString *target=mapping[original]?:library_path(original,frameworks);
        if (!target.length) {
            handles[i]=ABSENT_LIBRARY; LOG("[native] library %s absent on this platform; not opened\n",original.UTF8String); continue;
        }
        if ([target hasPrefix:@"@rpath/"]) target=[@(frameworks) stringByAppendingPathComponent:target.lastPathComponent];
        handles[i]=dlopen(target.fileSystemRepresentation,RTLD_NOW|RTLD_GLOBAL);
        if (!handles[i]) LOG("[native] library %s unavailable: %s\n",target.UTF8String,dlerror());
    }
}
// The library map and adapter folder, for the guest's own dlopen calls; set
// once before guest code runs.
static NSDictionary *guest_mapping;
static NSString *guest_frameworks;
// What the map says a dlopen of this path opens: an adapter, an iOS library,
// "" when absent, nil when it says nothing; a framework's /Versions/<v>/ may be
// left out. A generic build has no map and uses our adapter for the leaf name
// when there is one.
static NSString *mapped_library(NSString *original) {
    if (!guest_frameworks || !original) return nil;
    if (!guest_mapping) return leaf_absent(original) ? @"" : adapter_path(original,guest_frameworks.fileSystemRepresentation);
    id target=guest_mapping[original];
    if (!target) for (NSString *key in guest_mapping)
        if ([key isKindOfClass:NSString.class] && gl_same_install_name(key.UTF8String,original.UTF8String)) { target=guest_mapping[key]; break; }
    if (![target isKindOfClass:NSString.class]) return nil;
    if ([target hasPrefix:@"@rpath/"]) return [guest_frameworks stringByAppendingPathComponent:[target lastPathComponent]];
    return target;
}
static void *refuse_dlopen(const char *shown, const char *reason) {
    (void)dlerror();   // ours is the most recent error now
    snprintf(guest_dl_error,sizeof guest_dl_error,"dlopen(%s): %s",shown,reason);
    LOG("[native] dlopen(%s) refused: %s\n",shown,reason);
    return NULL;
}
static void *guest_dlopen(const char *path, int mode) {
    guest_dl_error[0]=0;
    if (!path) return dlopen(path,mode);   // the main program: the host's answer, as before
    char shown[1024]; loggable_path(path,shown,sizeof shown);
    // The executable or a carried library, by any name dyld takes, resolved
    // from the calling image (@loader_path, its @rpath).
    // A library answers from its own process slot; the executable they share,
    // from the calling thread's.
    size_t slot;
    const GuestLibrary *caller=library_in_slots((uint64_t)(uintptr_t)__builtin_return_address(0),&slot);
    if (!caller) slot=caller_slot(__builtin_return_address(0));
    GuestLinkSet *set=slot_set(slot);
    size_t index;
    if (gl_placed(set,caller?&caller->image:&guest.image,caller?caller->path:guest.path,path,&index)) {
        LOG("[native] dlopen(%s) -> placed %s%s\n",shown,index?set->libraries[index-1].install_name:"executable",
            slot?[NSString stringWithFormat:@" (process slot %zu)",slot].UTF8String:"");
        return (void *)(uintptr_t)(GUEST_HANDLE_TAG|((uint64_t)slot<<GUEST_HANDLE_SLOT_SHIFT)|index|((mode&RTLD_FIRST)?GUEST_HANDLE_FIRST:0));
    }
    // A mapped library never falls back to the real one beside its adapter.
    NSString *target=mapped_library(@(path));
    if (target && !target.length) return refuse_dlopen(shown,"absent on this platform");
    if (target) {
        void *handle=dlopen(target.fileSystemRepresentation,mode);
        LOG("[native] dlopen(%s) mapped to %s -> %p\n",shown,target.lastPathComponent.UTF8String,handle);
        return handle;
    }
    // Original code inside the application folder is placed by this loader or
    // not at all: never handed to the host's dyld.
    if (gl_inside(set,path)) return refuse_dlopen(shown,"not a library this application carries; only its placed images open");
    void *handle=dlopen(path,mode);
    LOG("[native] dlopen(%s) -> %p\n",shown,handle);
    return handle;
}
// dlsym on a placed image: its own exports, then, unless it was opened
// RTLD_FIRST, those of the libraries it links, as dyld searches a handle.
static void *placed_symbol(size_t slot, size_t index, const char *name, bool first) {
    GuestLinkSet *set=slot_set(slot);
    const GuestImage *image=index?&set->libraries[index-1].image:&guest.image;
    const char *path=index?set->libraries[index-1].path:guest.path;
    void *const *host=index?slot_hosts[slot][index-1]:guest.libraries;
    char symbol[1024]; uint64_t address=0;
    if (!name || snprintf(symbol,sizeof symbol,"_%s",name)>=(int)sizeof symbol) return NULL;
    if (gl_lookup(set,image,path,BIND_SPECIAL_DYLIB_SELF,symbol,&address,NULL)) return (void *)(uintptr_t)address;
    for (size_t i=0;!first && i<image->dylib_count;i++) {
        if (gl_lookup(set,image,path,(int)i+1,symbol,&address,NULL)) return (void *)(uintptr_t)address;
        void *value=host[i] && host[i]!=ABSENT_LIBRARY ? dlsym(host[i],name) : NULL;
        if (value) return value;
    }
    return NULL;
}
// The image being fixed up. Ordinals index its own list.
typedef struct { const GuestLinkSet *set; const GuestImage *image; const char *path; void *const *host; } GuestBinder;
static bool resolve(const char *symbol, int ordinal, bool weak, bool lazy, uint64_t *value, void *context) {
    const GuestBinder *binder = context;
    const char *name = symbol[0]=='_' ? symbol+1 : symbol;
    void *pointer = hook(name);
    // The application itself (its executable, or the carried library the ordinal
    // names) answers before the system does.
    uint64_t own_value=0;
    if (!pointer && binder && gl_lookup(binder->set,binder->image,binder->path,ordinal,symbol,&own_value,NULL)) {
        *value=own_value; return true;
    }
    bool named=binder && ordinal>0 && (size_t)ordinal<=binder->image->dylib_count;
    void *host=named && binder->host ? binder->host[ordinal-1] : NULL;
    // An absent library answers nothing, not even through what else is loaded.
    bool absent=host==ABSENT_LIBRARY;
    if (!pointer && host && !absent) pointer=dlsym(host,name);
    if (!pointer && !absent) pointer=dlsym(RTLD_DEFAULT,name);
    // Nothing provides it: a stub where no build-time analysis covered it, or null when weak.
    if (!pointer && ng_may_stub(guest_generic,binder && binder->image!=&guest.image,weak)) {
        GSKind kind=gs_kind_bound(symbol,binder && binder->image->lazy_bind_size,lazy);
        pointer=gs_bind(symbol,kind);
        if (pointer) LOG("[native] stub %s as %s ordinal=%d\n",symbol,stub_kinds[kind],ordinal);
    }
    if (!pointer && !weak) LOG("[native] unresolved %s ordinal=%d\n",symbol,ordinal);
    *value=(uintptr_t)pointer; return pointer || weak;
}
// Apple's ObjC SPI explicitly supports images created outside dyld.
static bool register_objc_image(const char *name, const struct mach_header *header) {
    static void (*map_images)(unsigned,const char *const *,const struct mach_header *const *);
    static void (*load_image)(const char *,const struct mach_header *);
    if (!map_images) map_images=dlsym(RTLD_DEFAULT,"_objc_map_images");
    if (!load_image) load_image=dlsym(RTLD_DEFAULT,"_objc_load_image");
    if (!map_images || !load_image) { LOG("[native] ObjC image registration unavailable\n"); return false; }
    const char *names[]={name};
    map_images(1,names,&header);
    load_image(name,header);
    return true;
}
// A process slot starts as the launch did: the executable's main, with the
// spawned command line. What it opens comes from the slot (guest_dlopen).
static void start_slot(size_t slot, int argc, char **argv) {
    char *executable_argument=NULL;
    asprintf(&executable_argument,"executable_path=%s",guest.path);
    const char *env[]={NULL}, *apple[]={executable_argument,NULL};
    LOG("[native] process slot %zu enters main with %d arguments\n",slot,argc);
    if (trace_guest) trace_segment_digests();
    int result=((int (*)(int,const char **,const char **,const char **))(guest.image.entry+guest.slide))(argc,(const char **)argv,env,apple);
    LOG("[native] process slot %zu: main returned %d\n",slot,result);
    gp_slot_exit(slot,result);
}
// A carried library's own initializers, already relocated.
static bool run_initializers(const GuestImage *image, uint64_t slide, const char *name,
                             int argc, const char **argv, const char **env, const char **apple) {
    for (uint64_t i=0;i<image->initializer_count;i++) {
        uintptr_t function=(uintptr_t)gi_placed_initializer(image,slide,i);
        if (!inside((void *)function,4) || (function&3)) {
            LOG("[native] %s: initializer %llu is not in the arena (%p)\n",name,(unsigned long long)i,(void *)function);
            return false;
        }
        LOG("[native] %s: initializer %llu native=%p\n",name,(unsigned long long)i,(void *)function);
        ((void (*)(int,const char **,const char **,const char **))function)(argc,argv,env,apple);
    }
    return true;
}
bool ng_initialize(const char *path, const char *frameworks, const char *library_map, FILE *log, bool full_startup) {
    // Failure can leave installed Objective-C hooks and an uncertain helper.
    // Do not reinstall hooks recursively or attempt another attachment in this
    // process, even if failure happened before the arena became writable.
    if (atomic_exchange(&initialization_attempted,true)) {
        fprintf(log,"[native] startup was already attempted; restart the app\n"); return false;
    }
    guest.log=log; guest.path=strdup(path);
    gs_log(log); gw_log(log);
    startup_begin("loading the app's executable",0);
    NSMutableArray *process_arguments=[NSMutableArray arrayWithObject:@(path)];
    for (size_t i=0;i<launch_argument_count;i++) [process_arguments addObject:@(launch_arguments[i])];
    guest_arguments=process_arguments;
    Method arguments_method=class_getInstanceMethod(NSProcessInfo.class,@selector(arguments));
    original_arguments=(void *)method_setImplementation(arguments_method,(IMP)guest_process_arguments);
    previous_exception_preprocessor=objc_setExceptionPreprocessor(log_exception);
    if (full_startup) {
        NSString *bundle_path=[[[@(path) stringByDeletingLastPathComponent] stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
        if ([bundle_path.pathExtension isEqual:@"app"]) {
            guest_bundle=[NSBundle bundleWithPath:bundle_path];
            guest_cf_bundle=CFBundleCreate(kCFAllocatorDefault,(__bridge CFURLRef)[NSURL fileURLWithPath:bundle_path isDirectory:YES]);
            LOG("[native] guest bundle path=%s identifier=%s CFBundle=%s\n",bundle_path.UTF8String,guest_bundle.bundleIdentifier.UTF8String,guest_cf_bundle?"present":"missing");
            if (guest_bundle) {
                Method method=class_getClassMethod(NSBundle.class,@selector(mainBundle));
                original_main_bundle=(void *)method_setImplementation(method,(IMP)guest_main_bundle);
                original_info_value=(void *)method_setImplementation(class_getInstanceMethod(NSBundle.class,@selector(objectForInfoDictionaryKey:)),(IMP)guest_info_value);
                original_info_dictionary=(void *)method_setImplementation(class_getInstanceMethod(NSBundle.class,@selector(infoDictionary)),(IMP)guest_info_dictionary);
            }
            install_resolving_symlinks();
            if (!original_executable_path) {
                original_executable_path=(void *)method_setImplementation(class_getInstanceMethod(NSBundle.class,@selector(executablePath)),(IMP)guest_bundle_executable_path);
                original_executable_url=(void *)method_setImplementation(class_getInstanceMethod(NSBundle.class,@selector(executableURL)),(IMP)guest_bundle_executable_url);
            }
        }
    }
    char error[2048]; bool ok=false; GFStats stats;
    // Reserve required address space before loading libraries or preparing the code arena.
    if (getenv("TOLKARA_VM_MAP")) {
        // Diagnostic: the address space as the system laid it out, read only (docs/MULTIPROCESS.md).
        // Every entry of 64 MiB or more, and all entries in the low range above the shared region
        // (12-64 GB); submaps are logged and then entered.
        vm_address_t at=0; natural_t depth=0;
        for (unsigned n=0;n<100000;n++) {
            vm_size_t size=0; vm_region_submap_info_data_64_t info; mach_msg_type_number_t count=VM_REGION_SUBMAP_INFO_COUNT_64;
            vm_address_t found=at;
            if (vm_region_recurse_64(mach_task_self(),&found,&size,&depth,(vm_region_recurse_info_t)&info,&count)!=KERN_SUCCESS) break;
            BOOL low=found<(vm_address_t)0x1000000000 && found+size>(vm_address_t)0x300000000;
            if (size>=((vm_size_t)64<<20) || low || info.is_submap)
                LOG("[vm-map] %#lx-%#lx %lu MiB prot %d/%d tag %u share %u submap %d object %#x offset %#llx resident %u depth %u\n",
                    (unsigned long)found,(unsigned long)(found+size),(unsigned long)(size>>20),info.protection,info.max_protection,
                    info.user_tag,info.share_mode,info.is_submap,info.object_id,(unsigned long long)info.offset,info.pages_resident,depth);
            if (info.is_submap) { depth++; at=found; continue; }
            if (found+size<=found) break;
            at=found+size;
        }
    }
    if (process_slots>1) {
        // TOLKARA_LARGE_RESERVE_MB: one aligned block at the top of the address space, kept
        // free from startup for a process that reserves that much at once (Chromium's
        // allocator wants 32 GiB in one piece; what the system leaves free is fragmented).
        const char *large_mb=getenv("TOLKARA_LARGE_RESERVE_MB");
        if (large_mb && *large_mb) {
            size_t large=(size_t)strtoull(large_mb,NULL,10)<<20, alignment=(size_t)16<<30;
            task_vm_info_data_t info={0}; mach_msg_type_number_t count=TASK_VM_INFO_COUNT;
            vm_address_t reserved=0;
            if (large && task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&info,&count)==KERN_SUCCESS &&
                info.max_address>=info.min_address && large<=info.max_address-info.min_address) {
                if (alignment>large) alignment=large;
                for (vm_address_t at=(vm_address_t)((info.max_address-large)&~(alignment-1)); at>=info.min_address && !reserved; at-=alignment) {
                    vm_address_t address=at;
                    if (vm_allocate(mach_task_self(),&address,large,VM_FLAGS_FIXED)==KERN_SUCCESS) {
                        vm_protect(mach_task_self(),address,large,TRUE,VM_PROT_NONE);
                        reserved=address;
                    }
                    if (at<alignment) break;
                }
            }
            if (reserved) {
                gp_set_large_reserve(reserved,reserved+large);
                LOG("[native] %zu MiB reserved at %#lx for large reservations (TOLKARA_LARGE_RESERVE_MB)\n",large>>20,(unsigned long)reserved);
            }
            else { LOG("[native] no room for %zu MiB of required large reservations; guest entry blocked (TOLKARA_LARGE_RESERVE_MB)\n",large>>20); goto done; }
        }
    }
    if (!gi_load(path,&guest.image,error,sizeof error)) { LOG("[native] load failed: %s\n",error); goto done; }
    // Carried libraries load as data too, placed beside the executable.
    if (!gl_load(&carried,&guest.image,path,error,sizeof error))
        LOG("[native] carried libraries unavailable: %s\n",error);
    // A runtime's libraries, opened by path later, are placed now as well.
    else if ((launch_root || launch_library_count) &&
             !gl_carry(&carried,launch_root,(const char *const *)launch_libraries,launch_library_count,error,sizeof error)) {
        LOG("[native] the profile's libraries cannot be placed: %s\n",error); goto done;
    }
    // The executable answers for its own exports whatever was carried.
    carried.executable_image=&guest.image;
    gl_report(&carried,log);
    // Process slots: each further one carries its own copy of the runtime's
    // libraries (docs/MULTIPROCESS.md). Objective-C classes a copy registers
    // again are reached through that copy's own class references; lookups by
    // name find the first copy's.
    gp_configure(process_slots,log,start_slot);
    gr_configure(log);
    slot_sets[0]=&carried;
    for (size_t k=1;k<process_slots;k++) {
        GuestLinkSet *set=calloc(1,sizeof *set);
        if (!set || !gl_load(set,&guest.image,path,error,sizeof error) ||
            !gl_carry(set,launch_root,(const char *const *)launch_libraries,launch_library_count,error,sizeof error)) {
            LOG("[native] process slot %zu cannot carry the runtime's libraries: %s\n",k,set?error:"out of memory"); goto done;
        }
        set->executable_image=&guest.image;
        slot_sets[k]=set;
        LOG("[native] process slot %zu: %zu libraries of its own\n",k,set->count);
    }
    guest.base=guest.image.header_address;
    uint64_t end=guest.base;
    for(size_t i=0;i<guest.image.segment_count;i++) {
        GISegment *s=&guest.image.segments[i]; if(s->prot && s->address+s->size>end) end=s->address+s->size;
    }
    // One region for everything: a debugger prepares it once. Every process
    // slot's libraries are placed now; nothing can be prepared later.
    static uint64_t library_offset[GP_MAX_PROCESSES][GL_MAX_LIBRARIES], library_low[GP_MAX_PROCESSES][GL_MAX_LIBRARIES];
    size_t total=(size_t)(end-guest.base);
    for (size_t k=0;k<process_slots;k++)
        for (size_t i=0;i<slot_set(k)->count;i++) {
            library_offset[k][i]=total;
            total+=(size_t)gi_extent(&slot_set(k)->libraries[i].image,&library_low[k][i]);
        }
    // A runtime's own code pool after the images (ng_set_code_pool).
    size_t page_size=(size_t)getpagesize(), pool_offset=total, pool_size=0;
    if (code_pool_size) {
        pool_size=(code_pool_size+page_size-1)/page_size*page_size;
        total+=pool_size;
        LOG("[native] code pool of %zu bytes after the images\n",pool_size);
    }
    // --jit-probe: one spare page after everything, for the arena stage.
    bool jit_probe=[NSProcessInfo.processInfo.arguments containsObject:@"--jit-probe"];
    size_t probe_offset=total;
    if (jit_probe) total+=(size_t)getpagesize();
    bool arena_ready;
    bool signed_backend=atomic_load(&use_signed_image);
    // The signed container is captured from one executable's own pages.
    // Nothing but the signed pages executes there: no code pool.
    if (signed_backend && pool_size) {
        LOG("[native] Local signing cannot provide a code pool, which this runtime needs; guest entry blocked\n");
        goto done;
    }
    if (signed_backend && carried.count) {
        LOG("[native] Local signing places only the application's own image; this one carries %zu librar%s of its own; guest entry blocked\n",
            carried.count,carried.count==1?"y":"ies");
        goto done;
    }
    bool local=false;
#if TOLKARA_INTEGRATED_AUTH
    local=!signed_backend && (atomic_load(&use_local_authorization) ||
        [NSProcessInfo.processInfo.arguments containsObject:@"--local-native-authorization"]);
#endif
    bool external=false;
#if !TOLKARA_INTEGRATED_AUTH
    // External JIT exists only in TolkaraDiagnostics, like its mode.
    external=!signed_backend && !local && (atomic_load(&use_external_authorization) ||
        [NSProcessInfo.processInfo.arguments containsObject:@"--external-authorization"]);
#endif
    if (!signed_backend) {
        // Only what certainly cannot fit is refused; the rest is the device's answer.
        size_t limit=nc_launch_limit(), available=nc_available_memory();
        LOG("[native] this image needs %zu bytes of executable memory; the limit is %zu (%zu bytes left to this process%s)\n",
            total,limit,available,available?"":", unknown here");
        if (total>limit) { LOG("[native] not enough room for this arena; guest entry blocked\n"); goto done; }
    }
    const char *split_setting=getenv("TOLKARA_SEPARATE_CODE_POOL");
    bool split_pool=local && pool_size && !jit_probe && split_setting && !strcmp(split_setting,"1");
    size_t image_arena_size=split_pool ? pool_offset : total;
    // With a separate pool: how much of it follows the images after all.
    size_t pool_with_images=0;
    // An arena an enabler provided earlier: taken, refused, or given back first.
    NGReservedChoice reserved=ng_reserved_choice(external,reserved_arena.published,total,reserved_arena.size);
    if (reserved==NG_RESERVED_REFUSE) {
        LOG("[native] the enabler provided %zu bytes and this image needs %zu; nothing is attached to ask again; guest entry blocked\n",
            reserved_arena.size,total);
        nc_destroy(&reserved_arena); goto done;
    }
    if (reserved==NG_RESERVED_GIVE_BACK) {
        LOG("[native] the arena reserved earlier (%zu bytes) is not used; given back\n",reserved_arena.size);
        nc_destroy(&reserved_arena);
    }
    bool take_reserved=reserved==NG_RESERVED_TAKE;
    startup_begin(signed_backend?"mapping the signed page container":"preparing execution memory",0);
    if (signed_backend)
        arena_ready=signed_image_prepare(guest.base+total,error,sizeof error);
#if TOLKARA_INTEGRATED_AUTH
    else if(local) {
        const char *low_only=getenv("TOLKARA_REQUIRE_LOW_ARENA");
        uintptr_t ceiling=split_pool || (low_only && !strcmp(low_only,"1")) ? ((uintptr_t)1<<36) : UINTPTR_MAX;
        // One attachment prepares both regions and confirms detachment before
        // either is published. An uncertain result quarantines both views.
        if(split_pool) {
            // The system's heap often leaves no single low range for the images
            // and the whole pool. Then the pool's first part follows the images
            // in the larger range and the rest takes the other; a pool that
            // comes out smaller is accepted down to three quarters.
            size_t room[2]; nc_low_room(room);
            if(room[0]<pool_offset+pool_size && room[0]>pool_offset) {
                size_t with_images=(room[0]-pool_offset)/page_size*page_size, apart=room[1]/page_size*page_size;
                if(with_images>pool_size) with_images=pool_size;
                if(apart>pool_size-with_images) apart=pool_size-with_images;
                if(with_images+apart>=pool_size/4*3) {
                    LOG("[native] no single low range for %zu bytes: %zu bytes of the code pool follow the images, %zu are apart%s\n",
                        pool_offset+pool_size,with_images,apart,with_images+apart<pool_size?" (smaller than asked)":"");
                    pool_with_images=with_images; pool_size=with_images+apart; image_arena_size=pool_offset+with_images;
                }
            }
            if(pool_size>pool_with_images)
                arena_ready=nc_create_pair(&guest.arena,image_arena_size,ceiling,
                    &separate_code_pool,pool_size-pool_with_images,TKPrepareLocalArenaPair,NULL,&local_quarantine,&separate_pool_quarantine);
            else
                arena_ready=nc_create_managed_below(&guest.arena,image_arena_size,ceiling,TKPrepareLocalArena,NULL,&local_quarantine);
        } else
            arena_ready=nc_create_managed_below(&guest.arena,total,ceiling,TKPrepareLocalArena,NULL,&local_quarantine);
        if (!arena_ready && errno==ENOSPC) {
            atomic_store(&no_low_room,true);
            LOG("[native] no suitable low-address execution region; preparation was not started; restart required\n");
        }
    }
#endif
    else if(take_reserved) {
        guest.arena=reserved_arena; reserved_arena=(NativeCodeMemory){0}; arena_ready=true;
        LOG("[native] using the arena reserved earlier: %zu bytes\n",guest.arena.size);
    }
    else if(external) {
        // An enabler first; otherwise an arena of our own.
        arena_ready=da_request_arena(&guest.arena,total,guest.log);
        if(!arena_ready) arena_ready=nc_create_managed(&guest.arena,total,prepare_externally,NULL,&external_quarantine);
    }
    else
        arena_ready=nc_create(&guest.arena,total,publish,NULL);
    if (!arena_ready) { LOG("[native] arena preparation failed errno=%d %s; guest entry blocked\n",errno,signed_backend?error:""); goto done; }
    // A protection change can be reported and not granted.
    LOG("[native] arena protection %#x\n",hd_protection(guest.arena.executable));
    // Whichever route prepared it: nothing attached, really executable.
    if (external && !da_entry_allowed(&guest.arena,guest.log)) { LOG("[native] guest entry blocked\n"); goto done; }
    guest.slide=(uintptr_t)guest.arena.executable-guest.base;
    for (size_t k=0;k<process_slots;k++) {
        GuestLinkSet *set=slot_set(k);
        set->executable_slide=guest.slide;
        for (size_t i=0;i<set->count;i++)
            set->libraries[i].slide=(uintptr_t)guest.arena.executable+library_offset[k][i]-library_low[k][i];
    }
    LOG("[native] arena ready base=%p slide=%#llx\n",guest.arena.executable,(unsigned long long)guest.slide);
    for (size_t k=0;k<process_slots;k++) gp_set_layout(k,&(GPSlotLayout){.set=slot_set(k)});
    if (pool_size) {
        // The process slots share the code pool, each taking a range when it starts
        // (TOLKARA_PROCESS_POOL rules, else equal shares); one slot takes all of it.
        const char *rules=process_slots>1?getenv("TOLKARA_PROCESS_POOL"):NULL;
        uintptr_t apart=(uintptr_t)separate_code_pool.executable, apart_size=pool_size-pool_with_images;
        if (!split_pool)
            gp_set_pool((uintptr_t)guest.arena.executable+pool_offset,(uintptr_t)guest.arena.executable+pool_offset+pool_size,(uintptr_t)guest.arena.writable+pool_offset,rules);
        else if (!pool_with_images)
            gp_set_pool(apart,apart+apart_size,(uintptr_t)separate_code_pool.writable,rules);
        else {
            gp_set_pool((uintptr_t)guest.arena.executable+pool_offset,(uintptr_t)guest.arena.executable+pool_offset+pool_with_images,(uintptr_t)guest.arena.writable+pool_offset,rules);
            if (apart_size && !gp_add_pool(apart,apart+apart_size,(uintptr_t)separate_code_pool.writable)) {
                LOG("[native] the code pool's second range was refused; guest entry blocked\n"); goto done;
            }
        }
        char *command[65]={(char *)guest.path};
        for (size_t i=0;i<launch_argument_count;i++) command[i+1]=launch_arguments[i];
        if (process_slots>1) {
            gp_set_environment_rules(getenv("TOLKARA_PROCESS_ENV"));
            gp_apply_environment_rules(0,(int)launch_argument_count,command+1);
        }
        // The rules see the program, not the runtime's own executable.
        if (!gp_take_pool(0,(int)launch_argument_count,command+1)) { LOG("[native] no code pool for the first process; guest entry blocked\n"); goto done; }
        const GPSlotLayout *first=gp_layout(0);
        expand_code_pool((char *)first->pool_start,(char *)first->pool_alias,first->pool_end-first->pool_start);
    }
    if (jit_probe) {
        // Diagnostic (docs/WINDOWS.md): now that the helper has prepared the
        // arena and detached, may this process execute memory it maps itself?
        // A runtime that generates code (an x86 emulator) needs that. Only our
        // own two-instruction sample runs; a kernel rejection may end the
        // process, so each stage is flushed first. Guest entry is skipped.
        // The arena first: memory the helper prepared, as a code pool would use it.
        size_t page=(size_t)getpagesize();
        HPArenaResult arena=arena_execution_probe((char *)guest.arena.executable+probe_offset,
                                                  (char *)guest.arena.writable+probe_offset,page,log);
        LOG("[jit-probe] arena: alias=%s rewrite=%s remap=%s(error %d) direct=%s after-direct=%s direct_errno=%d rwx_errno=%d\n",
            arena.alias_execute?"PASS":"FAIL",arena.alias_rewrite?"PASS":"FAIL",arena.remap_execute?"PASS":"FAIL",arena.remap_errno,
            arena.direct_rewrite?"PASS":"FAIL",arena.alias_after_direct?"PASS":"FAIL",arena.direct_errno,arena.rwx_errno);
        HPResult wx=host_execution_probe(HP_WRITE_THEN_EXECUTE,log);
        LOG("[jit-probe] write-then-execute: execute=%s rewrite=%s allocation_errno=%d protection_errno=%d\n",
            wx.executable?"PASS":"FAIL",wx.rewrite_executable?"PASS":"FAIL",wx.allocation_errno,wx.protection_errno);
        HPResult rwx=host_execution_probe(HP_READ_WRITE_EXECUTE,log);
        LOG("[jit-probe] read-write-execute: execute=%s rewrite=%s allocation_errno=%d protection_errno=%d\n",
            rwx.executable?"PASS":"FAIL",rwx.rewrite_executable?"PASS":"FAIL",rwx.allocation_errno,rwx.protection_errno);
        LOG("[jit-probe] done; guest entry skipped\n");
        goto done;
    }
    startup_begin("linking the app with system libraries",0);
    {
        NSData *data=[NSData dataWithContentsOfFile:@(library_map)];
        NSDictionary *mapping=data?[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]:nil;
        // A map comes with a build made for one executable.
        if (![mapping isKindOfClass:NSDictionary.class]) {
            LOG("[native] no library map; libraries are resolved by name and missing imports stubbed\n"); mapping=nil;
        }
        guest_generic=!mapping;
        guest_mapping=mapping; guest_frameworks=@(frameworks);
        // A generic build lists the libraries it presents as absent.
        if (!mapping) {
            NSString *list=[[@(library_map) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"absent.json"];
            NSData *absent=[NSData dataWithContentsOfFile:list];
            NSArray *leaves=absent?[NSJSONSerialization JSONObjectWithData:absent options:0 error:NULL]:nil;
            if ([leaves isKindOfClass:NSArray.class]) absent_leaves=[NSSet setWithArray:leaves];
            NSString *optional=[[@(library_map) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"opt-in.json"];
            NSData *opted=[NSData dataWithContentsOfFile:optional];
            NSArray *opt=opted?[NSJSONSerialization JSONObjectWithData:opted options:0 error:NULL]:nil;
            if ([opt isKindOfClass:NSArray.class]) {
                opt_in_leaves=[NSSet setWithArray:opt];
                for (NSString *leaf in opt) if ([leaf isKindOfClass:NSString.class])
                    LOG("[native] opt-in adapter %s: %s\n",leaf.UTF8String,adapter_wanted(leaf)?"used (TOLKARA_ADAPTERS)":"not used; the iOS library instead");
            }
        }
        NSString *support=[@(frameworks) stringByAppendingPathComponent:@"libAKSupport.dylib"];
        if (!dlopen(support.fileSystemRepresentation,RTLD_NOW|RTLD_GLOBAL)) { LOG("[native] support load failed: %s\n",dlerror()); goto done; }
        open_dependencies(&carried,&guest.image,guest.path,mapping,frameworks,guest.libraries);
        // A carried library's own dependencies, which the executable may not link;
        // each process slot's copies too.
        for (size_t k=0;k<process_slots;k++) {
            GuestLinkSet *set=slot_set(k);
            if (k && !(slot_hosts[k]=calloc(set->count?set->count:1,sizeof *slot_hosts[k]))) { LOG("[native] process slot %zu: out of memory\n",k); goto done; }
            for (size_t i=0;i<set->count;i++)
                open_dependencies(set,&set->libraries[i].image,set->libraries[i].path,mapping,frameworks,slot_hosts[k][i]);
        }
    }
    {
        dispatch_process_block=dlsym(RTLD_DEFAULT,"AKDispatchProcessBlock");
        void (*configure_callbacks)(size_t,size_t (*)(uintptr_t))=dlsym(RTLD_DEFAULT,"AKConfigureProcessCallbacks");
        if (configure_callbacks && process_slots>1) configure_callbacks(process_slots,gp_current_slot);
        gp_set_exit_callback(dlsym(RTLD_DEFAULT,"AKGuestProcessDidExit"));
        void (*set_end)(void (*)(int))=dlsym(RTLD_DEFAULT,"AKSetProcessEnd");
        if (set_end) set_end(ng_end_process);
        const char *reclaim=getenv("TOLKARA_PROCESS_RECLAIM_RANGES");
        if (reclaim && !strcmp(reclaim,"1"))
            gp_set_retirement_check(dlsym(RTLD_DEFAULT,"AKProcessRetirementComplete"));
        void (*set_nibs)(const char *)=dlsym(RTLD_DEFAULT,"AKSetGuestNibDirectory");
        if(set_nibs) set_nibs([NSHomeDirectory() stringByAppendingPathComponent:@"Documents/GuestCompatibility/Nibs"].fileSystemRepresentation);
        // The adapters' own bundle lookups (a storyboard by name) mean the application's bundle.
        void (*set_bundle)(const char *)=dlsym(RTLD_DEFAULT,"AKSetGuestBundlePath");
        if(set_bundle && guest_bundle) set_bundle(guest_bundle.bundlePath.fileSystemRepresentation);
    }
    trace_guest=[NSProcessInfo.processInfo.arguments containsObject:@"--trace-guest"];
    if (trace_guest) LOG("[native] tracing failed file access, created directories, getenv, sockets and the calls dlsym hands out (--trace-guest)\n");
    if (trace_guest) {
        struct sigaction crash_registers={0};
        crash_registers.sa_sigaction=guest_crash_registers;
        crash_registers.sa_flags=SA_SIGINFO|SA_RESETHAND;
        sigaction(SIGSEGV,&crash_registers,NULL);
        sigaction(SIGBUS,&crash_registers,NULL);
    }
    case_insensitive_files=[NSProcessInfo.processInfo.arguments containsObject:@"--case-insensitive-files"];
    if (case_insensitive_files) LOG("[native] file lookups retried ignoring case (--case-insensitive-files; experimental)\n");
    bool cyberpunk_software=[NSProcessInfo.processInfo.arguments containsObject:@"--cyberpunk-software-vm"];
    const char *steam_option=getenv("TOLKARA_STEAM_SOFTWARE_VM");
    bool steam_profile=[native_profile_identifier isEqualToString:@"steam-windows"];
    bool steam_software=[NSProcessInfo.processInfo.arguments containsObject:@"--steam-software-vm"] ||
        (steam_profile && steam_option && !strcmp(steam_option,"1"));
    bool software_requested=cyberpunk_software || steam_software;
    if (software_requested) {
        bool allowed_cyberpunk=cyberpunk_software && !steam_software &&
            [NSProcessInfo.processInfo.arguments containsObject:@"--app=cyberpunk-2077"] &&
            [@(guest.path) hasSuffix:@"Cyberpunk2077.app/Contents/MacOS/Cyberpunk2077"];
        bool allowed_steam=steam_software && !cyberpunk_software &&
            (steam_profile || [NSProcessInfo.processInfo.arguments containsObject:@"--app=steam-windows"]) &&
            [@(guest.path) hasSuffix:@"Steam/Wine/lib/wine/aarch64-unix/wine"];
        if ((!allowed_cyberpunk && !allowed_steam) || signed_image.active) {
            LOG("[software-vm] refused: opt-in does not match an authorized native profile\n"); goto done;
        }
        const char *backing=getenv("TOLKARA_SOFTWARE_VM_MB"), *force=getenv("TOLKARA_SOFTWARE_VM_FORCE_MB");
        char *rest=NULL; unsigned long long megabytes=4096, forced=0;
        if(backing && *backing) {
            megabytes=strtoull(backing,&rest,10);
            if(*rest || megabytes<64 || megabytes>8192) { LOG("[software-vm] backing must be 64..8192 whole MiB\n"); goto done; }
        }
        if(force && *force) {
            forced=strtoull(force,&rest,10);
            if(*rest || forced>(1ULL<<20)) { LOG("[software-vm] invalid forced reservation threshold\n"); goto done; }
        }
        const char *block_option=getenv("TOLKARA_SOFTWARE_VM_SMALL_BLOCKS");
        bool small_blocks=block_option && !strcmp(block_option,"1");
        bool started=small_blocks ? gsv_start_blocks((size_t)megabytes<<20,(size_t)forced<<20,fileno(guest.log)) :
                                    gsv_start((size_t)megabytes<<20,(size_t)forced<<20,fileno(guest.log));
        LOG("[software-vm] backing layout=%s\n",small_blocks?"small allocator blocks":"contiguous mmap");
        if(!started) {
            LOG("[software-vm] initialization failed\n"); goto done;
        }
        gsv_x86_ordered(allowed_steam);
        const char *native_pool=getenv("TOLKARA_SOFTWARE_VM_NATIVE_POOL_MB");
        if(native_pool && *native_pool) {
            unsigned long long native_mb=strtoull(native_pool,&rest,10);
            if(*rest || native_mb<64 || native_mb>(1ULL<<20)) {
                LOG("[software-vm] invalid preferred native pool size\n"); goto done;
            }
            gsv_prefer_native_pool((size_t)native_mb<<20);
            LOG("[software-vm] prefer native pool=%llu MiB; other large reservations use software\n",native_mb);
        }
        const char *forced_pool=getenv("TOLKARA_SOFTWARE_VM_FORCE_POOL_MB");
        if(forced_pool && *forced_pool) {
            unsigned long long forced_mb=strtoull(forced_pool,&rest,10);
            if(*rest || forced_mb<64 || forced_mb>(1ULL<<20)) {
                LOG("[software-vm] invalid forced software pool size\n"); goto done;
            }
            gsv_force_pool((size_t)forced_mb<<20);
            LOG("[software-vm] force exact pool=%llu MiB to software\n",forced_mb);
        }
        LOG("[software-vm] %s runtime emulation enabled, backing=%llu MiB; native mappings attempted first\n",steam_software?"Steam":"Cyberpunk",megabytes);
        const char *cpus=getenv("TOLKARA_SOFTWARE_VM_CPUS");
        if(cpus && *cpus) {
            unsigned long long limit=strtoull(cpus,&rest,10);
            if(*rest || !limit || limit>64) { LOG("[software-vm] CPU limit must be 1..64\n"); goto done; }
            software_cpu_limit=(unsigned)limit;
            LOG("[software-vm] experimental guest CPU topology limit=%u\n",software_cpu_limit);
        }
        if(trace_guest) schedule_memory_progress(1,0);
        if(getenv("TOLKARA_HOST_MEMORY_DIAGNOSTICS")) {
            schedule_host_memory();
        }
    }
    const char *budget_mb=getenv("TOLKARA_VM_BUDGET_MB");
    if (!software_requested && budget_mb && *budget_mb) {
        char *rest=NULL; unsigned long long megabytes=strtoull(budget_mb,&rest,10);
        if (*rest || !megabytes || megabytes>(1ULL<<24)) LOG("[native] TOLKARA_VM_BUDGET_MB ignored: whole megabytes, 1 to 16777216\n");
        else {
            // Reservations of 64 MB and more count; a downsized one is asked for 256 MB first.
            gv_init(&vm_budget,megabytes<<20,64u<<20,256u<<20);
            LOG("[native] virtual-memory budget of %llu MB for large reservations (TOLKARA_VM_BUDGET_MB; experimental)\n",megabytes);
        }
    }
    if([NSProcessInfo.processInfo.arguments containsObject:@"--sample-native"]) signal_log_fd=open([[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/native-signal.log"] fileSystemRepresentation],O_WRONLY|O_CREAT|O_TRUNC,0600);
    shader_wait_pending=dlsym(RTLD_DEFAULT,"AKShaderWaitPending");
    for (size_t k=0;k<process_slots;k++)
        for (size_t i=0;i<slot_set(k)->count;i++) {
            GuestLinkSet *set=slot_set(k);
            GuestLibrary *library=&set->libraries[i];
            GFStats library_stats;
            GuestBinder binder={.set=set,.image=&library->image,.path=library->path,.host=slot_hosts[k][i]};
            if (!gf_apply(&library->image,library->slide,resolve,&binder,&library_stats,error,sizeof error)) {
                LOG("[native] %s fixups failed: %s\n",library->install_name,error); goto done;
            }
            if (!k) LOG("[native] %s rebases=%zu binds=%zu\n",library->install_name,library_stats.rebases,library_stats.binds);
        }
    GuestBinder binder={.set=&carried,.image=&guest.image,.path=guest.path,.host=guest.libraries};
    if (!gf_apply(&guest.image,guest.slide,resolve,&binder,&stats,error,sizeof error)) { LOG("[native] fixups failed: %s\n",error); goto done; }
    LOG("[native] resolved rebases=%zu binds=%zu\n",stats.rebases,stats.binds);
    LOG("[native] stubs=%u of %u\n",gs_used(),gs_capacity());
    if (!setup_tls(&guest.image,guest.slide,"the application")) goto done;
    // Carried libraries get the treatment dyld gives them.
    for (size_t k=0;k<process_slots;k++)
        for (size_t i=0;i<slot_set(k)->count;i++) {
            GuestLibrary *library=&slot_set(k)->libraries[i];
            if (!setup_tls(&library->image,library->slide,library->install_name)) goto done;
        }
    size_t signed_pages_skipped=0;
    for(size_t i=0;i<guest.image.memory.count;i++) {
        GMPage *page=&guest.image.memory.pages[i];
        if(!page->bytes) continue;
        size_t offset=(size_t)(page->address-guest.base);
        if (signed_image.active) {
            // __TEXT pages after the rewritten range are already backed by the
            // signed container: never overwrite validated pages. Only the
            // rewritten range (original packed bytes) is staged onto anonymous
            // pages, with the bounds check nc_write applies in the other backend.
            if (offset>=signed_image.shadow_size && offset<signed_image.image.size) { signed_pages_skipped++; continue; }
            if (offset>guest.arena.size || GM_PAGE_SIZE>guest.arena.size-offset) {
                LOG("[signed-image] staged page %#llx lies outside the arena\n",(unsigned long long)page->address); goto done;
            }
            memcpy((char *)guest.arena.executable+offset,page->bytes,GM_PAGE_SIZE);
        }
        else if(!nc_write(&guest.arena,offset,page->bytes,GM_PAGE_SIZE)) goto done;
    }
    if (signed_image.active) LOG("[signed-image] %zu staged executable pages left to the signed container\n",signed_pages_skipped);
    for(size_t i=0;i<guest.image.segment_count;i++) {
        GISegment *s=&guest.image.segments[i]; if(!s->prot) continue;
        if (signed_image.active && (s->prot & GM_EXEC)) continue;  // remap already established RX
        if (mprotect((void *)(s->address+guest.slide),s->size,s->prot & ((s->prot&GM_EXEC)?~GM_WRITE:~0u))) {
            LOG("[native] segment protection failed: %s errno=%d\n",s->name,errno); goto done;
        }
    }
    // Carried libraries are never part of a signed container: plain pages.
    for (size_t k=0;k<process_slots;k++)
    for (size_t i=0;i<slot_set(k)->count;i++) {
        GuestLibrary *library=&slot_set(k)->libraries[i];
        uint64_t base=library_low[k][i];
        for (size_t j=0;j<library->image.memory.count;j++) {
            GMPage *page=&library->image.memory.pages[j];
            if (page->bytes && !nc_write(&guest.arena,(size_t)(page->address-base+library_offset[k][i]),page->bytes,GM_PAGE_SIZE)) {
                LOG("[native] %s: cannot place page %#llx\n",library->install_name,(unsigned long long)page->address); goto done;
            }
        }
        for (size_t j=0;j<library->image.segment_count;j++) {
            GISegment *s=&library->image.segments[j]; if(!s->prot) continue;
            if (mprotect((void *)(s->address+library->slide),s->size,s->prot & ((s->prot&GM_EXEC)?~GM_WRITE:~0u))) {
                LOG("[native] %s: segment protection failed: %s errno=%d\n",library->install_name,s->name,errno); goto done;
            }
        }
        gm_destroy(&library->image.memory);
    }
    if (!ng_unwind_add(&guest.image, guest.slide)) {
        LOG("[native] cannot register executable unwind metadata\n"); goto done;
    }
    for (size_t k = 0; k < process_slots; ++k)
        for (size_t i = 0; i < slot_set(k)->count; ++i) {
            GuestLibrary *library = &slot_set(k)->libraries[i];
            if (!ng_unwind_add(&library->image, library->slide)) {
                LOG("[native] cannot register library unwind metadata: %s\n", library->install_name); goto done;
            }
        }
    LOG("[native] unwind metadata registered for executable and %zu libraries\n", carried.count);
    { extern void ng_install_terminate_report(void); ng_install_terminate_report(); }
    guest_time_install();
    heap_owners_install();
    find_selector_later();
    {
        // Measured, not changed: a Mac's default "C" locale passes bytes above
        // 127 through mbstowcs one to one. Does this system's?
        wchar_t wide[4]={0}; size_t n=mbstowcs(wide,"\xc3\xa9",3);
        const char *current=setlocale(LC_CTYPE,NULL);
        LOG("[native] character type locale %s: mbstowcs of two high bytes -> %ld\n",current?current:"(none)",(long)n);
    }
    {
        // The application's own global operator new and delete serve the
        // system's libraries too, as dyld arranges on macOS (GuestOperatorNew.c).
        static const char *const names[5]={"__Znwm","__Znam","__ZnwmRKSt9nothrow_t","__ZdlPv","__ZdaPv"};
        void *own[5]={0};
        for (size_t i=0;i<5;i++) {
            uint64_t address=0; const char *by=NULL;
            if (gl_lookup(slot_set(0),&guest.image,guest.path,BIND_SPECIAL_DYLIB_MAIN_EXECUTABLE,names[i],&address,&by) &&
                inside((void *)(uintptr_t)address,4)) own[i]=(void *)(uintptr_t)address;
        }
        ng_operator_new_adopt(own[0],own[1],own[2],own[3],own[4]);
        if (ng_operator_new_forwarded())
            LOG("[native] the application defines operator new and delete; the system's libraries use them (%lu pointer slots in %lu images)\n",ng_operator_new_rebound_slots(),ng_operator_new_rebound_images());
    }
    if(gsv_enabled() && !gsv_code_alias(guest.arena.executable,guest.arena.writable,guest.arena.size)) {
        LOG("[software-vm] cannot register the loader-owned instruction view\n"); goto done;
    }
    if(gsv_enabled() && split_pool && separate_code_pool.size && !gsv_code_alias(separate_code_pool.executable,separate_code_pool.writable,separate_code_pool.size)) {
        LOG("[software-vm] cannot register the separate code-pool instruction view\n"); goto done;
    }
    {
        // The unpacking initializer runs in both backends. With Local signing
        // its code-writing operations verify the signed pages byte-for-byte
        // instead of writing through an RW alias. Read like the rest of the
        // initializers, after fixups: a chained record is no address.
        uintptr_t initializer=guest.image.initializer_count?(uintptr_t)gi_placed_initializer(&guest.image,guest.slide,0):0;
        gm_destroy(&guest.image.memory);
        if (guest.image.initializer_count && (!inside((void *)initializer,4) || (initializer&3))) {
            LOG("[native] invalid initializer 0=%p\n",(void *)initializer); goto done;
        }
        if (guest.image.initializer_count)
            LOG("[native] entering original initializer preferred=%#llx native=%p\n",(unsigned long long)(initializer-guest.slide),(void *)initializer);
        else LOG("[native] the application records no initializers\n");
        char *executable_argument=NULL;
        asprintf(&executable_argument,"executable_path=%s",guest.path);
        // argv outlives this call: the program may keep pointers into it. The
        // carried libraries' initializers, the client's and main all see it.
        const char **argv=calloc(launch_argument_count+2,sizeof *argv);
        argv[0]=guest.path;
        for (size_t i=0;i<launch_argument_count;i++) argv[i+1]=launch_arguments[i];
        const char *env[]={NULL}, *apple[]={executable_argument,NULL};
        int argc=(int)launch_argument_count+1;
        if (launch_argument_count) LOG("[native] %zu launch arguments after the executable path\n",launch_argument_count);
        // dyld order: a library's initializers before the client's, and
        // before those of the carried libraries that link it.
        size_t order[GL_MAX_LIBRARIES], ordered=gl_initialization_order(&carried,order);
        if (full_startup && ordered) startup_begin("starting the libraries the app carries",ordered);
        for (size_t n=0;full_startup && n<ordered;n++) {
            GuestLibrary *library=&carried.libraries[order[n]];
            LOG("[native] registering %s\n",library->install_name);
            if (!register_objc_image(library->path,(const struct mach_header *)(library->image.header_address+library->slide)) ||
                !run_initializers(&library->image,library->slide,library->install_name,argc,argv,env,apple)) { ok=false; goto done; }
            startup_count(n+1);
        }
        // Each process slot's copies, as the launch's own.
        for (size_t k=1;full_startup && k<process_slots;k++) {
            GuestLinkSet *set=slot_set(k);
            size_t slot_order[GL_MAX_LIBRARIES], slot_ordered=gl_initialization_order(set,slot_order);
            for (size_t n=0;n<slot_ordered;n++) {
                GuestLibrary *library=&set->libraries[slot_order[n]];
                if (!register_objc_image(library->path,(const struct mach_header *)(library->image.header_address+library->slide)) ||
                    !run_initializers(&library->image,library->slide,library->install_name,argc,argv,env,apple)) { ok=false; goto done; }
            }
            LOG("[native] process slot %zu: %zu libraries ready\n",k,slot_ordered);
        }
        // Nothing to call where the image records no initializer.
        startup_begin("running the app's startup code",full_startup?guest.image.initializer_count:1);
        if (guest.image.initializer_count) {
            ((void (*)(int,const char **,const char **,const char **))initializer)(argc,argv,env,apple);
            LOG("[native] first original initializer returned\n");
            startup_count(1);
        }
        ok=true;
        if (signed_image.active && !signed_image.shadow)
            LOG("[signed-image] no rewritten range: every __TEXT page was signed before the initializer; no unpack verification or restore needed\n");
        if (signed_image.shadow) {
            startup_begin("checking the unpacked code against the page container",0);
            // Determinism evidence: the regenerated range must equal the signed
            // container before its pages replace it. Any difference means the
            // container came from another capture: stop before running more code.
            size_t first=0, mismatched=si_count_mismatches(guest.arena.executable,signed_image.image.bytes,signed_image.shadow_size,&first);
            if (mismatched) {
                const unsigned char *regenerated=guest.arena.executable, *baked=signed_image.image.bytes;
                LOG("[signed-image] FATAL: unpack verification: %zu differing bytes of %zu; first at preferred=%#llx regenerated=%02x baked=%02x\n",
                    mismatched,(size_t)signed_image.shadow_size,(unsigned long long)(guest.base+first),regenerated[first],baked[first]);
                LOG("[signed-image] FATAL: the container was built from a different capture of this executable; rebuild it. Guest entry blocked.\n");
                ok=false; goto done;
            }
            LOG("[signed-image] unpack verification: regenerated shadow image identical to the signed container (%zu bytes)\n",
                (size_t)signed_image.shadow_size);
            signed_image.shadow=false;
            // Restore the kernel-validated signed pages for execution.
            vm_address_t target=(vm_address_t)guest.arena.executable;
            vm_prot_t current=VM_PROT_READ|VM_PROT_EXECUTE,maximum=current;
            kern_return_t result=vm_remap_new(mach_task_self(),&target,signed_image.shadow_size,0,
                VM_FLAGS_FIXED|VM_FLAGS_OVERWRITE,mach_task_self(),(vm_address_t)signed_image.image.bytes,false,&current,&maximum,VM_INHERIT_NONE);
            LOG("[signed-image] signed pages restored result=%d protection=%d\n",result,current);
            if (result!=KERN_SUCCESS || target!=(vm_address_t)guest.arena.executable ||
                !(current&VM_PROT_EXECUTE) || (current&VM_PROT_WRITE)) { LOG("[signed-image] restore failed\n"); ok=false; goto done; }
        }
        if (full_startup) {
            // Apple's ObjC SPI explicitly supports images created outside dyld.
            // Invoke after the client's unpacking initializer restores its code.
            LOG("[native] registering original ObjC image\n");
            if (!register_objc_image(path,(const struct mach_header *)guest.arena.executable)) { ok=false; goto done; }
            LOG("[native] ObjC image registration returned\n");
            for(uint64_t i=1;i<guest.image.initializer_count;i++) {
                uintptr_t function=(uintptr_t)gi_placed_initializer(&guest.image,guest.slide,i);
                if (!inside((void *)function,4) || (function&3)) { LOG("[native] invalid initializer %llu=%p\n",(unsigned long long)i,(void *)function); ok=false; goto done; }
                LOG("[native] initializer %llu preferred=%#llx native=%p\n",(unsigned long long)i,(unsigned long long)(function-guest.slide),(void *)function);
                ((void (*)(int,const char **,const char **,const char **))function)(argc,argv,env,apple);
                startup_count(i+1);
            }
            if (trace_guest) trace_segment_digests();
            if (trace_guest) {
                // What the application's own bundle says of its version, by both routes it can ask.
                NSString *byFoundation=[guest_bundle objectForInfoDictionaryKey:(__bridge NSString *)kCFBundleVersionKey];
                CFTypeRef byCore=guest_cf_bundle?CFBundleGetValueForInfoDictionaryKey(guest_cf_bundle,kCFBundleVersionKey):NULL;
                LOG("[native] bundle version: NSBundle=%s CFBundle=%s number=%u host=%s\n",byFoundation.description.UTF8String?:"(none)",
                    byCore?[(__bridge id)byCore description].UTF8String:"(none)",guest_cf_bundle?(unsigned)CFBundleGetVersionNumber(guest_cf_bundle):0,
                    [[NSBundle.mainBundle objectForInfoDictionaryKey:(__bridge NSString *)kCFBundleVersionKey] description].UTF8String?:"(none)");
            }
            LOG("[native] all %llu initializers returned; entering original main=%p\n",(unsigned long long)guest.image.initializer_count,(void *)(guest.image.entry+guest.slide));
            if([NSProcessInfo.processInfo.arguments containsObject:@"--sample-native"]) schedule_native_sample(mach_thread_self(),1);
            profile_main_thread(mach_thread_self());
            startup_begin("the app is running its own startup",0);
            // The second app runs the processes the first hands over, not a program of its own:
            // the first one here, as this app's own first program (its windows are the app's),
            // the run loop kept turning while it is awaited; later ones in slots.
#if TARGET_OS_IOS
            __block UIBackgroundTaskIdentifier handover_task=UIBackgroundTaskInvalid;
#endif
            if (getenv("TOLKARA_SLOT_HOST")) {
                // One finite owned test, not a background allowance for arbitrary guests.
                if ([NSProcessInfo.processInfo.arguments containsObject:@"--finite-handover-probe"]) {
#if TARGET_OS_IOS
                    if (![NSProcessInfo.processInfo.arguments containsObject:@"--app=mp-process-probe"] ||
                        ![@(guest.path) hasSuffix:@"MPTest/Wine/lib/wine/aarch64-unix/wine"] ||
                        UIApplication.sharedApplication.applicationState!=UIApplicationStateActive) {
                        LOG("[handover-probe] refused: expected owned profile in foreground\n"); ok=false; goto done;
                    }
                    handover_task=[UIApplication.sharedApplication beginBackgroundTaskWithName:@"Finite Wine handover validation"
                        expirationHandler:^{
                            LOG("[handover-probe] expired; ending owned diagnostic with exit 124\n");
                            if (handover_task!=UIBackgroundTaskInvalid)
                                [UIApplication.sharedApplication endBackgroundTask:handover_task];
                            _exit(124);
                        }];
                    if (handover_task==UIBackgroundTaskInvalid) {
                        LOG("[handover-probe] background allowance refused\n"); ok=false; goto done;
                    }
                    LOG("[handover-probe] finite background allowance started; no renewal\n");
#else
                    LOG("[handover-probe] requires iOS\n"); ok=false; goto done;
#endif
                }
                gr_serve_in_background();
                char **handed_argv=NULL, **handed_envp=NULL;
                while (!gr_take_first(&handed_argv,&handed_envp)) CFRunLoopRunInMode(kCFRunLoopDefaultMode,0.25,true);
                // This app's own settings (its profile, its rules) stay; the rest comes from the
                // first app, and the server connection is the one handed over.
                for (char **entry=handed_envp;entry && *entry;entry++) {
                    char *equals=strchr(*entry,'=');
                    if (!equals) continue;
                    char name[256]; size_t length=(size_t)(equals-*entry);
                    if (length>=sizeof name) continue;
                    memcpy(name,*entry,length); name[length]=0;
                    if (!getenv(name) || !strcmp(name,"WINESERVERSOCKET")) setenv(name,equals+1,1);
                }
                argc=0; while (handed_argv[argc]) argc++;
                handed_argv[0]=(char *)guest.path;  // the runtime's own executable, as at launch
                argv=(const char **)handed_argv;
                LOG("[native] slot host: entering main for %s\n",argc>1?argv[1]:argv[0]);
            }
            int result=((int (*)(int,const char **,const char **,const char **))(guest.image.entry+guest.slide))(argc,argv,env,apple);
#if TARGET_OS_IOS
            if (handover_task!=UIBackgroundTaskInvalid) {
                [UIApplication.sharedApplication endBackgroundTask:handover_task];
                handover_task=UIBackgroundTaskInvalid;
            }
#endif
            LOG("[native] original main returned %d\n",result);
            atomic_store(&main_result,result); atomic_store(&main_returned,true);
            ok=(result==0);
        }
    }
done:
    LOG("[native] result %s=%s\n",full_startup?"startup_return":"first_initializer",ok?"PASS":"FAIL");
    // Retain live mappings and library handles: initializer-created pointers and
    // worker threads may outlive this call. Only one guest per app process.
    host_debugger_guest_complete(ok);
    return ok;
}
