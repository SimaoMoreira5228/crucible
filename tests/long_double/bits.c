/* Each value is written twice: folded into a static object, and loaded by code. */
typedef long double ld;

union view {
    ld value;
    struct {
        unsigned long mantissa;
        unsigned short exponent;
    } part;
};

#define VALUES(X)                                                                          \
    X(0.1L, 0xcccccccccccccccdUL, 0x3ffb)                                                  \
    X(1.1L, 0x8ccccccccccccccdUL, 0x3fff)                                                  \
    X(1.0L, 0x8000000000000000UL, 0x3fff)                                                  \
    X(-2.5L, 0xa000000000000000UL, 0xc000)                                                 \
    X(0.0L, 0UL, 0)                                                                        \
    X(-0.0L, 0UL, 0x8000)                                                                  \
    X(3.14159265358979323846264338327950288L, 0xc90fdaa22168c235UL, 0x4000)                \
    X(1.18973149535723176502e+4932L, 0xffffffffffffffffUL, 0x7ffe)                         \
    X(3.36210314311209350626e-4932L, 0x8000000000000000UL, 1)                              \
    X(3.64519953188247460253e-4951L, 1UL, 0)                                               \
    X(1.0e-4940L, 0x0000000663278e62UL, 0)                                                 \
    X(1e-5000L, 0UL, 0)                                                                    \
    X(1e5000L, 0x8000000000000000UL, 0x7fff)                                               \
    X(0x1p-16445L, 1UL, 0)                                                                 \
    X(0x1p-16446L, 0UL, 0)                                                                 \
    X(0x1.8p-16445L, 2UL, 0)                                                               \
    X(0x0.fffffffffffffffep-16382L, 0x7fffffffffffffffUL, 0)                               \
    X(0x1.0000000000000001p0L, 0x8000000000000000UL, 0x3fff)                               \
    X(0x1.0000000000000003p0L,  0x8000000000000002UL, 0x3fff)                              \
    X(0x1.0000000000000001000000001p0L,  0x8000000000000001UL, 0x3fff)                     \
    X(0xf.fffffffffffffffp+16380L, 0xffffffffffffffffUL, 0x7ffe)                           \
    X(18446744073709551615.0L, 0xffffffffffffffffUL, 0x403e)                               \
    X(18446744073709551617.0L, 0x8000000000000000UL, 0x403f)                               \
    X(1.0L / 3, 0xaaaaaaaaaaaaaaabUL, 0x3ffd)                                              \
    X(1.0 / 3, 0xaaaaaaaaaaaaa800UL, 0x3ffd)                                               \
    X(0.1L + 0.2L, 0x999999999999999aUL, 0x3ffd)                                           \
    X((ld)18446744073709551615ULL, 0xffffffffffffffffUL, 0x403e)                           \
    X((ld)-9223372036854775807LL, 0xfffffffffffffffeUL, 0xc03d)                            \
    X(__builtin_huge_vall(), 0x8000000000000000UL, 0x7fff)                                 \
    X(-__builtin_infl(), 0x8000000000000000UL, 0xffff)

#define STATIC(value, mantissa, exponent) {value},
#define EXPECT(value, mantissa, exponent) {mantissa, exponent},
#define LOAD(value, mantissa, exponent) loaded[at++] = value;

static union view folded[] = {VALUES(STATIC)};

static const struct {
    unsigned long mantissa;
    unsigned short exponent;
} expected[] = {VALUES(EXPECT)};

int printf(const char *, ...);

/* The operands keep their own types, whatever the type of the object. */
static double halved = 1 / 2;
static const double one = 1;
_Static_assert(sizeof(one + 1.0L) == sizeof(ld), "a qualified double ranks below long double");

int main(void) {
    static union view view;
    ld loaded[64];
    int at = 0;
    int wrong = 0;
    VALUES(LOAD)

    /* A store writes the ten bytes of the value and leaves the padding alone. */
    static union {
        ld value;
        unsigned char bytes[16];
    } padded = {.bytes = {[10] = 7, [11] = 7, [12] = 7, [13] = 7, [14] = 7, [15] = 7}};
    volatile ld *target = &padded.value;
    *target = loaded[1];
    for (int i = 10; i < 16; i++) wrong |= padded.bytes[i] != 7;
    wrong |= halved != 0;
    for (int i = 0; i < at; i++) {
        view.value = loaded[i];
        if (folded[i].part.mantissa != expected[i].mantissa || folded[i].part.exponent != expected[i].exponent) {
            printf("static %d: %04x %016lx\n", i, folded[i].part.exponent, folded[i].part.mantissa);
            wrong = 1;
        }
        if (view.part.mantissa != expected[i].mantissa || view.part.exponent != expected[i].exponent) {
            printf("loaded %d: %04x %016lx\n", i, view.part.exponent, view.part.mantissa);
            wrong = 1;
        }
    }
    return wrong;
}
