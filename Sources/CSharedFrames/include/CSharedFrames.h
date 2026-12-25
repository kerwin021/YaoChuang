#pragma once
#include <sys/mman.h>
#include <fcntl.h>

// Darwin declares shm_open variadic and Swift cannot call it directly.
static inline int yc_create_shared_frames(const char *name) {
    return shm_open(name,O_RDWR | O_CREAT | O_EXCL,0600);
}
