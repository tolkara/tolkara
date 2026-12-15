#include "GuestTLS.h"
#include <stdlib.h>
#include <string.h>
bool gt_create(GuestTLS *tls, const void *bytes, size_t size, size_t alignment,
               uintptr_t descriptors, size_t descriptors_size) {
    if (tls->initialized || !bytes || !size || size>16*1024*1024 || !alignment ||
        (alignment&(alignment-1)) || alignment>1024*1024 || descriptors_size%24 ||
        descriptors_size>UINTPTR_MAX-descriptors) return false;
    if (alignment<sizeof(void *)) alignment=sizeof(void *);
    GuestTLS staged={.size=size,.alignment=alignment,.descriptors=descriptors,.descriptors_size=descriptors_size};
    staged.bytes=malloc(size);
    if (!staged.bytes) return false;
    memcpy(staged.bytes,bytes,size);
    if (pthread_key_create(&staged.key,free)) { free(staged.bytes); return false; }
    staged.initialized=true; *tls=staged; return true;
}
void *gt_address(GuestTLS *tls, const uint64_t descriptor[3]) {
    uintptr_t address=(uintptr_t)descriptor;
    if (!tls->initialized || address<tls->descriptors || address-tls->descriptors>=tls->descriptors_size ||
        (address-tls->descriptors)%24 || descriptor[2]>=tls->size) return NULL;
    void *storage=pthread_getspecific(tls->key);
    if (!storage) {
        if (posix_memalign(&storage,tls->alignment,tls->size)) return NULL;
        memcpy(storage,tls->bytes,tls->size);
        if (pthread_setspecific(tls->key,storage)) { free(storage); return NULL; }
    }
    if (gt_short_path && descriptor[1]!=(GT_KEY_MARK<<32|(uint64_t)tls->key) && (uint64_t)tls->key<=UINT32_MAX)
        __atomic_store_n((uint64_t *)(uintptr_t)&descriptor[1],GT_KEY_MARK<<32|(uint64_t)tls->key,__ATOMIC_RELEASE);
    return (char *)storage+descriptor[2];
}
bool gt_short_path;
bool gt_register(GTImage *image, const char *name, const void *bytes, size_t size, size_t alignment,
                 uintptr_t descriptors, size_t descriptors_size) {
    if (!image || !descriptors_size || descriptors_size%24 || descriptors_size>UINTPTR_MAX-descriptors) return false;
    GTImage staged={.name=name,.descriptors=descriptors,.descriptors_size=descriptors_size};
    if (size && !gt_create(&staged.tls,bytes,size,alignment,descriptors,descriptors_size)) return false;
    *image=staged; return true;
}
void *gt_find(GTImage *images, size_t count, const uint64_t descriptor[3], const char **owner) {
    uintptr_t address=(uintptr_t)descriptor;
    if (owner) *owner=NULL;
    for (size_t i=0;i<count;i++) {
        if (address-images[i].descriptors>=images[i].descriptors_size) continue;
        if (owner) *owner=images[i].name;
        return gt_address(&images[i].tls,descriptor);
    }
    return NULL;
}
void gt_destroy(GuestTLS *tls) {
    if (tls->initialized) {
        free(pthread_getspecific(tls->key)); pthread_setspecific(tls->key,NULL);
        pthread_key_delete(tls->key); free(tls->bytes);
    }
    *tls=(GuestTLS){0};
}
