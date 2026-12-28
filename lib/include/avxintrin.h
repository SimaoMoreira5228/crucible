/* NOTE: only intrinsics that compile are declared, so that any other fails where it is used. */
#ifndef _AVXINTRIN_H_INCLUDED
#define _AVXINTRIN_H_INCLUDED

typedef double __v4df __attribute__((__vector_size__(32)));
typedef float __v8sf __attribute__((__vector_size__(32)));
typedef long long __v4di __attribute__((__vector_size__(32)));
typedef unsigned long long __v4du __attribute__((__vector_size__(32)));
typedef int __v8si __attribute__((__vector_size__(32)));
typedef unsigned int __v8su __attribute__((__vector_size__(32)));
typedef short __v16hi __attribute__((__vector_size__(32)));
typedef unsigned short __v16hu __attribute__((__vector_size__(32)));
typedef char __v32qi __attribute__((__vector_size__(32)));
typedef signed char __v32qs __attribute__((__vector_size__(32)));
typedef unsigned char __v32qu __attribute__((__vector_size__(32)));

typedef float __m256 __attribute__((__vector_size__(32), __may_alias__));
typedef long long __m256i __attribute__((__vector_size__(32), __may_alias__));
typedef double __m256d __attribute__((__vector_size__(32), __may_alias__));

typedef float __m256_u __attribute__((__vector_size__(32), __may_alias__, __aligned__(1)));
typedef long long __m256i_u __attribute__((__vector_size__(32), __may_alias__, __aligned__(1)));
typedef double __m256d_u __attribute__((__vector_size__(32), __may_alias__, __aligned__(1)));

#define _CMP_EQ_OQ 0x00
#define _CMP_LT_OS 0x01
#define _CMP_LE_OS 0x02
#define _CMP_UNORD_Q 0x03
#define _CMP_NEQ_UQ 0x04
#define _CMP_NLT_US 0x05
#define _CMP_NLE_US 0x06
#define _CMP_ORD_Q 0x07
#define _CMP_EQ_UQ 0x08
#define _CMP_NGE_US 0x09
#define _CMP_NGT_US 0x0a
#define _CMP_FALSE_OQ 0x0b
#define _CMP_NEQ_OQ 0x0c
#define _CMP_GE_OS 0x0d
#define _CMP_GT_OS 0x0e
#define _CMP_TRUE_UQ 0x0f
#define _CMP_EQ_OS 0x10
#define _CMP_LT_OQ 0x11
#define _CMP_LE_OQ 0x12
#define _CMP_UNORD_S 0x13
#define _CMP_NEQ_US 0x14
#define _CMP_NLT_UQ 0x15
#define _CMP_NLE_UQ 0x16
#define _CMP_ORD_S 0x17
#define _CMP_EQ_US 0x18
#define _CMP_NGE_UQ 0x19
#define _CMP_NGT_UQ 0x1a
#define _CMP_FALSE_OS 0x1b
#define _CMP_NEQ_OS 0x1c
#define _CMP_GE_OQ 0x1d
#define _CMP_GT_OQ 0x1e
#define _CMP_TRUE_US 0x1f

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_add_ps(__m256 __a, __m256 __b) {
    return __a + __b;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_sub_ps(__m256 __a, __m256 __b) {
    return __a - __b;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_mul_ps(__m256 __a, __m256 __b) {
    return __a * __b;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_div_ps(__m256 __a, __m256 __b) {
    return __a / __b;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_and_ps(__m256 __a, __m256 __b) {
    return (__m256)((__v8su)__a & (__v8su)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_andnot_ps(__m256 __a, __m256 __b) {
    return (__m256)(~(__v8su)__a & (__v8su)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_or_ps(__m256 __a, __m256 __b) {
    return (__m256)((__v8su)__a | (__v8su)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_xor_ps(__m256 __a, __m256 __b) {
    return (__m256)((__v8su)__a ^ (__v8su)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_min_ps(__m256 __a, __m256 __b) {
    return (__m256)__builtin_ia32_minps256(__a, __b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_max_ps(__m256 __a, __m256 __b) {
    return (__m256)__builtin_ia32_maxps256(__a, __b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_sqrt_ps(__m256 __a) {
    return (__m256)__builtin_ia32_sqrtps256(__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_hadd_ps(__m256 __a, __m256 __b) {
    return (__m256)__builtin_ia32_haddps256(__a, __b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_hsub_ps(__m256 __a, __m256 __b) {
    return (__m256)__builtin_ia32_hsubps256(__a, __b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_addsub_ps(__m256 __a, __m256 __b) {
    return __builtin_shufflevector(__a - __b, __a + __b, 0, 9, 2, 11, 4, 13, 6, 15);
}

#define _mm256_round_ps(v, m) ((__m256)__builtin_ia32_roundps256((__m256)(v), (m)))
#define _mm256_ceil_ps(v) _mm256_round_ps((v), _MM_FROUND_CEIL)
#define _mm256_floor_ps(v) _mm256_round_ps((v), _MM_FROUND_FLOOR)
#define _mm256_cmp_ps(a, b, p) ((__m256)__builtin_ia32_cmpps256((__m256)(a), (__m256)(b), (p)))
#define _mm256_shuffle_ps(a, b, m) ((__m256)__builtin_ia32_shufps256((__m256)(a), (__m256)(b), (m)))
#define _mm256_blend_ps(a, b, m) ((__m256)__builtin_ia32_blendps256((__m256)(a), (__m256)(b), (m)))

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_blendv_ps(__m256 __a, __m256 __b, __m256 __m) {
    return (__m256)__builtin_ia32_blendvps256(__a, __b, __m);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_unpacklo_ps(__m256 __a, __m256 __b) {
    return __builtin_shufflevector(__a, __b, 0, 8, 1, 9, 4, 12, 5, 13);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_unpackhi_ps(__m256 __a, __m256 __b) {
    return __builtin_shufflevector(__a, __b, 2, 10, 3, 11, 6, 14, 7, 15);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_movemask_ps(__m256 __a) {
    return __builtin_ia32_movmskps256(__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_add_pd(__m256d __a, __m256d __b) {
    return __a + __b;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_sub_pd(__m256d __a, __m256d __b) {
    return __a - __b;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_mul_pd(__m256d __a, __m256d __b) {
    return __a * __b;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_div_pd(__m256d __a, __m256d __b) {
    return __a / __b;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_and_pd(__m256d __a, __m256d __b) {
    return (__m256d)((__v4du)__a & (__v4du)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_andnot_pd(__m256d __a, __m256d __b) {
    return (__m256d)(~(__v4du)__a & (__v4du)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_or_pd(__m256d __a, __m256d __b) {
    return (__m256d)((__v4du)__a | (__v4du)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_xor_pd(__m256d __a, __m256d __b) {
    return (__m256d)((__v4du)__a ^ (__v4du)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_min_pd(__m256d __a, __m256d __b) {
    return (__m256d)__builtin_ia32_minpd256(__a, __b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_max_pd(__m256d __a, __m256d __b) {
    return (__m256d)__builtin_ia32_maxpd256(__a, __b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_sqrt_pd(__m256d __a) {
    return (__m256d)__builtin_ia32_sqrtpd256(__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_hadd_pd(__m256d __a, __m256d __b) {
    return (__m256d)__builtin_ia32_haddpd256(__a, __b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_hsub_pd(__m256d __a, __m256d __b) {
    return (__m256d)__builtin_ia32_hsubpd256(__a, __b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_addsub_pd(__m256d __a, __m256d __b) {
    return __builtin_shufflevector(__a - __b, __a + __b, 0, 5, 2, 7);
}

#define _mm256_round_pd(v, m) ((__m256d)__builtin_ia32_roundpd256((__m256d)(v), (m)))
#define _mm256_ceil_pd(v) _mm256_round_pd((v), _MM_FROUND_CEIL)
#define _mm256_floor_pd(v) _mm256_round_pd((v), _MM_FROUND_FLOOR)
#define _mm256_cmp_pd(a, b, p) ((__m256d)__builtin_ia32_cmppd256((__m256d)(a), (__m256d)(b), (p)))
#define _mm256_shuffle_pd(a, b, m) \
    ((__m256d)__builtin_ia32_shufpd256((__m256d)(a), (__m256d)(b), (m)))
#define _mm256_blend_pd(a, b, m) \
    ((__m256d)__builtin_ia32_blendpd256((__m256d)(a), (__m256d)(b), (m)))

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_blendv_pd(__m256d __a, __m256d __b, __m256d __m) {
    return (__m256d)__builtin_ia32_blendvpd256(__a, __b, __m);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_unpacklo_pd(__m256d __a, __m256d __b) {
    return __builtin_shufflevector(__a, __b, 0, 4, 2, 6);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_unpackhi_pd(__m256d __a, __m256d __b) {
    return __builtin_shufflevector(__a, __b, 1, 5, 3, 7);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_movemask_pd(__m256d __a) {
    return __builtin_ia32_movmskpd256(__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_movehdup_ps(__m256 __a) {
    return __builtin_shufflevector(__a, __a, 1, 1, 3, 3, 5, 5, 7, 7);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_moveldup_ps(__m256 __a) {
    return __builtin_shufflevector(__a, __a, 0, 0, 2, 2, 4, 4, 6, 6);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_movedup_pd(__m256d __a) {
    return __builtin_shufflevector(__a, __a, 0, 0, 2, 2);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm_testz_ps(__m128 __a, __m128 __b) {
    return _mm_movemask_ps((__m128)((__v4su)__a & (__v4su)__b)) == 0;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm_testc_ps(__m128 __a, __m128 __b) {
    return _mm_movemask_ps((__m128)(~(__v4su)__a & (__v4su)__b)) == 0;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm_testnzc_ps(__m128 __a, __m128 __b) {
    return _mm_movemask_ps((__m128)((__v4su)__a & (__v4su)__b)) != 0 && _mm_movemask_ps((__m128)(~(__v4su)__a & (__v4su)__b)) != 0;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm_testz_pd(__m128d __a, __m128d __b) {
    return _mm_movemask_pd((__m128d)((__v2du)__a & (__v2du)__b)) == 0;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm_testc_pd(__m128d __a, __m128d __b) {
    return _mm_movemask_pd((__m128d)(~(__v2du)__a & (__v2du)__b)) == 0;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm_testnzc_pd(__m128d __a, __m128d __b) {
    return _mm_movemask_pd((__m128d)((__v2du)__a & (__v2du)__b)) != 0 && _mm_movemask_pd((__m128d)(~(__v2du)__a & (__v2du)__b)) != 0;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_testz_ps(__m256 __a, __m256 __b) {
    return _mm256_movemask_ps((__m256)((__v8su)__a & (__v8su)__b)) == 0;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_testc_ps(__m256 __a, __m256 __b) {
    return _mm256_movemask_ps((__m256)(~(__v8su)__a & (__v8su)__b)) == 0;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_testnzc_ps(__m256 __a, __m256 __b) {
    return _mm256_movemask_ps((__m256)((__v8su)__a & (__v8su)__b)) != 0 && _mm256_movemask_ps((__m256)(~(__v8su)__a & (__v8su)__b)) != 0;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_testz_pd(__m256d __a, __m256d __b) {
    return _mm256_movemask_pd((__m256d)((__v4du)__a & (__v4du)__b)) == 0;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_testc_pd(__m256d __a, __m256d __b) {
    return _mm256_movemask_pd((__m256d)(~(__v4du)__a & (__v4du)__b)) == 0;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_testnzc_pd(__m256d __a, __m256d __b) {
    return _mm256_movemask_pd((__m256d)((__v4du)__a & (__v4du)__b)) != 0 && _mm256_movemask_pd((__m256d)(~(__v4du)__a & (__v4du)__b)) != 0;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_testz_si256(__m256i __a, __m256i __b) {
    return __builtin_ia32_ptestz256((__v4di)__a, (__v4di)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_testc_si256(__m256i __a, __m256i __b) {
    return __builtin_ia32_ptestc256((__v4di)__a, (__v4di)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_testnzc_si256(__m256i __a, __m256i __b) {
    return __builtin_ia32_ptestnzc256((__v4di)__a, (__v4di)__b);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_cvtepi32_ps(__m256i __a) {
    return (__m256)__builtin_ia32_cvtdq2ps256((__v8si)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cvtps_epi32(__m256 __a) {
    return (__m256i)__builtin_ia32_cvtps2dq256(__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_cvttps_epi32(__m256 __a) {
    return (__m256i)__builtin_ia32_cvttps2dq256(__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_cvtps_pd(__m128 __a) {
    return (__m256d)__builtin_ia32_cvtps2pd256(__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128
_mm256_cvtpd_ps(__m256d __a) {
    return (__m128)__builtin_ia32_cvtpd2ps256(__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_cvtepi32_pd(__m128i __a) {
    return (__m256d)__builtin_ia32_cvtdq2pd256((__v4si)__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm256_cvtpd_epi32(__m256d __a) {
    return (__m128i)__builtin_ia32_cvtpd2dq256(__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm256_cvttpd_epi32(__m256d __a) {
    return (__m128i)__builtin_ia32_cvttpd2dq256(__a);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) float
_mm256_cvtss_f32(__m256 __a) {
    return __a[0];
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) double
_mm256_cvtsd_f64(__m256d __a) {
    return __a[0];
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_cvtsi256_si32(__m256i __a) {
    return ((__v8si)__a)[0];
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) long long
_mm256_cvtsi256_si64(__m256i __a) {
    return __a[0];
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_zeroupper(void) {
}

#define _mm_permute_ps(a, m) ((__m128)__builtin_ia32_vpermilps((__m128)(a), (m)))
#define _mm_permute_pd(a, m) ((__m128d)__builtin_ia32_vpermilpd((__m128d)(a), (m)))
#define _mm256_permute_ps(a, m) ((__m256)__builtin_ia32_vpermilps256((__m256)(a), (m)))
#define _mm256_permute_pd(a, m) ((__m256d)__builtin_ia32_vpermilpd256((__m256d)(a), (m)))
#define _mm256_permute2f128_ps(a, b, m) \
    ((__m256)__builtin_ia32_vperm2f128_ps256((__m256)(a), (__m256)(b), (m)))
#define _mm256_extractf128_ps(a, n) ((__m128)__builtin_ia32_vextractf128_ps256((__m256)(a), (n)))
#define _mm256_insertf128_ps(a, b, n) \
    ((__m256)__builtin_ia32_vinsertf128_ps256((__m256)(a), (__m128)(b), (n)))
#define _mm256_permute2f128_pd(a, b, m) \
    ((__m256d)__builtin_ia32_vperm2f128_pd256((__m256d)(a), (__m256d)(b), (m)))
#define _mm256_extractf128_pd(a, n) ((__m128d)__builtin_ia32_vextractf128_pd256((__m256d)(a), (n)))
#define _mm256_insertf128_pd(a, b, n) \
    ((__m256d)__builtin_ia32_vinsertf128_pd256((__m256d)(a), (__m128d)(b), (n)))
#define _mm256_permute2f128_si256(a, b, m) \
    ((__m256i)__builtin_ia32_vperm2f128_si256((__m256i)(a), (__m256i)(b), (m)))
#define _mm256_extractf128_si256(a, n) \
    ((__m128i)__builtin_ia32_vextractf128_si256((__m256i)(a), (n)))
#define _mm256_insertf128_si256(a, b, n) \
    ((__m256i)__builtin_ia32_vinsertf128_si256((__m256i)(a), (__m128i)(b), (n)))

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_extract_epi8(__m256i __a, int const __n) {
    return ((__v32qu)__a)[__n & 31];
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_extract_epi16(__m256i __a, int const __n) {
    return ((__v16hu)__a)[__n & 15];
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) int
_mm256_extract_epi32(__m256i __a, int const __n) {
    return ((__v8si)__a)[__n & 7];
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) long long
_mm256_extract_epi64(__m256i __a, int const __n) {
    return ((__v4di)__a)[__n & 3];
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_insert_epi8(__m256i __a, char __x, int const __n) {
    __v32qi __v = (__v32qi)__a;
    __v[__n & 31] = __x;
    return (__m256i)__v;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_insert_epi16(__m256i __a, short __x, int const __n) {
    __v16hi __v = (__v16hi)__a;
    __v[__n & 15] = __x;
    return (__m256i)__v;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_insert_epi32(__m256i __a, int __x, int const __n) {
    __v8si __v = (__v8si)__a;
    __v[__n & 7] = __x;
    return (__m256i)__v;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_insert_epi64(__m256i __a, long long __x, int const __n) {
    __v4di __v = (__v4di)__a;
    __v[__n & 3] = __x;
    return (__m256i)__v;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_load_ps(float const *__p) {
    return *(__m256 const *)__p;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_loadu_ps(float const *__p) {
    return *(__m256_u const *)__p;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_store_ps(float *__p, __m256 __a) {
    *(__m256 *)__p = __a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_storeu_ps(float *__p, __m256 __a) {
    *(__m256_u *)__p = __a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_stream_ps(float *__p, __m256 __a) {
    *(__m256 *)__p = __a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_load_pd(double const *__p) {
    return *(__m256d const *)__p;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_loadu_pd(double const *__p) {
    return *(__m256d_u const *)__p;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_store_pd(double *__p, __m256d __a) {
    *(__m256d *)__p = __a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_storeu_pd(double *__p, __m256d __a) {
    *(__m256d_u *)__p = __a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_stream_pd(double *__p, __m256d __a) {
    *(__m256d *)__p = __a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_load_si256(__m256i const *__p) {
    return *(__m256i const *)__p;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_loadu_si256(__m256i_u const *__p) {
    return *(__m256i_u const *)__p;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_store_si256(__m256i *__p, __m256i __a) {
    *(__m256i *)__p = __a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_storeu_si256(__m256i_u *__p, __m256i __a) {
    *(__m256i_u *)__p = __a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_stream_si256(__m256i *__p, __m256i __a) {
    *(__m256i *)__p = __a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_lddqu_si256(__m256i const *__p) {
    return *(__m256i_u const *)__p;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128
_mm_broadcast_ss(float const *__p) {
    return __extension__(__m128){*__p, *__p, *__p, *__p};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_broadcast_ss(float const *__p) {
    return __extension__(__m256){*__p, *__p, *__p, *__p, *__p, *__p, *__p, *__p};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_broadcast_sd(double const *__p) {
    return __extension__(__m256d){*__p, *__p, *__p, *__p};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_broadcast_ps(__m128 const *__p) {
    __m128 __x = *__p;
    return __builtin_shufflevector(__x, __x, 0, 1, 2, 3, 0, 1, 2, 3);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_broadcast_pd(__m128d const *__p) {
    __m128d __x = *__p;
    return __builtin_shufflevector(__x, __x, 0, 1, 0, 1);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128
_mm_maskload_ps(float const *__p, __m128i __m) {
    __m128 __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        if (((__v4si)__m)[__i] < 0) {
            ((float *)&__r)[__i] = ((float const *)__p)[__i];
        }
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm_maskstore_ps(float *__p, __m128i __m, __m128 __a) {
    for (int __i = 0; __i < 4; __i++) {
        if (((__v4si)__m)[__i] < 0) {
            ((float *)__p)[__i] = ((float const *)&__a)[__i];
        }
    }
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_maskload_ps(float const *__p, __m256i __m) {
    __m256 __r = {0};
    for (int __i = 0; __i < 8; __i++) {
        if (((__v8si)__m)[__i] < 0) {
            ((float *)&__r)[__i] = ((float const *)__p)[__i];
        }
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_maskstore_ps(float *__p, __m256i __m, __m256 __a) {
    for (int __i = 0; __i < 8; __i++) {
        if (((__v8si)__m)[__i] < 0) {
            ((float *)__p)[__i] = ((float const *)&__a)[__i];
        }
    }
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128d
_mm_maskload_pd(double const *__p, __m128i __m) {
    __m128d __r = {0};
    for (int __i = 0; __i < 2; __i++) {
        if (((__v2di)__m)[__i] < 0) {
            ((double *)&__r)[__i] = ((double const *)__p)[__i];
        }
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm_maskstore_pd(double *__p, __m128i __m, __m128d __a) {
    for (int __i = 0; __i < 2; __i++) {
        if (((__v2di)__m)[__i] < 0) {
            ((double *)__p)[__i] = ((double const *)&__a)[__i];
        }
    }
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_maskload_pd(double const *__p, __m256i __m) {
    __m256d __r = {0};
    for (int __i = 0; __i < 4; __i++) {
        if (((__v4di)__m)[__i] < 0) {
            ((double *)&__r)[__i] = ((double const *)__p)[__i];
        }
    }
    return __r;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_maskstore_pd(double *__p, __m256i __m, __m256d __a) {
    for (int __i = 0; __i < 4; __i++) {
        if (((__v4di)__m)[__i] < 0) {
            ((double *)__p)[__i] = ((double const *)&__a)[__i];
        }
    }
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_set_pd(double __e0, double __e1, double __e2, double __e3) {
    return __extension__(__m256d){__e3, __e2, __e1, __e0};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_setr_pd(double __e0, double __e1, double __e2, double __e3) {
    return __extension__(__m256d){__e0, __e1, __e2, __e3};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_set1_pd(double __x) {
    return __extension__(__m256d){__x, __x, __x, __x};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_set_ps(float __e0, float __e1, float __e2, float __e3, float __e4, float __e5, float __e6, float __e7) {
    return __extension__(__m256){__e7, __e6, __e5, __e4, __e3, __e2, __e1, __e0};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_setr_ps(float __e0, float __e1, float __e2, float __e3, float __e4, float __e5, float __e6, float __e7) {
    return __extension__(__m256){__e0, __e1, __e2, __e3, __e4, __e5, __e6, __e7};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_set1_ps(float __x) {
    return __extension__(__m256){__x, __x, __x, __x, __x, __x, __x, __x};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_set_epi8(char __e0, char __e1, char __e2, char __e3, char __e4, char __e5, char __e6, char __e7, char __e8, char __e9, char __e10, char __e11, char __e12, char __e13, char __e14, char __e15, char __e16, char __e17, char __e18, char __e19, char __e20, char __e21, char __e22, char __e23, char __e24, char __e25, char __e26, char __e27, char __e28, char __e29, char __e30, char __e31) {
    return (__m256i)__extension__(__v32qi){__e31, __e30, __e29, __e28, __e27, __e26, __e25, __e24, __e23, __e22, __e21, __e20, __e19, __e18, __e17, __e16, __e15, __e14, __e13, __e12, __e11, __e10, __e9, __e8, __e7, __e6, __e5, __e4, __e3, __e2, __e1, __e0};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_setr_epi8(char __e0, char __e1, char __e2, char __e3, char __e4, char __e5, char __e6, char __e7, char __e8, char __e9, char __e10, char __e11, char __e12, char __e13, char __e14, char __e15, char __e16, char __e17, char __e18, char __e19, char __e20, char __e21, char __e22, char __e23, char __e24, char __e25, char __e26, char __e27, char __e28, char __e29, char __e30, char __e31) {
    return (__m256i)__extension__(__v32qi){__e0, __e1, __e2, __e3, __e4, __e5, __e6, __e7, __e8, __e9, __e10, __e11, __e12, __e13, __e14, __e15, __e16, __e17, __e18, __e19, __e20, __e21, __e22, __e23, __e24, __e25, __e26, __e27, __e28, __e29, __e30, __e31};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_set1_epi8(char __x) {
    return (__m256i)__extension__(__v32qi){__x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_set_epi16(short __e0, short __e1, short __e2, short __e3, short __e4, short __e5, short __e6, short __e7, short __e8, short __e9, short __e10, short __e11, short __e12, short __e13, short __e14, short __e15) {
    return (__m256i)__extension__(__v16hi){__e15, __e14, __e13, __e12, __e11, __e10, __e9, __e8, __e7, __e6, __e5, __e4, __e3, __e2, __e1, __e0};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_setr_epi16(short __e0, short __e1, short __e2, short __e3, short __e4, short __e5, short __e6, short __e7, short __e8, short __e9, short __e10, short __e11, short __e12, short __e13, short __e14, short __e15) {
    return (__m256i)__extension__(__v16hi){__e0, __e1, __e2, __e3, __e4, __e5, __e6, __e7, __e8, __e9, __e10, __e11, __e12, __e13, __e14, __e15};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_set1_epi16(short __x) {
    return (__m256i)__extension__(__v16hi){__x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x, __x};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_set_epi32(int __e0, int __e1, int __e2, int __e3, int __e4, int __e5, int __e6, int __e7) {
    return (__m256i)__extension__(__v8si){__e7, __e6, __e5, __e4, __e3, __e2, __e1, __e0};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_setr_epi32(int __e0, int __e1, int __e2, int __e3, int __e4, int __e5, int __e6, int __e7) {
    return (__m256i)__extension__(__v8si){__e0, __e1, __e2, __e3, __e4, __e5, __e6, __e7};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_set1_epi32(int __x) {
    return (__m256i)__extension__(__v8si){__x, __x, __x, __x, __x, __x, __x, __x};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_set_epi64x(long long __e0, long long __e1, long long __e2, long long __e3) {
    return (__m256i)__extension__(__v4di){__e3, __e2, __e1, __e0};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_setr_epi64x(long long __e0, long long __e1, long long __e2, long long __e3) {
    return (__m256i)__extension__(__v4di){__e0, __e1, __e2, __e3};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_set1_epi64x(long long __x) {
    return (__m256i)__extension__(__v4di){__x, __x, __x, __x};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_setzero_ps(void) {
    return __extension__(__m256){0};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_undefined_ps(void) {
    return __extension__(__m256){0};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_setzero_pd(void) {
    return __extension__(__m256d){0};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_undefined_pd(void) {
    return __extension__(__m256d){0};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_setzero_si256(void) {
    return __extension__(__m256i){0};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_undefined_si256(void) {
    return __extension__(__m256i){0};
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_castpd_ps(__m256d __a) {
    return (__m256)__a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_castpd_si256(__m256d __a) {
    return (__m256i)__a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_castps_pd(__m256 __a) {
    return (__m256d)__a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_castps_si256(__m256 __a) {
    return (__m256i)__a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_castsi256_ps(__m256i __a) {
    return (__m256)__a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_castsi256_pd(__m256i __a) {
    return (__m256d)__a;
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128
_mm256_castps256_ps128(__m256 __a) {
    return __builtin_shufflevector(__a, __a, 0, 1, 2, 3);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_castps128_ps256(__m128 __a) {
    return __builtin_shufflevector(__a, __a, 0, 1, 2, 3, -1, -1, -1, -1);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_zextps128_ps256(__m128 __a) {
    return __builtin_shufflevector(__a, __extension__(__m128){0}, 0, 1, 2, 3, 4, 5, 6, 7);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_set_m128(__m128 __high, __m128 __low) {
    return __builtin_shufflevector(__low, __high, 0, 1, 2, 3, 4, 5, 6, 7);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_setr_m128(__m128 __low, __m128 __high) {
    return __builtin_shufflevector(__low, __high, 0, 1, 2, 3, 4, 5, 6, 7);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256
_mm256_loadu2_m128(float const *__high, float const *__low) {
    return _mm256_set_m128(_mm_loadu_ps(__high), _mm_loadu_ps(__low));
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_storeu2_m128(float *__high, float *__low, __m256 __a) {
    _mm_storeu_ps(__low, _mm256_castps256_ps128(__a));
    _mm_storeu_ps(__high, _mm256_extractf128_ps(__a, 1));
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128d
_mm256_castpd256_pd128(__m256d __a) {
    return __builtin_shufflevector(__a, __a, 0, 1);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_castpd128_pd256(__m128d __a) {
    return __builtin_shufflevector(__a, __a, 0, 1, -1, -1);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_zextpd128_pd256(__m128d __a) {
    return __builtin_shufflevector(__a, __extension__(__m128d){0}, 0, 1, 2, 3);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_set_m128d(__m128d __high, __m128d __low) {
    return __builtin_shufflevector(__low, __high, 0, 1, 2, 3);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_setr_m128d(__m128d __low, __m128d __high) {
    return __builtin_shufflevector(__low, __high, 0, 1, 2, 3);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256d
_mm256_loadu2_m128d(double const *__high, double const *__low) {
    return _mm256_set_m128d(_mm_loadu_pd(__high), _mm_loadu_pd(__low));
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_storeu2_m128d(double *__high, double *__low, __m256d __a) {
    _mm_storeu_pd(__low, _mm256_castpd256_pd128(__a));
    _mm_storeu_pd(__high, _mm256_extractf128_pd(__a, 1));
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m128i
_mm256_castsi256_si128(__m256i __a) {
    return __builtin_shufflevector(__a, __a, 0, 1);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_castsi128_si256(__m128i __a) {
    return __builtin_shufflevector(__a, __a, 0, 1, -1, -1);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_zextsi128_si256(__m128i __a) {
    return __builtin_shufflevector(__a, __extension__(__m128i){0}, 0, 1, 2, 3);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_set_m128i(__m128i __high, __m128i __low) {
    return __builtin_shufflevector(__low, __high, 0, 1, 2, 3);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_setr_m128i(__m128i __low, __m128i __high) {
    return __builtin_shufflevector(__low, __high, 0, 1, 2, 3);
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) __m256i
_mm256_loadu2_m128i(__m128i_u const *__high, __m128i_u const *__low) {
    return _mm256_set_m128i(_mm_loadu_si128(__high), _mm_loadu_si128(__low));
}

static __inline__ __attribute__((__always_inline__, __target__("avx2"))) void
_mm256_storeu2_m128i(__m128i_u *__high, __m128i_u *__low, __m256i __a) {
    _mm_storeu_si128(__low, _mm256_castsi256_si128(__a));
    _mm_storeu_si128(__high, _mm256_extractf128_si256(__a, 1));
}

#endif
