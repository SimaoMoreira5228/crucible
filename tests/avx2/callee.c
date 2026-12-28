#include "abi.h"
__m256i callee_vec(__m256i a, __m256 b, __m256d c, int n, __m256i d, __m256i e, __m256i f, __m256i g, __m256i h, __m256i i, __m256i j) {
    __m256i r = _mm256_add_epi32(a, _mm256_castps_si256(b));
    r = _mm256_add_epi32(r, _mm256_castpd_si256(c));
    r = _mm256_add_epi32(r, _mm256_set1_epi32(n));
    r = _mm256_sub_epi32(r, d);
    r = _mm256_xor_si256(r, _mm256_add_epi32(e, f));
    r = _mm256_add_epi32(r, _mm256_add_epi32(g, h));
    return _mm256_sub_epi32(r, _mm256_add_epi32(i, j));
}
struct two callee_two(int x, struct two a) { a.a = _mm256_add_ps(a.a, _mm256_set1_ps(x)); a.b = _mm256_add_pd(a.b, _mm256_set1_pd(x)); return a; }
struct mixed callee_mixed(struct mixed a) { a.v = _mm256_add_epi32(a.v, _mm256_set1_epi32(a.tag)); a.tag++; return a; }
struct halves callee_halves(struct halves a) { __m128i t = a.a; a.a = a.b; a.b = t; return a; }
union u callee_union(union u a) { a.i[3] += 100; return a; }
