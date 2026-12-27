ld shared = 1.1L;
void show(const char *what, ld x) { printf("%s %La %.21Lg\n", what, x, x); }
ld add(ld a, ld b) { return a + b; }
ld arith(int op, ld a, ld b) {
    switch (op) {
    case 0: return a + b;
    case 1: return a - b;
    case 2: return a * b;
    case 3: return a / b;
    case 4: return -a;
    case 5: return __builtin_fabsl(a);
    case 6: { ld r = a; r += b; r *= b; r -= a; r /= b; return r; }
    case 7: { ld r = a; r++; ++r; r--; --r; ld s = r++; return s + r; }
    default: return a ? b : -b;
    }
}
int compare(ld a, ld b) {
    int r = 0;
    r = r * 2 + (a == b);
    r = r * 2 + (a != b);
    r = r * 2 + (a < b);
    r = r * 2 + (a <= b);
    r = r * 2 + (a > b);
    r = r * 2 + (a >= b);
    r = r * 2 + !a;
    r = r * 2 + (a && b);
    r = r * 2 + (a || b);
    if (a) r += 1000;
    return r;
}
ld odd(long a, long b, long c, long d, long e, long f, long g, ld x, int h, ld y) {
    return a + b + c + d + e + f + g + x * 3 + h + y * 7;
}
ld mixed(double a, ld b, float c, ld d, int e, double f, double g, double h, double i, double j, double k, double l, double m, ld n) {
    return a + b * 2 + c * 4 + d * 8 + e * 16 + f + g + h + i + j + k + l * 32 + m * 64 + n * 128;
}
struct one wrap(ld x) { struct one s = {x}; return s; }
struct tagged tag(ld x, int n) { struct tagged s = {x, n}; return s; }
struct lead led(char c, ld x) { struct lead s = {c, x}; return s; }
struct two pair(ld a, ld b) { struct two s = {a, b}; return s; }
union mix mixu(ld x) { union mix u; u.x = x; return u; }
union raw rawu(ld x) { union raw u = {0}; u.x = x; return u; }
union num numu(ld x) { union num u; u.x = x; return u; }
struct nest nested(ld x) { struct nest s = {{x}}; return s; }
ld take_one(int a, struct one s, ld y) { return a + s.x * 2 + y * 4; }
ld take_tagged(long a, long b, long c, long d, long e, long f, long g, struct tagged s, ld y) {
    return a + b + c + d + e + f + g + s.x * 2 + s.n * 4 + y * 8;
}
ld take_lead(struct lead s, struct two t) { return s.c + s.x * 2 + t.a * 4 + t.b * 8; }
ld take_unions(union mix a, union raw b, union num c, struct nest d, struct arr e) {
    return a.x + b.x * 2 + c.x * 4 + d.in.x * 8 + e.v[0] * 16 + e.v[1] * 32;
}
ld sum(int n, ...) {
    va_list ap;
    va_start(ap, n);
    ld total = 0;
    for (int i = 0; i < n; i++) {
        total = total * 3 + va_arg(ap, int);
        total = total * 3 + va_arg(ap, ld);
        total = total * 3 + va_arg(ap, double);
    }
    va_list copy;
    va_copy(copy, ap);
    total += va_arg(copy, ld);
    total += va_arg(ap, ld);
    va_end(copy);
    va_end(ap);
    return total;
}
ld sum_one(int n, ...) {
    va_list ap;
    va_start(ap, n);
    ld total = 0;
    for (int i = 0; i < n; i++) {
        total = total * 3 + va_arg(ap, long);
        total = total * 3 + va_arg(ap, struct one).x;
        struct tagged t = va_arg(ap, struct tagged);
        total = total * 3 + t.x + t.n;
    }
    va_end(ap);
    return total;
}
ld call_back(ld (*f)(ld, ld), ld a, ld b) { return f(a, f(b, a)); }
ld fib(int n, ld a, ld b) {
    ld c = 7.5L, d = -0.25L;
    for (int i = 0; i < n; i++) {
        ld t = a; a = b; b = t + b;
        ld u = c; c = d; d = u;
    }
    return a * 1000 + b + c * 3 + d * 5;
}
