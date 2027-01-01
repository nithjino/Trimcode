#pragma once

#include <fontconfig/fontconfig.h>
#include <pango/pangocairo.h>
#include <sys/statfs.h>

// GNU extensions that Swift's Glibc module leaves out.
extern int pipe2(int descriptors[2], int flags);
extern int renameat2(int oldDirectory, const char *oldPath, int newDirectory, const char *newPath, unsigned int flags);
static const unsigned int renameNoReplace = 1; // RENAME_NOREPLACE
static const long utimeOmit = (1L << 30) - 2L; // UTIME_OMIT
