#include <immintrin.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
struct two { __m256 a; __m256d b; };
struct mixed { int tag; __m256i v; };
struct halves { __m128i a, b; };
union u { __m256i v; int i[8]; };
__m256i callee_vec(__m256i a, __m256 b, __m256d c, int n, __m256i d, __m256i e, __m256i f, __m256i g, __m256i h, __m256i i, __m256i j);
struct two callee_two(int x, struct two a);
struct mixed callee_mixed(struct mixed a);
struct halves callee_halves(struct halves a);
union u callee_union(union u a);
// NOTE: always built by the system compiler, since Crucible cannot read a vector from a `va_list`.
int callee_variadic(int count, ...);
void print(const char *name, const void *p, int bytes);
