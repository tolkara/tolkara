// `ditto -x -k archive folder` inside this process (Unpack.h). What ditto does
// with each kind of entry was measured on macOS 27 with archives made by ditto,
// by zip and by hand; tests/test_task_unpack.m holds this against /usr/bin/ditto.
#include "Unpack.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <sys/stat.h>
#include <time.h>
// The launcher's ZIP reader, private to this library.
#pragma GCC visibility push(hidden)
#include "../../launcher/Download/ZipArchive.c"
#pragma GCC visibility pop

enum { KIND_FILE, KIND_FOLDER, KIND_LINK, KIND_OTHER };

// A folder the archive names: its permissions and time are set when everything
// is in it, so a folder without write permission can still be filled.
typedef struct { char *path; mode_t mode; bool created; struct timespec times[2]; } Folder;

typedef struct {
    int root;
    char *reason; size_t reason_size;
    Folder *folders; size_t folder_count, folder_capacity;
    unsigned temporary;
} Unpack;

static int fail(Unpack *unpack, const char *format, ...) __attribute__((format(printf, 2, 3)));
static int fail(Unpack *unpack, const char *format, ...) {
    if (unpack->reason && unpack->reason_size && !unpack->reason[0]) {
        va_list arguments;
        va_start(arguments, format);
        vsnprintf(unpack->reason, unpack->reason_size, format, arguments);
        va_end(arguments);
    }
    return 1;
}

static int entry_kind(const ZAEntry *entry) {
    mode_t type = entry->mode & S_IFMT;
    if (type == S_IFLNK) return KIND_LINK;
    if (type == S_IFDIR || entry->name[entry->name_length - 1] == '/') return KIND_FOLDER;
    return type == S_IFREG || !type ? KIND_FILE : KIND_OTHER;
}

// ditto keeps the nine permission bits of an entry that states its type and has
// any; everything else gets what a new file or folder has by default.
static mode_t entry_permissions(const ZAEntry *entry, int kind) {
    mode_t type = entry->mode & S_IFMT, bits = entry->mode & 0777;
    if (kind == KIND_FOLDER) return type == S_IFDIR && bits ? bits : 0755;
    return type == S_IFREG && bits ? bits : 0644;
}

// When the entry was last read and changed. ditto takes both from the Unix
// field (0x5855) among the extra fields of the entry's own header, which is
// where ditto and zip put them; without one, both are the MS-DOS time, read as
// local standard time whatever the season and whatever the numbers.
static void entry_times(const ZAArchive *archive, const ZAEntry *entry, struct timespec times[2]) {
    uint8_t header[LOCAL_HEADER];
    uint8_t *extra = NULL;
    size_t length = 0;
    if (read_at(archive->fd, entry->offset, header, sizeof header) && le32(header) == 0x04034b50 && (length = le16(header + 28)) &&
        (extra = malloc(length)) && !read_at(archive->fd, (uint64_t)entry->offset + LOCAL_HEADER + le16(header + 26), extra, length)) length = 0;
    bool found = false;
    for (size_t at = 0; extra && !found && at + 4 <= length;) {
        size_t size = le16(extra + at + 2);
        if (size > length - at - 4) break;
        if (le16(extra + at) == 0x5855 && size >= 8) {
            times[0] = (struct timespec){(time_t)(int32_t)le32(extra + at + 4), 0};
            times[1] = (struct timespec){(time_t)(int32_t)le32(extra + at + 8), 0};
            found = true;
        }
        at += 4 + size;
    }
    free(extra);
    if (found) return;
    struct tm parts = {.tm_year = (entry->date >> 9) + 80, .tm_mon = ((entry->date >> 5) & 15) - 1, .tm_mday = entry->date & 31,
                       .tm_hour = entry->time >> 11, .tm_min = (entry->time >> 5) & 63, .tm_sec = (entry->time & 31) * 2, .tm_isdst = 0};
    times[0] = times[1] = (struct timespec){mktime(&parts), 0};
}

// The entry's name as a path below the destination: no empty or "." parts, no
// slash at either end (ditto reads "/a//./b/" as "a/b"). False for a ".." part
// or one longer than a file name can be. An empty result is the destination.
static bool entry_path(const ZAEntry *entry, char out[ZA_MAX_NAME + 1]) {
    size_t made = 0;
    for (size_t at = 0; at < entry->name_length;) {
        size_t end = at;
        while (end < entry->name_length && entry->name[end] != '/') end++;
        size_t length = end - at;
        if (length == 2 && !memcmp(entry->name + at, "..", 2)) return false;
        if (length > NAME_MAX) return false;
        if (length && !(length == 1 && entry->name[at] == '.')) {
            if (made) out[made++] = '/';
            memcpy(out + made, entry->name + at, length);
            made += length;
        }
        at = end + 1;
    }
    out[made] = 0;
    return true;
}

// AppleDouble: "._name" beside a file, or anything under "__MACOSX".
static bool apple_double(const char *path) {
    if (!strncmp(path, "__MACOSX", 8) && (!path[8] || path[8] == '/')) return true;
    for (const char *part = path; part; part = strchr(part, '/')) {
        if (*part == '/') part++;
        if (part[0] == '.' && part[1] == '_') return true;
    }
    return false;
}

// The folder that holds the last part of `path`, opened; missing folders on the
// way are made as mkdir makes them. No part may be a symbolic link. -1 with errno.
static int open_parent(Unpack *unpack, const char *path, const char **leaf) {
    int folder = fcntl(unpack->root, F_DUPFD_CLOEXEC, 0);
    const char *part = path;
    for (const char *slash; folder >= 0 && (slash = strchr(part, '/')); part = slash + 1) {
        char name[NAME_MAX + 1];
        memcpy(name, part, (size_t)(slash - part));
        name[slash - part] = 0;
        int next = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (next < 0 && errno == ENOENT && (!mkdirat(folder, name, 0777) || errno == EEXIST))
            next = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        int error = errno;
        close(folder);
        errno = error;
        folder = next;
    }
    *leaf = part;
    return folder;
}

static void temporary_name(Unpack *unpack, char out[64]) {
    snprintf(out, 64, ".ak-unpack-%d-%u", (int)getpid(), unpack->temporary++);
}

static int unpack_folder(Unpack *unpack, const ZAArchive *archive, const ZAEntry *entry, const char *path) {
    if (!*path) return 0;   // the destination itself
    const char *leaf;
    int parent = open_parent(unpack, path, &leaf);
    if (parent < 0) return fail(unpack, "%s: %s", path, strerror(errno));
    bool created = !mkdirat(parent, leaf, 0777);
    int error = errno;
    struct stat status;
    if (!created && (error != EEXIST || fstatat(parent, leaf, &status, AT_SYMLINK_NOFOLLOW) || !S_ISDIR(status.st_mode))) {
        close(parent);
        return fail(unpack, "%s: %s", path, strerror(error == EEXIST ? ENOTDIR : error));
    }
    close(parent);
    if (unpack->folder_count == unpack->folder_capacity) {
        size_t capacity = unpack->folder_capacity ? unpack->folder_capacity * 2 : 64;
        Folder *folders = realloc(unpack->folders, capacity * sizeof *folders);
        if (!folders) return fail(unpack, "%s: out of memory", path);
        unpack->folders = folders; unpack->folder_capacity = capacity;
    }
    Folder *folder = &unpack->folders[unpack->folder_count];
    *folder = (Folder){.path = strdup(path), .mode = entry_permissions(entry, KIND_FOLDER), .created = created};
    if (!folder->path) return fail(unpack, "%s: out of memory", path);
    entry_times(archive, entry, folder->times);
    unpack->folder_count++;
    return 0;
}

typedef struct { int fd; int error; } FileSink;
static bool to_file(void *context, const uint8_t *bytes, size_t length) {
    FileSink *sink = context;
    while (length) {
        ssize_t wrote = write(sink->fd, bytes, length);
        if (wrote < 0 && errno == EINTR) continue;
        if (wrote <= 0) { sink->error = wrote ? errno : EIO; return false; }
        bytes += wrote; length -= (size_t)wrote;
    }
    return true;
}

static int unpack_file(Unpack *unpack, const ZAArchive *archive, uint32_t index, const char *path) {
    const ZAEntry *entry = &archive->entries[index];
    const char *leaf;
    int parent = open_parent(unpack, path, &leaf);
    if (parent < 0) return fail(unpack, "%s: %s", path, strerror(errno));
    char temporary[64];
    temporary_name(unpack, temporary);
    unlinkat(parent, temporary, 0);
    FileSink sink = {openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600), 0};
    int failed = 0;
    if (sink.fd < 0) failed = fail(unpack, "%s: %s", path, strerror(errno));
    else {
        if (!za_extract(archive, index, to_file, &sink))
            failed = sink.error ? fail(unpack, "%s: %s", path, strerror(sink.error)) : fail(unpack, "%s: damaged in the archive", path);
        struct timespec times[2];
        entry_times(archive, entry, times);
        if (!failed && fchmod(sink.fd, entry_permissions(entry, KIND_FILE))) failed = fail(unpack, "%s: %s", path, strerror(errno));
        if (!failed && futimens(sink.fd, times)) failed = fail(unpack, "%s: %s", path, strerror(errno));
        if (close(sink.fd) && !failed) failed = fail(unpack, "%s: %s", path, strerror(errno));
        // Over what was there: another file or a link is replaced, a folder is not.
        if (!failed && renameat(parent, temporary, parent, leaf)) failed = fail(unpack, "%s: %s", path, strerror(errno));
        if (failed) unlinkat(parent, temporary, 0);
    }
    close(parent);
    return failed;
}

typedef struct { char text[PATH_MAX]; size_t length; } LinkSink;
static bool to_link(void *context, const uint8_t *bytes, size_t length) {
    LinkSink *sink = context;
    if (length >= sizeof sink->text - sink->length) return false;
    memcpy(sink->text + sink->length, bytes, length);
    sink->length += length;
    return true;
}

// A symbolic link: the entry's content is where it points. Its permissions are
// those every new link gets, and its time is when it was unpacked, as with ditto.
static int unpack_link(Unpack *unpack, const ZAArchive *archive, uint32_t index, const char *path) {
    LinkSink sink = {.length = 0};
    if (!za_extract(archive, index, to_link, &sink) || !sink.length || memchr(sink.text, 0, sink.length))
        return fail(unpack, "%s: damaged in the archive", path);
    sink.text[sink.length] = 0;
    const char *leaf;
    int parent = open_parent(unpack, path, &leaf);
    if (parent < 0) return fail(unpack, "%s: %s", path, strerror(errno));
    char temporary[64];
    temporary_name(unpack, temporary);
    unlinkat(parent, temporary, 0);
    int failed = 0;
    if (symlinkat(sink.text, parent, temporary)) failed = fail(unpack, "%s: %s", path, strerror(errno));
    else if (renameat(parent, temporary, parent, leaf)) {
        failed = fail(unpack, "%s: %s", path, strerror(errno));
        unlinkat(parent, temporary, 0);
    }
    close(parent);
    return failed;
}

// Opens the destination, making it and the folders above it when missing.
static int open_destination(const char *destination) {
    int root = open(destination, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (root >= 0 || errno != ENOENT) return root;
    char *path = strdup(destination);
    if (!path) { errno = ENOMEM; return -1; }
    for (char *at = path + 1; ; at++) {
        if (*at && *at != '/') continue;
        char kept = *at;
        *at = 0;
        if (mkdir(path, 0777) && errno != EEXIST && errno != EISDIR) { int error = errno; free(path); errno = error; return -1; }
        *at = kept;
        if (!kept) break;
    }
    free(path);
    return open(destination, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
}

int AKUnpackZip(const char *archive_path, const char *destination, char *reason, size_t reason_size) {
    Unpack unpack = {.root = -1, .reason = reason, .reason_size = reason_size};
    if (reason && reason_size) reason[0] = 0;
    if (!archive_path || !destination || !*destination) return fail(&unpack, "no archive or destination");
    ZAArchive archive;
    if (!za_open(&archive, archive_path)) return fail(&unpack, "%s: not a ZIP archive this can read", archive_path);
    char path[ZA_MAX_NAME + 1];
    int failed = 0;
    // Everything that is refused is refused before the destination is touched.
    for (uint32_t i = 0; !failed && i < archive.count; i++) {
        const ZAEntry *entry = &archive.entries[i];
        int kind = entry_kind(entry);
        if (!entry_path(entry, path)) failed = fail(&unpack, "%.*s: a name that leaves the destination", (int)entry->name_length, entry->name);
        else if (apple_double(path)) failed = fail(&unpack, "%s: extended attributes (AppleDouble) are not unpacked", path);
        else if (kind == KIND_OTHER) failed = fail(&unpack, "%s: not a file, folder or link", path);
        else if (kind != KIND_FOLDER && !*path) failed = fail(&unpack, "%.*s: no name", (int)entry->name_length, entry->name);
        else if (kind == KIND_LINK && (!entry->size || entry->size >= PATH_MAX)) failed = fail(&unpack, "%s: not a link", path);
    }
    if (!failed && (unpack.root = open_destination(destination)) < 0) failed = fail(&unpack, "%s: %s", destination, strerror(errno));
    for (uint32_t i = 0; !failed && i < archive.count; i++) {
        const ZAEntry *entry = &archive.entries[i];
        entry_path(entry, path);
        switch (entry_kind(entry)) {
            case KIND_FOLDER: failed = unpack_folder(&unpack, &archive, entry, path); break;
            case KIND_LINK: failed = unpack_link(&unpack, &archive, i, path); break;
            default: failed = unpack_file(&unpack, &archive, i, path); break;
        }
    }
    // Innermost first: a folder that loses its permissions no longer lets its folders be reached.
    for (size_t i = unpack.folder_count; i-- > 0;) {
        Folder *folder = &unpack.folders[i];
        if (fchmodat(unpack.root, folder->path, folder->mode, 0) && !failed) failed = fail(&unpack, "%s: %s", folder->path, strerror(errno));
        if (folder->created && utimensat(unpack.root, folder->path, folder->times, 0) && !failed)
            failed = fail(&unpack, "%s: %s", folder->path, strerror(errno));
        free(folder->path);
    }
    free(unpack.folders);
    if (unpack.root >= 0) close(unpack.root);
    za_close(&archive);
    return failed;
}
