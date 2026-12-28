#include <immintrin.h>
#include <stdio.h>

#define AVX2 __attribute__((target("avx2")))

static inline AVX2 __m256i mix(__m256i a, __m256i b) {
    return _mm256_xor_si256(_mm256_add_epi32(a, b), _mm256_srli_epi32(a, 7));
}

static AVX2 unsigned sum_wide(const unsigned *words, int count) {
    __m256i total = _mm256_set1_epi32(1);
    for (int i = 0; i + 8 <= count; i += 8) {
        total = mix(total, _mm256_loadu_si256((const __m256i *)(words + i)));
    }
    total = _mm256_permutevar8x32_epi32(total, _mm256_set_epi32(0, 1, 2, 3, 4, 5, 6, 7));
    unsigned lanes[8];
    _mm256_storeu_si256((__m256i *)lanes, total);
    unsigned result = 0;
    for (int i = 0; i < 8; i++) {
        result = result * 31 + lanes[i];
    }
    return result;
}

static unsigned sum_narrow(const unsigned *words, int count) {
    unsigned result = 0;
    for (int i = 0; i < count; i++) {
        result = result * 31 + words[i];
    }
    return result;
}

int main(void) {
    unsigned words[256];
    for (int i = 0; i < 256; i++) {
        words[i] = 2654435761u * (unsigned)(i + 1);
    }
    unsigned (*sum)(const unsigned *, int) = sum_narrow;
    if (__builtin_cpu_supports("avx2")) {
        sum = sum_wide;
    }
    printf("%08x %08x\n", sum(words, 256), sum_narrow(words, 256));
    return 0;
}
