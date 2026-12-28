#include "abi.h"
void print(const char *name, const void *p, int bytes) {
    printf("%s", name);
    for (int i = 0; i < bytes / 4; i++) printf(" %08x", ((const unsigned *)p)[i]);
    printf("\n");
}
static __m256i make(int s) { return _mm256_setr_epi32(s, s + 1, s + 2, s + 3, s * 5, s * 7, -s, ~s); }
static __m256i global_vector;
static __m256i table[3] = {{1, 2, 3, 4}, {5, 6, 7, 8}};
int main(void) {
    __m256i r = callee_vec(make(1), _mm256_castsi256_ps(make(2)), _mm256_castsi256_pd(make(3)), 4, make(5), make(6), make(7), make(8), make(9), make(10), make(11));
    print("vec", &r, 32);
    struct two t = callee_two(3, (struct two){_mm256_set1_ps(1.5f), _mm256_set1_pd(2.5)});
    print("two", &t, 64);
    struct mixed m = callee_mixed((struct mixed){7, make(2)});
    print("mixed", &m.v, 32);
    struct halves h = callee_halves((struct halves){_mm_set1_epi32(1), _mm_set1_epi32(2)});
    print("halves", &h, 32);
    union u u = callee_union((union u){make(9)});
    print("union", &u, 32);
    printf("variadic %d\n", callee_variadic(3, make(1), 1.0, 2, make(3), 3.0, 4, make(5), 5.0, 6));
    for (int k = 0; k < 3; k++) {
        char pad = k;
        __m256i local = make(k);
        struct mixed array[2] = {{k, local}, {pad, local}};
        printf("align %d %d %d %d\n", (int)((unsigned long)&local % 32), (int)((unsigned long)array % 32),
               (int)((unsigned long)&global_vector % 32), (int)((unsigned long)table % 32));
        print("array", &array[1].v, 32);
    }
    printf("sizes %zu %zu %zu %zu %zu\n", sizeof(__m256i), _Alignof(__m256i), sizeof(struct mixed), _Alignof(struct two), __alignof__(max_align_t));
    print("table", table, 96);
    printf("cpu %d %d\n", __builtin_cpu_supports("avx2") != 0, __builtin_cpu_supports("sse4.2") != 0);
    return 0;
}
