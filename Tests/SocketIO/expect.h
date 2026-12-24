/* A check that shows what it found and the last error of a system call. */
#ifndef __EXPECT_H__
#define __EXPECT_H__

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define expect(found, wanted)                                                  \
    expect_number (found, wanted, #found, __FILE__, __LINE__)
#define expect_text(found, wanted)                                             \
    expect_string (found, wanted, #found, __FILE__, __LINE__)

static inline void
expect_number (long long found, long long wanted, const char *text,
               const char *file, int line)
{
    if (found == wanted)
        return;
    fprintf (stderr, "%s:%d: %s is %lld, expected %lld (last error: %s)\n",
             file, line, text, found, wanted, strerror (errno));
    abort ();
}

static inline void
expect_string (const char *found, const char *wanted, const char *text,
               const char *file, int line)
{
    if (!strcmp (found, wanted))
        return;
    fprintf (stderr, "%s:%d: %s is %s, expected %s\n", file, line, text, found,
             wanted);
    abort ();
}

#endif /* __EXPECT_H__ */
