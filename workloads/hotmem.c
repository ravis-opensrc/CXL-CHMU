/* Minimal no-libc workload for the CHMU test: allocate LEN MiB on
 * node 1, touch it, report the range, then report per-half node placement. */
typedef unsigned long u64;
static long sc(long n, long a, long b, long c, long d, long e, long f)
{
long r;
register long r10 __asm__("r10") = d;
register long r8 __asm__("r8") = e;
register long r9 __asm__("r9") = f;
__asm__ volatile("syscall" : "=a"(r) : "a"(n), "D"(a), "S"(b), "d"(c),
"r"(r10), "r"(r8), "r"(r9) : "rcx", "r11", "memory");
return r;
}
static void wr(const char *s) { long n = 0; while (s[n]) n++; sc(1, 1, (long)s, n, 0, 0, 0); }
static char *num(char *p, u64 v, int base)
{
char t[32]; int i = 0;
do { t[i++] = "0123456789abcdef"[v % base]; v /= base; } while (v);
while (i) *p++ = t[--i];
*p = 0; return p;
}
static u64 atou(const char *s) { u64 v = 0; while (*s >= '0' && *s <= '9') v = v * 10 + (*s++ - '0'); return v; }
#define PG 4096UL
#define BATCH 4096
static void *pages[BATCH]; static int status[BATCH];
static void count(char *base, u64 npg, u64 *n0, u64 *n1)
{
u64 i, j; *n0 = *n1 = 0;
for (i = 0; i < npg; i += BATCH) {
u64 k = npg - i < BATCH ? npg - i : BATCH;
for (j = 0; j < k; j++) pages[j] = base + (i + j) * PG;
if (sc(279, 0, k, (long)pages, 0, (long)status, 0) < 0) continue;
for (j = 0; j < k; j++) { if (status[j] == 0) (*n0)++; else if (status[j] == 1) (*n1)++; }
}
}
/* Pages whose PFN is in [lo, hi), on node 0 (status 0), and the rest. */
static unsigned long pm[BATCH];
static void count_pfn(int fd, char *base, u64 npg, u64 lo, u64 hi,
     u64 *in, u64 *out, u64 *n0)
{
u64 i, j; *in = *out = *n0 = 0;
for (i = 0; i < npg; i += BATCH) {
u64 k = npg - i < BATCH ? npg - i : BATCH;
long off = (long)(((u64)base / PG) + i) * 8;
if (sc(17, fd, (long)pm, k * 8, off, 0, 0) != (long)(k * 8)) continue;
for (j = 0; j < k; j++) pages[j] = base + (i + j) * PG;
if (sc(279, 0, k, (long)pages, 0, (long)status, 0) < 0) continue;
for (j = 0; j < k; j++) {
u64 pfn = pm[j] & ((1UL << 55) - 1);
if (!(pm[j] >> 63)) continue;
if (status[j] == 0) (*n0)++;
else if (pfn >= lo && pfn < hi) (*in)++;
else (*out)++;
}
}
}
int main(int argc, char **argv)
{
u64 mib = argc > 1 ? atou(argv[1]) : 1024, secs = argc > 2 ? atou(argv[2]) : 60;
u64 len = mib << 20, npg = len / PG, half = npg / 2, t, i, a, b, c, d;
unsigned long mask = 2; /* node 1 */
char buf[256], *p;
char *m = (char *)sc(9, 0, len, 3, 0x22, -1, 0); /* RW, PRIVATE|ANON */
struct { long s, ns; } ts = { 2, 0 };

if ((long)m < 0) { wr("mmap failed\n"); sc(231, 1, 0, 0, 0, 0, 0); }
sc(28, (long)m, len, 15, 0, 0, 0); /* MADV_NOHUGEPAGE */
if (sc(237, (long)m, len, 2, (long)&mask, 64, 0)) /* MPOL_BIND */
wr("mbind failed\n");
for (i = 0; i < npg; i++) m[i * PG] = 1;
p = buf; p = num(p, sc(39, 0, 0, 0, 0, 0, 0), 10);
*p++ = ' '; p = num(p, (u64)m, 10); *p++ = ' '; p = num(p, len, 10); *p++ = '\n'; *p = 0;
wr("HOTMEM "); wr(buf);
if (argc > 4 && argv[3][0] == 's') {
/* scan mode: keep reading the first HOT_KIB KiB, report placement */
u64 hot = (atou(argv[4]) << 10) / PG, a2, b2, c2, d2, last = 0, pass = 0;
struct { long s, ns; } now;

sc(228, 1, (long)&now, 0, 0, 0, 0); /* CLOCK_MONOTONIC */
last = now.s;
{
int fd = sc(2, (long)"/proc/self/pagemap", 0, 0, 0, 0, 0);
for (i = 0; i < 8 && i < hot; i++) {
unsigned long e = 0;
sc(17, fd, (long)&e, 8, (long)(((u64)m / PG) + i * 64) * 8, 0, 0);
p = buf; p = num(p, i * 64, 10); wr("HOTPFN page="); wr(buf);
p = buf; p = num(p, (e & ((1UL << 55) - 1)) * PG, 16); wr(" hpa=0x"); wr(buf); wr("\n");
}
}
for (t = 0; t <= secs; ) {
volatile char sink = 0;
for (i = 0; i < hot; i++) sink += m[i * PG];
pass++;
sc(228, 1, (long)&now, 0, 0, 0, 0);
if ((u64)now.s - last < 5) continue;
t += now.s - last; last = now.s;
count(m, hot, &a2, &b2);
/* cold pages are sampled, 1 in 64, and scaled back */
{
u64 j, k = 0;
for (j = hot; j < npg && k < BATCH; j += 64) pages[k++] = m + j * PG;
c2 = d2 = 0;
if (sc(279, 0, k, (long)pages, 0, (long)status, 0) >= 0)
for (j = 0; j < k; j++) { if (status[j] == 0) c2 += 64; else if (status[j] == 1) d2 += 64; }
}
p = buf; p = num(p, t, 10); wr("SCAN t="); wr(buf);
p = buf; p = num(p, pass, 10); wr(" passes="); wr(buf);
p = buf; p = num(p, a2, 10); wr(" hot_n0="); wr(buf);
p = buf; p = num(p, b2, 10); wr(" hot_n1="); wr(buf);
p = buf; p = num(p, c2, 10); wr(" cold_n0="); wr(buf);
p = buf; p = num(p, d2, 10); wr(" cold_n1="); wr(buf); wr("\n");
pass = 0;
}
return 0;
}
if (argc > 4) {
u64 lo = atou(argv[3]), hi = atou(argv[4]), x, y, z;
int fd = sc(2, (long)"/proc/self/pagemap", 0, 0, 0, 0, 0);

for (t = 0; t <= secs; t += 2) {
count_pfn(fd, m, npg, lo, hi, &x, &y, &z);
p = buf; p = num(p, t, 10); wr("PFN t="); wr(buf);
p = buf; p = num(p, z, 10); wr(" n0="); wr(buf);
p = buf; p = num(p, x, 10); wr(" n1_hotrange="); wr(buf);
p = buf; p = num(p, y, 10); wr(" n1_coldrange="); wr(buf); wr("\n");
sc(35, (long)&ts, 0, 0, 0, 0, 0);
}
return 0;
}
for (t = 0; t <= secs; t += 2) {
count(m, half, &a, &b);
count(m + half * PG, npg - half, &c, &d);
p = buf; p = num(p, t, 10);
wr("PLACE t="); wr(buf);
p = buf; p = num(p, a, 10); wr(" hot_n0="); wr(buf);
p = buf; p = num(p, b, 10); wr(" hot_n1="); wr(buf);
p = buf; p = num(p, c, 10); wr(" cold_n0="); wr(buf);
p = buf; p = num(p, d, 10); wr(" cold_n1="); wr(buf); wr("\n");
/* keep the hot half warm for PTE-based setups; harmless here */
for (i = 0; i < half; i += 64) m[i * PG]++;
sc(35, (long)&ts, 0, 0, 0, 0, 0);
}
return 0;
}
__asm__(".globl _start\n_start:\n xor %rbp,%rbp\n mov (%rsp),%rdi\n lea 8(%rsp),%rsi\n and $-16,%rsp\n call main\n mov %rax,%rdi\n mov $231,%rax\n syscall\n");
