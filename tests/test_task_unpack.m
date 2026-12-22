// The NSTask adapter's `ditto -x -k` against /usr/bin/ditto itself: the same
// archive unpacked by both must give the same tree (names, kinds, permissions,
// content, links, times), into new and into filled folders. Then what the
// adapter refuses where ditto is lax, and that every other command is still
// reported as not started. Runs on the Mac, where the adapter replaces
// NSTask's methods as it does on the iPad.
//
// TOLKARA_UNPACK_ARCHIVE names one more archive to hold against ditto (a real
// update, which is not ours to keep here).
#import <Foundation/Foundation.h>
#import "Unpack.h"
#import "zip_writer.h"
#include <spawn.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>

extern char **environ;
static NSString *work;
static time_t began;

static NSString *in_work(NSString *name) { return [work stringByAppendingPathComponent:name]; }

// The real tool, started without NSTask.
static int tool(NSArray<NSString *> *arguments) {
    char *argv[16] = {0};
    for (NSUInteger i = 0; i < arguments.count; i++) argv[i] = (char *)arguments[i].fileSystemRepresentation;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0);   // ditto's own complaints
    pid_t child;
    int status = 0;
    assert(!posix_spawn(&child, argv[0], &actions, NULL, argv, environ));
    posix_spawn_file_actions_destroy(&actions);
    assert(waitpid(child, &status, 0) == child);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128;
}

// The adapter: an NSTask as an application makes one.
static int task(NSArray<NSString *> *arguments, NSString *directory) {
    NSTask *made = [NSTask new];
    made.launchPath = arguments[0];
    made.arguments = [arguments subarrayWithRange:NSMakeRange(1, arguments.count - 1)];
    if (directory) made.currentDirectoryPath = directory;
    dispatch_semaphore_t handled = dispatch_semaphore_create(0);
    made.terminationHandler = ^(NSTask *ended) { assert(ended == made); dispatch_semaphore_signal(handled); };
    [made launch];
    [made waitUntilExit];
    assert(!made.isRunning && made.terminationReason == NSTaskTerminationReasonExit);
    assert(!dispatch_semaphore_wait(handled, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)));
    return made.terminationStatus;
}

static NSArray<NSString *> *listing(NSString *root) {
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *name in [NSFileManager.defaultManager enumeratorAtPath:root]) [names addObject:name];
    return [names sortedArrayUsingSelector:@selector(compare:)];
}

// A time set from the archive is the same in both; one that was not set is
// the moment of unpacking in both.
static bool same_time(struct timespec a, struct timespec b) {
    return a.tv_sec == b.tv_sec || (a.tv_sec >= began && b.tv_sec >= began);
}

// Nil when the two trees are the same, else the first difference.
static NSString *difference(NSString *a, NSString *b) {
    NSArray<NSString *> *names = listing(a), *others = listing(b);
    if (![names isEqual:others]) return [NSString stringWithFormat:@"names differ: %@ / %@", names, others];
    for (NSString *name in [names arrayByAddingObject:@""]) {
        NSString *first = [a stringByAppendingPathComponent:name], *second = [b stringByAppendingPathComponent:name];
        struct stat x, y;
        assert(!lstat(first.fileSystemRepresentation, &x) && !lstat(second.fileSystemRepresentation, &y));
        if (x.st_mode != y.st_mode) return [NSString stringWithFormat:@"%@: mode %o / %o", name, x.st_mode, y.st_mode];
        if (S_ISLNK(x.st_mode)) {
            char p[PATH_MAX] = {0}, q[PATH_MAX] = {0};
            assert(readlink(first.fileSystemRepresentation, p, sizeof p - 1) > 0 && readlink(second.fileSystemRepresentation, q, sizeof q - 1) > 0);
            if (strcmp(p, q)) return [NSString stringWithFormat:@"%@: link %s / %s", name, p, q];
            continue;
        }
        if (!same_time(x.st_mtimespec, y.st_mtimespec))
            return [NSString stringWithFormat:@"%@: changed %ld / %ld", name, (long)x.st_mtimespec.tv_sec, (long)y.st_mtimespec.tv_sec];
        if (S_ISREG(x.st_mode)) {
            if (!same_time(x.st_atimespec, y.st_atimespec))
                return [NSString stringWithFormat:@"%@: read %ld / %ld", name, (long)x.st_atimespec.tv_sec, (long)y.st_atimespec.tv_sec];
            // Read through a descriptor opened by the owner's right: the file may have no permissions.
            chmod(first.fileSystemRepresentation, 0600); chmod(second.fileSystemRepresentation, 0600);
            NSData *p = [NSData dataWithContentsOfFile:first], *q = [NSData dataWithContentsOfFile:second];
            chmod(first.fileSystemRepresentation, x.st_mode & 07777); chmod(second.fileSystemRepresentation, y.st_mode & 07777);
            struct timespec restore[2] = {x.st_atimespec, x.st_mtimespec}, restore2[2] = {y.st_atimespec, y.st_mtimespec};
            utimensat(AT_FDCWD, first.fileSystemRepresentation, restore, 0); utimensat(AT_FDCWD, second.fileSystemRepresentation, restore2, 0);
            if (!p || ![p isEqual:q]) return [NSString stringWithFormat:@"%@: content differs", name];
        }
    }
    return nil;
}

static void put(NSString *path, const char *text, mode_t mode) {
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    FILE *file = fopen(path.fileSystemRepresentation, "wb");
    assert(file && fwrite(text, 1, strlen(text), file) == strlen(text) && !fclose(file));
    assert(!chmod(path.fileSystemRepresentation, mode));
}
static void folder(NSString *path, mode_t mode) {
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:&error]) {
        fprintf(stderr, "%s: %s\n", path.UTF8String, error.description.UTF8String); abort();
    }
    assert(!chmod(path.fileSystemRepresentation, mode));
}
static void stamp(NSString *path, time_t when) {
    struct timespec times[2] = {{when, 0}, {when, 0}};
    assert(!utimensat(AT_FDCWD, path.fileSystemRepresentation, times, AT_SYMLINK_NOFOLLOW));
}
static NSString *archive_of(ZipWriter *writer, NSString *name) {
    zw_finish(writer);
    NSString *path = in_work(name);
    assert([[NSData dataWithBytes:writer->file.bytes length:writer->file.size] writeToFile:path atomically:NO]);
    zw_free(writer);
    return path;
}
static uint32_t dos(int year, int month, int day, int hour, int minute, int second) {
    return (uint32_t)((year - 1980) << 9 | month << 5 | day) << 16 | (uint32_t)(hour << 11 | minute << 5 | second / 2);
}

static unsigned serial;
// Unpacks `archive` with ditto and with the adapter into two folders that
// `fill` (if any) prepared alike. Both must end alike: the same status, and
// after a success the same tree.
static int both(NSString *archive, void (^fill)(NSString *root), const char *what) {
    NSString *reference = in_work([NSString stringWithFormat:@"ditto-%u", serial]), *ours = in_work([NSString stringWithFormat:@"ours-%u", serial]);
    serial++;
    if (fill) { fill(reference); fill(ours); }
    int expected = tool(@[@"/usr/bin/ditto", @"-x", @"-k", archive, reference]);
    int status = task(@[@"/usr/bin/ditto", @"-x", @"-k", archive, ours], nil);
    if (!!status != !!expected) { fprintf(stderr, "%s: ditto ended with %d, the adapter with %d\n", what, expected, status); exit(1); }
    NSString *differs = expected ? nil : difference(reference, ours);
    if (differs) { fprintf(stderr, "%s: %s\n", what, differs.UTF8String); exit(1); }
    assert(status == 0 || status == 1);
    return status;
}

// Refused by the adapter before anything is written (ditto unpacks these).
static void refused(NSString *archive, const char *what) {
    NSString *ours = in_work([NSString stringWithFormat:@"refused-%u", serial++]);
    int status = task(@[@"/usr/bin/ditto", @"-x", @"-k", archive, ours], nil);
    if (status != 1 || [NSFileManager.defaultManager fileExistsAtPath:ours]) { fprintf(stderr, "%s: not refused (status %d)\n", what, status); exit(1); }
}

int main(void) {
    @autoreleasepool {
        const char *temporary = getenv("TMPDIR");
        work = [@(temporary && *temporary ? temporary : "/tmp") stringByAppendingPathComponent:[NSString stringWithFormat:@"tolkara-task-unpack-%d", (int)getpid()]];
        // The same spelling ditto's own messages would use; also what the tests compare under.
        [NSFileManager.defaultManager removeItemAtPath:work error:NULL];
        folder(work, 0755);
        work = work.stringByResolvingSymlinksInPath;
        began = time(NULL);

        // An application as ditto archives one: programs, read-only files, an
        // empty folder and an empty file, links (to a file, a folder, nothing),
        // a name outside ASCII, old times in summer and winter.
        NSString *tree = in_work(@"made/Game.app");
        put([tree stringByAppendingPathComponent:@"Contents/MacOS/Game"], "#!/bin/sh\nexit 0\n", 0755);
        put([tree stringByAppendingPathComponent:@"Contents/Info.plist"], "<plist/>\n", 0644);
        put([tree stringByAppendingPathComponent:@"Contents/Resources/secret"], "s", 0600);
        put([tree stringByAppendingPathComponent:@"Contents/Resources/readonly"], "r", 0444);
        put([tree stringByAppendingPathComponent:@"Contents/Resources/empty"], "", 0644);
        put([tree stringByAppendingPathComponent:@"Contents/Resources/ünï cödé.txt"], "u", 0640);
        NSMutableData *large = [NSMutableData dataWithLength:700000];
        for (NSUInteger i = 0; i < large.length; i++) ((uint8_t *)large.mutableBytes)[i] = (uint8_t)(i * 7 + (i >> 8));
        assert([large writeToFile:[tree stringByAppendingPathComponent:@"Contents/Resources/large.bin"] atomically:NO]);
        folder([tree stringByAppendingPathComponent:@"Contents/Frameworks/Lib.framework/Versions/A"], 0755);
        put([tree stringByAppendingPathComponent:@"Contents/Frameworks/Lib.framework/Versions/A/Lib"], "lib", 0755);
        assert(!symlink("A", [tree stringByAppendingPathComponent:@"Contents/Frameworks/Lib.framework/Versions/Current"].fileSystemRepresentation));
        assert(!symlink("Versions/Current/Lib", [tree stringByAppendingPathComponent:@"Contents/Frameworks/Lib.framework/Lib"].fileSystemRepresentation));
        assert(!symlink("/nonexistent/place", [tree stringByAppendingPathComponent:@"Contents/Resources/dangling"].fileSystemRepresentation));
        folder([tree stringByAppendingPathComponent:@"Contents/Resources/none"], 0755);
        folder([tree stringByAppendingPathComponent:@"Contents/Resources/private"], 0700);
        put([tree stringByAppendingPathComponent:@"Contents/Resources/locked/inside"], "i", 0644);
        stamp([tree stringByAppendingPathComponent:@"Contents/Info.plist"], 1577930645);            // January 2020, an odd second
        stamp([tree stringByAppendingPathComponent:@"Contents/MacOS/Game"], 1593601445);             // July 2020
        stamp([tree stringByAppendingPathComponent:@"Contents/Resources/none"], 1500000001);
        stamp([tree stringByAppendingPathComponent:@"Contents/Frameworks/Lib.framework/Lib"], 1400000000);   // a link's time is not kept
        stamp([tree stringByAppendingPathComponent:@"Contents/Resources/locked"], 1300000000);
        assert(!chmod([tree stringByAppendingPathComponent:@"Contents/Resources/locked"].fileSystemRepresentation, 0555));
        stamp([tree stringByAppendingPathComponent:@"Contents"], 1200000000);
        NSString *application = in_work(@"application.zip"), *contents = in_work(@"contents.zip");
        // --norsrc: no AppleDouble entries for the attributes this Mac puts on new files.
        assert(!tool(@[@"/usr/bin/ditto", @"-c", @"-k", @"--norsrc", @"--keepParent", tree, application]));
        assert(!tool(@[@"/usr/bin/ditto", @"-c", @"-k", @"--norsrc", tree, contents]));
        assert(both(application, nil, "an application into a new folder") == 0);
        assert(both(contents, nil, "its contents into a new folder") == 0);
        mode_t usual = umask(027);
        assert(both(application, nil, "with another umask") == 0);
        umask(usual);

        // Over an older copy: files are replaced (one of them read-only, one a
        // link), others stay, folders take the archive's permissions.
        void (^older)(NSString *) = ^(NSString *root) {
            NSString *old = [root stringByAppendingPathComponent:@"Game.app"];
            put([old stringByAppendingPathComponent:@"Contents/MacOS/Game"], "old program, longer than the new one\n", 0555);
            put([old stringByAppendingPathComponent:@"Contents/Resources/readonly"], "old", 0444);
            put([old stringByAppendingPathComponent:@"Contents/Resources/kept"], "kept", 0600);
            put([old stringByAppendingPathComponent:@"elsewhere"], "target", 0644);
            assert(!symlink("../../elsewhere", [old stringByAppendingPathComponent:@"Contents/Resources/secret"].fileSystemRepresentation));
            put([old stringByAppendingPathComponent:@"Contents/Resources/dangling"], "was a file", 0644);
            folder([old stringByAppendingPathComponent:@"Contents/Frameworks/Lib.framework/Versions"], 0755);
            assert(!symlink("B", [old stringByAppendingPathComponent:@"Contents/Frameworks/Lib.framework/Versions/Current"].fileSystemRepresentation));
            folder([old stringByAppendingPathComponent:@"Contents/Resources/private"], 0755);
            stamp([old stringByAppendingPathComponent:@"Contents/Resources/private"], 1100000000);
            put([root stringByAppendingPathComponent:@"Content.ggpk"], "data", 0644);
            stamp([root stringByAppendingPathComponent:@"Content.ggpk"], 1000000000);
        };
        assert(both(application, older, "over an older copy") == 0);
        assert([[NSString stringWithContentsOfFile:in_work(@"ours-3/Game.app/elsewhere") encoding:NSUTF8StringEncoding error:NULL] isEqual:@"target"]);

        // Made by hand: what an archive from elsewhere can hold.
        ZipWriter writer = {0};
        zw_stamp = dos(2019, 5, 6, 7, 8, 10);   // summer
        zw_add(&writer, "d/", "", 0, 0, S_IFDIR | 0700);
        zw_add(&writer, "d/suid", "x", 1, 1, S_IFREG | 04755);
        zw_add(&writer, "d/sticky/", "", 0, 0, S_IFDIR | 01777);
        zw_add(&writer, "d/writeonly", "y", 1, 0, S_IFREG | 0222);
        zw_add(&writer, "d/nobits", "y", 1, 0, S_IFREG);
        zw_add(&writer, "d/nobitsdir/", "", 0, 0, S_IFDIR);
        zw_add(&writer, "implied/deep/file", "z", 1, 1, S_IFREG | 0640);
        zw_stamp = dos(2019, 12, 6, 23, 59, 58);   // winter
        zw_add(&writer, "notunix.txt", "dos", 3, 0, 0);
        zw_add(&writer, "notunixdir/", "", 0, 0, 0);
        zw_add(&writer, "notype", "q", 1, 0, 0755);
        zw_add(&writer, "old/", "", 0, 0, S_IFDIR | 0755);
        zw_add(&writer, "old/child", "c", 1, 0, S_IFREG | 0644);
        zw_add(&writer, "link", "old/child", 9, 0, S_IFLNK | 0777);
        zw_add(&writer, "packedlink", "old", 3, 1, S_IFLNK | 0755);
        zw_add(&writer, "a/./b", "2", 1, 0, S_IFREG | 0644);
        zw_add(&writer, "x//y", "2", 1, 0, S_IFREG | 0644);
        zw_add(&writer, "/rooted/file", "2", 1, 0, S_IFREG | 0644);
        zw_add(&writer, "twice", "first", 5, 0, S_IFREG | 0644);
        zw_add(&writer, "twice", "second", 6, 0, S_IFREG | 0600);
        zw_stamp = 0;   // no date at all
        zw_add(&writer, "undated", "u", 1, 0, S_IFREG | 0644);
        NSString *made = archive_of(&writer, @"made.zip");
        assert(both(made, nil, "an archive made by hand") == 0);
        usual = umask(027);
        assert(both(made, nil, "an archive made by hand, another umask") == 0);
        umask(usual);
        assert(both(made, ^(NSString *root) {
            folder([root stringByAppendingPathComponent:@"d"], 0755);
            stamp([root stringByAppendingPathComponent:@"d"], 1100000000);
            folder([root stringByAppendingPathComponent:@"old"], 0700);
            put([root stringByAppendingPathComponent:@"link"], "file", 0644);
            assert(!symlink("nowhere", [root stringByAppendingPathComponent:@"notype"].fileSystemRepresentation));
        }, "an archive made by hand, into a filled folder") == 0);

        // What neither can do ends with a failure in both.
        struct { const char *name; mode_t mode; void (^fill)(NSString *); const char *what; } clashes[] = {
            {"thing", S_IFREG | 0644, ^(NSString *root) { folder([root stringByAppendingPathComponent:@"thing"], 0755); }, "a file where a folder is"},
            {"thing", S_IFLNK | 0777, ^(NSString *root) { folder([root stringByAppendingPathComponent:@"thing"], 0755); }, "a link where a folder is"},
            {"thing/", S_IFDIR | 0755, ^(NSString *root) { put([root stringByAppendingPathComponent:@"thing"], "f", 0644); }, "a folder where a file is"},
            {"thing/", S_IFDIR | 0755, ^(NSString *root) {
                folder([root stringByAppendingPathComponent:@"real"], 0755);
                assert(!symlink("real", [root stringByAppendingPathComponent:@"thing"].fileSystemRepresentation)); }, "a folder where a link to one is"},
            {"shut/file", S_IFREG | 0644, ^(NSString *root) { folder([root stringByAppendingPathComponent:@"shut"], 0555); }, "a file in a folder without write permission"},
        };
        for (size_t i = 0; i < sizeof clashes / sizeof *clashes; i++) {
            ZipWriter clash = {0};
            zw_stamp = dos(2020, 1, 1, 0, 0, 0);
            zw_add(&clash, clashes[i].name, "target", 6, 0, clashes[i].mode);
            assert(both(archive_of(&clash, @"clash.zip"), clashes[i].fill, clashes[i].what) == 1);
        }
        assert(both(in_work(@"missing.zip"), nil, "no archive") == 1);
        assert(both(tree, nil, "a folder as the archive") == 1);
        put(in_work(@"text.zip"), "this is not an archive, whatever its name says\n", 0644);
        assert(both(in_work(@"text.zip"), nil, "a text file as the archive") == 1);

        // Stricter than ditto, and nothing written.
        const char *names[] = {"../outside", "in/../../outside", "..", "dir/._file", "._top", "__MACOSX/dir/._file", "pipe"};
        for (size_t i = 0; i < sizeof names / sizeof *names; i++) {
            ZipWriter strict = {0};
            zw_add(&strict, "fine", "1", 1, 0, S_IFREG | 0644);
            zw_add(&strict, names[i], "2", 1, 0, strcmp(names[i], "pipe") ? S_IFREG | 0644 : S_IFIFO | 0644);
            refused(archive_of(&strict, @"strict.zip"), names[i]);
        }
        assert(![NSFileManager.defaultManager fileExistsAtPath:in_work(@"outside")]);
        // Content that does not match its checksum: the file does not appear, an earlier one stays.
        ZipWriter damaged = {0};
        zw_add(&damaged, "good", "good", 4, 0, S_IFREG | 0644);
        zw_add(&damaged, "bad", "abcdefgh", 8, 0, S_IFREG | 0644);
        zw_finish(&damaged);
        uint8_t *content = memmem(damaged.file.bytes, damaged.file.size, "abcdefgh", 8);
        assert(content);
        content[3] ^= 0x20;
        assert([[NSData dataWithBytes:damaged.file.bytes length:damaged.file.size] writeToFile:in_work(@"damaged.zip") atomically:NO]);
        zw_free(&damaged);
        put(in_work(@"damaged/bad"), "before", 0644);
        assert(task(@[@"/usr/bin/ditto", @"-x", @"-k", in_work(@"damaged.zip"), in_work(@"damaged")], nil) == 1);
        assert([[NSString stringWithContentsOfFile:in_work(@"damaged/bad") encoding:NSUTF8StringEncoding error:NULL] isEqual:@"before"]);
        assert([[NSString stringWithContentsOfFile:in_work(@"damaged/good") encoding:NSUTF8StringEncoding error:NULL] isEqual:@"good"]);
        assert([listing(in_work(@"damaged")) isEqual:(@[@"bad", @"good"])]);   // nothing of ours left behind
        char reason[256];
        assert(AKUnpackZip(in_work(@"damaged.zip").fileSystemRepresentation, in_work(@"damaged").fileSystemRepresentation, reason, sizeof reason) == 1);
        assert(strstr(reason, "bad: damaged"));

        // As Path of Exile 2's updater asks: the archive by its full path, the
        // folder as "." in the task's working directory, and the file that is
        // replaced in use (mapped, as the running application's executable is).
        NSString *game = in_work(@"game");
        put([game stringByAppendingPathComponent:@"Game.app/Contents/MacOS/Game"], "the running program\n", 0755);
        int running = open([game stringByAppendingPathComponent:@"Game.app/Contents/MacOS/Game"].fileSystemRepresentation, O_RDONLY);
        const char *mapped = mmap(NULL, 20, PROT_READ, MAP_PRIVATE, running, 0);
        assert(running >= 0 && mapped != MAP_FAILED);
        assert(task(@[@"/usr/bin/ditto", @"-x", @"-k", application, @"."], game) == 0);
        assert(!memcmp(mapped, "the running program\n", 20));
        munmap((void *)mapped, 20); close(running);
        put(in_work(@"game-ditto/Game.app/Contents/MacOS/Game"), "the running program\n", 0755);
        assert(!tool(@[@"/usr/bin/ditto", @"-x", @"-k", application, in_work(@"game-ditto")]));
        NSString *differs = difference(in_work(@"game-ditto"), game);
        if (differs) { fprintf(stderr, "into the working directory: %s\n", differs.UTF8String); return 1; }
        // -k before -x, a relative archive, and the process's own directory when the task has none.
        assert(chdir(work.fileSystemRepresentation) == 0);
        assert(task(@[@"/usr/bin/ditto", @"-k", @"-x", @"application.zip", @"relative"], nil) == 0);
        differs = difference(in_work(@"ditto-0"), in_work(@"relative"));
        if (differs) { fprintf(stderr, "relative paths: %s\n", differs.UTF8String); return 1; }

        // Everything else is a program that could not be started.
        assert(task(@[@"/usr/bin/ditto", @"-c", @"-k", tree, in_work(@"never.zip")], nil) == 127);
        assert(task(@[@"/usr/bin/ditto", @"-x", @"-k", @"--rsrc", application, in_work(@"never")], nil) == 127);
        assert(task(@[@"/usr/bin/ditto", @"-x", application, in_work(@"never")], nil) == 127);
        assert(task(@[@"/usr/bin/ditto", @"-x", @"-k", application], nil) == 127);
        assert(task(@[@"/usr/bin/unzip", application, @"-d", in_work(@"never")], nil) == 127);
        assert(task(@[@"/bin/sh", @"-c", @"exit 0"], nil) == 127);
        assert(![NSFileManager.defaultManager fileExistsAtPath:in_work(@"never")] && ![NSFileManager.defaultManager fileExistsAtPath:in_work(@"never.zip")]);
        NSTask *other = [NSTask new];
        other.executableURL = [NSURL fileURLWithPath:@"/bin/ls"];
        NSError *error = nil;
        assert(![other launchAndReturnError:&error] && error && other.terminationStatus == 127 && !other.isRunning);
        // The modern spelling, with a pipe whose end the reader waits for.
        NSTask *modern = [NSTask new];
        modern.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
        modern.arguments = @[@"-x", @"-k", application, @"modern"];
        modern.currentDirectoryURL = [NSURL fileURLWithPath:work];
        NSPipe *output = [NSPipe pipe];
        modern.standardOutput = output; modern.standardError = output;
        assert([modern launchAndReturnError:&error]);
        assert([output.fileHandleForReading readDataToEndOfFile].length == 0);
        [modern waitUntilExit];
        assert(modern.terminationStatus == 0 && !difference(in_work(@"ditto-0"), in_work(@"modern")));

        const char *real = getenv("TOLKARA_UNPACK_ARCHIVE");
        if (real && *real) {
            assert(both(@(real), nil, "TOLKARA_UNPACK_ARCHIVE") == 0);
            printf("%s: unpacked the same as by ditto (%lu entries in the tree)\n", real,
                   (unsigned long)listing(in_work([NSString stringWithFormat:@"ours-%u", serial - 1])).count);
        }

        // Folders without permissions would keep the tree from being removed.
        for (NSString *name in [NSFileManager.defaultManager enumeratorAtPath:work]) {
            struct stat status;
            NSString *path = in_work(name);
            if (!lstat(path.fileSystemRepresentation, &status) && S_ISDIR(status.st_mode)) chmod(path.fileSystemRepresentation, 0755);
        }
        [NSFileManager.defaultManager removeItemAtPath:work error:NULL];
        puts("test_task_unpack: ok");
    }
    return 0;
}
