// Unpacking a ZIP archive into a folder the way `/usr/bin/ditto -x -k` does,
// inside this process: an iPad app cannot start ditto (Tasks.m).
#pragma once
#include <stddef.h>

// Unpacks `archive` into the folder `destination`, which is made when it is
// missing. 0 when everything was unpacked; otherwise 1, ditto's status for a
// failure, with the reason in `reason`. For an archive ditto unpacks without
// complaint the result is the same tree: the same files, folders and links,
// permissions and modification times. It is stricter where ditto is lax:
//  - an entry whose content does not match its CRC-32 fails (ditto writes it);
//  - a name with ".." fails before anything is written (ditto drops the "..");
//  - no folder is entered through a symbolic link;
//  - AppleDouble entries ("._name", "__MACOSX/": extended attributes and
//    resource forks), ZIP64 and entries that are not a file, folder or link
//    fail before anything is written.
// A file is written beside its place and renamed over what was there, so a
// file that is in use (the running application's own executable) keeps its
// content for whoever has it open. Memory use does not grow with the archive.
int AKUnpackZip(const char *archive, const char *destination, char *reason, size_t reason_size);
