#include <smmintrin.h>
#include <stdio.h>
static void show(const char *name, const void *v) { const unsigned *u = v; printf("%-10s %08x %08x %08x %08x\n", name, u[0], u[1], u[2], u[3]); }
#define F(name, expr) { __m128 r = (expr); show(name, &r); }
#define D(name, expr) { __m128d r = (expr); show(name, &r); }
#define I(name, expr) { __m128i r = (expr); show(name, &r); }
__attribute__((noinline)) static void run(const unsigned char *bytes, const float *f, const double *d) {
    __m128 a = _mm_loadu_ps(f), b = _mm_loadu_ps(f + 4);
    __m128d p = _mm_loadu_pd(d), q = _mm_loadu_pd(d + 2);
    __m128i x = _mm_lddqu_si128((const __m128i *)(bytes + 1)), y = _mm_loadu_si128((const __m128i *)(bytes + 16));
    I("lddqu", x)
    F("moveldup", _mm_moveldup_ps(a)) F("movehdup", _mm_movehdup_ps(a))
    F("addsub_ps", _mm_addsub_ps(a, b)) D("addsub_pd", _mm_addsub_pd(p, q))
    F("round_ss", _mm_round_ss(a, b, _MM_FROUND_TO_NEG_INF)) D("round_sd", _mm_round_sd(p, q, _MM_FROUND_TO_POS_INF))
    F("round_ps", _mm_floor_ps(b)) D("round_pd", _mm_ceil_pd(q))
    F("insert", _mm_insert_ps(a, b, 0x90)) F("insert_z", _mm_insert_ps(a, b, 0x65))
    I("shuffle", _mm_shuffle_epi8(x, y)) I("sign", _mm_sign_epi8(x, y)) I("abs", _mm_abs_epi16(y))
    I("maddubs", _mm_maddubs_epi16(x, y)) I("mulhrs", _mm_mulhrs_epi16(x, y))
    I("min_epi32", _mm_min_epi32(x, y)) I("max_epu16", _mm_max_epu16(x, y)) I("packus", _mm_packus_epi32(x, y))
    I("mul_epi32", _mm_mul_epi32(x, y)) I("hadd", _mm_hadd_epi16(x, y)) I("blend", _mm_blend_epi16(x, y, 0x5a))
}
int main(void) {
    static unsigned char bytes[48]; static float f[8] = { 1.5f, -2.25f, 3.75f, -4.5f, 10.25f, -0.5f, 2.5f, 7.0f };
    static double d[4] = { 1.25, -2.5, 3.5, -0.75 };
    for (int i = 0; i < 48; i++) bytes[i] = (unsigned char)(i * 73 + 19);
    run(bytes, f, d);
    return 0;
}
