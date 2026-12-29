/* NOTE: only intrinsics that compile are declared, so that any other fails where it is used. */
#ifndef _IMMINTRIN_H_INCLUDED
#define _IMMINTRIN_H_INCLUDED

#include <emmintrin.h>
#include <smmintrin.h>
#include <tmmintrin.h>

/* NOTE: declared without `-mavx2` too, for the functions that ask for AVX2 with `target`. */
#include <avxintrin.h>

#include <avx2intrin.h>
#include <wmmintrin.h>

#define _mm256_clmulepi64_epi128(a, b, selector)                                                   \
    ((__m256i)__builtin_ia32_vpclmulqdq_v4di((__v4di)(__m256i)(a), (__v4di)(__m256i)(b),           \
                                             (int)(selector)))

static __inline__ unsigned long long __rdtsc(void) {
    unsigned int low;
    unsigned int high;

    __asm__ __volatile__("rdtsc" : "=a"(low), "=d"(high));

    return ((unsigned long long)high << 32) | low;
}

#endif
