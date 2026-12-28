/* NOTE: only intrinsics that compile are declared, so that any other fails where it is used. */
#ifndef _IMMINTRIN_H_INCLUDED
#define _IMMINTRIN_H_INCLUDED

#include <emmintrin.h>
#include <smmintrin.h>
#include <tmmintrin.h>

/* NOTE: declared without `-mavx2` too, for the functions that ask for AVX2 with `target`. */
#include <avxintrin.h>

#include <avx2intrin.h>

static __inline__ unsigned long long __rdtsc(void) {
    unsigned int low;
    unsigned int high;

    __asm__ __volatile__("rdtsc" : "=a"(low), "=d"(high));

    return ((unsigned long long)high << 32) | low;
}

#endif
