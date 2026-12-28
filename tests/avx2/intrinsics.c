// NOTE: every intrinsic of `avxintrin.h` and `avx2intrin.h` and the SSE ones that reach the same\n// builtins, on random inputs.
#include <immintrin.h>
int printf(const char *format, ...);

static unsigned long long state = 0x9e3779b97f4a7c15ULL;

static unsigned long long next(void) {
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}

static __m256i vi[3];
static __m256 vf[3];
static __m256d vd[3];
static __m128i xi[3];
static __m128 xf[3];
static __m128d xd[3];
static unsigned long long si;
static unsigned long long in[32];
static float fin[8];
static double din[4];
static _Alignas(32) unsigned char buffer[1024];
static _Alignas(32) unsigned char scratch[96];

// NOTE: values at the edges of the integer and floating point ranges turn up often.
static unsigned long long word(void) {
    static const unsigned long long edges[] = {
        0, ~0ULL, 0x8000000080000000ULL, 0x7fffffff7fffffffULL, 0x8000800080008000ULL,
        0x7fff7fff7fff7fffULL, 0x8080808080808080ULL, 0x7f7f7f7f7f7f7f7fULL, 0x0100010001000100ULL,
    };
    unsigned long long pick = next();
    return pick % 4 == 0 ? edges[pick / 4 % 9] : next();
}

static float single(void) {
    static const float edges[] = {0.0f, -0.0f, 1.0f, -1.0f, 2.5f, -2.5f, 0.5f, 1e30f, -1e30f, 3e9f};
    unsigned long long pick = next();
    if (pick % 16 == 0) {
        return __builtin_nanf("");
    }
    if (pick % 16 == 1) {
        return pick & 16 ? __builtin_inff() : -__builtin_inff();
    }
    if (pick % 4 == 0) {
        return edges[pick / 4 % 10];
    }
    return (float)(long long)(next() % 2000001 - 1000000) / 64.0f;
}

static void fill(void) {
    unsigned long long words[18];
    float floats[36];
    double doubles[18];
    for (int i = 0; i < 18; i++) {
        words[i] = word();
    }
    for (int i = 0; i < 36; i++) {
        floats[i] = single();
    }
    for (int i = 0; i < 18; i++) {
        doubles[i] = single();
    }
    __builtin_memcpy(vi, words, sizeof vi);
    __builtin_memcpy(xi, words + 12, sizeof xi);
    __builtin_memcpy(vf, floats, sizeof vf);
    __builtin_memcpy(xf, floats + 24, sizeof xf);
    __builtin_memcpy(vd, doubles, sizeof vd);
    __builtin_memcpy(xd, doubles + 12, sizeof xd);
    // NOTE: shift counts near the lane width are the ones that tell the forms apart.
    si = next() % 3 == 0 ? next() : next() % 70;
    if (next() % 2 == 0) {
        unsigned long long high = next();
        xi[1] = _mm_set_epi64x((long long)high, (long long)(next() % 70));
    }
    for (int i = 0; i < 32; i++) {
        in[i] = next();
    }
    for (int i = 0; i < 8; i++) {
        fin[i] = single();
    }
    for (int i = 0; i < 4; i++) {
        din[i] = single();
    }
    for (int i = 0; i < 1024; i += 8) {
        unsigned long long value = word();
        __builtin_memcpy(buffer + i, &value, 8);
    }
}

static __m256i near256_32(void) {
    __m256i r;
    for (int i = 0; i < 8; i++) {
        ((int *)&r)[i] = (int)(in[i] % 64) - 32;
    }
    return r;
}

static __m128i near128_32(void) {
    __m128i r;
    for (int i = 0; i < 4; i++) {
        ((int *)&r)[i] = (int)(in[i] % 64) - 32;
    }
    return r;
}

static __m256i near256_64(void) {
    __m256i r;
    for (int i = 0; i < 4; i++) {
        ((long long *)&r)[i] = (long long)(in[i] % 64) - 32;
    }
    return r;
}

static __m128i near128_64(void) {
    __m128i r;
    for (int i = 0; i < 2; i++) {
        ((long long *)&r)[i] = (long long)(in[i] % 64) - 32;
    }
    return r;
}

static unsigned long long mix(unsigned long long h, const void *bytes, unsigned size) {
    for (unsigned i = 0; i < size; i++) {
        h = (h ^ ((const unsigned char *)bytes)[i]) * 0x100000001b3ULL;
    }
    return h;
}

// NOTE: which NaN an operation gives depends on the order the compiler puts its operands in.
static unsigned long long mixf(unsigned long long h, const void *bytes, unsigned size) {
    for (unsigned i = 0; i < size; i += 4) {
        float value;
        __builtin_memcpy(&value, (const char *)bytes + i, 4);
        if (value != value) {
            value = 12345.0f;
        }
        h = mix(h, &value, 4);
    }
    return h;
}

static unsigned long long mixd(unsigned long long h, const void *bytes, unsigned size) {
    for (unsigned i = 0; i < size; i += 8) {
        double value;
        __builtin_memcpy(&value, (const char *)bytes + i, 8);
        if (value != value) {
            value = 12345.0;
        }
        h = mix(h, &value, 8);
    }
    return h;
}

#define ROUNDS 200
#define RUN(mixer, name, ...)                                 \
    do {                                                      \
        unsigned long long h = 0xcbf29ce484222325ULL;         \
        for (int round = 0; round < ROUNDS; round++) {        \
            fill();                                           \
            __typeof__(__VA_ARGS__) v = __VA_ARGS__;          \
            h = mixer(h, &v, sizeof v);                       \
        }                                                     \
        printf("%s %016llx\n", name, h);                      \
    } while (0)
#define RUNR(name, ...) RUN(mix, name, __VA_ARGS__)
#define RUNF(name, ...) RUN(mixf, name, __VA_ARGS__)
#define RUND(name, ...) RUN(mixd, name, __VA_ARGS__)
#define RUNM(name, ...)                                       \
    do {                                                      \
        unsigned long long h = 0xcbf29ce484222325ULL;         \
        for (int round = 0; round < ROUNDS; round++) {        \
            fill();                                           \
            __builtin_memcpy(scratch, buffer, sizeof scratch); \
            __VA_ARGS__;                                      \
            h = mix(h, scratch, sizeof scratch);              \
        }                                                     \
        printf("%s %016llx\n", name, h);                      \
    } while (0)

__attribute__((noinline)) static void group0(void) {
    RUNF("_mm256_add_ps", _mm256_add_ps(vf[0], vf[1]));
    RUNF("_mm256_sub_ps", _mm256_sub_ps(vf[0], vf[1]));
    RUNF("_mm256_mul_ps", _mm256_mul_ps(vf[0], vf[1]));
    RUNF("_mm256_div_ps", _mm256_div_ps(vf[0], vf[1]));
    RUNF("_mm256_and_ps", _mm256_and_ps(vf[0], vf[1]));
    RUNF("_mm256_andnot_ps", _mm256_andnot_ps(vf[0], vf[1]));
    RUNF("_mm256_or_ps", _mm256_or_ps(vf[0], vf[1]));
    RUNF("_mm256_xor_ps", _mm256_xor_ps(vf[0], vf[1]));
    RUNF("_mm256_min_ps", _mm256_min_ps(vf[0], vf[1]));
    RUNF("_mm256_max_ps", _mm256_max_ps(vf[0], vf[1]));
    RUNF("_mm256_sqrt_ps", _mm256_sqrt_ps(vf[0]));
    RUNF("_mm256_hadd_ps", _mm256_hadd_ps(vf[0], vf[1]));
    RUNF("_mm256_hsub_ps", _mm256_hsub_ps(vf[0], vf[1]));
    RUNF("_mm256_addsub_ps", _mm256_addsub_ps(vf[0], vf[1]));
    RUNF("_mm256_blendv_ps", _mm256_blendv_ps(vf[0], vf[1], vf[2]));
    RUNF("_mm256_unpacklo_ps", _mm256_unpacklo_ps(vf[0], vf[1]));
    RUNF("_mm256_unpackhi_ps", _mm256_unpackhi_ps(vf[0], vf[1]));
    RUNR("_mm256_movemask_ps", _mm256_movemask_ps(vf[0]));
    RUND("_mm256_add_pd", _mm256_add_pd(vd[0], vd[1]));
    RUND("_mm256_sub_pd", _mm256_sub_pd(vd[0], vd[1]));
    RUND("_mm256_mul_pd", _mm256_mul_pd(vd[0], vd[1]));
    RUND("_mm256_div_pd", _mm256_div_pd(vd[0], vd[1]));
    RUND("_mm256_and_pd", _mm256_and_pd(vd[0], vd[1]));
    RUND("_mm256_andnot_pd", _mm256_andnot_pd(vd[0], vd[1]));
    RUND("_mm256_or_pd", _mm256_or_pd(vd[0], vd[1]));
    RUND("_mm256_xor_pd", _mm256_xor_pd(vd[0], vd[1]));
    RUND("_mm256_min_pd", _mm256_min_pd(vd[0], vd[1]));
    RUND("_mm256_max_pd", _mm256_max_pd(vd[0], vd[1]));
    RUND("_mm256_sqrt_pd", _mm256_sqrt_pd(vd[0]));
    RUND("_mm256_hadd_pd", _mm256_hadd_pd(vd[0], vd[1]));
    RUND("_mm256_hsub_pd", _mm256_hsub_pd(vd[0], vd[1]));
    RUND("_mm256_addsub_pd", _mm256_addsub_pd(vd[0], vd[1]));
    RUND("_mm256_blendv_pd", _mm256_blendv_pd(vd[0], vd[1], vd[2]));
    RUND("_mm256_unpacklo_pd", _mm256_unpacklo_pd(vd[0], vd[1]));
    RUND("_mm256_unpackhi_pd", _mm256_unpackhi_pd(vd[0], vd[1]));
    RUNR("_mm256_movemask_pd", _mm256_movemask_pd(vd[0]));
    RUNF("_mm256_movehdup_ps", _mm256_movehdup_ps(vf[0]));
    RUNF("_mm256_moveldup_ps", _mm256_moveldup_ps(vf[0]));
    RUND("_mm256_movedup_pd", _mm256_movedup_pd(vd[0]));
    RUNR("_mm_testz_ps", _mm_testz_ps(xf[0], xf[1]));
}

__attribute__((noinline)) static void group1(void) {
    RUNR("_mm_testc_ps", _mm_testc_ps(xf[0], xf[1]));
    RUNR("_mm_testnzc_ps", _mm_testnzc_ps(xf[0], xf[1]));
    RUNR("_mm_testz_pd", _mm_testz_pd(xd[0], xd[1]));
    RUNR("_mm_testc_pd", _mm_testc_pd(xd[0], xd[1]));
    RUNR("_mm_testnzc_pd", _mm_testnzc_pd(xd[0], xd[1]));
    RUNR("_mm256_testz_ps", _mm256_testz_ps(vf[0], vf[1]));
    RUNR("_mm256_testc_ps", _mm256_testc_ps(vf[0], vf[1]));
    RUNR("_mm256_testnzc_ps", _mm256_testnzc_ps(vf[0], vf[1]));
    RUNR("_mm256_testz_pd", _mm256_testz_pd(vd[0], vd[1]));
    RUNR("_mm256_testc_pd", _mm256_testc_pd(vd[0], vd[1]));
    RUNR("_mm256_testnzc_pd", _mm256_testnzc_pd(vd[0], vd[1]));
    RUNR("_mm256_testz_si256", _mm256_testz_si256(vi[0], vi[1]));
    RUNR("_mm256_testc_si256", _mm256_testc_si256(vi[0], vi[1]));
    RUNR("_mm256_testnzc_si256", _mm256_testnzc_si256(vi[0], vi[1]));
    RUNF("_mm256_cvtepi32_ps", _mm256_cvtepi32_ps(vi[0]));
    RUNR("_mm256_cvtps_epi32", _mm256_cvtps_epi32(vf[0]));
    RUNR("_mm256_cvttps_epi32", _mm256_cvttps_epi32(vf[0]));
    RUND("_mm256_cvtps_pd", _mm256_cvtps_pd(xf[0]));
    RUNF("_mm256_cvtpd_ps", _mm256_cvtpd_ps(vd[0]));
    RUND("_mm256_cvtepi32_pd", _mm256_cvtepi32_pd(xi[0]));
    RUNR("_mm256_cvtpd_epi32", _mm256_cvtpd_epi32(vd[0]));
    RUNR("_mm256_cvttpd_epi32", _mm256_cvttpd_epi32(vd[0]));
    RUNR("_mm256_cvtss_f32", _mm256_cvtss_f32(vf[0]));
    RUNR("_mm256_cvtsd_f64", _mm256_cvtsd_f64(vd[0]));
    RUNR("_mm256_cvtsi256_si32", _mm256_cvtsi256_si32(vi[0]));
    RUNR("_mm256_extract_epi8 0", _mm256_extract_epi8(vi[0], 0));
    RUNR("_mm256_extract_epi8 1", _mm256_extract_epi8(vi[0], 1));
    RUNR("_mm256_extract_epi8 16", _mm256_extract_epi8(vi[0], 16));
    RUNR("_mm256_extract_epi8 31", _mm256_extract_epi8(vi[0], 31));
    RUNR("_mm256_extract_epi16 0", _mm256_extract_epi16(vi[0], 0));
    RUNR("_mm256_extract_epi16 1", _mm256_extract_epi16(vi[0], 1));
    RUNR("_mm256_extract_epi16 8", _mm256_extract_epi16(vi[0], 8));
    RUNR("_mm256_extract_epi16 15", _mm256_extract_epi16(vi[0], 15));
    RUNR("_mm256_extract_epi32 0", _mm256_extract_epi32(vi[0], 0));
    RUNR("_mm256_extract_epi32 1", _mm256_extract_epi32(vi[0], 1));
    RUNR("_mm256_extract_epi32 4", _mm256_extract_epi32(vi[0], 4));
    RUNR("_mm256_extract_epi32 7", _mm256_extract_epi32(vi[0], 7));
    RUNR("_mm256_insert_epi8 0", _mm256_insert_epi8(vi[0], (char)si, 0));
    RUNR("_mm256_insert_epi8 1", _mm256_insert_epi8(vi[0], (char)si, 1));
    RUNR("_mm256_insert_epi8 16", _mm256_insert_epi8(vi[0], (char)si, 16));
}

__attribute__((noinline)) static void group2(void) {
    RUNR("_mm256_insert_epi8 31", _mm256_insert_epi8(vi[0], (char)si, 31));
    RUNR("_mm256_insert_epi16 0", _mm256_insert_epi16(vi[0], (short)si, 0));
    RUNR("_mm256_insert_epi16 1", _mm256_insert_epi16(vi[0], (short)si, 1));
    RUNR("_mm256_insert_epi16 8", _mm256_insert_epi16(vi[0], (short)si, 8));
    RUNR("_mm256_insert_epi16 15", _mm256_insert_epi16(vi[0], (short)si, 15));
    RUNR("_mm256_insert_epi32 0", _mm256_insert_epi32(vi[0], (int)si, 0));
    RUNR("_mm256_insert_epi32 1", _mm256_insert_epi32(vi[0], (int)si, 1));
    RUNR("_mm256_insert_epi32 4", _mm256_insert_epi32(vi[0], (int)si, 4));
    RUNR("_mm256_insert_epi32 7", _mm256_insert_epi32(vi[0], (int)si, 7));
    RUNR("_mm256_insert_epi64 0", _mm256_insert_epi64(vi[0], (long long)si, 0));
    RUNR("_mm256_insert_epi64 1", _mm256_insert_epi64(vi[0], (long long)si, 1));
    RUNR("_mm256_insert_epi64 2", _mm256_insert_epi64(vi[0], (long long)si, 2));
    RUNR("_mm256_insert_epi64 3", _mm256_insert_epi64(vi[0], (long long)si, 3));
    RUND("_mm256_set_pd", _mm256_set_pd(din[0], din[1], din[2], din[3]));
    RUND("_mm256_setr_pd", _mm256_setr_pd(din[0], din[1], din[2], din[3]));
    RUND("_mm256_set1_pd", _mm256_set1_pd(din[0]));
    RUNF("_mm256_set_ps", _mm256_set_ps(fin[0], fin[1], fin[2], fin[3], fin[4], fin[5], fin[6], fin[7]));
    RUNF("_mm256_setr_ps", _mm256_setr_ps(fin[0], fin[1], fin[2], fin[3], fin[4], fin[5], fin[6], fin[7]));
    RUNF("_mm256_set1_ps", _mm256_set1_ps(fin[0]));
    RUNR("_mm256_set_epi8", _mm256_set_epi8((char)in[0], (char)in[1], (char)in[2], (char)in[3], (char)in[4], (char)in[5], (char)in[6], (char)in[7], (char)in[8], (char)in[9], (char)in[10], (char)in[11], (char)in[12], (char)in[13], (char)in[14], (char)in[15], (char)in[16], (char)in[17], (char)in[18], (char)in[19], (char)in[20], (char)in[21], (char)in[22], (char)in[23], (char)in[24], (char)in[25], (char)in[26], (char)in[27], (char)in[28], (char)in[29], (char)in[30], (char)in[31]));
    RUNR("_mm256_setr_epi8", _mm256_setr_epi8((char)in[0], (char)in[1], (char)in[2], (char)in[3], (char)in[4], (char)in[5], (char)in[6], (char)in[7], (char)in[8], (char)in[9], (char)in[10], (char)in[11], (char)in[12], (char)in[13], (char)in[14], (char)in[15], (char)in[16], (char)in[17], (char)in[18], (char)in[19], (char)in[20], (char)in[21], (char)in[22], (char)in[23], (char)in[24], (char)in[25], (char)in[26], (char)in[27], (char)in[28], (char)in[29], (char)in[30], (char)in[31]));
    RUNR("_mm256_set1_epi8", _mm256_set1_epi8((char)in[0]));
    RUNR("_mm256_set_epi16", _mm256_set_epi16((short)in[0], (short)in[1], (short)in[2], (short)in[3], (short)in[4], (short)in[5], (short)in[6], (short)in[7], (short)in[8], (short)in[9], (short)in[10], (short)in[11], (short)in[12], (short)in[13], (short)in[14], (short)in[15]));
    RUNR("_mm256_setr_epi16", _mm256_setr_epi16((short)in[0], (short)in[1], (short)in[2], (short)in[3], (short)in[4], (short)in[5], (short)in[6], (short)in[7], (short)in[8], (short)in[9], (short)in[10], (short)in[11], (short)in[12], (short)in[13], (short)in[14], (short)in[15]));
    RUNR("_mm256_set1_epi16", _mm256_set1_epi16((short)in[0]));
    RUNR("_mm256_set_epi32", _mm256_set_epi32((int)in[0], (int)in[1], (int)in[2], (int)in[3], (int)in[4], (int)in[5], (int)in[6], (int)in[7]));
    RUNR("_mm256_setr_epi32", _mm256_setr_epi32((int)in[0], (int)in[1], (int)in[2], (int)in[3], (int)in[4], (int)in[5], (int)in[6], (int)in[7]));
    RUNR("_mm256_set1_epi32", _mm256_set1_epi32((int)in[0]));
    RUNR("_mm256_set_epi64x", _mm256_set_epi64x((long long)in[0], (long long)in[1], (long long)in[2], (long long)in[3]));
    RUNR("_mm256_setr_epi64x", _mm256_setr_epi64x((long long)in[0], (long long)in[1], (long long)in[2], (long long)in[3]));
    RUNR("_mm256_set1_epi64x", _mm256_set1_epi64x((long long)in[0]));
    RUNF("_mm256_setzero_ps", _mm256_setzero_ps());
    RUND("_mm256_setzero_pd", _mm256_setzero_pd());
    RUNR("_mm256_setzero_si256", _mm256_setzero_si256());
    RUNF("_mm256_castpd_ps", _mm256_castpd_ps(vd[0]));
    RUNR("_mm256_castpd_si256", _mm256_castpd_si256(vd[0]));
    RUND("_mm256_castps_pd", _mm256_castps_pd(vf[0]));
    RUNR("_mm256_castps_si256", _mm256_castps_si256(vf[0]));
    RUNF("_mm256_castsi256_ps", _mm256_castsi256_ps(vi[0]));
    RUND("_mm256_castsi256_pd", _mm256_castsi256_pd(vi[0]));
}

__attribute__((noinline)) static void group3(void) {
    RUNF("_mm256_castps256_ps128", _mm256_castps256_ps128(vf[0]));
    RUNF("_mm256_castps128_ps256", _mm256_castps256_ps128(_mm256_castps128_ps256(xf[0])));
    RUNF("_mm256_zextps128_ps256", _mm256_zextps128_ps256(xf[0]));
    RUNF("_mm256_set_m128", _mm256_set_m128(xf[0], xf[1]));
    RUNF("_mm256_setr_m128", _mm256_setr_m128(xf[0], xf[1]));
    RUND("_mm256_castpd256_pd128", _mm256_castpd256_pd128(vd[0]));
    RUND("_mm256_castpd128_pd256", _mm256_castpd256_pd128(_mm256_castpd128_pd256(xd[0])));
    RUND("_mm256_zextpd128_pd256", _mm256_zextpd128_pd256(xd[0]));
    RUND("_mm256_set_m128d", _mm256_set_m128d(xd[0], xd[1]));
    RUND("_mm256_setr_m128d", _mm256_setr_m128d(xd[0], xd[1]));
    RUNR("_mm256_castsi256_si128", _mm256_castsi256_si128(vi[0]));
    RUNR("_mm256_castsi128_si256", _mm256_castsi256_si128(_mm256_castsi128_si256(xi[0])));
    RUNR("_mm256_zextsi128_si256", _mm256_zextsi128_si256(xi[0]));
    RUNR("_mm256_set_m128i", _mm256_set_m128i(xi[0], xi[1]));
    RUNR("_mm256_setr_m128i", _mm256_setr_m128i(xi[0], xi[1]));
    RUNR("_mm256_add_epi8", _mm256_add_epi8(vi[0], vi[1]));
    RUNR("_mm256_sub_epi8", _mm256_sub_epi8(vi[0], vi[1]));
    RUNR("_mm256_cmpeq_epi8", _mm256_cmpeq_epi8(vi[0], vi[1]));
    RUNR("_mm256_cmpgt_epi8", _mm256_cmpgt_epi8(vi[0], vi[1]));
    RUNR("_mm256_add_epi16", _mm256_add_epi16(vi[0], vi[1]));
    RUNR("_mm256_sub_epi16", _mm256_sub_epi16(vi[0], vi[1]));
    RUNR("_mm256_cmpeq_epi16", _mm256_cmpeq_epi16(vi[0], vi[1]));
    RUNR("_mm256_cmpgt_epi16", _mm256_cmpgt_epi16(vi[0], vi[1]));
    RUNR("_mm256_add_epi32", _mm256_add_epi32(vi[0], vi[1]));
    RUNR("_mm256_sub_epi32", _mm256_sub_epi32(vi[0], vi[1]));
    RUNR("_mm256_cmpeq_epi32", _mm256_cmpeq_epi32(vi[0], vi[1]));
    RUNR("_mm256_cmpgt_epi32", _mm256_cmpgt_epi32(vi[0], vi[1]));
    RUNR("_mm256_add_epi64", _mm256_add_epi64(vi[0], vi[1]));
    RUNR("_mm256_sub_epi64", _mm256_sub_epi64(vi[0], vi[1]));
    RUNR("_mm256_cmpeq_epi64", _mm256_cmpeq_epi64(vi[0], vi[1]));
    RUNR("_mm256_cmpgt_epi64", _mm256_cmpgt_epi64(vi[0], vi[1]));
    RUNR("_mm256_mullo_epi16", _mm256_mullo_epi16(vi[0], vi[1]));
    RUNR("_mm256_mullo_epi32", _mm256_mullo_epi32(vi[0], vi[1]));
    RUNR("_mm256_and_si256", _mm256_and_si256(vi[0], vi[1]));
    RUNR("_mm256_andnot_si256", _mm256_andnot_si256(vi[0], vi[1]));
    RUNR("_mm256_or_si256", _mm256_or_si256(vi[0], vi[1]));
    RUNR("_mm256_xor_si256", _mm256_xor_si256(vi[0], vi[1]));
    RUNR("_mm256_adds_epi8", _mm256_adds_epi8(vi[0], vi[1]));
    RUNR("_mm256_adds_epu8", _mm256_adds_epu8(vi[0], vi[1]));
    RUNR("_mm256_subs_epi8", _mm256_subs_epi8(vi[0], vi[1]));
}

__attribute__((noinline)) static void group4(void) {
    RUNR("_mm256_subs_epu8", _mm256_subs_epu8(vi[0], vi[1]));
    RUNR("_mm256_avg_epu8", _mm256_avg_epu8(vi[0], vi[1]));
    RUNR("_mm256_adds_epi16", _mm256_adds_epi16(vi[0], vi[1]));
    RUNR("_mm256_adds_epu16", _mm256_adds_epu16(vi[0], vi[1]));
    RUNR("_mm256_subs_epi16", _mm256_subs_epi16(vi[0], vi[1]));
    RUNR("_mm256_subs_epu16", _mm256_subs_epu16(vi[0], vi[1]));
    RUNR("_mm256_avg_epu16", _mm256_avg_epu16(vi[0], vi[1]));
    RUNR("_mm256_min_epi8", _mm256_min_epi8(vi[0], vi[1]));
    RUNR("_mm256_min_epu8", _mm256_min_epu8(vi[0], vi[1]));
    RUNR("_mm256_max_epi8", _mm256_max_epi8(vi[0], vi[1]));
    RUNR("_mm256_max_epu8", _mm256_max_epu8(vi[0], vi[1]));
    RUNR("_mm256_sign_epi8", _mm256_sign_epi8(vi[0], vi[1]));
    RUNR("_mm256_abs_epi8", _mm256_abs_epi8(vi[0]));
    RUNR("_mm256_min_epi16", _mm256_min_epi16(vi[0], vi[1]));
    RUNR("_mm256_min_epu16", _mm256_min_epu16(vi[0], vi[1]));
    RUNR("_mm256_max_epi16", _mm256_max_epi16(vi[0], vi[1]));
    RUNR("_mm256_max_epu16", _mm256_max_epu16(vi[0], vi[1]));
    RUNR("_mm256_sign_epi16", _mm256_sign_epi16(vi[0], vi[1]));
    RUNR("_mm256_abs_epi16", _mm256_abs_epi16(vi[0]));
    RUNR("_mm256_min_epi32", _mm256_min_epi32(vi[0], vi[1]));
    RUNR("_mm256_min_epu32", _mm256_min_epu32(vi[0], vi[1]));
    RUNR("_mm256_max_epi32", _mm256_max_epi32(vi[0], vi[1]));
    RUNR("_mm256_max_epu32", _mm256_max_epu32(vi[0], vi[1]));
    RUNR("_mm256_sign_epi32", _mm256_sign_epi32(vi[0], vi[1]));
    RUNR("_mm256_abs_epi32", _mm256_abs_epi32(vi[0]));
    RUNR("_mm256_mulhi_epi16", _mm256_mulhi_epi16(vi[0], vi[1]));
    RUNR("_mm256_mulhi_epu16", _mm256_mulhi_epu16(vi[0], vi[1]));
    RUNR("_mm256_mulhrs_epi16", _mm256_mulhrs_epi16(vi[0], vi[1]));
    RUNR("_mm256_madd_epi16", _mm256_madd_epi16(vi[0], vi[1]));
    RUNR("_mm256_maddubs_epi16", _mm256_maddubs_epi16(vi[0], vi[1]));
    RUNR("_mm256_mul_epi32", _mm256_mul_epi32(vi[0], vi[1]));
    RUNR("_mm256_mul_epu32", _mm256_mul_epu32(vi[0], vi[1]));
    RUNR("_mm256_sad_epu8", _mm256_sad_epu8(vi[0], vi[1]));
    RUNR("_mm256_shuffle_epi8", _mm256_shuffle_epi8(vi[0], vi[1]));
    RUNR("_mm256_packs_epi16", _mm256_packs_epi16(vi[0], vi[1]));
    RUNR("_mm256_packs_epi32", _mm256_packs_epi32(vi[0], vi[1]));
    RUNR("_mm256_packus_epi16", _mm256_packus_epi16(vi[0], vi[1]));
    RUNR("_mm256_packus_epi32", _mm256_packus_epi32(vi[0], vi[1]));
    RUNR("_mm256_hadd_epi16", _mm256_hadd_epi16(vi[0], vi[1]));
    RUNR("_mm256_hadd_epi32", _mm256_hadd_epi32(vi[0], vi[1]));
}

__attribute__((noinline)) static void group5(void) {
    RUNR("_mm256_hadds_epi16", _mm256_hadds_epi16(vi[0], vi[1]));
    RUNR("_mm256_hsub_epi16", _mm256_hsub_epi16(vi[0], vi[1]));
    RUNR("_mm256_hsub_epi32", _mm256_hsub_epi32(vi[0], vi[1]));
    RUNR("_mm256_hsubs_epi16", _mm256_hsubs_epi16(vi[0], vi[1]));
    RUNR("_mm256_movemask_epi8", _mm256_movemask_epi8(vi[0]));
    RUNR("_mm256_blendv_epi8", _mm256_blendv_epi8(vi[0], vi[1], vi[2]));
    RUNR("_mm256_slli_epi16", _mm256_slli_epi16(vi[0], (int)si));
    RUNR("_mm256_sll_epi16", _mm256_sll_epi16(vi[0], xi[0]));
    RUNR("_mm256_slli_epi32", _mm256_slli_epi32(vi[0], (int)si));
    RUNR("_mm256_sll_epi32", _mm256_sll_epi32(vi[0], xi[0]));
    RUNR("_mm256_slli_epi64", _mm256_slli_epi64(vi[0], (int)si));
    RUNR("_mm256_sll_epi64", _mm256_sll_epi64(vi[0], xi[0]));
    RUNR("_mm256_srli_epi16", _mm256_srli_epi16(vi[0], (int)si));
    RUNR("_mm256_srl_epi16", _mm256_srl_epi16(vi[0], xi[0]));
    RUNR("_mm256_srli_epi32", _mm256_srli_epi32(vi[0], (int)si));
    RUNR("_mm256_srl_epi32", _mm256_srl_epi32(vi[0], xi[0]));
    RUNR("_mm256_srli_epi64", _mm256_srli_epi64(vi[0], (int)si));
    RUNR("_mm256_srl_epi64", _mm256_srl_epi64(vi[0], xi[0]));
    RUNR("_mm256_srai_epi16", _mm256_srai_epi16(vi[0], (int)si));
    RUNR("_mm256_sra_epi16", _mm256_sra_epi16(vi[0], xi[0]));
    RUNR("_mm256_srai_epi32", _mm256_srai_epi32(vi[0], (int)si));
    RUNR("_mm256_sra_epi32", _mm256_sra_epi32(vi[0], xi[0]));
    RUNR("_mm_sllv_epi32", _mm_sllv_epi32(xi[0], xi[1]));
    RUNR("_mm_srlv_epi32", _mm_srlv_epi32(xi[0], xi[1]));
    RUNR("_mm_srav_epi32", _mm_srav_epi32(xi[0], xi[1]));
    RUNR("_mm_sllv_epi64", _mm_sllv_epi64(xi[0], xi[1]));
    RUNR("_mm_srlv_epi64", _mm_srlv_epi64(xi[0], xi[1]));
    RUNR("_mm256_sllv_epi32", _mm256_sllv_epi32(vi[0], vi[1]));
    RUNR("_mm256_srlv_epi32", _mm256_srlv_epi32(vi[0], vi[1]));
    RUNR("_mm256_srav_epi32", _mm256_srav_epi32(vi[0], vi[1]));
    RUNR("_mm256_sllv_epi64", _mm256_sllv_epi64(vi[0], vi[1]));
    RUNR("_mm256_srlv_epi64", _mm256_srlv_epi64(vi[0], vi[1]));
    RUNR("_mm256_permutevar8x32_epi32", _mm256_permutevar8x32_epi32(vi[0], vi[1]));
    RUNF("_mm256_permutevar8x32_ps", _mm256_permutevar8x32_ps(vf[0], vi[0]));
    RUNR("_mm256_unpacklo_epi8", _mm256_unpacklo_epi8(vi[0], vi[1]));
    RUNR("_mm256_unpackhi_epi8", _mm256_unpackhi_epi8(vi[0], vi[1]));
    RUNR("_mm256_unpacklo_epi16", _mm256_unpacklo_epi16(vi[0], vi[1]));
    RUNR("_mm256_unpackhi_epi16", _mm256_unpackhi_epi16(vi[0], vi[1]));
    RUNR("_mm256_unpacklo_epi32", _mm256_unpacklo_epi32(vi[0], vi[1]));
    RUNR("_mm256_unpackhi_epi32", _mm256_unpackhi_epi32(vi[0], vi[1]));
}

__attribute__((noinline)) static void group6(void) {
    RUNR("_mm256_unpacklo_epi64", _mm256_unpacklo_epi64(vi[0], vi[1]));
    RUNR("_mm256_unpackhi_epi64", _mm256_unpackhi_epi64(vi[0], vi[1]));
    RUNR("_mm256_cvtepi8_epi16", _mm256_cvtepi8_epi16(xi[0]));
    RUNR("_mm256_cvtepu8_epi16", _mm256_cvtepu8_epi16(xi[0]));
    RUNR("_mm256_cvtepi8_epi32", _mm256_cvtepi8_epi32(xi[0]));
    RUNR("_mm256_cvtepu8_epi32", _mm256_cvtepu8_epi32(xi[0]));
    RUNR("_mm256_cvtepi8_epi64", _mm256_cvtepi8_epi64(xi[0]));
    RUNR("_mm256_cvtepu8_epi64", _mm256_cvtepu8_epi64(xi[0]));
    RUNR("_mm256_cvtepi16_epi32", _mm256_cvtepi16_epi32(xi[0]));
    RUNR("_mm256_cvtepu16_epi32", _mm256_cvtepu16_epi32(xi[0]));
    RUNR("_mm256_cvtepi16_epi64", _mm256_cvtepi16_epi64(xi[0]));
    RUNR("_mm256_cvtepu16_epi64", _mm256_cvtepu16_epi64(xi[0]));
    RUNR("_mm256_cvtepi32_epi64", _mm256_cvtepi32_epi64(xi[0]));
    RUNR("_mm256_cvtepu32_epi64", _mm256_cvtepu32_epi64(xi[0]));
    RUNF("_mm256_broadcastss_ps", _mm256_broadcastss_ps(xf[0]));
    RUND("_mm256_broadcastsd_pd", _mm256_broadcastsd_pd(xd[0]));
    RUNF("_mm_broadcastss_ps", _mm_broadcastss_ps(xf[0]));
    RUND("_mm_broadcastsd_pd", _mm_broadcastsd_pd(xd[0]));
    RUNR("_mm_broadcastb_epi8", _mm_broadcastb_epi8(xi[0]));
    RUNR("_mm256_broadcastb_epi8", _mm256_broadcastb_epi8(xi[0]));
    RUNR("_mm_broadcastw_epi16", _mm_broadcastw_epi16(xi[0]));
    RUNR("_mm256_broadcastw_epi16", _mm256_broadcastw_epi16(xi[0]));
    RUNR("_mm_broadcastd_epi32", _mm_broadcastd_epi32(xi[0]));
    RUNR("_mm256_broadcastd_epi32", _mm256_broadcastd_epi32(xi[0]));
    RUNR("_mm_broadcastq_epi64", _mm_broadcastq_epi64(xi[0]));
    RUNR("_mm256_broadcastq_epi64", _mm256_broadcastq_epi64(xi[0]));
    RUNR("_mm_broadcastsi128_si256", _mm256_castsi256_si128(_mm_broadcastsi128_si256(xi[0])));
    RUNR("_mm256_broadcastsi128_si256", _mm256_castsi256_si128(_mm256_broadcastsi128_si256(xi[0])));
    RUNF("_mm256_round_ps 0", _mm256_round_ps(vf[0], 0));
    RUNF("_mm256_round_ps 1", _mm256_round_ps(vf[0], 1));
    RUNF("_mm256_round_ps 2", _mm256_round_ps(vf[0], 2));
    RUNF("_mm256_round_ps 3", _mm256_round_ps(vf[0], 3));
    RUNF("_mm256_round_ps 4", _mm256_round_ps(vf[0], 4));
    RUNF("_mm256_round_ps 8", _mm256_round_ps(vf[0], 8));
    RUNF("_mm256_round_ps 9", _mm256_round_ps(vf[0], 9));
    RUNF("_mm256_round_ps 10", _mm256_round_ps(vf[0], 10));
    RUNF("_mm256_round_ps 11", _mm256_round_ps(vf[0], 11));
    RUNF("_mm256_ceil_ps", _mm256_ceil_ps(vf[0]));
    RUNF("_mm256_floor_ps", _mm256_floor_ps(vf[0]));
    RUNF("_mm256_cmp_ps 0", _mm256_cmp_ps(vf[0], vf[1], 0));
}

__attribute__((noinline)) static void group7(void) {
    RUNF("_mm256_cmp_ps 1", _mm256_cmp_ps(vf[0], vf[1], 1));
    RUNF("_mm256_cmp_ps 2", _mm256_cmp_ps(vf[0], vf[1], 2));
    RUNF("_mm256_cmp_ps 3", _mm256_cmp_ps(vf[0], vf[1], 3));
    RUNF("_mm256_cmp_ps 4", _mm256_cmp_ps(vf[0], vf[1], 4));
    RUNF("_mm256_cmp_ps 5", _mm256_cmp_ps(vf[0], vf[1], 5));
    RUNF("_mm256_cmp_ps 6", _mm256_cmp_ps(vf[0], vf[1], 6));
    RUNF("_mm256_cmp_ps 7", _mm256_cmp_ps(vf[0], vf[1], 7));
    RUNF("_mm256_cmp_ps 8", _mm256_cmp_ps(vf[0], vf[1], 8));
    RUNF("_mm256_cmp_ps 9", _mm256_cmp_ps(vf[0], vf[1], 9));
    RUNF("_mm256_cmp_ps 10", _mm256_cmp_ps(vf[0], vf[1], 10));
    RUNF("_mm256_cmp_ps 11", _mm256_cmp_ps(vf[0], vf[1], 11));
    RUNF("_mm256_cmp_ps 12", _mm256_cmp_ps(vf[0], vf[1], 12));
    RUNF("_mm256_cmp_ps 13", _mm256_cmp_ps(vf[0], vf[1], 13));
    RUNF("_mm256_cmp_ps 14", _mm256_cmp_ps(vf[0], vf[1], 14));
    RUNF("_mm256_cmp_ps 15", _mm256_cmp_ps(vf[0], vf[1], 15));
    RUNF("_mm256_cmp_ps 16", _mm256_cmp_ps(vf[0], vf[1], 16));
    RUNF("_mm256_cmp_ps 17", _mm256_cmp_ps(vf[0], vf[1], 17));
    RUNF("_mm256_cmp_ps 18", _mm256_cmp_ps(vf[0], vf[1], 18));
    RUNF("_mm256_cmp_ps 19", _mm256_cmp_ps(vf[0], vf[1], 19));
    RUNF("_mm256_cmp_ps 20", _mm256_cmp_ps(vf[0], vf[1], 20));
    RUNF("_mm256_cmp_ps 21", _mm256_cmp_ps(vf[0], vf[1], 21));
    RUNF("_mm256_cmp_ps 22", _mm256_cmp_ps(vf[0], vf[1], 22));
    RUNF("_mm256_cmp_ps 23", _mm256_cmp_ps(vf[0], vf[1], 23));
    RUNF("_mm256_cmp_ps 24", _mm256_cmp_ps(vf[0], vf[1], 24));
    RUNF("_mm256_cmp_ps 25", _mm256_cmp_ps(vf[0], vf[1], 25));
    RUNF("_mm256_cmp_ps 26", _mm256_cmp_ps(vf[0], vf[1], 26));
    RUNF("_mm256_cmp_ps 27", _mm256_cmp_ps(vf[0], vf[1], 27));
    RUNF("_mm256_cmp_ps 28", _mm256_cmp_ps(vf[0], vf[1], 28));
    RUNF("_mm256_cmp_ps 29", _mm256_cmp_ps(vf[0], vf[1], 29));
    RUNF("_mm256_cmp_ps 30", _mm256_cmp_ps(vf[0], vf[1], 30));
    RUNF("_mm256_cmp_ps 31", _mm256_cmp_ps(vf[0], vf[1], 31));
    RUNF("_mm256_shuffle_ps 0x00", _mm256_shuffle_ps(vf[0], vf[1], 0));
    RUNF("_mm256_shuffle_ps 0x08", _mm256_shuffle_ps(vf[0], vf[1], 8));
    RUNF("_mm256_shuffle_ps 0x1b", _mm256_shuffle_ps(vf[0], vf[1], 27));
    RUNF("_mm256_shuffle_ps 0x21", _mm256_shuffle_ps(vf[0], vf[1], 33));
    RUNF("_mm256_shuffle_ps 0x31", _mm256_shuffle_ps(vf[0], vf[1], 49));
    RUNF("_mm256_shuffle_ps 0x4e", _mm256_shuffle_ps(vf[0], vf[1], 78));
    RUNF("_mm256_shuffle_ps 0x55", _mm256_shuffle_ps(vf[0], vf[1], 85));
    RUNF("_mm256_shuffle_ps 0x80", _mm256_shuffle_ps(vf[0], vf[1], 128));
    RUNF("_mm256_shuffle_ps 0x88", _mm256_shuffle_ps(vf[0], vf[1], 136));
}

__attribute__((noinline)) static void group8(void) {
    RUNF("_mm256_shuffle_ps 0x93", _mm256_shuffle_ps(vf[0], vf[1], 147));
    RUNF("_mm256_shuffle_ps 0xaa", _mm256_shuffle_ps(vf[0], vf[1], 170));
    RUNF("_mm256_shuffle_ps 0xe4", _mm256_shuffle_ps(vf[0], vf[1], 228));
    RUNF("_mm256_shuffle_ps 0xff", _mm256_shuffle_ps(vf[0], vf[1], 255));
    RUNF("_mm256_blend_ps 0x00", _mm256_blend_ps(vf[0], vf[1], 0));
    RUNF("_mm256_blend_ps 0x08", _mm256_blend_ps(vf[0], vf[1], 8));
    RUNF("_mm256_blend_ps 0x1b", _mm256_blend_ps(vf[0], vf[1], 27));
    RUNF("_mm256_blend_ps 0x21", _mm256_blend_ps(vf[0], vf[1], 33));
    RUNF("_mm256_blend_ps 0x31", _mm256_blend_ps(vf[0], vf[1], 49));
    RUNF("_mm256_blend_ps 0x4e", _mm256_blend_ps(vf[0], vf[1], 78));
    RUNF("_mm256_blend_ps 0x55", _mm256_blend_ps(vf[0], vf[1], 85));
    RUNF("_mm256_blend_ps 0x80", _mm256_blend_ps(vf[0], vf[1], 128));
    RUNF("_mm256_blend_ps 0x88", _mm256_blend_ps(vf[0], vf[1], 136));
    RUNF("_mm256_blend_ps 0x93", _mm256_blend_ps(vf[0], vf[1], 147));
    RUNF("_mm256_blend_ps 0xaa", _mm256_blend_ps(vf[0], vf[1], 170));
    RUNF("_mm256_blend_ps 0xe4", _mm256_blend_ps(vf[0], vf[1], 228));
    RUNF("_mm256_blend_ps 0xff", _mm256_blend_ps(vf[0], vf[1], 255));
    RUND("_mm256_round_pd 0", _mm256_round_pd(vd[0], 0));
    RUND("_mm256_round_pd 1", _mm256_round_pd(vd[0], 1));
    RUND("_mm256_round_pd 2", _mm256_round_pd(vd[0], 2));
    RUND("_mm256_round_pd 3", _mm256_round_pd(vd[0], 3));
    RUND("_mm256_round_pd 4", _mm256_round_pd(vd[0], 4));
    RUND("_mm256_round_pd 8", _mm256_round_pd(vd[0], 8));
    RUND("_mm256_round_pd 9", _mm256_round_pd(vd[0], 9));
    RUND("_mm256_round_pd 10", _mm256_round_pd(vd[0], 10));
    RUND("_mm256_round_pd 11", _mm256_round_pd(vd[0], 11));
    RUND("_mm256_ceil_pd", _mm256_ceil_pd(vd[0]));
    RUND("_mm256_floor_pd", _mm256_floor_pd(vd[0]));
    RUND("_mm256_cmp_pd 0", _mm256_cmp_pd(vd[0], vd[1], 0));
    RUND("_mm256_cmp_pd 1", _mm256_cmp_pd(vd[0], vd[1], 1));
    RUND("_mm256_cmp_pd 2", _mm256_cmp_pd(vd[0], vd[1], 2));
    RUND("_mm256_cmp_pd 3", _mm256_cmp_pd(vd[0], vd[1], 3));
    RUND("_mm256_cmp_pd 4", _mm256_cmp_pd(vd[0], vd[1], 4));
    RUND("_mm256_cmp_pd 5", _mm256_cmp_pd(vd[0], vd[1], 5));
    RUND("_mm256_cmp_pd 6", _mm256_cmp_pd(vd[0], vd[1], 6));
    RUND("_mm256_cmp_pd 7", _mm256_cmp_pd(vd[0], vd[1], 7));
    RUND("_mm256_cmp_pd 8", _mm256_cmp_pd(vd[0], vd[1], 8));
    RUND("_mm256_cmp_pd 9", _mm256_cmp_pd(vd[0], vd[1], 9));
    RUND("_mm256_cmp_pd 10", _mm256_cmp_pd(vd[0], vd[1], 10));
    RUND("_mm256_cmp_pd 11", _mm256_cmp_pd(vd[0], vd[1], 11));
}

__attribute__((noinline)) static void group9(void) {
    RUND("_mm256_cmp_pd 12", _mm256_cmp_pd(vd[0], vd[1], 12));
    RUND("_mm256_cmp_pd 13", _mm256_cmp_pd(vd[0], vd[1], 13));
    RUND("_mm256_cmp_pd 14", _mm256_cmp_pd(vd[0], vd[1], 14));
    RUND("_mm256_cmp_pd 15", _mm256_cmp_pd(vd[0], vd[1], 15));
    RUND("_mm256_cmp_pd 16", _mm256_cmp_pd(vd[0], vd[1], 16));
    RUND("_mm256_cmp_pd 17", _mm256_cmp_pd(vd[0], vd[1], 17));
    RUND("_mm256_cmp_pd 18", _mm256_cmp_pd(vd[0], vd[1], 18));
    RUND("_mm256_cmp_pd 19", _mm256_cmp_pd(vd[0], vd[1], 19));
    RUND("_mm256_cmp_pd 20", _mm256_cmp_pd(vd[0], vd[1], 20));
    RUND("_mm256_cmp_pd 21", _mm256_cmp_pd(vd[0], vd[1], 21));
    RUND("_mm256_cmp_pd 22", _mm256_cmp_pd(vd[0], vd[1], 22));
    RUND("_mm256_cmp_pd 23", _mm256_cmp_pd(vd[0], vd[1], 23));
    RUND("_mm256_cmp_pd 24", _mm256_cmp_pd(vd[0], vd[1], 24));
    RUND("_mm256_cmp_pd 25", _mm256_cmp_pd(vd[0], vd[1], 25));
    RUND("_mm256_cmp_pd 26", _mm256_cmp_pd(vd[0], vd[1], 26));
    RUND("_mm256_cmp_pd 27", _mm256_cmp_pd(vd[0], vd[1], 27));
    RUND("_mm256_cmp_pd 28", _mm256_cmp_pd(vd[0], vd[1], 28));
    RUND("_mm256_cmp_pd 29", _mm256_cmp_pd(vd[0], vd[1], 29));
    RUND("_mm256_cmp_pd 30", _mm256_cmp_pd(vd[0], vd[1], 30));
    RUND("_mm256_cmp_pd 31", _mm256_cmp_pd(vd[0], vd[1], 31));
    RUND("_mm256_shuffle_pd 0x00", _mm256_shuffle_pd(vd[0], vd[1], 0));
    RUND("_mm256_shuffle_pd 0x01", _mm256_shuffle_pd(vd[0], vd[1], 1));
    RUND("_mm256_shuffle_pd 0x03", _mm256_shuffle_pd(vd[0], vd[1], 3));
    RUND("_mm256_shuffle_pd 0x04", _mm256_shuffle_pd(vd[0], vd[1], 4));
    RUND("_mm256_shuffle_pd 0x05", _mm256_shuffle_pd(vd[0], vd[1], 5));
    RUND("_mm256_shuffle_pd 0x08", _mm256_shuffle_pd(vd[0], vd[1], 8));
    RUND("_mm256_shuffle_pd 0x0a", _mm256_shuffle_pd(vd[0], vd[1], 10));
    RUND("_mm256_shuffle_pd 0x0b", _mm256_shuffle_pd(vd[0], vd[1], 11));
    RUND("_mm256_shuffle_pd 0x0e", _mm256_shuffle_pd(vd[0], vd[1], 14));
    RUND("_mm256_shuffle_pd 0x0f", _mm256_shuffle_pd(vd[0], vd[1], 15));
    RUND("_mm256_blend_pd 0x00", _mm256_blend_pd(vd[0], vd[1], 0));
    RUND("_mm256_blend_pd 0x01", _mm256_blend_pd(vd[0], vd[1], 1));
    RUND("_mm256_blend_pd 0x03", _mm256_blend_pd(vd[0], vd[1], 3));
    RUND("_mm256_blend_pd 0x04", _mm256_blend_pd(vd[0], vd[1], 4));
    RUND("_mm256_blend_pd 0x05", _mm256_blend_pd(vd[0], vd[1], 5));
    RUND("_mm256_blend_pd 0x08", _mm256_blend_pd(vd[0], vd[1], 8));
    RUND("_mm256_blend_pd 0x0a", _mm256_blend_pd(vd[0], vd[1], 10));
    RUND("_mm256_blend_pd 0x0b", _mm256_blend_pd(vd[0], vd[1], 11));
    RUND("_mm256_blend_pd 0x0e", _mm256_blend_pd(vd[0], vd[1], 14));
    RUND("_mm256_blend_pd 0x0f", _mm256_blend_pd(vd[0], vd[1], 15));
}

__attribute__((noinline)) static void group10(void) {
    RUNF("_mm_permute_ps 0x00", _mm_permute_ps(xf[0], 0));
    RUNF("_mm_permute_ps 0x08", _mm_permute_ps(xf[0], 8));
    RUNF("_mm_permute_ps 0x1b", _mm_permute_ps(xf[0], 27));
    RUNF("_mm_permute_ps 0x21", _mm_permute_ps(xf[0], 33));
    RUNF("_mm_permute_ps 0x31", _mm_permute_ps(xf[0], 49));
    RUNF("_mm_permute_ps 0x4e", _mm_permute_ps(xf[0], 78));
    RUNF("_mm_permute_ps 0x55", _mm_permute_ps(xf[0], 85));
    RUNF("_mm_permute_ps 0x80", _mm_permute_ps(xf[0], 128));
    RUNF("_mm_permute_ps 0x88", _mm_permute_ps(xf[0], 136));
    RUNF("_mm_permute_ps 0x93", _mm_permute_ps(xf[0], 147));
    RUNF("_mm_permute_ps 0xaa", _mm_permute_ps(xf[0], 170));
    RUNF("_mm_permute_ps 0xe4", _mm_permute_ps(xf[0], 228));
    RUNF("_mm_permute_ps 0xff", _mm_permute_ps(xf[0], 255));
    RUND("_mm_permute_pd 0x00", _mm_permute_pd(xd[0], 0));
    RUND("_mm_permute_pd 0x01", _mm_permute_pd(xd[0], 1));
    RUND("_mm_permute_pd 0x02", _mm_permute_pd(xd[0], 2));
    RUND("_mm_permute_pd 0x03", _mm_permute_pd(xd[0], 3));
    RUNF("_mm256_permute_ps 0x00", _mm256_permute_ps(vf[0], 0));
    RUNF("_mm256_permute_ps 0x08", _mm256_permute_ps(vf[0], 8));
    RUNF("_mm256_permute_ps 0x1b", _mm256_permute_ps(vf[0], 27));
    RUNF("_mm256_permute_ps 0x21", _mm256_permute_ps(vf[0], 33));
    RUNF("_mm256_permute_ps 0x31", _mm256_permute_ps(vf[0], 49));
    RUNF("_mm256_permute_ps 0x4e", _mm256_permute_ps(vf[0], 78));
    RUNF("_mm256_permute_ps 0x55", _mm256_permute_ps(vf[0], 85));
    RUNF("_mm256_permute_ps 0x80", _mm256_permute_ps(vf[0], 128));
    RUNF("_mm256_permute_ps 0x88", _mm256_permute_ps(vf[0], 136));
    RUNF("_mm256_permute_ps 0x93", _mm256_permute_ps(vf[0], 147));
    RUNF("_mm256_permute_ps 0xaa", _mm256_permute_ps(vf[0], 170));
    RUNF("_mm256_permute_ps 0xe4", _mm256_permute_ps(vf[0], 228));
    RUNF("_mm256_permute_ps 0xff", _mm256_permute_ps(vf[0], 255));
    RUND("_mm256_permute_pd 0x00", _mm256_permute_pd(vd[0], 0));
    RUND("_mm256_permute_pd 0x01", _mm256_permute_pd(vd[0], 1));
    RUND("_mm256_permute_pd 0x03", _mm256_permute_pd(vd[0], 3));
    RUND("_mm256_permute_pd 0x04", _mm256_permute_pd(vd[0], 4));
    RUND("_mm256_permute_pd 0x05", _mm256_permute_pd(vd[0], 5));
    RUND("_mm256_permute_pd 0x08", _mm256_permute_pd(vd[0], 8));
    RUND("_mm256_permute_pd 0x0a", _mm256_permute_pd(vd[0], 10));
    RUND("_mm256_permute_pd 0x0b", _mm256_permute_pd(vd[0], 11));
    RUND("_mm256_permute_pd 0x0e", _mm256_permute_pd(vd[0], 14));
    RUND("_mm256_permute_pd 0x0f", _mm256_permute_pd(vd[0], 15));
}

__attribute__((noinline)) static void group11(void) {
    RUNF("_mm256_permute2f128_ps 0x00", _mm256_permute2f128_ps(vf[0], vf[1], 0));
    RUNF("_mm256_permute2f128_ps 0x08", _mm256_permute2f128_ps(vf[0], vf[1], 8));
    RUNF("_mm256_permute2f128_ps 0x1b", _mm256_permute2f128_ps(vf[0], vf[1], 27));
    RUNF("_mm256_permute2f128_ps 0x21", _mm256_permute2f128_ps(vf[0], vf[1], 33));
    RUNF("_mm256_permute2f128_ps 0x31", _mm256_permute2f128_ps(vf[0], vf[1], 49));
    RUNF("_mm256_permute2f128_ps 0x4e", _mm256_permute2f128_ps(vf[0], vf[1], 78));
    RUNF("_mm256_permute2f128_ps 0x55", _mm256_permute2f128_ps(vf[0], vf[1], 85));
    RUNF("_mm256_permute2f128_ps 0x80", _mm256_permute2f128_ps(vf[0], vf[1], 128));
    RUNF("_mm256_permute2f128_ps 0x88", _mm256_permute2f128_ps(vf[0], vf[1], 136));
    RUNF("_mm256_permute2f128_ps 0x93", _mm256_permute2f128_ps(vf[0], vf[1], 147));
    RUNF("_mm256_permute2f128_ps 0xaa", _mm256_permute2f128_ps(vf[0], vf[1], 170));
    RUNF("_mm256_permute2f128_ps 0xe4", _mm256_permute2f128_ps(vf[0], vf[1], 228));
    RUNF("_mm256_permute2f128_ps 0xff", _mm256_permute2f128_ps(vf[0], vf[1], 255));
    RUNF("_mm256_extractf128_ps 0", _mm256_extractf128_ps(vf[0], 0));
    RUNF("_mm256_extractf128_ps 1", _mm256_extractf128_ps(vf[0], 1));
    RUNF("_mm256_insertf128_ps 0", _mm256_insertf128_ps(vf[0], xf[1], 0));
    RUNF("_mm256_insertf128_ps 1", _mm256_insertf128_ps(vf[0], xf[1], 1));
    RUND("_mm256_permute2f128_pd 0x00", _mm256_permute2f128_pd(vd[0], vd[1], 0));
    RUND("_mm256_permute2f128_pd 0x08", _mm256_permute2f128_pd(vd[0], vd[1], 8));
    RUND("_mm256_permute2f128_pd 0x1b", _mm256_permute2f128_pd(vd[0], vd[1], 27));
    RUND("_mm256_permute2f128_pd 0x21", _mm256_permute2f128_pd(vd[0], vd[1], 33));
    RUND("_mm256_permute2f128_pd 0x31", _mm256_permute2f128_pd(vd[0], vd[1], 49));
    RUND("_mm256_permute2f128_pd 0x4e", _mm256_permute2f128_pd(vd[0], vd[1], 78));
    RUND("_mm256_permute2f128_pd 0x55", _mm256_permute2f128_pd(vd[0], vd[1], 85));
    RUND("_mm256_permute2f128_pd 0x80", _mm256_permute2f128_pd(vd[0], vd[1], 128));
    RUND("_mm256_permute2f128_pd 0x88", _mm256_permute2f128_pd(vd[0], vd[1], 136));
    RUND("_mm256_permute2f128_pd 0x93", _mm256_permute2f128_pd(vd[0], vd[1], 147));
    RUND("_mm256_permute2f128_pd 0xaa", _mm256_permute2f128_pd(vd[0], vd[1], 170));
    RUND("_mm256_permute2f128_pd 0xe4", _mm256_permute2f128_pd(vd[0], vd[1], 228));
    RUND("_mm256_permute2f128_pd 0xff", _mm256_permute2f128_pd(vd[0], vd[1], 255));
    RUND("_mm256_extractf128_pd 0", _mm256_extractf128_pd(vd[0], 0));
    RUND("_mm256_extractf128_pd 1", _mm256_extractf128_pd(vd[0], 1));
    RUND("_mm256_insertf128_pd 0", _mm256_insertf128_pd(vd[0], xd[1], 0));
    RUND("_mm256_insertf128_pd 1", _mm256_insertf128_pd(vd[0], xd[1], 1));
    RUNR("_mm256_permute2f128_si256 0x00", _mm256_permute2f128_si256(vi[0], vi[1], 0));
    RUNR("_mm256_permute2f128_si256 0x08", _mm256_permute2f128_si256(vi[0], vi[1], 8));
    RUNR("_mm256_permute2f128_si256 0x1b", _mm256_permute2f128_si256(vi[0], vi[1], 27));
    RUNR("_mm256_permute2f128_si256 0x21", _mm256_permute2f128_si256(vi[0], vi[1], 33));
    RUNR("_mm256_permute2f128_si256 0x31", _mm256_permute2f128_si256(vi[0], vi[1], 49));
    RUNR("_mm256_permute2f128_si256 0x4e", _mm256_permute2f128_si256(vi[0], vi[1], 78));
}

__attribute__((noinline)) static void group12(void) {
    RUNR("_mm256_permute2f128_si256 0x55", _mm256_permute2f128_si256(vi[0], vi[1], 85));
    RUNR("_mm256_permute2f128_si256 0x80", _mm256_permute2f128_si256(vi[0], vi[1], 128));
    RUNR("_mm256_permute2f128_si256 0x88", _mm256_permute2f128_si256(vi[0], vi[1], 136));
    RUNR("_mm256_permute2f128_si256 0x93", _mm256_permute2f128_si256(vi[0], vi[1], 147));
    RUNR("_mm256_permute2f128_si256 0xaa", _mm256_permute2f128_si256(vi[0], vi[1], 170));
    RUNR("_mm256_permute2f128_si256 0xe4", _mm256_permute2f128_si256(vi[0], vi[1], 228));
    RUNR("_mm256_permute2f128_si256 0xff", _mm256_permute2f128_si256(vi[0], vi[1], 255));
    RUNR("_mm256_extractf128_si256 0", _mm256_extractf128_si256(vi[0], 0));
    RUNR("_mm256_extractf128_si256 1", _mm256_extractf128_si256(vi[0], 1));
    RUNR("_mm256_insertf128_si256 0", _mm256_insertf128_si256(vi[0], xi[1], 0));
    RUNR("_mm256_insertf128_si256 1", _mm256_insertf128_si256(vi[0], xi[1], 1));
    RUNR("_mm256_alignr_epi8 0", _mm256_alignr_epi8(vi[0], vi[1], 0));
    RUNR("_mm256_alignr_epi8 1", _mm256_alignr_epi8(vi[0], vi[1], 1));
    RUNR("_mm256_alignr_epi8 4", _mm256_alignr_epi8(vi[0], vi[1], 4));
    RUNR("_mm256_alignr_epi8 8", _mm256_alignr_epi8(vi[0], vi[1], 8));
    RUNR("_mm256_alignr_epi8 15", _mm256_alignr_epi8(vi[0], vi[1], 15));
    RUNR("_mm256_alignr_epi8 16", _mm256_alignr_epi8(vi[0], vi[1], 16));
    RUNR("_mm256_alignr_epi8 17", _mm256_alignr_epi8(vi[0], vi[1], 17));
    RUNR("_mm256_alignr_epi8 31", _mm256_alignr_epi8(vi[0], vi[1], 31));
    RUNR("_mm256_alignr_epi8 32", _mm256_alignr_epi8(vi[0], vi[1], 32));
    RUNR("_mm256_alignr_epi8 40", _mm256_alignr_epi8(vi[0], vi[1], 40));
    RUNR("_mm256_slli_si256 0", _mm256_slli_si256(vi[0], 0));
    RUNR("_mm256_slli_si256 1", _mm256_slli_si256(vi[0], 1));
    RUNR("_mm256_slli_si256 4", _mm256_slli_si256(vi[0], 4));
    RUNR("_mm256_slli_si256 8", _mm256_slli_si256(vi[0], 8));
    RUNR("_mm256_slli_si256 15", _mm256_slli_si256(vi[0], 15));
    RUNR("_mm256_slli_si256 16", _mm256_slli_si256(vi[0], 16));
    RUNR("_mm256_slli_si256 17", _mm256_slli_si256(vi[0], 17));
    RUNR("_mm256_slli_si256 31", _mm256_slli_si256(vi[0], 31));
    RUNR("_mm256_slli_si256 32", _mm256_slli_si256(vi[0], 32));
    RUNR("_mm256_slli_si256 40", _mm256_slli_si256(vi[0], 40));
    RUNR("_mm256_bslli_epi128 0", _mm256_bslli_epi128(vi[0], 0));
    RUNR("_mm256_bslli_epi128 1", _mm256_bslli_epi128(vi[0], 1));
    RUNR("_mm256_bslli_epi128 4", _mm256_bslli_epi128(vi[0], 4));
    RUNR("_mm256_bslli_epi128 8", _mm256_bslli_epi128(vi[0], 8));
    RUNR("_mm256_bslli_epi128 15", _mm256_bslli_epi128(vi[0], 15));
    RUNR("_mm256_bslli_epi128 16", _mm256_bslli_epi128(vi[0], 16));
    RUNR("_mm256_bslli_epi128 17", _mm256_bslli_epi128(vi[0], 17));
    RUNR("_mm256_bslli_epi128 31", _mm256_bslli_epi128(vi[0], 31));
    RUNR("_mm256_bslli_epi128 32", _mm256_bslli_epi128(vi[0], 32));
}

__attribute__((noinline)) static void group13(void) {
    RUNR("_mm256_bslli_epi128 40", _mm256_bslli_epi128(vi[0], 40));
    RUNR("_mm256_srli_si256 0", _mm256_srli_si256(vi[0], 0));
    RUNR("_mm256_srli_si256 1", _mm256_srli_si256(vi[0], 1));
    RUNR("_mm256_srli_si256 4", _mm256_srli_si256(vi[0], 4));
    RUNR("_mm256_srli_si256 8", _mm256_srli_si256(vi[0], 8));
    RUNR("_mm256_srli_si256 15", _mm256_srli_si256(vi[0], 15));
    RUNR("_mm256_srli_si256 16", _mm256_srli_si256(vi[0], 16));
    RUNR("_mm256_srli_si256 17", _mm256_srli_si256(vi[0], 17));
    RUNR("_mm256_srli_si256 31", _mm256_srli_si256(vi[0], 31));
    RUNR("_mm256_srli_si256 32", _mm256_srli_si256(vi[0], 32));
    RUNR("_mm256_srli_si256 40", _mm256_srli_si256(vi[0], 40));
    RUNR("_mm256_bsrli_epi128 0", _mm256_bsrli_epi128(vi[0], 0));
    RUNR("_mm256_bsrli_epi128 1", _mm256_bsrli_epi128(vi[0], 1));
    RUNR("_mm256_bsrli_epi128 4", _mm256_bsrli_epi128(vi[0], 4));
    RUNR("_mm256_bsrli_epi128 8", _mm256_bsrli_epi128(vi[0], 8));
    RUNR("_mm256_bsrli_epi128 15", _mm256_bsrli_epi128(vi[0], 15));
    RUNR("_mm256_bsrli_epi128 16", _mm256_bsrli_epi128(vi[0], 16));
    RUNR("_mm256_bsrli_epi128 17", _mm256_bsrli_epi128(vi[0], 17));
    RUNR("_mm256_bsrli_epi128 31", _mm256_bsrli_epi128(vi[0], 31));
    RUNR("_mm256_bsrli_epi128 32", _mm256_bsrli_epi128(vi[0], 32));
    RUNR("_mm256_bsrli_epi128 40", _mm256_bsrli_epi128(vi[0], 40));
    RUNR("_mm256_shuffle_epi32 0x00", _mm256_shuffle_epi32(vi[0], 0));
    RUNR("_mm256_shuffle_epi32 0x08", _mm256_shuffle_epi32(vi[0], 8));
    RUNR("_mm256_shuffle_epi32 0x1b", _mm256_shuffle_epi32(vi[0], 27));
    RUNR("_mm256_shuffle_epi32 0x21", _mm256_shuffle_epi32(vi[0], 33));
    RUNR("_mm256_shuffle_epi32 0x31", _mm256_shuffle_epi32(vi[0], 49));
    RUNR("_mm256_shuffle_epi32 0x4e", _mm256_shuffle_epi32(vi[0], 78));
    RUNR("_mm256_shuffle_epi32 0x55", _mm256_shuffle_epi32(vi[0], 85));
    RUNR("_mm256_shuffle_epi32 0x80", _mm256_shuffle_epi32(vi[0], 128));
    RUNR("_mm256_shuffle_epi32 0x88", _mm256_shuffle_epi32(vi[0], 136));
    RUNR("_mm256_shuffle_epi32 0x93", _mm256_shuffle_epi32(vi[0], 147));
    RUNR("_mm256_shuffle_epi32 0xaa", _mm256_shuffle_epi32(vi[0], 170));
    RUNR("_mm256_shuffle_epi32 0xe4", _mm256_shuffle_epi32(vi[0], 228));
    RUNR("_mm256_shuffle_epi32 0xff", _mm256_shuffle_epi32(vi[0], 255));
    RUNR("_mm256_shufflehi_epi16 0x00", _mm256_shufflehi_epi16(vi[0], 0));
    RUNR("_mm256_shufflehi_epi16 0x08", _mm256_shufflehi_epi16(vi[0], 8));
    RUNR("_mm256_shufflehi_epi16 0x1b", _mm256_shufflehi_epi16(vi[0], 27));
    RUNR("_mm256_shufflehi_epi16 0x21", _mm256_shufflehi_epi16(vi[0], 33));
    RUNR("_mm256_shufflehi_epi16 0x31", _mm256_shufflehi_epi16(vi[0], 49));
    RUNR("_mm256_shufflehi_epi16 0x4e", _mm256_shufflehi_epi16(vi[0], 78));
}

__attribute__((noinline)) static void group14(void) {
    RUNR("_mm256_shufflehi_epi16 0x55", _mm256_shufflehi_epi16(vi[0], 85));
    RUNR("_mm256_shufflehi_epi16 0x80", _mm256_shufflehi_epi16(vi[0], 128));
    RUNR("_mm256_shufflehi_epi16 0x88", _mm256_shufflehi_epi16(vi[0], 136));
    RUNR("_mm256_shufflehi_epi16 0x93", _mm256_shufflehi_epi16(vi[0], 147));
    RUNR("_mm256_shufflehi_epi16 0xaa", _mm256_shufflehi_epi16(vi[0], 170));
    RUNR("_mm256_shufflehi_epi16 0xe4", _mm256_shufflehi_epi16(vi[0], 228));
    RUNR("_mm256_shufflehi_epi16 0xff", _mm256_shufflehi_epi16(vi[0], 255));
    RUNR("_mm256_shufflelo_epi16 0x00", _mm256_shufflelo_epi16(vi[0], 0));
    RUNR("_mm256_shufflelo_epi16 0x08", _mm256_shufflelo_epi16(vi[0], 8));
    RUNR("_mm256_shufflelo_epi16 0x1b", _mm256_shufflelo_epi16(vi[0], 27));
    RUNR("_mm256_shufflelo_epi16 0x21", _mm256_shufflelo_epi16(vi[0], 33));
    RUNR("_mm256_shufflelo_epi16 0x31", _mm256_shufflelo_epi16(vi[0], 49));
    RUNR("_mm256_shufflelo_epi16 0x4e", _mm256_shufflelo_epi16(vi[0], 78));
    RUNR("_mm256_shufflelo_epi16 0x55", _mm256_shufflelo_epi16(vi[0], 85));
    RUNR("_mm256_shufflelo_epi16 0x80", _mm256_shufflelo_epi16(vi[0], 128));
    RUNR("_mm256_shufflelo_epi16 0x88", _mm256_shufflelo_epi16(vi[0], 136));
    RUNR("_mm256_shufflelo_epi16 0x93", _mm256_shufflelo_epi16(vi[0], 147));
    RUNR("_mm256_shufflelo_epi16 0xaa", _mm256_shufflelo_epi16(vi[0], 170));
    RUNR("_mm256_shufflelo_epi16 0xe4", _mm256_shufflelo_epi16(vi[0], 228));
    RUNR("_mm256_shufflelo_epi16 0xff", _mm256_shufflelo_epi16(vi[0], 255));
    RUNR("_mm256_blend_epi16 0x00", _mm256_blend_epi16(vi[0], vi[1], 0));
    RUNR("_mm256_blend_epi16 0x08", _mm256_blend_epi16(vi[0], vi[1], 8));
    RUNR("_mm256_blend_epi16 0x1b", _mm256_blend_epi16(vi[0], vi[1], 27));
    RUNR("_mm256_blend_epi16 0x21", _mm256_blend_epi16(vi[0], vi[1], 33));
    RUNR("_mm256_blend_epi16 0x31", _mm256_blend_epi16(vi[0], vi[1], 49));
    RUNR("_mm256_blend_epi16 0x4e", _mm256_blend_epi16(vi[0], vi[1], 78));
    RUNR("_mm256_blend_epi16 0x55", _mm256_blend_epi16(vi[0], vi[1], 85));
    RUNR("_mm256_blend_epi16 0x80", _mm256_blend_epi16(vi[0], vi[1], 128));
    RUNR("_mm256_blend_epi16 0x88", _mm256_blend_epi16(vi[0], vi[1], 136));
    RUNR("_mm256_blend_epi16 0x93", _mm256_blend_epi16(vi[0], vi[1], 147));
    RUNR("_mm256_blend_epi16 0xaa", _mm256_blend_epi16(vi[0], vi[1], 170));
    RUNR("_mm256_blend_epi16 0xe4", _mm256_blend_epi16(vi[0], vi[1], 228));
    RUNR("_mm256_blend_epi16 0xff", _mm256_blend_epi16(vi[0], vi[1], 255));
    RUNR("_mm256_blend_epi32 0x00", _mm256_blend_epi32(vi[0], vi[1], 0));
    RUNR("_mm256_blend_epi32 0x08", _mm256_blend_epi32(vi[0], vi[1], 8));
    RUNR("_mm256_blend_epi32 0x1b", _mm256_blend_epi32(vi[0], vi[1], 27));
    RUNR("_mm256_blend_epi32 0x21", _mm256_blend_epi32(vi[0], vi[1], 33));
    RUNR("_mm256_blend_epi32 0x31", _mm256_blend_epi32(vi[0], vi[1], 49));
    RUNR("_mm256_blend_epi32 0x4e", _mm256_blend_epi32(vi[0], vi[1], 78));
    RUNR("_mm256_blend_epi32 0x55", _mm256_blend_epi32(vi[0], vi[1], 85));
}

__attribute__((noinline)) static void group15(void) {
    RUNR("_mm256_blend_epi32 0x80", _mm256_blend_epi32(vi[0], vi[1], 128));
    RUNR("_mm256_blend_epi32 0x88", _mm256_blend_epi32(vi[0], vi[1], 136));
    RUNR("_mm256_blend_epi32 0x93", _mm256_blend_epi32(vi[0], vi[1], 147));
    RUNR("_mm256_blend_epi32 0xaa", _mm256_blend_epi32(vi[0], vi[1], 170));
    RUNR("_mm256_blend_epi32 0xe4", _mm256_blend_epi32(vi[0], vi[1], 228));
    RUNR("_mm256_blend_epi32 0xff", _mm256_blend_epi32(vi[0], vi[1], 255));
    RUNR("_mm_blend_epi32 0x00", _mm_blend_epi32(xi[0], xi[1], 0));
    RUNR("_mm_blend_epi32 0x01", _mm_blend_epi32(xi[0], xi[1], 1));
    RUNR("_mm_blend_epi32 0x03", _mm_blend_epi32(xi[0], xi[1], 3));
    RUNR("_mm_blend_epi32 0x04", _mm_blend_epi32(xi[0], xi[1], 4));
    RUNR("_mm_blend_epi32 0x05", _mm_blend_epi32(xi[0], xi[1], 5));
    RUNR("_mm_blend_epi32 0x08", _mm_blend_epi32(xi[0], xi[1], 8));
    RUNR("_mm_blend_epi32 0x0a", _mm_blend_epi32(xi[0], xi[1], 10));
    RUNR("_mm_blend_epi32 0x0b", _mm_blend_epi32(xi[0], xi[1], 11));
    RUNR("_mm_blend_epi32 0x0e", _mm_blend_epi32(xi[0], xi[1], 14));
    RUNR("_mm_blend_epi32 0x0f", _mm_blend_epi32(xi[0], xi[1], 15));
    RUNR("_mm256_permute4x64_epi64 0x00", _mm256_permute4x64_epi64(vi[0], 0));
    RUNR("_mm256_permute4x64_epi64 0x08", _mm256_permute4x64_epi64(vi[0], 8));
    RUNR("_mm256_permute4x64_epi64 0x1b", _mm256_permute4x64_epi64(vi[0], 27));
    RUNR("_mm256_permute4x64_epi64 0x21", _mm256_permute4x64_epi64(vi[0], 33));
    RUNR("_mm256_permute4x64_epi64 0x31", _mm256_permute4x64_epi64(vi[0], 49));
    RUNR("_mm256_permute4x64_epi64 0x4e", _mm256_permute4x64_epi64(vi[0], 78));
    RUNR("_mm256_permute4x64_epi64 0x55", _mm256_permute4x64_epi64(vi[0], 85));
    RUNR("_mm256_permute4x64_epi64 0x80", _mm256_permute4x64_epi64(vi[0], 128));
    RUNR("_mm256_permute4x64_epi64 0x88", _mm256_permute4x64_epi64(vi[0], 136));
    RUNR("_mm256_permute4x64_epi64 0x93", _mm256_permute4x64_epi64(vi[0], 147));
    RUNR("_mm256_permute4x64_epi64 0xaa", _mm256_permute4x64_epi64(vi[0], 170));
    RUNR("_mm256_permute4x64_epi64 0xe4", _mm256_permute4x64_epi64(vi[0], 228));
    RUNR("_mm256_permute4x64_epi64 0xff", _mm256_permute4x64_epi64(vi[0], 255));
    RUND("_mm256_permute4x64_pd 0x00", _mm256_permute4x64_pd(vd[0], 0));
    RUND("_mm256_permute4x64_pd 0x08", _mm256_permute4x64_pd(vd[0], 8));
    RUND("_mm256_permute4x64_pd 0x1b", _mm256_permute4x64_pd(vd[0], 27));
    RUND("_mm256_permute4x64_pd 0x21", _mm256_permute4x64_pd(vd[0], 33));
    RUND("_mm256_permute4x64_pd 0x31", _mm256_permute4x64_pd(vd[0], 49));
    RUND("_mm256_permute4x64_pd 0x4e", _mm256_permute4x64_pd(vd[0], 78));
    RUND("_mm256_permute4x64_pd 0x55", _mm256_permute4x64_pd(vd[0], 85));
    RUND("_mm256_permute4x64_pd 0x80", _mm256_permute4x64_pd(vd[0], 128));
    RUND("_mm256_permute4x64_pd 0x88", _mm256_permute4x64_pd(vd[0], 136));
    RUND("_mm256_permute4x64_pd 0x93", _mm256_permute4x64_pd(vd[0], 147));
    RUND("_mm256_permute4x64_pd 0xaa", _mm256_permute4x64_pd(vd[0], 170));
}

__attribute__((noinline)) static void group16(void) {
    RUND("_mm256_permute4x64_pd 0xe4", _mm256_permute4x64_pd(vd[0], 228));
    RUND("_mm256_permute4x64_pd 0xff", _mm256_permute4x64_pd(vd[0], 255));
    RUNR("_mm256_permute2x128_si256 0x00", _mm256_permute2x128_si256(vi[0], vi[1], 0));
    RUNR("_mm256_permute2x128_si256 0x08", _mm256_permute2x128_si256(vi[0], vi[1], 8));
    RUNR("_mm256_permute2x128_si256 0x1b", _mm256_permute2x128_si256(vi[0], vi[1], 27));
    RUNR("_mm256_permute2x128_si256 0x21", _mm256_permute2x128_si256(vi[0], vi[1], 33));
    RUNR("_mm256_permute2x128_si256 0x31", _mm256_permute2x128_si256(vi[0], vi[1], 49));
    RUNR("_mm256_permute2x128_si256 0x4e", _mm256_permute2x128_si256(vi[0], vi[1], 78));
    RUNR("_mm256_permute2x128_si256 0x55", _mm256_permute2x128_si256(vi[0], vi[1], 85));
    RUNR("_mm256_permute2x128_si256 0x80", _mm256_permute2x128_si256(vi[0], vi[1], 128));
    RUNR("_mm256_permute2x128_si256 0x88", _mm256_permute2x128_si256(vi[0], vi[1], 136));
    RUNR("_mm256_permute2x128_si256 0x93", _mm256_permute2x128_si256(vi[0], vi[1], 147));
    RUNR("_mm256_permute2x128_si256 0xaa", _mm256_permute2x128_si256(vi[0], vi[1], 170));
    RUNR("_mm256_permute2x128_si256 0xe4", _mm256_permute2x128_si256(vi[0], vi[1], 228));
    RUNR("_mm256_permute2x128_si256 0xff", _mm256_permute2x128_si256(vi[0], vi[1], 255));
    RUNR("_mm256_extracti128_si256 0", _mm256_extracti128_si256(vi[0], 0));
    RUNR("_mm256_extracti128_si256 1", _mm256_extracti128_si256(vi[0], 1));
    RUNR("_mm256_inserti128_si256 0", _mm256_inserti128_si256(vi[0], xi[1], 0));
    RUNR("_mm256_inserti128_si256 1", _mm256_inserti128_si256(vi[0], xi[1], 1));
    RUNF("_mm256_load_ps", _mm256_load_ps((void const *)(buffer + 32)));
    RUNF("_mm256_loadu_ps", _mm256_loadu_ps((void const *)(buffer + 3)));
    RUNM("_mm256_store_ps", _mm256_store_ps((void *)(scratch + 32), vf[0]));
    RUNM("_mm256_storeu_ps", _mm256_storeu_ps((void *)(scratch + 3), vf[0]));
    RUNM("_mm256_stream_ps", _mm256_stream_ps((void *)(scratch + 32), vf[0]));
    RUND("_mm256_load_pd", _mm256_load_pd((void const *)(buffer + 32)));
    RUND("_mm256_loadu_pd", _mm256_loadu_pd((void const *)(buffer + 3)));
    RUNM("_mm256_store_pd", _mm256_store_pd((void *)(scratch + 32), vd[0]));
    RUNM("_mm256_storeu_pd", _mm256_storeu_pd((void *)(scratch + 3), vd[0]));
    RUNM("_mm256_stream_pd", _mm256_stream_pd((void *)(scratch + 32), vd[0]));
    RUNR("_mm256_load_si256", _mm256_load_si256((void const *)(buffer + 32)));
    RUNR("_mm256_loadu_si256", _mm256_loadu_si256((void const *)(buffer + 3)));
    RUNM("_mm256_store_si256", _mm256_store_si256((void *)(scratch + 32), vi[0]));
    RUNM("_mm256_storeu_si256", _mm256_storeu_si256((void *)(scratch + 3), vi[0]));
    RUNM("_mm256_stream_si256", _mm256_stream_si256((void *)(scratch + 32), vi[0]));
    RUNR("_mm256_lddqu_si256", _mm256_lddqu_si256((void const *)(buffer + 3)));
    RUNF("_mm_broadcast_ss", _mm_broadcast_ss((void const *)(buffer + 3)));
    RUNF("_mm256_broadcast_ss", _mm256_broadcast_ss((void const *)(buffer + 3)));
    RUND("_mm256_broadcast_sd", _mm256_broadcast_sd((void const *)(buffer + 3)));
    RUNF("_mm256_broadcast_ps", _mm256_broadcast_ps((void const *)(buffer + 3)));
    RUND("_mm256_broadcast_pd", _mm256_broadcast_pd((void const *)(buffer + 3)));
}

__attribute__((noinline)) static void group17(void) {
    RUNF("_mm_maskload_ps", _mm_maskload_ps((void const *)(buffer + 8), xi[0]));
    RUNM("_mm_maskstore_ps", _mm_maskstore_ps((void *)(scratch + 3), xi[0], xf[1]));
    RUNF("_mm256_maskload_ps", _mm256_maskload_ps((void const *)(buffer + 8), vi[0]));
    RUNM("_mm256_maskstore_ps", _mm256_maskstore_ps((void *)(scratch + 3), vi[0], vf[1]));
    RUND("_mm_maskload_pd", _mm_maskload_pd((void const *)(buffer + 8), xi[0]));
    RUNM("_mm_maskstore_pd", _mm_maskstore_pd((void *)(scratch + 3), xi[0], xd[1]));
    RUND("_mm256_maskload_pd", _mm256_maskload_pd((void const *)(buffer + 8), vi[0]));
    RUNM("_mm256_maskstore_pd", _mm256_maskstore_pd((void *)(scratch + 3), vi[0], vd[1]));
    RUNF("_mm256_loadu2_m128", _mm256_loadu2_m128((void const *)(buffer + 40), (void const *)(buffer + 5)));
    RUNM("_mm256_storeu2_m128", _mm256_storeu2_m128((void *)(scratch + 40), (void *)(scratch + 5), vf[0]));
    RUND("_mm256_loadu2_m128d", _mm256_loadu2_m128d((void const *)(buffer + 40), (void const *)(buffer + 5)));
    RUNM("_mm256_storeu2_m128d", _mm256_storeu2_m128d((void *)(scratch + 40), (void *)(scratch + 5), vd[0]));
    RUNR("_mm256_loadu2_m128i", _mm256_loadu2_m128i((void const *)(buffer + 40), (void const *)(buffer + 5)));
    RUNM("_mm256_storeu2_m128i", _mm256_storeu2_m128i((void *)(scratch + 40), (void *)(scratch + 5), vi[0]));
    RUNR("_mm256_stream_load_si256", _mm256_stream_load_si256((void const *)(buffer + 32)));
    RUNR("_mm_maskload_epi32", _mm_maskload_epi32((void const *)(buffer + 8), xi[0]));
    RUNM("_mm_maskstore_epi32", _mm_maskstore_epi32((void *)(scratch + 3), xi[0], xi[1]));
    RUNR("_mm256_maskload_epi32", _mm256_maskload_epi32((void const *)(buffer + 8), vi[0]));
    RUNM("_mm256_maskstore_epi32", _mm256_maskstore_epi32((void *)(scratch + 3), vi[0], vi[1]));
    RUNR("_mm_maskload_epi64", _mm_maskload_epi64((void const *)(buffer + 8), xi[0]));
    RUNM("_mm_maskstore_epi64", _mm_maskstore_epi64((void *)(scratch + 3), xi[0], xi[1]));
    RUNR("_mm256_maskload_epi64", _mm256_maskload_epi64((void const *)(buffer + 8), vi[0]));
    RUNM("_mm256_maskstore_epi64", _mm256_maskstore_epi64((void *)(scratch + 3), vi[0], vi[1]));
    RUNF("_mm_i32gather_ps 1", _mm_i32gather_ps((void const *)(buffer + 512), near128_32(), 1));
    RUNF("_mm_i32gather_ps 4", _mm_i32gather_ps((void const *)(buffer + 512), near128_32(), 4));
    RUNF("_mm_i32gather_ps 8", _mm_i32gather_ps((void const *)(buffer + 512), near128_32(), 8));
    RUNF("_mm_mask_i32gather_ps 1", _mm_mask_i32gather_ps(xf[0], (void const *)(buffer + 512), near128_32(), xf[1], 1));
    RUNF("_mm_mask_i32gather_ps 4", _mm_mask_i32gather_ps(xf[0], (void const *)(buffer + 512), near128_32(), xf[1], 4));
    RUNF("_mm_mask_i32gather_ps 8", _mm_mask_i32gather_ps(xf[0], (void const *)(buffer + 512), near128_32(), xf[1], 8));
    RUNF("_mm256_i32gather_ps 1", _mm256_i32gather_ps((void const *)(buffer + 512), near256_32(), 1));
    RUNF("_mm256_i32gather_ps 4", _mm256_i32gather_ps((void const *)(buffer + 512), near256_32(), 4));
    RUNF("_mm256_i32gather_ps 8", _mm256_i32gather_ps((void const *)(buffer + 512), near256_32(), 8));
    RUNF("_mm256_mask_i32gather_ps 1", _mm256_mask_i32gather_ps(vf[0], (void const *)(buffer + 512), near256_32(), vf[1], 1));
    RUNF("_mm256_mask_i32gather_ps 4", _mm256_mask_i32gather_ps(vf[0], (void const *)(buffer + 512), near256_32(), vf[1], 4));
    RUNF("_mm256_mask_i32gather_ps 8", _mm256_mask_i32gather_ps(vf[0], (void const *)(buffer + 512), near256_32(), vf[1], 8));
    RUND("_mm_i32gather_pd 1", _mm_i32gather_pd((void const *)(buffer + 512), near128_32(), 1));
    RUND("_mm_i32gather_pd 4", _mm_i32gather_pd((void const *)(buffer + 512), near128_32(), 4));
    RUND("_mm_i32gather_pd 8", _mm_i32gather_pd((void const *)(buffer + 512), near128_32(), 8));
    RUND("_mm_mask_i32gather_pd 1", _mm_mask_i32gather_pd(xd[0], (void const *)(buffer + 512), near128_32(), xd[1], 1));
    RUND("_mm_mask_i32gather_pd 4", _mm_mask_i32gather_pd(xd[0], (void const *)(buffer + 512), near128_32(), xd[1], 4));
}

__attribute__((noinline)) static void group18(void) {
    RUND("_mm_mask_i32gather_pd 8", _mm_mask_i32gather_pd(xd[0], (void const *)(buffer + 512), near128_32(), xd[1], 8));
    RUND("_mm256_i32gather_pd 1", _mm256_i32gather_pd((void const *)(buffer + 512), near128_32(), 1));
    RUND("_mm256_i32gather_pd 4", _mm256_i32gather_pd((void const *)(buffer + 512), near128_32(), 4));
    RUND("_mm256_i32gather_pd 8", _mm256_i32gather_pd((void const *)(buffer + 512), near128_32(), 8));
    RUND("_mm256_mask_i32gather_pd 1", _mm256_mask_i32gather_pd(vd[0], (void const *)(buffer + 512), near128_32(), vd[1], 1));
    RUND("_mm256_mask_i32gather_pd 4", _mm256_mask_i32gather_pd(vd[0], (void const *)(buffer + 512), near128_32(), vd[1], 4));
    RUND("_mm256_mask_i32gather_pd 8", _mm256_mask_i32gather_pd(vd[0], (void const *)(buffer + 512), near128_32(), vd[1], 8));
    RUNR("_mm_i32gather_epi32 1", _mm_i32gather_epi32((void const *)(buffer + 512), near128_32(), 1));
    RUNR("_mm_i32gather_epi32 4", _mm_i32gather_epi32((void const *)(buffer + 512), near128_32(), 4));
    RUNR("_mm_i32gather_epi32 8", _mm_i32gather_epi32((void const *)(buffer + 512), near128_32(), 8));
    RUNR("_mm_mask_i32gather_epi32 1", _mm_mask_i32gather_epi32(xi[0], (void const *)(buffer + 512), near128_32(), xi[1], 1));
    RUNR("_mm_mask_i32gather_epi32 4", _mm_mask_i32gather_epi32(xi[0], (void const *)(buffer + 512), near128_32(), xi[1], 4));
    RUNR("_mm_mask_i32gather_epi32 8", _mm_mask_i32gather_epi32(xi[0], (void const *)(buffer + 512), near128_32(), xi[1], 8));
    RUNR("_mm256_i32gather_epi32 1", _mm256_i32gather_epi32((void const *)(buffer + 512), near256_32(), 1));
    RUNR("_mm256_i32gather_epi32 4", _mm256_i32gather_epi32((void const *)(buffer + 512), near256_32(), 4));
    RUNR("_mm256_i32gather_epi32 8", _mm256_i32gather_epi32((void const *)(buffer + 512), near256_32(), 8));
    RUNR("_mm256_mask_i32gather_epi32 1", _mm256_mask_i32gather_epi32(vi[0], (void const *)(buffer + 512), near256_32(), vi[1], 1));
    RUNR("_mm256_mask_i32gather_epi32 4", _mm256_mask_i32gather_epi32(vi[0], (void const *)(buffer + 512), near256_32(), vi[1], 4));
    RUNR("_mm256_mask_i32gather_epi32 8", _mm256_mask_i32gather_epi32(vi[0], (void const *)(buffer + 512), near256_32(), vi[1], 8));
    RUNR("_mm_i32gather_epi64 1", _mm_i32gather_epi64((void const *)(buffer + 512), near128_32(), 1));
    RUNR("_mm_i32gather_epi64 4", _mm_i32gather_epi64((void const *)(buffer + 512), near128_32(), 4));
    RUNR("_mm_i32gather_epi64 8", _mm_i32gather_epi64((void const *)(buffer + 512), near128_32(), 8));
    RUNR("_mm_mask_i32gather_epi64 1", _mm_mask_i32gather_epi64(xi[0], (void const *)(buffer + 512), near128_32(), xi[1], 1));
    RUNR("_mm_mask_i32gather_epi64 4", _mm_mask_i32gather_epi64(xi[0], (void const *)(buffer + 512), near128_32(), xi[1], 4));
    RUNR("_mm_mask_i32gather_epi64 8", _mm_mask_i32gather_epi64(xi[0], (void const *)(buffer + 512), near128_32(), xi[1], 8));
    RUNR("_mm256_i32gather_epi64 1", _mm256_i32gather_epi64((void const *)(buffer + 512), near128_32(), 1));
    RUNR("_mm256_i32gather_epi64 4", _mm256_i32gather_epi64((void const *)(buffer + 512), near128_32(), 4));
    RUNR("_mm256_i32gather_epi64 8", _mm256_i32gather_epi64((void const *)(buffer + 512), near128_32(), 8));
    RUNR("_mm256_mask_i32gather_epi64 1", _mm256_mask_i32gather_epi64(vi[0], (void const *)(buffer + 512), near128_32(), vi[1], 1));
    RUNR("_mm256_mask_i32gather_epi64 4", _mm256_mask_i32gather_epi64(vi[0], (void const *)(buffer + 512), near128_32(), vi[1], 4));
    RUNR("_mm256_mask_i32gather_epi64 8", _mm256_mask_i32gather_epi64(vi[0], (void const *)(buffer + 512), near128_32(), vi[1], 8));
    RUNF("_mm_i64gather_ps 1", _mm_i64gather_ps((void const *)(buffer + 512), near128_64(), 1));
    RUNF("_mm_i64gather_ps 4", _mm_i64gather_ps((void const *)(buffer + 512), near128_64(), 4));
    RUNF("_mm_i64gather_ps 8", _mm_i64gather_ps((void const *)(buffer + 512), near128_64(), 8));
    RUNF("_mm_mask_i64gather_ps 1", _mm_mask_i64gather_ps(xf[0], (void const *)(buffer + 512), near128_64(), xf[1], 1));
    RUNF("_mm_mask_i64gather_ps 4", _mm_mask_i64gather_ps(xf[0], (void const *)(buffer + 512), near128_64(), xf[1], 4));
    RUNF("_mm_mask_i64gather_ps 8", _mm_mask_i64gather_ps(xf[0], (void const *)(buffer + 512), near128_64(), xf[1], 8));
    RUNF("_mm256_i64gather_ps 1", _mm256_i64gather_ps((void const *)(buffer + 512), near256_64(), 1));
    RUNF("_mm256_i64gather_ps 4", _mm256_i64gather_ps((void const *)(buffer + 512), near256_64(), 4));
    RUNF("_mm256_i64gather_ps 8", _mm256_i64gather_ps((void const *)(buffer + 512), near256_64(), 8));
}

__attribute__((noinline)) static void group19(void) {
    RUNF("_mm256_mask_i64gather_ps 1", _mm256_mask_i64gather_ps(xf[0], (void const *)(buffer + 512), near256_64(), xf[1], 1));
    RUNF("_mm256_mask_i64gather_ps 4", _mm256_mask_i64gather_ps(xf[0], (void const *)(buffer + 512), near256_64(), xf[1], 4));
    RUNF("_mm256_mask_i64gather_ps 8", _mm256_mask_i64gather_ps(xf[0], (void const *)(buffer + 512), near256_64(), xf[1], 8));
    RUND("_mm_i64gather_pd 1", _mm_i64gather_pd((void const *)(buffer + 512), near128_64(), 1));
    RUND("_mm_i64gather_pd 4", _mm_i64gather_pd((void const *)(buffer + 512), near128_64(), 4));
    RUND("_mm_i64gather_pd 8", _mm_i64gather_pd((void const *)(buffer + 512), near128_64(), 8));
    RUND("_mm_mask_i64gather_pd 1", _mm_mask_i64gather_pd(xd[0], (void const *)(buffer + 512), near128_64(), xd[1], 1));
    RUND("_mm_mask_i64gather_pd 4", _mm_mask_i64gather_pd(xd[0], (void const *)(buffer + 512), near128_64(), xd[1], 4));
    RUND("_mm_mask_i64gather_pd 8", _mm_mask_i64gather_pd(xd[0], (void const *)(buffer + 512), near128_64(), xd[1], 8));
    RUND("_mm256_i64gather_pd 1", _mm256_i64gather_pd((void const *)(buffer + 512), near256_64(), 1));
    RUND("_mm256_i64gather_pd 4", _mm256_i64gather_pd((void const *)(buffer + 512), near256_64(), 4));
    RUND("_mm256_i64gather_pd 8", _mm256_i64gather_pd((void const *)(buffer + 512), near256_64(), 8));
    RUND("_mm256_mask_i64gather_pd 1", _mm256_mask_i64gather_pd(vd[0], (void const *)(buffer + 512), near256_64(), vd[1], 1));
    RUND("_mm256_mask_i64gather_pd 4", _mm256_mask_i64gather_pd(vd[0], (void const *)(buffer + 512), near256_64(), vd[1], 4));
    RUND("_mm256_mask_i64gather_pd 8", _mm256_mask_i64gather_pd(vd[0], (void const *)(buffer + 512), near256_64(), vd[1], 8));
    RUNR("_mm_i64gather_epi32 1", _mm_i64gather_epi32((void const *)(buffer + 512), near128_64(), 1));
    RUNR("_mm_i64gather_epi32 4", _mm_i64gather_epi32((void const *)(buffer + 512), near128_64(), 4));
    RUNR("_mm_i64gather_epi32 8", _mm_i64gather_epi32((void const *)(buffer + 512), near128_64(), 8));
    RUNR("_mm_mask_i64gather_epi32 1", _mm_mask_i64gather_epi32(xi[0], (void const *)(buffer + 512), near128_64(), xi[1], 1));
    RUNR("_mm_mask_i64gather_epi32 4", _mm_mask_i64gather_epi32(xi[0], (void const *)(buffer + 512), near128_64(), xi[1], 4));
    RUNR("_mm_mask_i64gather_epi32 8", _mm_mask_i64gather_epi32(xi[0], (void const *)(buffer + 512), near128_64(), xi[1], 8));
    RUNR("_mm256_i64gather_epi32 1", _mm256_i64gather_epi32((void const *)(buffer + 512), near256_64(), 1));
    RUNR("_mm256_i64gather_epi32 4", _mm256_i64gather_epi32((void const *)(buffer + 512), near256_64(), 4));
    RUNR("_mm256_i64gather_epi32 8", _mm256_i64gather_epi32((void const *)(buffer + 512), near256_64(), 8));
    RUNR("_mm256_mask_i64gather_epi32 1", _mm256_mask_i64gather_epi32(xi[0], (void const *)(buffer + 512), near256_64(), xi[1], 1));
    RUNR("_mm256_mask_i64gather_epi32 4", _mm256_mask_i64gather_epi32(xi[0], (void const *)(buffer + 512), near256_64(), xi[1], 4));
    RUNR("_mm256_mask_i64gather_epi32 8", _mm256_mask_i64gather_epi32(xi[0], (void const *)(buffer + 512), near256_64(), xi[1], 8));
    RUNR("_mm_i64gather_epi64 1", _mm_i64gather_epi64((void const *)(buffer + 512), near128_64(), 1));
    RUNR("_mm_i64gather_epi64 4", _mm_i64gather_epi64((void const *)(buffer + 512), near128_64(), 4));
    RUNR("_mm_i64gather_epi64 8", _mm_i64gather_epi64((void const *)(buffer + 512), near128_64(), 8));
    RUNR("_mm_mask_i64gather_epi64 1", _mm_mask_i64gather_epi64(xi[0], (void const *)(buffer + 512), near128_64(), xi[1], 1));
    RUNR("_mm_mask_i64gather_epi64 4", _mm_mask_i64gather_epi64(xi[0], (void const *)(buffer + 512), near128_64(), xi[1], 4));
    RUNR("_mm_mask_i64gather_epi64 8", _mm_mask_i64gather_epi64(xi[0], (void const *)(buffer + 512), near128_64(), xi[1], 8));
    RUNR("_mm256_i64gather_epi64 1", _mm256_i64gather_epi64((void const *)(buffer + 512), near256_64(), 1));
    RUNR("_mm256_i64gather_epi64 4", _mm256_i64gather_epi64((void const *)(buffer + 512), near256_64(), 4));
    RUNR("_mm256_i64gather_epi64 8", _mm256_i64gather_epi64((void const *)(buffer + 512), near256_64(), 8));
    RUNR("_mm256_mask_i64gather_epi64 1", _mm256_mask_i64gather_epi64(vi[0], (void const *)(buffer + 512), near256_64(), vi[1], 1));
    RUNR("_mm256_mask_i64gather_epi64 4", _mm256_mask_i64gather_epi64(vi[0], (void const *)(buffer + 512), near256_64(), vi[1], 4));
    RUNR("_mm256_mask_i64gather_epi64 8", _mm256_mask_i64gather_epi64(vi[0], (void const *)(buffer + 512), near256_64(), vi[1], 8));
    RUNR("_mm_hadd_epi16", _mm_hadd_epi16(xi[0], xi[1]));
}

__attribute__((noinline)) static void group20(void) {
    RUNR("_mm_hadd_epi32", _mm_hadd_epi32(xi[0], xi[1]));
    RUNR("_mm_hadds_epi16", _mm_hadds_epi16(xi[0], xi[1]));
    RUNR("_mm_hsub_epi16", _mm_hsub_epi16(xi[0], xi[1]));
    RUNR("_mm_hsub_epi32", _mm_hsub_epi32(xi[0], xi[1]));
    RUNR("_mm_hsubs_epi16", _mm_hsubs_epi16(xi[0], xi[1]));
    RUNR("_mm_maddubs_epi16", _mm_maddubs_epi16(xi[0], xi[1]));
    RUNR("_mm_mulhrs_epi16", _mm_mulhrs_epi16(xi[0], xi[1]));
    RUNR("_mm_shuffle_epi8", _mm_shuffle_epi8(xi[0], xi[1]));
    RUNR("_mm_sign_epi8", _mm_sign_epi8(xi[0], xi[1]));
    RUNR("_mm_sign_epi16", _mm_sign_epi16(xi[0], xi[1]));
    RUNR("_mm_sign_epi32", _mm_sign_epi32(xi[0], xi[1]));
    RUNR("_mm_cmpeq_epi64", _mm_cmpeq_epi64(xi[0], xi[1]));
    RUNR("_mm_cmpgt_epi64", _mm_cmpgt_epi64(xi[0], xi[1]));
    RUNR("_mm_min_epi8", _mm_min_epi8(xi[0], xi[1]));
    RUNR("_mm_max_epi8", _mm_max_epi8(xi[0], xi[1]));
    RUNR("_mm_min_epu16", _mm_min_epu16(xi[0], xi[1]));
    RUNR("_mm_max_epu16", _mm_max_epu16(xi[0], xi[1]));
    RUNR("_mm_min_epi32", _mm_min_epi32(xi[0], xi[1]));
    RUNR("_mm_max_epi32", _mm_max_epi32(xi[0], xi[1]));
    RUNR("_mm_min_epu32", _mm_min_epu32(xi[0], xi[1]));
    RUNR("_mm_max_epu32", _mm_max_epu32(xi[0], xi[1]));
    RUNR("_mm_mullo_epi32", _mm_mullo_epi32(xi[0], xi[1]));
    RUNR("_mm_mul_epi32", _mm_mul_epi32(xi[0], xi[1]));
    RUNR("_mm_packus_epi32", _mm_packus_epi32(xi[0], xi[1]));
    RUNR("_mm_abs_epi8", _mm_abs_epi8(xi[0]));
    RUNR("_mm_abs_epi16", _mm_abs_epi16(xi[0]));
    RUNR("_mm_abs_epi32", _mm_abs_epi32(xi[0]));
    RUNR("_mm_cvtepi8_epi32", _mm_cvtepi8_epi32(xi[0]));
    RUNR("_mm_cvtepi16_epi32", _mm_cvtepi16_epi32(xi[0]));
    RUNR("_mm_cvtepi8_epi64", _mm_cvtepi8_epi64(xi[0]));
    RUNR("_mm_cvtepi32_epi64", _mm_cvtepi32_epi64(xi[0]));
    RUNR("_mm_cvtepi16_epi64", _mm_cvtepi16_epi64(xi[0]));
    RUNR("_mm_cvtepi8_epi16", _mm_cvtepi8_epi16(xi[0]));
    RUNR("_mm_cvtepu8_epi32", _mm_cvtepu8_epi32(xi[0]));
    RUNR("_mm_cvtepu16_epi32", _mm_cvtepu16_epi32(xi[0]));
    RUNR("_mm_cvtepu8_epi64", _mm_cvtepu8_epi64(xi[0]));
    RUNR("_mm_cvtepu32_epi64", _mm_cvtepu32_epi64(xi[0]));
    RUNR("_mm_cvtepu16_epi64", _mm_cvtepu16_epi64(xi[0]));
    RUNR("_mm_cvtepu8_epi16", _mm_cvtepu8_epi16(xi[0]));
    RUNR("_mm_testz_si128", _mm_testz_si128(xi[0], xi[1]));
}

__attribute__((noinline)) static void group21(void) {
    RUNR("_mm_testc_si128", _mm_testc_si128(xi[0], xi[1]));
    RUNR("_mm_testnzc_si128", _mm_testnzc_si128(xi[0], xi[1]));
    RUNF("_mm_hadd_ps", _mm_hadd_ps(xf[0], xf[1]));
    RUNF("_mm_hsub_ps", _mm_hsub_ps(xf[0], xf[1]));
    RUNF("_mm_blendv_ps", _mm_blendv_ps(xf[0], xf[1], xf[2]));
    RUNF("_mm_blend_ps 0", _mm_blend_ps(xf[0], xf[1], 0));
    RUNF("_mm_blend_ps 1", _mm_blend_ps(xf[0], xf[1], 1));
    RUNF("_mm_blend_ps 2", _mm_blend_ps(xf[0], xf[1], 2));
    RUNF("_mm_blend_ps 3", _mm_blend_ps(xf[0], xf[1], 3));
    RUNF("_mm_blend_ps 4", _mm_blend_ps(xf[0], xf[1], 4));
    RUNF("_mm_blend_ps 5", _mm_blend_ps(xf[0], xf[1], 5));
    RUNF("_mm_blend_ps 6", _mm_blend_ps(xf[0], xf[1], 6));
    RUNF("_mm_blend_ps 7", _mm_blend_ps(xf[0], xf[1], 7));
    RUNF("_mm_blend_ps 8", _mm_blend_ps(xf[0], xf[1], 8));
    RUNF("_mm_blend_ps 9", _mm_blend_ps(xf[0], xf[1], 9));
    RUNF("_mm_blend_ps 10", _mm_blend_ps(xf[0], xf[1], 10));
    RUNF("_mm_blend_ps 11", _mm_blend_ps(xf[0], xf[1], 11));
    RUNF("_mm_blend_ps 12", _mm_blend_ps(xf[0], xf[1], 12));
    RUNF("_mm_blend_ps 13", _mm_blend_ps(xf[0], xf[1], 13));
    RUNF("_mm_blend_ps 14", _mm_blend_ps(xf[0], xf[1], 14));
    RUNF("_mm_blend_ps 15", _mm_blend_ps(xf[0], xf[1], 15));
    RUNF("_mm_round_ps 0", _mm_round_ps(xf[0], 0));
    RUNF("_mm_round_ps 1", _mm_round_ps(xf[0], 1));
    RUNF("_mm_round_ps 2", _mm_round_ps(xf[0], 2));
    RUNF("_mm_round_ps 3", _mm_round_ps(xf[0], 3));
    RUNF("_mm_round_ps 4", _mm_round_ps(xf[0], 4));
    RUNF("_mm_round_ps 8", _mm_round_ps(xf[0], 8));
    RUNF("_mm_round_ps 9", _mm_round_ps(xf[0], 9));
    RUNF("_mm_round_ps 10", _mm_round_ps(xf[0], 10));
    RUNF("_mm_round_ps 11", _mm_round_ps(xf[0], 11));
    RUND("_mm_hadd_pd", _mm_hadd_pd(xd[0], xd[1]));
    RUND("_mm_hsub_pd", _mm_hsub_pd(xd[0], xd[1]));
    RUND("_mm_blendv_pd", _mm_blendv_pd(xd[0], xd[1], xd[2]));
    RUND("_mm_blend_pd 0", _mm_blend_pd(xd[0], xd[1], 0));
    RUND("_mm_blend_pd 1", _mm_blend_pd(xd[0], xd[1], 1));
    RUND("_mm_blend_pd 2", _mm_blend_pd(xd[0], xd[1], 2));
    RUND("_mm_blend_pd 3", _mm_blend_pd(xd[0], xd[1], 3));
    RUND("_mm_round_pd 0", _mm_round_pd(xd[0], 0));
    RUND("_mm_round_pd 1", _mm_round_pd(xd[0], 1));
    RUND("_mm_round_pd 2", _mm_round_pd(xd[0], 2));
}

__attribute__((noinline)) static void group22(void) {
    RUND("_mm_round_pd 3", _mm_round_pd(xd[0], 3));
    RUND("_mm_round_pd 4", _mm_round_pd(xd[0], 4));
    RUND("_mm_round_pd 8", _mm_round_pd(xd[0], 8));
    RUND("_mm_round_pd 9", _mm_round_pd(xd[0], 9));
    RUND("_mm_round_pd 10", _mm_round_pd(xd[0], 10));
    RUND("_mm_round_pd 11", _mm_round_pd(xd[0], 11));
    RUNR("_mm_unpacklo_epi8", _mm_unpacklo_epi8(xi[0], xi[1]));
    RUNR("_mm_unpackhi_epi8", _mm_unpackhi_epi8(xi[0], xi[1]));
    RUNR("_mm_unpacklo_epi16", _mm_unpacklo_epi16(xi[0], xi[1]));
    RUNR("_mm_unpackhi_epi16", _mm_unpackhi_epi16(xi[0], xi[1]));
    RUNR("_mm_unpacklo_epi32", _mm_unpacklo_epi32(xi[0], xi[1]));
    RUNR("_mm_unpackhi_epi32", _mm_unpackhi_epi32(xi[0], xi[1]));
    RUNR("_mm_unpacklo_epi64", _mm_unpacklo_epi64(xi[0], xi[1]));
    RUNR("_mm_unpackhi_epi64", _mm_unpackhi_epi64(xi[0], xi[1]));
    RUNF("_mm_unpacklo_ps", _mm_unpacklo_ps(xf[0], xf[1]));
    RUNF("_mm_unpackhi_ps", _mm_unpackhi_ps(xf[0], xf[1]));
    RUND("_mm_unpacklo_pd", _mm_unpacklo_pd(xd[0], xd[1]));
    RUND("_mm_unpackhi_pd", _mm_unpackhi_pd(xd[0], xd[1]));
    RUND("_mm_movedup_pd", _mm_movedup_pd(xd[0]));
    RUNR("_mm_blendv_epi8", _mm_blendv_epi8(xi[0], xi[1], xi[2]));
    RUNR("_mm_blend_epi16 0", _mm_blend_epi16(xi[0], xi[1], 0));
    RUNR("_mm_blend_epi16 27", _mm_blend_epi16(xi[0], xi[1], 27));
    RUNR("_mm_blend_epi16 78", _mm_blend_epi16(xi[0], xi[1], 78));
    RUNR("_mm_blend_epi16 147", _mm_blend_epi16(xi[0], xi[1], 147));
    RUNR("_mm_blend_epi16 170", _mm_blend_epi16(xi[0], xi[1], 170));
    RUNR("_mm_blend_epi16 228", _mm_blend_epi16(xi[0], xi[1], 228));
    RUNR("_mm_blend_epi16 255", _mm_blend_epi16(xi[0], xi[1], 255));
    RUNR("_mm_blend_epi16 85", _mm_blend_epi16(xi[0], xi[1], 85));
    RUNR("_mm_blend_epi16 136", _mm_blend_epi16(xi[0], xi[1], 136));
    RUNR("_mm_blend_epi16 33", _mm_blend_epi16(xi[0], xi[1], 33));
    RUNR("_mm_blend_epi16 49", _mm_blend_epi16(xi[0], xi[1], 49));
    RUNR("_mm_blend_epi16 8", _mm_blend_epi16(xi[0], xi[1], 8));
    RUNR("_mm_blend_epi16 128", _mm_blend_epi16(xi[0], xi[1], 128));
    RUNR("_mm_alignr_epi8 0", _mm_alignr_epi8(xi[0], xi[1], 0));
    RUNR("_mm_alignr_epi8 1", _mm_alignr_epi8(xi[0], xi[1], 1));
    RUNR("_mm_alignr_epi8 4", _mm_alignr_epi8(xi[0], xi[1], 4));
    RUNR("_mm_alignr_epi8 8", _mm_alignr_epi8(xi[0], xi[1], 8));
    RUNR("_mm_alignr_epi8 15", _mm_alignr_epi8(xi[0], xi[1], 15));
    RUNR("_mm_alignr_epi8 16", _mm_alignr_epi8(xi[0], xi[1], 16));
    RUNR("_mm_alignr_epi8 17", _mm_alignr_epi8(xi[0], xi[1], 17));
}

__attribute__((noinline)) static void group23(void) {
    RUNR("_mm_alignr_epi8 31", _mm_alignr_epi8(xi[0], xi[1], 31));
    RUNR("_mm_alignr_epi8 32", _mm_alignr_epi8(xi[0], xi[1], 32));
    RUNR("_mm_alignr_epi8 40", _mm_alignr_epi8(xi[0], xi[1], 40));
    RUNR("_mm_extract_ps 0", _mm_extract_ps(xf[0], 0));
    RUNR("_mm_extract_ps 1", _mm_extract_ps(xf[0], 1));
    RUNR("_mm_extract_ps 2", _mm_extract_ps(xf[0], 2));
    RUNR("_mm_extract_ps 3", _mm_extract_ps(xf[0], 3));
    RUNR("_mm_extract_epi8 0", _mm_extract_epi8(xi[0], 0));
    RUNR("_mm_extract_epi8 7", _mm_extract_epi8(xi[0], 7));
    RUNR("_mm_extract_epi8 15", _mm_extract_epi8(xi[0], 15));
    RUNR("_mm_extract_epi32 0", _mm_extract_epi32(xi[0], 0));
    RUNR("_mm_extract_epi32 1", _mm_extract_epi32(xi[0], 1));
    RUNR("_mm_extract_epi32 2", _mm_extract_epi32(xi[0], 2));
    RUNR("_mm_extract_epi32 3", _mm_extract_epi32(xi[0], 3));
    RUNR("_mm_extract_epi64 0", _mm_extract_epi64(xi[0], 0));
    RUNR("_mm_extract_epi64 1", _mm_extract_epi64(xi[0], 1));
    RUNR("_mm_insert_epi8 0", _mm_insert_epi8(xi[0], (int)si, 0));
    RUNR("_mm_insert_epi8 7", _mm_insert_epi8(xi[0], (int)si, 7));
    RUNR("_mm_insert_epi8 15", _mm_insert_epi8(xi[0], (int)si, 15));
    RUNR("_mm_insert_epi32 0", _mm_insert_epi32(xi[0], (int)si, 0));
    RUNR("_mm_insert_epi32 1", _mm_insert_epi32(xi[0], (int)si, 1));
    RUNR("_mm_insert_epi32 2", _mm_insert_epi32(xi[0], (int)si, 2));
    RUNR("_mm_insert_epi32 3", _mm_insert_epi32(xi[0], (int)si, 3));
    RUNR("_mm_insert_epi64 0", _mm_insert_epi64(xi[0], (long long)si, 0));
    RUNR("_mm_insert_epi64 1", _mm_insert_epi64(xi[0], (long long)si, 1));
}

int main(void) {
    group0();
    group1();
    group2();
    group3();
    group4();
    group5();
    group6();
    group7();
    group8();
    group9();
    group10();
    group11();
    group12();
    group13();
    group14();
    group15();
    group16();
    group17();
    group18();
    group19();
    group20();
    group21();
    group22();
    group23();
    return 0;
}
