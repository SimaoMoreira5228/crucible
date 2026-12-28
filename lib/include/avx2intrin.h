/* NOTE: only intrinsics that compile are declared, so that any other fails where it is used. */
#ifndef _AVX2INTRIN_H_INCLUDED
#define _AVX2INTRIN_H_INCLUDED

typedef float __gather_float_u __attribute__((__aligned__(1), __may_alias__));
typedef double __gather_double_u __attribute__((__aligned__(1), __may_alias__));
typedef int __gather_int_u __attribute__((__aligned__(1), __may_alias__));
typedef long long __gather_long_long_u __attribute__((__aligned__(1), __may_alias__));

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_add_epi8(__m256i __a, __m256i __b) {
    return (__m256i)((__v32qu)__a + (__v32qu)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sub_epi8(__m256i __a, __m256i __b) {
    return (__m256i)((__v32qu)__a - (__v32qu)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cmpeq_epi8(__m256i __a, __m256i __b) {
    return (__m256i)((__v32qs)__a == (__v32qs)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cmpgt_epi8(__m256i __a, __m256i __b) {
    return (__m256i)((__v32qs)__a > (__v32qs)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_add_epi16(__m256i __a, __m256i __b) {
    return (__m256i)((__v16hu)__a + (__v16hu)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sub_epi16(__m256i __a, __m256i __b) {
    return (__m256i)((__v16hu)__a - (__v16hu)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cmpeq_epi16(__m256i __a, __m256i __b) {
    return (__m256i)((__v16hi)__a == (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cmpgt_epi16(__m256i __a, __m256i __b) {
    return (__m256i)((__v16hi)__a > (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_add_epi32(__m256i __a, __m256i __b) {
    return (__m256i)((__v8su)__a + (__v8su)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sub_epi32(__m256i __a, __m256i __b) {
    return (__m256i)((__v8su)__a - (__v8su)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cmpeq_epi32(__m256i __a, __m256i __b) {
    return (__m256i)((__v8si)__a == (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cmpgt_epi32(__m256i __a, __m256i __b) {
    return (__m256i)((__v8si)__a > (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_add_epi64(__m256i __a, __m256i __b) {
    return (__m256i)((__v4du)__a + (__v4du)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sub_epi64(__m256i __a, __m256i __b) {
    return (__m256i)((__v4du)__a - (__v4du)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cmpeq_epi64(__m256i __a, __m256i __b) {
    return (__m256i)((__v4di)__a == (__v4di)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cmpgt_epi64(__m256i __a, __m256i __b) {
    return (__m256i)((__v4di)__a > (__v4di)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_mullo_epi16(__m256i __a, __m256i __b) {
    return (__m256i)((__v16hu)__a * (__v16hu)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_mullo_epi32(__m256i __a, __m256i __b) {
    return (__m256i)((__v8su)__a * (__v8su)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_and_si256(__m256i __a, __m256i __b) {
    return (__m256i)((__v4du)__a & (__v4du)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_andnot_si256(__m256i __a, __m256i __b) {
    return (__m256i)(~(__v4du)__a & (__v4du)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_or_si256(__m256i __a, __m256i __b) {
    return (__m256i)((__v4du)__a | (__v4du)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_xor_si256(__m256i __a, __m256i __b) {
    return (__m256i)((__v4du)__a ^ (__v4du)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_adds_epi8(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_paddsb256((__v32qi)__a, (__v32qi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_adds_epu8(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_paddusb256((__v32qi)__a, (__v32qi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_subs_epi8(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_psubsb256((__v32qi)__a, (__v32qi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_subs_epu8(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_psubusb256((__v32qi)__a, (__v32qi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_avg_epu8(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pavgb256((__v32qi)__a, (__v32qi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_adds_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_paddsw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_adds_epu16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_paddusw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_subs_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_psubsw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_subs_epu16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_psubusw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_avg_epu16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pavgw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_min_epi8(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pminsb256((__v32qi)__a, (__v32qi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_min_epu8(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pminub256((__v32qi)__a, (__v32qi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_max_epi8(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pmaxsb256((__v32qi)__a, (__v32qi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_max_epu8(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pmaxub256((__v32qi)__a, (__v32qi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sign_epi8(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_psignb256((__v32qi)__a, (__v32qi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_abs_epi8(__m256i __a) {
    return (__m256i)__builtin_ia32_pabsb256((__v32qi)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_min_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pminsw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_min_epu16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pminuw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_max_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pmaxsw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_max_epu16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pmaxuw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sign_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_psignw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_abs_epi16(__m256i __a) {
    return (__m256i)__builtin_ia32_pabsw256((__v16hi)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_min_epi32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pminsd256((__v8si)__a, (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_min_epu32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pminud256((__v8si)__a, (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_max_epi32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pmaxsd256((__v8si)__a, (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_max_epu32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pmaxud256((__v8si)__a, (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sign_epi32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_psignd256((__v8si)__a, (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_abs_epi32(__m256i __a) {
    return (__m256i)__builtin_ia32_pabsd256((__v8si)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_mulhi_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pmulhw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_mulhi_epu16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pmulhuw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_mulhrs_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pmulhrsw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_madd_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pmaddwd256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_maddubs_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pmaddubsw256((__v32qi)__a, (__v32qi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_mul_epi32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pmuldq256((__v8si)__a, (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_mul_epu32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pmuludq256((__v8si)__a, (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sad_epu8(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_psadbw256((__v32qi)__a, (__v32qi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_shuffle_epi8(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_pshufb256((__v32qi)__a, (__v32qi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_packs_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_packsswb256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_packs_epi32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_packssdw256((__v8si)__a, (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_packus_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_packuswb256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_packus_epi32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_packusdw256((__v8si)__a, (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_hadd_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_phaddw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_hadd_epi32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_phaddd256((__v8si)__a, (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_hadds_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_phaddsw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_hsub_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_phsubw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_hsub_epi32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_phsubd256((__v8si)__a, (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_hsubs_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_phsubsw256((__v16hi)__a, (__v16hi)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_movemask_epi8(__m256i __a) {
    return __builtin_ia32_pmovmskb256((__v32qi)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_blendv_epi8(__m256i __a, __m256i __b, __m256i __m) {
    return (__m256i)__builtin_ia32_pblendvb256((__v32qi)__a, (__v32qi)__b, (__v32qi)__m);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_slli_epi16(__m256i __a, int __n) {
    return (__m256i)__builtin_ia32_psllwi256((__v16hi)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sll_epi16(__m256i __a, __m128i __n) {
    return (__m256i)__builtin_ia32_psllw256((__v16hi)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_slli_epi32(__m256i __a, int __n) {
    return (__m256i)__builtin_ia32_pslldi256((__v8si)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sll_epi32(__m256i __a, __m128i __n) {
    return (__m256i)__builtin_ia32_pslld256((__v8si)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_slli_epi64(__m256i __a, int __n) {
    return (__m256i)__builtin_ia32_psllqi256((__v4di)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sll_epi64(__m256i __a, __m128i __n) {
    return (__m256i)__builtin_ia32_psllq256((__v4di)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_srli_epi16(__m256i __a, int __n) {
    return (__m256i)__builtin_ia32_psrlwi256((__v16hi)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_srl_epi16(__m256i __a, __m128i __n) {
    return (__m256i)__builtin_ia32_psrlw256((__v16hi)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_srli_epi32(__m256i __a, int __n) {
    return (__m256i)__builtin_ia32_psrldi256((__v8si)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_srl_epi32(__m256i __a, __m128i __n) {
    return (__m256i)__builtin_ia32_psrld256((__v8si)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_srli_epi64(__m256i __a, int __n) {
    return (__m256i)__builtin_ia32_psrlqi256((__v4di)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_srl_epi64(__m256i __a, __m128i __n) {
    return (__m256i)__builtin_ia32_psrlq256((__v4di)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_srai_epi16(__m256i __a, int __n) {
    return (__m256i)__builtin_ia32_psrawi256((__v16hi)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sra_epi16(__m256i __a, __m128i __n) {
    return (__m256i)__builtin_ia32_psraw256((__v16hi)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_srai_epi32(__m256i __a, int __n) {
    return (__m256i)__builtin_ia32_psradi256((__v8si)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sra_epi32(__m256i __a, __m128i __n) {
    return (__m256i)__builtin_ia32_psrad256((__v8si)__a, __n);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_sllv_epi32(__m128i __a, __m128i __b) {
    return (__m128i)__builtin_ia32_psllv4si((__v4si)__a, (__v4si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_srlv_epi32(__m128i __a, __m128i __b) {
    return (__m128i)__builtin_ia32_psrlv4si((__v4si)__a, (__v4si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_srav_epi32(__m128i __a, __m128i __b) {
    return (__m128i)__builtin_ia32_psrav4si((__v4si)__a, (__v4si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_sllv_epi64(__m128i __a, __m128i __b) {
    return (__m128i)__builtin_ia32_psllv2di((__v2di)__a, (__v2di)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_srlv_epi64(__m128i __a, __m128i __b) {
    return (__m128i)__builtin_ia32_psrlv2di((__v2di)__a, (__v2di)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sllv_epi32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_psllv8si((__v8si)__a, (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_srlv_epi32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_psrlv8si((__v8si)__a, (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_srav_epi32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_psrav8si((__v8si)__a, (__v8si)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_sllv_epi64(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_psllv4di((__v4di)__a, (__v4di)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_srlv_epi64(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_ia32_psrlv4di((__v4di)__a, (__v4di)__b);
}

#define _mm256_alignr_epi8(a, b, n) \
    ((__m256i)__builtin_ia32_palignr256((__v32qi)(__m256i)(a), (__v32qi)(__m256i)(b), (n) * 8))
#define _mm256_slli_si256(a, n) ((__m256i)__builtin_ia32_pslldqi256((__v32qi)(__m256i)(a), (n) * 8))
#define _mm256_bslli_epi128(a, n) \
    ((__m256i)__builtin_ia32_pslldqi256((__v32qi)(__m256i)(a), (n) * 8))
#define _mm256_srli_si256(a, n) ((__m256i)__builtin_ia32_psrldqi256((__v32qi)(__m256i)(a), (n) * 8))
#define _mm256_bsrli_epi128(a, n) \
    ((__m256i)__builtin_ia32_psrldqi256((__v32qi)(__m256i)(a), (n) * 8))
#define _mm256_shuffle_epi32(a, n) ((__m256i)__builtin_ia32_pshufd256((__v8si)(__m256i)(a), (n)))
#define _mm256_shufflehi_epi16(a, n) \
    ((__m256i)__builtin_ia32_pshufhw256((__v16hi)(__m256i)(a), (n)))
#define _mm256_shufflelo_epi16(a, n) \
    ((__m256i)__builtin_ia32_pshuflw256((__v16hi)(__m256i)(a), (n)))
#define _mm256_blend_epi16(a, b, m) \
    ((__m256i)__builtin_ia32_pblendw256((__v16hi)(__m256i)(a), (__v16hi)(__m256i)(b), (m)))
#define _mm256_blend_epi32(a, b, m) \
    ((__m256i)__builtin_ia32_pblendd256((__v8si)(__m256i)(a), (__v8si)(__m256i)(b), (m)))
#define _mm_blend_epi32(a, b, m) \
    ((__m128i)__builtin_ia32_pblendd128((__v4si)(__m128i)(a), (__v4si)(__m128i)(b), (m)))
#define _mm256_permute4x64_epi64(a, m) \
    ((__m256i)__builtin_ia32_permdi256((__v4di)(__m256i)(a), (m)))
#define _mm256_permute4x64_pd(a, m) ((__m256d)__builtin_ia32_permdf256((__m256d)(a), (m)))
#define _mm256_permute2x128_si256(a, b, m) \
    ((__m256i)__builtin_ia32_permti256((__m256i)(a), (__m256i)(b), (m)))
#define _mm256_extracti128_si256(a, n) ((__m128i)__builtin_ia32_extract128i256((__m256i)(a), (n)))
#define _mm256_inserti128_si256(a, b, n) \
    ((__m256i)__builtin_ia32_insert128i256((__m256i)(a), (__m128i)(b), (n)))

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_permutevar8x32_epi32(__m256i __a, __m256i __index) {
    return (__m256i)__builtin_ia32_permvarsi256((__v8si)__a, (__v8si)__index);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_permutevar8x32_ps(__m256 __a, __m256i __index) {
    return (__m256)__builtin_ia32_permvarsi256((__v8si)__a, (__v8si)__index);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_unpacklo_epi8(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_shufflevector((__v32qi)__a, (__v32qi)__b, 0, 32, 1, 33, 2, 34, 3, 35, 4, 36, 5, 37, 6, 38, 7, 39, 16, 48, 17, 49, 18, 50, 19, 51, 20, 52, 21, 53, 22, 54, 23, 55);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_unpackhi_epi8(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_shufflevector((__v32qi)__a, (__v32qi)__b, 8, 40, 9, 41, 10, 42, 11, 43, 12, 44, 13, 45, 14, 46, 15, 47, 24, 56, 25, 57, 26, 58, 27, 59, 28, 60, 29, 61, 30, 62, 31, 63);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_unpacklo_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_shufflevector((__v16hi)__a, (__v16hi)__b, 0, 16, 1, 17, 2, 18, 3, 19, 8, 24, 9, 25, 10, 26, 11, 27);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_unpackhi_epi16(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_shufflevector((__v16hi)__a, (__v16hi)__b, 4, 20, 5, 21, 6, 22, 7, 23, 12, 28, 13, 29, 14, 30, 15, 31);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_unpacklo_epi32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_shufflevector((__v8si)__a, (__v8si)__b, 0, 8, 1, 9, 4, 12, 5, 13);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_unpackhi_epi32(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_shufflevector((__v8si)__a, (__v8si)__b, 2, 10, 3, 11, 6, 14, 7, 15);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_unpacklo_epi64(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_shufflevector((__v4di)__a, (__v4di)__b, 0, 4, 2, 6);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_unpackhi_epi64(__m256i __a, __m256i __b) {
    return (__m256i)__builtin_shufflevector((__v4di)__a, (__v4di)__b, 1, 5, 3, 7);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cvtepi8_epi16(__m128i __a) {
    return (__m256i)__builtin_ia32_pmovsxbw256((__v16qs)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cvtepu8_epi16(__m128i __a) {
    return (__m256i)__builtin_ia32_pmovzxbw256((__v16qs)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cvtepi8_epi32(__m128i __a) {
    return (__m256i)__builtin_ia32_pmovsxbd256((__v16qs)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cvtepu8_epi32(__m128i __a) {
    return (__m256i)__builtin_ia32_pmovzxbd256((__v16qs)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cvtepi8_epi64(__m128i __a) {
    return (__m256i)__builtin_ia32_pmovsxbq256((__v16qs)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cvtepu8_epi64(__m128i __a) {
    return (__m256i)__builtin_ia32_pmovzxbq256((__v16qs)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cvtepi16_epi32(__m128i __a) {
    return (__m256i)__builtin_ia32_pmovsxwd256((__v8hi)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cvtepu16_epi32(__m128i __a) {
    return (__m256i)__builtin_ia32_pmovzxwd256((__v8hi)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cvtepi16_epi64(__m128i __a) {
    return (__m256i)__builtin_ia32_pmovsxwq256((__v8hi)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cvtepu16_epi64(__m128i __a) {
    return (__m256i)__builtin_ia32_pmovzxwq256((__v8hi)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cvtepi32_epi64(__m128i __a) {
    return (__m256i)__builtin_ia32_pmovsxdq256((__v4si)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cvtepu32_epi64(__m128i __a) {
    return (__m256i)__builtin_ia32_pmovzxdq256((__v4si)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_broadcastss_ps(__m128 __a) {
    return __builtin_shufflevector(__a, __a, 0, 0, 0, 0, 0, 0, 0, 0);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_broadcastsd_pd(__m128d __a) {
    return __builtin_shufflevector(__a, __a, 0, 0, 0, 0);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128
_mm_broadcastss_ps(__m128 __a) {
    return __builtin_shufflevector(__a, __a, 0, 0, 0, 0);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128d
_mm_broadcastsd_pd(__m128d __a) {
    return __builtin_shufflevector(__a, __a, 0, 0);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_broadcastb_epi8(__m128i __a) {
    return (__m128i)__builtin_shufflevector((__v16qi)__a, (__v16qi)__a, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_broadcastb_epi8(__m128i __a) {
    return (__m256i)__builtin_shufflevector((__v16qi)__a, (__v16qi)__a, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_broadcastw_epi16(__m128i __a) {
    return (__m128i)__builtin_shufflevector((__v8hi)__a, (__v8hi)__a, 0, 0, 0, 0, 0, 0, 0, 0);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_broadcastw_epi16(__m128i __a) {
    return (__m256i)__builtin_shufflevector((__v8hi)__a, (__v8hi)__a, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_broadcastd_epi32(__m128i __a) {
    return (__m128i)__builtin_shufflevector((__v4si)__a, (__v4si)__a, 0, 0, 0, 0);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_broadcastd_epi32(__m128i __a) {
    return (__m256i)__builtin_shufflevector((__v4si)__a, (__v4si)__a, 0, 0, 0, 0, 0, 0, 0, 0);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_broadcastq_epi64(__m128i __a) {
    return (__m128i)__builtin_shufflevector((__v2di)__a, (__v2di)__a, 0, 0);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_broadcastq_epi64(__m128i __a) {
    return (__m256i)__builtin_shufflevector((__v2di)__a, (__v2di)__a, 0, 0, 0, 0);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm_broadcastsi128_si256(__m128i __a) {
    return __builtin_shufflevector(__a, __a, 0, 1, 0, 1);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_broadcastsi128_si256(__m128i __a) {
    return __builtin_shufflevector(__a, __a, 0, 1, 0, 1);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_stream_load_si256(__m256i const *__p) {
    return *__p;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_maskload_epi32(int const *__p, __m128i __m) {
    __m128i __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        if (((__v4si)__m)[__i] < 0) {
            ((int *)&__r)[__i] = ((int const *)__p)[__i];
        }
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm_maskstore_epi32(int *__p, __m128i __m, __m128i __a) {
    for (int __i = 0; __i < 4; __i++) {
        if (((__v4si)__m)[__i] < 0) {
            ((int *)__p)[__i] = ((int const *)&__a)[__i];
        }
    }
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_maskload_epi32(int const *__p, __m256i __m) {
    __m256i __r = {0};
    for (int __i = 0; __i < 8; __i++) {
        if (((__v8si)__m)[__i] < 0) {
            ((int *)&__r)[__i] = ((int const *)__p)[__i];
        }
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_maskstore_epi32(int *__p, __m256i __m, __m256i __a) {
    for (int __i = 0; __i < 8; __i++) {
        if (((__v8si)__m)[__i] < 0) {
            ((int *)__p)[__i] = ((int const *)&__a)[__i];
        }
    }
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_maskload_epi64(long long const *__p, __m128i __m) {
    __m128i __r = {0};
    for (int __i = 0; __i < 2; __i++) {
        if (((__v2di)__m)[__i] < 0) {
            ((long long *)&__r)[__i] = ((long long const *)__p)[__i];
        }
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm_maskstore_epi64(long long *__p, __m128i __m, __m128i __a) {
    for (int __i = 0; __i < 2; __i++) {
        if (((__v2di)__m)[__i] < 0) {
            ((long long *)__p)[__i] = ((long long const *)&__a)[__i];
        }
    }
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_maskload_epi64(long long const *__p, __m256i __m) {
    __m256i __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        if (((__v4di)__m)[__i] < 0) {
            ((long long *)&__r)[__i] = ((long long const *)__p)[__i];
        }
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_maskstore_epi64(long long *__p, __m256i __m, __m256i __a) {
    for (int __i = 0; __i < 4; __i++) {
        if (((__v4di)__m)[__i] < 0) {
            ((long long *)__p)[__i] = ((long long const *)&__a)[__i];
        }
    }
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128
_mm_i32gather_ps(float const *__base, __m128i __index, int const __scale) {
    __m128 __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((float *)&__r)[__i] = *(__gather_float_u const *)((char const *)__base + (long long)((__v4si)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128
_mm_mask_i32gather_ps(__m128 __src, float const *__base, __m128i __index, __m128 __mask, int const __scale) {
    __m128 __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((float *)&__r)[__i] = ((__v4si)__mask)[__i] < 0
            ? *(__gather_float_u const *)((char const *)__base + (long long)((__v4si)__index)[__i] * __scale)
            : ((float const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_i32gather_ps(float const *__base, __m256i __index, int const __scale) {
    __m256 __r = {0};
    for (int __i = 0; __i < 8; __i++) {
        ((float *)&__r)[__i] = *(__gather_float_u const *)((char const *)__base + (long long)((__v8si)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_mask_i32gather_ps(__m256 __src, float const *__base, __m256i __index, __m256 __mask, int const __scale) {
    __m256 __r = {0};
    for (int __i = 0; __i < 8; __i++) {
        ((float *)&__r)[__i] = ((__v8si)__mask)[__i] < 0
            ? *(__gather_float_u const *)((char const *)__base + (long long)((__v8si)__index)[__i] * __scale)
            : ((float const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128d
_mm_i32gather_pd(double const *__base, __m128i __index, int const __scale) {
    __m128d __r = {0};
    for (int __i = 0; __i < 2; __i++) {
        ((double *)&__r)[__i] = *(__gather_double_u const *)((char const *)__base + (long long)((__v4si)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128d
_mm_mask_i32gather_pd(__m128d __src, double const *__base, __m128i __index, __m128d __mask, int const __scale) {
    __m128d __r = {0};
    for (int __i = 0; __i < 2; __i++) {
        ((double *)&__r)[__i] = ((__v2di)__mask)[__i] < 0
            ? *(__gather_double_u const *)((char const *)__base + (long long)((__v4si)__index)[__i] * __scale)
            : ((double const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_i32gather_pd(double const *__base, __m128i __index, int const __scale) {
    __m256d __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((double *)&__r)[__i] = *(__gather_double_u const *)((char const *)__base + (long long)((__v4si)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_mask_i32gather_pd(__m256d __src, double const *__base, __m128i __index, __m256d __mask, int const __scale) {
    __m256d __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((double *)&__r)[__i] = ((__v4di)__mask)[__i] < 0
            ? *(__gather_double_u const *)((char const *)__base + (long long)((__v4si)__index)[__i] * __scale)
            : ((double const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_i32gather_epi32(int const *__base, __m128i __index, int const __scale) {
    __m128i __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((int *)&__r)[__i] = *(__gather_int_u const *)((char const *)__base + (long long)((__v4si)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_mask_i32gather_epi32(__m128i __src, int const *__base, __m128i __index, __m128i __mask, int const __scale) {
    __m128i __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((int *)&__r)[__i] = ((__v4si)__mask)[__i] < 0
            ? *(__gather_int_u const *)((char const *)__base + (long long)((__v4si)__index)[__i] * __scale)
            : ((int const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_i32gather_epi32(int const *__base, __m256i __index, int const __scale) {
    __m256i __r = {0};
    for (int __i = 0; __i < 8; __i++) {
        ((int *)&__r)[__i] = *(__gather_int_u const *)((char const *)__base + (long long)((__v8si)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_mask_i32gather_epi32(__m256i __src, int const *__base, __m256i __index, __m256i __mask, int const __scale) {
    __m256i __r = {0};
    for (int __i = 0; __i < 8; __i++) {
        ((int *)&__r)[__i] = ((__v8si)__mask)[__i] < 0
            ? *(__gather_int_u const *)((char const *)__base + (long long)((__v8si)__index)[__i] * __scale)
            : ((int const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_i32gather_epi64(long long const *__base, __m128i __index, int const __scale) {
    __m128i __r = {0};
    for (int __i = 0; __i < 2; __i++) {
        ((long long *)&__r)[__i] = *(__gather_long_long_u const *)((char const *)__base + (long long)((__v4si)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_mask_i32gather_epi64(__m128i __src, long long const *__base, __m128i __index, __m128i __mask, int const __scale) {
    __m128i __r = {0};
    for (int __i = 0; __i < 2; __i++) {
        ((long long *)&__r)[__i] = ((__v2di)__mask)[__i] < 0
            ? *(__gather_long_long_u const *)((char const *)__base + (long long)((__v4si)__index)[__i] * __scale)
            : ((long long const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_i32gather_epi64(long long const *__base, __m128i __index, int const __scale) {
    __m256i __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((long long *)&__r)[__i] = *(__gather_long_long_u const *)((char const *)__base + (long long)((__v4si)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_mask_i32gather_epi64(__m256i __src, long long const *__base, __m128i __index, __m256i __mask, int const __scale) {
    __m256i __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((long long *)&__r)[__i] = ((__v4di)__mask)[__i] < 0
            ? *(__gather_long_long_u const *)((char const *)__base + (long long)((__v4si)__index)[__i] * __scale)
            : ((long long const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128
_mm_i64gather_ps(float const *__base, __m128i __index, int const __scale) {
    __m128 __r = {0};
    for (int __i = 0; __i < 2; __i++) {
        ((float *)&__r)[__i] = *(__gather_float_u const *)((char const *)__base + (long long)((__v2di)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128
_mm_mask_i64gather_ps(__m128 __src, float const *__base, __m128i __index, __m128 __mask, int const __scale) {
    __m128 __r = {0};
    for (int __i = 0; __i < 2; __i++) {
        ((float *)&__r)[__i] = ((__v4si)__mask)[__i] < 0
            ? *(__gather_float_u const *)((char const *)__base + (long long)((__v2di)__index)[__i] * __scale)
            : ((float const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128
_mm256_i64gather_ps(float const *__base, __m256i __index, int const __scale) {
    __m128 __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((float *)&__r)[__i] = *(__gather_float_u const *)((char const *)__base + (long long)((__v4di)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128
_mm256_mask_i64gather_ps(__m128 __src, float const *__base, __m256i __index, __m128 __mask, int const __scale) {
    __m128 __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((float *)&__r)[__i] = ((__v4si)__mask)[__i] < 0
            ? *(__gather_float_u const *)((char const *)__base + (long long)((__v4di)__index)[__i] * __scale)
            : ((float const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128d
_mm_i64gather_pd(double const *__base, __m128i __index, int const __scale) {
    __m128d __r = {0};
    for (int __i = 0; __i < 2; __i++) {
        ((double *)&__r)[__i] = *(__gather_double_u const *)((char const *)__base + (long long)((__v2di)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128d
_mm_mask_i64gather_pd(__m128d __src, double const *__base, __m128i __index, __m128d __mask, int const __scale) {
    __m128d __r = {0};
    for (int __i = 0; __i < 2; __i++) {
        ((double *)&__r)[__i] = ((__v2di)__mask)[__i] < 0
            ? *(__gather_double_u const *)((char const *)__base + (long long)((__v2di)__index)[__i] * __scale)
            : ((double const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_i64gather_pd(double const *__base, __m256i __index, int const __scale) {
    __m256d __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((double *)&__r)[__i] = *(__gather_double_u const *)((char const *)__base + (long long)((__v4di)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_mask_i64gather_pd(__m256d __src, double const *__base, __m256i __index, __m256d __mask, int const __scale) {
    __m256d __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((double *)&__r)[__i] = ((__v4di)__mask)[__i] < 0
            ? *(__gather_double_u const *)((char const *)__base + (long long)((__v4di)__index)[__i] * __scale)
            : ((double const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_i64gather_epi32(int const *__base, __m128i __index, int const __scale) {
    __m128i __r = {0};
    for (int __i = 0; __i < 2; __i++) {
        ((int *)&__r)[__i] = *(__gather_int_u const *)((char const *)__base + (long long)((__v2di)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_mask_i64gather_epi32(__m128i __src, int const *__base, __m128i __index, __m128i __mask, int const __scale) {
    __m128i __r = {0};
    for (int __i = 0; __i < 2; __i++) {
        ((int *)&__r)[__i] = ((__v4si)__mask)[__i] < 0
            ? *(__gather_int_u const *)((char const *)__base + (long long)((__v2di)__index)[__i] * __scale)
            : ((int const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm256_i64gather_epi32(int const *__base, __m256i __index, int const __scale) {
    __m128i __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((int *)&__r)[__i] = *(__gather_int_u const *)((char const *)__base + (long long)((__v4di)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm256_mask_i64gather_epi32(__m128i __src, int const *__base, __m256i __index, __m128i __mask, int const __scale) {
    __m128i __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((int *)&__r)[__i] = ((__v4si)__mask)[__i] < 0
            ? *(__gather_int_u const *)((char const *)__base + (long long)((__v4di)__index)[__i] * __scale)
            : ((int const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_i64gather_epi64(long long const *__base, __m128i __index, int const __scale) {
    __m128i __r = {0};
    for (int __i = 0; __i < 2; __i++) {
        ((long long *)&__r)[__i] = *(__gather_long_long_u const *)((char const *)__base + (long long)((__v2di)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm_mask_i64gather_epi64(__m128i __src, long long const *__base, __m128i __index, __m128i __mask, int const __scale) {
    __m128i __r = {0};
    for (int __i = 0; __i < 2; __i++) {
        ((long long *)&__r)[__i] = ((__v2di)__mask)[__i] < 0
            ? *(__gather_long_long_u const *)((char const *)__base + (long long)((__v2di)__index)[__i] * __scale)
            : ((long long const *)&__src)[__i];
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_i64gather_epi64(long long const *__base, __m256i __index, int const __scale) {
    __m256i __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((long long *)&__r)[__i] = *(__gather_long_long_u const *)((char const *)__base + (long long)((__v4di)__index)[__i] * __scale);
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_mask_i64gather_epi64(__m256i __src, long long const *__base, __m256i __index, __m256i __mask, int const __scale) {
    __m256i __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        ((long long *)&__r)[__i] = ((__v4di)__mask)[__i] < 0
            ? *(__gather_long_long_u const *)((char const *)__base + (long long)((__v4di)__index)[__i] * __scale)
            : ((long long const *)&__src)[__i];
    }
    return __r;
}

#endif
