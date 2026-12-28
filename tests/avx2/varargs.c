#include "abi.h"
int callee_variadic(int count, ...) {
    va_list list;
    va_start(list, count);
    int sum = 0;
    for (int k = 0; k < count; k++) {
        __m256i v = va_arg(list, __m256i);
        int out[8];
        _mm256_storeu_si256((__m256i *)out, v);
        for (int l = 0; l < 8; l++) sum = sum * 31 + out[l];
        sum += (int)va_arg(list, double);
        sum += va_arg(list, int);
    }
    va_end(list);
    return sum;
}
