static void bytes(const char *what, ld x) {
    unsigned char b[16];
    memcpy(b, &x, sizeof x);
    printf("%s ", what);
    for (int i = 9; i >= 0; i--) printf("%02x", b[i]);
    printf("\n");
}
#define LITERALS(X) X(0.0L) X(-0.0L) X(0.1L) X(1.1L) X(1.0L) X(3.14159265358979323846264338327950288L) \
    X(LDBL_MAX) X(LDBL_MIN) X(LDBL_EPSILON) X(3.64519953188247460253e-4951L) X(1.8e-4951L) X(1e-5000L) \
    X(3.3621031431120935e-4932L) X(1.0e-4940L) X(0x1p-16445L) X(0x1p-16446L) X(0x1.8p-16445L) \
    X(0x1.00000000000000001p0L) X(0x1.00000000000000001000000001p0L) X(0x1.00000000000000003p0L) \
    X(0x0.8p1L) X(0xf.fffffffffffffffp+16380L) X(0x123.456p-7L) X(18446744073709551615.0L) \
    X(18446744073709551617.0L) X(36893488147419103232.0L) X(1e4932L) X(123456789012345678901234567890e-10L) \
    X(.5L) X(5.L) X(5e3L) X(00012.500l) X(1.0000000000000000000542101086242752217003726400434970855712890625L)
#define ST(v) v,
static ld table[] = { LITERALS(ST) 1.0L / 3, 2.0L / 7 * 3, 1.5L + 2, 10 - 0.5L, -(1.0L / 0.0L), 1.0 / 3, 1.0f / 3,
    1.0 / 3 + 0.0L, (ld)(1.0f / 3.0f), 18446744073709551615ULL, -9223372036854775807LL - 1, (ld)0x8000000000000001ULL,
    HUGE_VALL, INFINITY, 1.0L > 0.5L, 1 ? 2.5L : 0, (ld)(int)3.9L, 100.0L * 100.0L - 1.0L / 3.0L, 0x1p-16445L * 0.5L,
    0x1p-16445L * 0.75L, LDBL_MAX * 2, LDBL_MIN / 3, 1e300 * 1e10L };
static double narrowed[] = { 1.0L / 3, (double)0.1L, 1.0 / 3 * 1.0L, LDBL_MAX, LDBL_MIN, 0x1.00000000000008p0L, 0x1.000000000000081p0L };
static float singles[] = { 1.0L / 3, 0x1.000001p0L, 0x1.00000100000001p0L, LDBL_MAX };
static unsigned long long wholes[] = { 1.5L, 18446744073709551615.0L, 9223372036854775808.0L, 2.9 };
static long long signeds[] = { -1.5L, -9223372036854775808.0L, -2.9 };
static _Bool flags[] = { 0.5L, -0.0L, 1e-4951L };
struct packed { char c; ld x; int n; };
static struct packed packed = { 1, 2.5L, 3 };
_Static_assert(sizeof(ld) == 16, "size");
_Static_assert(_Alignof(ld) == 16, "alignment");
_Static_assert(sizeof(struct lead) == 32, "lead");
_Static_assert(sizeof(struct tagged) == 32, "tagged");
_Static_assert(sizeof(union mix) == 16, "mix");

static ld sub2(ld a, ld b) { return a - b * 2; }

int main(void) {
#define RT(v) bytes("literal", v);
    LITERALS(RT)
    for (unsigned i = 0; i < sizeof table / sizeof *table; i++) bytes("static", table[i]);
    for (unsigned i = 0; i < sizeof narrowed / sizeof *narrowed; i++) printf("narrow %a\n", narrowed[i]);
    for (unsigned i = 0; i < sizeof singles / sizeof *singles; i++) printf("single %a\n", singles[i]);
    for (unsigned i = 0; i < sizeof wholes / sizeof *wholes; i++) printf("whole %llu\n", wholes[i]);
    for (unsigned i = 0; i < sizeof signeds / sizeof *signeds; i++) printf("signed %lld\n", signeds[i]);
    printf("flags %d %d %d\n", flags[0], flags[1], flags[2]);
    printf("packed %d %Lf %d %lu\n", packed.c, packed.x, packed.n, sizeof packed);
    printf("max %La %.30Lg %Lf\n", LDBL_MAX, LDBL_MIN, 1.1L);

    volatile ld zero = 0, inf = HUGE_VALL, nan = __builtin_nanl("");
    ld samples[] = { zero, -zero, 1, -1, 0.1L, 1.1L, -2.5L, 1e20L, LDBL_MAX, -LDBL_MAX, LDBL_MIN, 0x1p-16445L, inf, -inf, nan };
    int count = sizeof samples / sizeof *samples;
    for (int i = 0; i < count; i++) {
        for (int j = 0; j < count; j++) {
            ld a = samples[i], b = samples[j];
            printf("%d %d compare %d", i, j, compare(a, b));
            for (int op = 0; op < 9; op++) {
                ld r = arith(op, a, b);
                if (r != r) printf(" nan");
                else printf(" %La", r);
            }
            printf("\n");
        }
    }

    double doubles[] = { 0.0, -0.0, 1.5, -1.5, 1.0 / 3, 1e308, 4.9e-324, __builtin_inf(), -__builtin_inf(), __builtin_nan("") };
    for (int i = 0; i < 10; i++) {
        volatile double d = doubles[i];
        volatile float f = (float)doubles[i];
        ld a = d, b = f;
        show("fromdouble", a);
        show("fromfloat", b);
        printf("back %a %a\n", (double)a, (float)a);
    }
    ld rounding[] = { 0x1.00000000000008p0L, 0x1.00000000000018p0L, 0x1.000001p0L, 0x1.000003p0L, 0x1.0000000000000801p0L,
        LDBL_MAX, LDBL_MIN, 0x1p-1074L, 0x1p-1075L, 0x1.8p-1075L, 0x1p-149L, 0x1p-150L };
    for (int i = 0; i < 12; i++) {
        volatile ld v = rounding[i];
        printf("round %a %a\n", (double)v, (float)v);
    }

    volatile unsigned long long u[] = { 0, 1, 0x7fffffffffffffffULL, 0x8000000000000000ULL, 0x8000000000000001ULL,
        0xfffffffffffffffeULL, 0xffffffffffffffffULL };
    for (int i = 0; i < 7; i++) {
        ld a = u[i];
        ld s = (long long)u[i];
        show("u64", a);
        show("s64", s);
        ld from32 = (unsigned)u[i], from32s = (int)u[i], from16 = (short)u[i], from8 = (unsigned char)u[i], fromc = (signed char)u[i];
        _Bool flag = u[i] & 1;
        printf("small %Lg %Lg %Lg %Lg %Lg %Lg %Lg\n", from32, from32s, from16, from8, fromc, (ld)flag, (ld)(unsigned long)u[i]);
        printf("back %llu %llu\n", (unsigned long long)a, (unsigned long long)(long long)s);
    }
    volatile ld w[] = { 0.0L, -0.0L, 0.9L, -0.9L, 1.5L, 100.7L, 127.9L, 32767.9L, 65535.5L, 2147483647.5L, 4294967295.5L,
        9223372036854775807.0L, 9223372036854775808.0L, 9223372036854777856.0L, 18446744073709549568.0L, 18446744073709551615.0L };
    for (int i = 0; i < 16; i++) {
        ld v = w[i];
        printf("toint %llu", (unsigned long long)v);
        if (v < 9223372036854775808.0L) printf(" %lld %lld", (long long)v, (long long)(long)-v);
        if (v < 4294967296.0L) printf(" %u", (unsigned)v);
        if (v < 2147483648.0L) printf(" %d %d", (int)v, (int)-v);
        if (v < 32768.0L) printf(" %d", (short)v);
        if (v < 65536.0L) printf(" %u", (unsigned short)v);
        if (v < 128.0L) printf(" %d", (signed char)v);
        if (v < 256.0L) printf(" %u", (unsigned char)v);
        printf(" %d\n", (_Bool)v);
    }
    volatile ld third = 1.0L / 3;
    double q = third;
    int n = 100;
    printf("converted %La %La %La\n", third + q, third * n, n / third);
    printf("select %La %La\n", zero ? third : q, third ? n : third);

    show("add", add(third, 1.1L));
    show("odd", odd(1, 2, 3, 4, 5, 6, 7, third, 9, 1.1L));
    show("mixed", mixed(1.5, third, 2.5f, 1.1L, 3, 1, 2, 3, 4, 5, 6, 7, 8, 9.25L));
    show("wrap", wrap(third).x);
    struct tagged t = tag(third, 5);
    printf("tag %La %d\n", t.x, t.n);
    struct lead l = led('a', third);
    printf("led %d %La\n", l.c, l.x);
    struct two p = pair(third, 1.1L);
    printf("pair %La %La\n", p.a, p.b);
    show("mixu", mixu(third).x);
    show("rawu", rawu(third).x);
    show("numu", numu(third).x);
    show("nested", nested(third).in.x);
    show("take_one", take_one(1, wrap(third), 1.1L));
    show("take_tagged", take_tagged(1, 2, 3, 4, 5, 6, 7, t, 1.1L));
    show("take_lead", take_lead(l, p));
    struct arr two = {{third, 1.1L}};
    show("take_unions", take_unions(mixu(1), rawu(2), numu(3), nested(4), two));
    float f = 2.5f;
    short h = -3;
    show("sum", sum(2, h, third, f, 'x', 1.1L, 2.5, 10.5L, 0));
    show("sum_one", sum_one(2, 1L, wrap(third), t, 2L, wrap(1.1L), t));
    show("call_back", call_back(sub2, third, 1.1L));
    show("call_back2", call_back(add, third, 1.1L));
    for (int i = 0; i < 6; i++) show("fib", fib(i, third, 1.1L));
    ld (*indirect)(ld, ld) = add;
    show("indirect", indirect(third, third));
    shared += third;
    show("shared", shared);
    ld *at = &shared;
    *at *= 2;
    at[0]++;
    show("shared", *at);
    printf("%Lf %.10Le %Lg %8.3Lf|%-20.15Lg| %d %Lf %f\n", third, 1.1L, LDBL_MAX, -third, third, 5, 2.5L, 1.5);
    char text[64];
    snprintf(text, sizeof text, "%.19Lg", third);
    puts(text);
    return 0;
}
