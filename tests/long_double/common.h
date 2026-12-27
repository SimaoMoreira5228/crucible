/* Without system headers, which the library interface does not search for. */
typedef __builtin_va_list va_list;
#define va_start(list, last) __builtin_va_start(list, last)
#define va_arg(list, type) __builtin_va_arg(list, type)
#define va_end(list) __builtin_va_end(list)
#define va_copy(to, from) __builtin_va_copy(to, from)
int printf(const char *, ...);
int snprintf(char *, unsigned long, const char *, ...);
int puts(const char *);
void *memcpy(void *, const void *, unsigned long);
#define LDBL_MAX 0x0.ffffffffffffffffp16384L
#define LDBL_MIN 0x1p-16382L
#define LDBL_EPSILON 0x1p-63L
#define HUGE_VALL __builtin_huge_vall()
#define INFINITY __builtin_inff()
typedef long double ld;
struct one { ld x; };
struct tagged { ld x; int n; };
struct lead { char c; ld x; };
struct two { ld a, b; };
union mix { ld x; double d; };
union raw { ld x; unsigned char b[16]; };
union num { ld x; int n; };
struct nest { struct one in; };
struct arr { ld v[2]; };
ld add(ld, ld);
ld arith(int, ld, ld);
int compare(ld, ld);
ld odd(long, long, long, long, long, long, long, ld, int, ld);
ld mixed(double, ld, float, ld, int, double, double, double, double, double, double, double, double, ld);
struct one wrap(ld);
struct tagged tag(ld, int);
struct lead led(char, ld);
struct two pair(ld, ld);
union mix mixu(ld);
union raw rawu(ld);
union num numu(ld);
struct nest nested(ld);
ld take_one(int, struct one, ld);
ld take_tagged(long, long, long, long, long, long, long, struct tagged, ld);
ld take_lead(struct lead, struct two);
ld take_unions(union mix, union raw, union num, struct nest, struct arr);
ld sum(int, ...);
ld sum_one(int, ...);
ld call_back(ld (*)(ld, ld), ld, ld);
ld fib(int, ld, ld);
extern ld shared;
void show(const char *, ld);
