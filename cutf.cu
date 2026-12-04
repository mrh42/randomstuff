#include <cuda_runtime.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <inttypes.h>
#include <math.h>
#include <time.h>
#include <unistd.h>

#define CUDA_CHECK(call)                                                       \
    do {                                                                       \
        cudaError_t err = call;                                                \
        if (err != cudaSuccess) {                                              \
            fprintf(stderr, "CUDA Error at %s:%d - %s\n", __FILE__, __LINE__,  \
                    cudaGetErrorString(err));                                  \
            exit(EXIT_FAILURE);                                                \
        }                                                                      \
    } while (0)

#define M 446185740U // 4 * 3 * 5 * 7 * 11 * 13 * 17 * 19 * 23
#define MnLen 26
#define ListN 72990720U
#define MAX_MN 135745657U
#define XX_WORDS (1 + (MAX_MN / 32))
#define MAX_FOUND_PER_CHUNK 64

const uint32_t h_Mn[MnLen] = {
    (179U * 181U * 191U),               // 0  -   6,188,209
    (193U * 197U * 199U),               // 1  -   7,566,179
    (29U * 31U * 37U * 41U * 43U),      // 2  -  58,642,669
    (47U * 53U * 59U * 61U),            // 3  -   8,965,109
    (67U * 71U * 73U * 79U),            // 4  -  27,433,619
    (83U * 89U * 97U * 101U),           // 5  -  72,370,439
    (103U * 107U * 109U * 113U),        // 6  - 135,745,657
    (127U * 131U * 137U),               // 7  -   2,279,269
    (149U * 151U * 157U),               // 8  -   3,532,343
    (163U * 167U * 173U),               // 9  -   4,709,233
    (211U * 223U * 227U),               // 10 -  10,681,031
    (229U * 233U * 239U),               // 11 -  12,752,323
    (241U * 251U * 257U),               // 12 -  15,546,187
    (139U * 263U * 269U),               // 13 -   9,833,833
    (271U * 277U * 281U),               // 14 -  21,093,827
    (283U * 293U * 307U),               // 15 -  25,456,133
    (311U * 313U * 317U),               // 16 -  30,857,731
    (331U * 337U * 347U),               // 17 -  38,706,809
    (349U * 353U * 359U),               // 18 -  44,227,723
    (367U * 373U * 379U),               // 19 -  51,881,689
    (383U * 389U * 397U),               // 20 -  59,147,839
    (401U * 409U * 419U),               // 21 -  68,719,771
    (421U * 431U * 433U),               // 22 -  78,568,283
    (439U * 443U * 449U),               // 23 -  87,320,173
    (457U * 461U * 463U),               // 24 -  97,543,451
    (467U * 479U * 487U)                // 25 - 108,938,491
};

__constant__ uint32_t d_Mn[MnLen];

struct uint128_c {
    uint64_t Lo, Hi;
};

struct uint256_c {
    uint64_t d0, d1, d2, d3;
};

struct KModArray {
    uint32_t v[MnLen];
};

// ============================================================================
// PTX-Accelerated 128/256-bit Device Arithmetic & Montgomery Math
// ============================================================================

__host__ __device__ __forceinline__ uint32_t Mod128(uint128_c X, uint32_t Q) {
    if (X.Hi == 0ULL) {
        return (uint32_t)(X.Lo % (uint64_t)Q);
    }
    uint64_t q = (uint64_t)Q;
    uint64_t B = (1ULL << 32) % q;

    uint64_t x3 = (uint32_t)(X.Hi >> 32);
    uint64_t x2 = (uint32_t)(X.Hi);
    uint64_t x1 = (uint32_t)(X.Lo >> 32);
    uint64_t x0 = (uint32_t)(X.Lo);

    uint64_t r = x3 % q;
    r = (r * B + x2) % q;
    r = (r * B + x1) % q;
    r = (r * B + x0) % q;
    return (uint32_t)r;
}

__device__ __forceinline__ bool Mod0(uint128_c X, uint32_t Q) {
    return Mod128(X, Q) == 0;
}

__device__ __forceinline__ bool geq128(uint128_c A, uint128_c B) {
    return (A.Hi > B.Hi) || (A.Hi == B.Hi && A.Lo >= B.Lo);
}

__device__ __forceinline__ void sub128_inplace(uint128_c &A, uint128_c B) {
    asm("sub.cc.u64  %0, %0, %2;\n\t"
        "subc.u64    %1, %1, %3;"
        : "+l"(A.Lo), "+l"(A.Hi)
        : "l"(B.Lo), "l"(B.Hi));
}

// Compute Q = 2 * P * k + 1 (where k is 128-bit, P is 64-bit, Q < 2^128)
__device__ __forceinline__ uint128_c calc_Q_full(uint64_t P, uint128_c k) {
    uint64_t lo = k.Lo * P;
    uint64_t hi = __umul64hi(k.Lo, P) + k.Hi * P;
    uint128_c Q;
    Q.Hi = (hi << 1) | (lo >> 63);
    Q.Lo = (lo << 1) | 1ULL;
    return Q;
}

// Compute Q = 2 * P * i + 1 for Sieve 1 (i is 32-bit)
__device__ __forceinline__ uint128_c calc_Q_offset(uint64_t P, uint32_t i) {
    uint64_t ii = (uint64_t)i;
    uint64_t lo = P * ii;
    uint64_t hi = __umul64hi(P, ii);
    uint128_c Q;
    Q.Hi = (hi << 1) | (lo >> 63);
    Q.Lo = (lo << 1) | 1ULL;
    return Q;
}

// 64-bit inverse mod 2^64 (Newton-Raphson), returns -Q.Lo^{-1} mod 2^64
// Starting with (3*a)^2 = 1 mod 8 gives 3 bits immediately -> only 5 iterations needed!
__device__ __forceinline__ uint64_t MontN0Prime(uint64_t a) {
    uint64_t x = (3ULL * a) ^ 2ULL; // 5 correct bits! (5 -> 10 -> 20 -> 40 -> 64: 4 iterations!)
    x *= 2ULL - a * x;
    x *= 2ULL - a * x;
    x *= 2ULL - a * x;
    x *= 2ULL - a * x;
    return 0ULL - x;
}

// Fast 128-bit squaring -> 256-bit using 3 64x64 multiplies + PTX carry chain
__device__ __forceinline__ uint256_c Sq256(uint128_c A) {
    uint64_t p0_lo = A.Lo * A.Lo;
    uint64_t p0_hi = __umul64hi(A.Lo, A.Lo);

    uint64_t m_lo  = A.Lo * A.Hi;
    uint64_t m_hi  = __umul64hi(A.Lo, A.Hi);

    uint64_t p2_lo = A.Hi * A.Hi;
    uint64_t p2_hi = __umul64hi(A.Hi, A.Hi);

    // Double cross-term (m_hi : m_lo) -> (m2 : m1 : m0)
    uint64_t m0 = m_lo << 1;
    uint64_t m1 = (m_hi << 1) | (m_lo >> 63);
    uint64_t m2 = m_hi >> 63;

    uint256_c X;
    X.d0 = p0_lo;
    asm("add.cc.u64  %0, %3, %4;\n\t"
        "addc.cc.u64 %1, %5, %6;\n\t"
        "addc.u64    %2, %7, %8;"
        : "=l"(X.d1), "=l"(X.d2), "=l"(X.d3)
        : "l"(p0_hi), "l"(m0),
          "l"(p2_lo), "l"(m1),
          "l"(p2_hi), "l"(m2));
    return X;
}

// PTX-accelerated Montgomery Reduction for 2-limb (128-bit) modulus N
__device__ __forceinline__ uint128_c MontReduce2(uint256_c T, uint128_c N, uint64_t n0prime) {
    uint64_t t0 = T.d0;
    uint64_t t1 = T.d1;
    uint64_t t2 = T.d2;
    uint64_t t3 = T.d3;
    uint64_t t4 = 0ULL;

    // Step 0: clear t0
    {
        uint64_t m     = t0 * n0prime;
        uint64_t p0_lo = m * N.Lo;
        uint64_t p0_hi = __umul64hi(m, N.Lo);
        uint64_t p1_lo = m * N.Hi;
        uint64_t p1_hi = __umul64hi(m, N.Hi);

        // First add (p0_hi : p0_lo) to (t3 : t2 : t1 : t0)
        asm("add.cc.u64  %0, %0, %5;\n\t"
            "addc.cc.u64 %1, %1, %6;\n\t"
            "addc.cc.u64 %2, %2, 0;\n\t"
            "addc.cc.u64 %3, %3, 0;\n\t"
            "addc.u64    %4, 0,  0;"
            : "+l"(t0), "+l"(t1), "+l"(t2), "+l"(t3), "=l"(t4)
            : "l"(p0_lo), "l"(p0_hi));

        // Second add (p1_hi : p1_lo) shifted by 1 limb into (t4 : t3 : t2 : t1)
        asm("add.cc.u64  %0, %0, %4;\n\t"
            "addc.cc.u64 %1, %1, %5;\n\t"
            "addc.cc.u64 %2, %2, 0;\n\t"
            "addc.u64    %3, %3, 0;"
            : "+l"(t1), "+l"(t2), "+l"(t3), "+l"(t4)
            : "l"(p1_lo), "l"(p1_hi));
    }

    // Step 1: clear t1 (which is the new low limb)
    {
        uint64_t m     = t1 * n0prime;
        uint64_t p0_lo = m * N.Lo;
        uint64_t p0_hi = __umul64hi(m, N.Lo);
        uint64_t p1_lo = m * N.Hi;
        uint64_t p1_hi = __umul64hi(m, N.Hi);

        asm("add.cc.u64  %0, %0, %4;\n\t"
            "addc.cc.u64 %1, %1, %5;\n\t"
            "addc.cc.u64 %2, %2, 0;\n\t"
            "addc.u64    %3, %3, 0;"
            : "+l"(t1), "+l"(t2), "+l"(t3), "+l"(t4)
            : "l"(p0_lo), "l"(p0_hi));

        asm("add.cc.u64  %0, %0, %3;\n\t"
            "addc.cc.u64 %1, %1, %4;\n\t"
            "addc.u64    %2, %2, 0;"
            : "+l"(t2), "+l"(t3), "+l"(t4)
            : "l"(p1_lo), "l"(p1_hi));
    }

    // Result is 3-limb (t4 : t3 : t2), where t4 is 0 or 1, and value < 2*N
    uint128_c res = {t2, t3};
    if (t4 != 0ULL || geq128(res, N)) {
        sub128_inplace(res, N);
    }
    return res;
}

__device__ __forceinline__ void MontDouble(uint128_c &A, uint128_c N) {
    uint64_t top = A.Hi >> 63;
    A.Hi = (A.Hi << 1) | (A.Lo >> 63);
    A.Lo = (A.Lo << 1);

    if (top != 0ULL || geq128(A, N)) {
        sub128_inplace(A, N);
    }
}

// Compute oneBar = 2^128 mod Q without slow FP64 instructions by jumping directly
// to the bit-length of Q and performing (128 - bitlen + 1) modular doublings.
__device__ __forceinline__ uint128_c MontOne_Fast(uint128_c Q) {
    int bitlen;
    if (Q.Hi != 0ULL) {
        bitlen = 128 - __clzll(Q.Hi);
    } else {
        bitlen = 64 - __clzll(Q.Lo);
    }

    int shift = bitlen - 1; // 2^shift < Q < 2^(shift+1)
    uint128_c R;
    if (shift >= 64) {
        R.Lo = 0ULL;
        R.Hi = 1ULL << (shift - 64);
    } else {
        R.Lo = 1ULL << shift;
        R.Hi = 0ULL;
    }

    int steps = 128 - shift;
    for (int i = 0; i < steps; i++) {
        MontDouble(R, Q);
    }
    return R;
}

// Warp-aggregated append
__device__ __forceinline__ void warp_append(uint32_t *list, uint32_t *counter, uint32_t val) {
    unsigned int active = __activemask();
    int lane = threadIdx.x & 31;
    int leader = __ffs(active) - 1;
    int total = __popc(active);

    uint32_t warp_base = 0;
    if (lane == leader) {
        warp_base = atomicAdd(counter, (uint32_t)total);
    }
    warp_base = __shfl_sync(active, warp_base, leader);

    unsigned int prefix_mask = (1U << lane) - 1U;
    int offset = __popc(active & prefix_mask);
    list[warp_base + offset] = val;
}

// ============================================================================
// CUDA Kernels
// ============================================================================

__global__ void kernel_sieve1(
    uint64_t P,
    uint32_t * __restrict__ List,
    uint32_t * __restrict__ xLl,
    uint32_t * __restrict__ Xx)
{
    uint32_t tid = blockIdx.x * blockDim.x + threadIdx.x;
    uint32_t stride = gridDim.x * blockDim.x;

    for (uint32_t i = tid; i < M; i += stride) {
        uint128_c Q = calc_Q_offset(P, i);

        uint64_t qa7 = Q.Lo & 7ULL;
        bool y = (qa7 == 3ULL) || (qa7 == 5ULL) || Mod0(Q, 3) ||
                 Mod0(Q, 5)  || Mod0(Q, 7)  || Mod0(Q, 11) || Mod0(Q, 13) ||
                 Mod0(Q, 17) || Mod0(Q, 19) || Mod0(Q, 23);

        if (!y) {
            warp_append(List, xLl, i);
        }

        uint32_t word = i >> 5;
        uint32_t bit  = 1U << (i & 31);

        #define SET_XX(idx, cond) \
            if (i < d_Mn[idx]) { \
                if (cond) atomicOr(&Xx[(size_t)(idx) * XX_WORDS + word], bit); \
            }

        SET_XX(2,  Mod0(Q,29)  || Mod0(Q,31)  || Mod0(Q,37)  || Mod0(Q,41)  || Mod0(Q,43));
        SET_XX(3,  Mod0(Q,47)  || Mod0(Q,53)  || Mod0(Q,59)  || Mod0(Q,61));
        SET_XX(4,  Mod0(Q,67)  || Mod0(Q,71)  || Mod0(Q,73)  || Mod0(Q,79));
        SET_XX(5,  Mod0(Q,83)  || Mod0(Q,89)  || Mod0(Q,97)  || Mod0(Q,101));
        SET_XX(6,  Mod0(Q,103) || Mod0(Q,107) || Mod0(Q,109) || Mod0(Q,113));
        SET_XX(7,  Mod0(Q,127) || Mod0(Q,131) || Mod0(Q,137));
        SET_XX(8,  Mod0(Q,149) || Mod0(Q,151) || Mod0(Q,157));
        SET_XX(9,  Mod0(Q,163) || Mod0(Q,167) || Mod0(Q,173));
        SET_XX(0,  Mod0(Q,179) || Mod0(Q,181) || Mod0(Q,191));
        SET_XX(1,  Mod0(Q,193) || Mod0(Q,197) || Mod0(Q,199));
        SET_XX(10, Mod0(Q,211) || Mod0(Q,223) || Mod0(Q,227));
        SET_XX(11, Mod0(Q,229) || Mod0(Q,233) || Mod0(Q,239));
        SET_XX(12, Mod0(Q,241) || Mod0(Q,251) || Mod0(Q,257));
        SET_XX(13, Mod0(Q,139) || Mod0(Q,263) || Mod0(Q,269));
        SET_XX(14, Mod0(Q,271) || Mod0(Q,277) || Mod0(Q,281));
        SET_XX(15, Mod0(Q,283) || Mod0(Q,293) || Mod0(Q,307));
        SET_XX(16, Mod0(Q,311) || Mod0(Q,313) || Mod0(Q,317));
        SET_XX(17, Mod0(Q,331) || Mod0(Q,337) || Mod0(Q,347));
        SET_XX(18, Mod0(Q,349) || Mod0(Q,353) || Mod0(Q,359));
        SET_XX(19, Mod0(Q,367) || Mod0(Q,373) || Mod0(Q,379));
        SET_XX(20, Mod0(Q,383) || Mod0(Q,389) || Mod0(Q,397));
        SET_XX(21, Mod0(Q,401) || Mod0(Q,409) || Mod0(Q,419));
        SET_XX(22, Mod0(Q,421) || Mod0(Q,431) || Mod0(Q,433));
        SET_XX(23, Mod0(Q,439) || Mod0(Q,443) || Mod0(Q,449));
        SET_XX(24, Mod0(Q,457) || Mod0(Q,461) || Mod0(Q,463));
        SET_XX(25, Mod0(Q,467) || Mod0(Q,479) || Mod0(Q,487));

        #undef SET_XX
    }
}

__global__ void kernel_sieve2(
    KModArray kmod,
    const uint32_t * __restrict__ List,
    uint32_t xLl,
    uint32_t * __restrict__ List2,
    uint32_t * __restrict__ xL2,
    const uint32_t * __restrict__ Xx)
{
    uint32_t tid = blockIdx.x * blockDim.x + threadIdx.x;
    uint32_t stride = gridDim.x * blockDim.x;

    for (uint32_t i = tid; i < xLl; i += stride) {
        uint32_t o = List[i];
        bool cc = true;

        #pragma unroll
        for (int j = 0; j < MnLen; j++) {
            uint32_t ix = (o + kmod.v[j]) % d_Mn[j];
            uint32_t mask = Xx[(size_t)j * XX_WORDS + (ix >> 5)];
            if ((mask & (1U << (ix & 31))) != 0) {
                cc = false;
                break;
            }
        }

        if (cc) {
            warp_append(List2, xL2, o);
        }
    }
}

// Trial Factoring Kernel (Montgomery 128-bit)
__global__ void kernel_tf(
    uint64_t P,
    int top_bit,
    uint128_c base_K,
    const uint32_t * __restrict__ List2,
    const uint32_t * __restrict__ d_xL2,
    uint128_c * __restrict__ d_Found,
    uint32_t * __restrict__ d_NFound)
{
    uint32_t limit = *d_xL2;
    uint32_t tid = blockIdx.x * blockDim.x + threadIdx.x;
    uint32_t stride = gridDim.x * blockDim.x;

    for (uint32_t i = tid; i < limit; i += stride) {
        uint32_t o = List2[i];

        uint128_c k;
        asm("add.cc.u64 %0, %2, %4;\n\t"
            "addc.u64   %1, %3, 0;"
            : "=l"(k.Lo), "=l"(k.Hi)
            : "l"(base_K.Lo), "l"(base_K.Hi), "l"((uint64_t)o));

        if ((k.Lo | k.Hi) == 0ULL) continue;

        uint128_c Q = calc_Q_full(P, k);
        uint128_c oneBar = MontOne_Fast(Q);
        uint64_t n0prime = MontN0Prime(Q.Lo);

        // Notice top_bit of P is always 1:
        // Starting A at 2 in Montgomery form (MontDouble(oneBar)) skips the MSB iteration!
        uint128_c A = oneBar;
        MontDouble(A, Q);

        for (int b = top_bit - 1; b >= 0; b--) {
            uint256_c T = Sq256(A);
            A = MontReduce2(T, Q, n0prime);
            if ((P >> b) & 1ULL) {
                MontDouble(A, Q);
            }
        }

        // 2^P mod Q == 1  <=>  A == oneBar
        if (A.Lo == oneBar.Lo && A.Hi == oneBar.Hi) {
            uint32_t idx = atomicAdd(d_NFound, 1U);
            if (idx < MAX_FOUND_PER_CHUNK) {
                d_Found[idx] = k;
            }
        }
    }
}

// ============================================================================
// Host Utilities (__uint128_t formatting, verification, & Mersenne JSON log)
// ============================================================================

typedef unsigned __int128 u128;

void u128_to_str(u128 v, char *buf) {
    if (v == 0) {
        strcpy(buf, "0");
        return;
    }
    char tmp[64];
    int pos = 0;
    while (v > 0) {
        tmp[pos++] = '0' + (int)(v % 10);
        v /= 10;
    }
    for (int i = 0; i < pos; i++) {
        buf[i] = tmp[pos - 1 - i];
    }
    buf[pos] = '\0';
}

u128 str_to_u128(const char *s) {
    u128 res = 0;
    while (*s >= '0' && *s <= '9') {
        res = res * 10 + (u128)(*s - '0');
        s++;
    }
    return res;
}

u128 k_from_bit(uint64_t P, unsigned int bit) {
    if (bit <= 1) return 1;
    u128 k = ((u128)1) << (bit - 1);
    return k / (u128)P;
}

double k_to_bit(uint64_t P, u128 K) {
    if (K <= 1) return 1.0;
    double q = (double)K * (double)P * 2.0 + 1.0;
    return log2(q);
}

double est_ghz_days(u128 delta_K) {
    return (double)delta_K / 2465155716822.9;
}

// Host check: verify 2^P == 1 (mod Q) using 128-bit binary exponentiation
// Note: Safe on host for Q < 2^64 via native mod, or general 128-bit shift-add mod
u128 mulmod128_host(u128 a, u128 b, u128 m) {
    u128 res = 0;
    a %= m;
    while (b > 0) {
        if (b & 1) {
            res = (res >= m - a) ? (res - (m - a)) : (res + a);
        }
        a = (a >= m - a) ? (a - (m - a)) : (a + a);
        b >>= 1;
    }
    return res;
}

bool verify_mersenne_factor_host(uint64_t P, u128 Q) {
    u128 acc = 1;
    u128 base = 2;
    uint64_t exp = P;
    while (exp > 0) {
        if (exp & 1ULL) acc = mulmod128_host(acc, base, Q);
        base = mulmod128_host(base, base, Q);
        exp >>= 1;
    }
    return acc == 1;
}

// Miller-Rabin primality test on u128 to filter composite factors (matching gvtf.go)
bool is_probable_prime_u128(u128 n) {
    if (n < 2) return false;
    if (n == 2 || n == 3) return true;
    if ((n & 1) == 0) return false;

    u128 d = n - 1;
    int r = 0;
    while ((d & 1) == 0) {
        d >>= 1;
        r++;
    }

    const uint64_t bases[] = {2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37};
    for (size_t i = 0; i < sizeof(bases) / sizeof(bases[0]); i++) {
        u128 a = bases[i];
        if (a >= n) break;
        // Compute a^d mod n
        u128 x = 1, base = a, exp = d;
        while (exp > 0) {
            if (exp & 1) x = mulmod128_host(x, base, n);
            base = mulmod128_host(base, base, n);
            exp >>= 1;
        }
        if (x == 1 || x == n - 1) continue;
        bool comp = true;
        for (int j = 1; j < r; j++) {
            x = mulmod128_host(x, x, n);
            if (x == n - 1) {
                comp = false;
                break;
            }
        }
        if (comp) return false;
    }
    return true;
}

int cmp_u128(const void *a, const void *b) {
    u128 va = *(const u128 *)a;
    u128 vb = *(const u128 *)b;
    return (va > vb) - (va < vb);
}

double monotonic_sec() {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

// ============================================================================
// Main Driver
// ============================================================================

void print_usage(const char *prog) {
    printf("Usage: %s [options]\n", prog);
    printf("  -exponent <P>    Mersenne exponent to test (default: 4112322971)\n");
    printf("  -bitlo <bits>    Starting bit level (default: 0 -> k=1)\n");
    printf("  -bithi <bits>    Ending bit level (default: 68)\n");
    printf("  -k1 <k>          Explicit starting K value (if -bitlo is 0)\n");
    printf("  -devn <id>       CUDA device ID (default: 0)\n");
    printf("  -username <str>  Username for JSON output\n");
    printf("  -host <str>      Hostname for JSON output\n");
}

int main(int argc, char **argv) {
    uint64_t P = 4112322971ULL;
    unsigned int bitlo = 0;
    unsigned int bithi = 68;
    const char *k1_str = "1";
    int devn = 0;

    char default_user[128] = "anonymous";
    char default_host[128] = "localhost";
    if (getenv("USER")) strncpy(default_user, getenv("USER"), sizeof(default_user) - 1);
    gethostname(default_host, sizeof(default_host) - 1);

    const char *username = default_user;
    const char *hostname = default_host;

    for (int i = 1; i < argc; i++) {
        if ((strcmp(argv[i], "-exponent") == 0 || strcmp(argv[i], "--exponent") == 0) && i + 1 < argc) {
            P = strtoull(argv[++i], NULL, 10);
        } else if ((strcmp(argv[i], "-bitlo") == 0 || strcmp(argv[i], "--bitlo") == 0) && i + 1 < argc) {
            bitlo = (unsigned int)strtoul(argv[++i], NULL, 10);
        } else if ((strcmp(argv[i], "-bithi") == 0 || strcmp(argv[i], "--bithi") == 0) && i + 1 < argc) {
            bithi = (unsigned int)strtoul(argv[++i], NULL, 10);
        } else if ((strcmp(argv[i], "-k1") == 0 || strcmp(argv[i], "--k1") == 0) && i + 1 < argc) {
            k1_str = argv[++i];
        } else if ((strcmp(argv[i], "-devn") == 0 || strcmp(argv[i], "--devn") == 0) && i + 1 < argc) {
            devn = atoi(argv[++i]);
        } else if ((strcmp(argv[i], "-username") == 0 || strcmp(argv[i], "--username") == 0) && i + 1 < argc) {
            username = argv[++i];
        } else if ((strcmp(argv[i], "-host") == 0 || strcmp(argv[i], "--host") == 0) && i + 1 < argc) {
            hostname = argv[++i];
        } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            print_usage(argv[0]);
            return 0;
        }
    }

    if (!is_probable_prime_u128((u128)P)) {
        fprintf(stderr, "Error: Exponent %" PRIu64 " does not look prime!\n", P);
        return EXIT_FAILURE;
    }
    if (bithi >= 127) {
        fprintf(stderr, "Error: bithi (%u) must be < 127 for 128-bit Montgomery arithmetic.\n", bithi);
        return EXIT_FAILURE;
    }

    u128 K1 = (bitlo == 0) ? str_to_u128(k1_str) : k_from_bit(P, bitlo);
    if (K1 == 0) K1 = 1;
    u128 K2 = k_from_bit(P, bithi);

    // Align starting K down to M boundary (matching gvtf.go)
    u128 K = (K1 / (u128)M) * (u128)M;

    CUDA_CHECK(cudaSetDevice(devn));
    cudaDeviceProp prop;
    CUDA_CHECK(cudaGetDeviceProperties(&prop, devn));

    char s_k1[64], s_k2[64];
    u128_to_str(K1, s_k1);
    u128_to_str(K2, s_k2);

    printf("# Using GPU [%d]: %s\n", devn, prop.name);
    printf("# Testing M%" PRIu64 " from bit %.2f to %u (K: %s .. %s)\n",
           P, k_to_bit(P, K1), bithi, s_k1, s_k2);

    // Copy Mn table to constant memory
    CUDA_CHECK(cudaMemcpyToSymbol(d_Mn, h_Mn, sizeof(h_Mn)));

    // Allocate Device Memory
    uint32_t  *d_List = NULL, *d_List2 = NULL, *d_Xx = NULL;
    uint32_t  *d_xLl = NULL, *d_xL2 = NULL, *d_NFound = NULL;
    uint128_c *d_Found = NULL;

    size_t list_bytes = (size_t)ListN * sizeof(uint32_t);
    size_t xx_bytes   = (size_t)MnLen * XX_WORDS * sizeof(uint32_t);

    CUDA_CHECK(cudaMalloc(&d_List,   list_bytes));
    CUDA_CHECK(cudaMalloc(&d_List2,  list_bytes));
    CUDA_CHECK(cudaMalloc(&d_Xx,     xx_bytes));
    CUDA_CHECK(cudaMalloc(&d_xLl,    sizeof(uint32_t)));
    CUDA_CHECK(cudaMalloc(&d_xL2,    sizeof(uint32_t)));
    CUDA_CHECK(cudaMalloc(&d_NFound, sizeof(uint32_t)));
    CUDA_CHECK(cudaMalloc(&d_Found,  MAX_FOUND_PER_CHUNK * sizeof(uint128_c)));

    // Pinned host memory for fast async factor count polling
    uint32_t  *h_NFound_pinned = NULL;
    uint128_c *h_Found_pinned  = NULL;
    CUDA_CHECK(cudaMallocHost(&h_NFound_pinned, sizeof(uint32_t)));
    CUDA_CHECK(cudaMallocHost(&h_Found_pinned,  MAX_FOUND_PER_CHUNK * sizeof(uint128_c)));

    int threads = 1024;
    int sieve_blocks = prop.multiProcessorCount * 32;
    int tf_blocks    = prop.multiProcessorCount * 32;

    // Find MSB of P (63 - clzll(P))
    int top_bit = 63 - __builtin_clzll(P);

    // ------------------------------------------------------------------------
    // Setup & Phase 1 Sieve
    // ------------------------------------------------------------------------
    double t0 = monotonic_sec();
    CUDA_CHECK(cudaMemset(d_Xx, 0, xx_bytes));
    CUDA_CHECK(cudaMemset(d_xLl, 0, sizeof(uint32_t)));

    kernel_sieve1<<<sieve_blocks, threads>>>(P, d_List, d_xLl, d_Xx);
    CUDA_CHECK(cudaDeviceSynchronize());

    uint32_t h_xLl = 0;
    CUDA_CHECK(cudaMemcpy(&h_xLl, d_xLl, sizeof(uint32_t), cudaMemcpyDeviceToHost));
    printf("# Setup & Sieve 1 for M%" PRIu64 " took %.2f ms (survivors: %u)\n",
           P, (monotonic_sec() - t0) * 1000.0, h_xLl);

    if (h_xLl != ListN) {
        fprintf(stderr, "Error: Sieve 1 count %u != expected %u\n", h_xLl, ListN);
        return EXIT_FAILURE;
    }

    // ------------------------------------------------------------------------
    // Main Sieve 2 + Trial Factoring Loop
    // ------------------------------------------------------------------------
    u128 found_k[1024];
    int total_found_k = 0;

    u128 last_K = K;
    int64_t chunk_count = 0;
    double report_start = monotonic_sec();
    double run_start = report_start;
    bool first_chunk_logged = false;

    while (true) {
        uint128_c gpu_K = {(uint64_t)K, (uint64_t)(K >> 64)};

        // Compute K % Mn[j] on CPU
        KModArray kmod;
        for (int j = 0; j < MnLen; j++) {
            kmod.v[j] = Mod128(gpu_K, h_Mn[j]);
        }

        // Queue Sieve 2 + TF back-to-back on the same CUDA stream
        CUDA_CHECK(cudaMemsetAsync(d_xL2, 0, sizeof(uint32_t)));
        CUDA_CHECK(cudaMemsetAsync(d_NFound, 0, sizeof(uint32_t)));

        double c0 = first_chunk_logged ? 0.0 : monotonic_sec();

        kernel_sieve2<<<sieve_blocks, threads>>>(kmod, d_List, h_xLl, d_List2, d_xL2, d_Xx);
        if (!first_chunk_logged) {
            CUDA_CHECK(cudaDeviceSynchronize());
            uint32_t h_xL2 = 0;
            CUDA_CHECK(cudaMemcpy(&h_xL2, d_xL2, sizeof(uint32_t), cudaMemcpyDeviceToHost));
            printf("# Block: %u, first sieve: %u, second sieve: %u (%.2f%%) (%.2f ms)\n",
                   M, h_xLl, h_xL2, 100.0 * (double)h_xL2 / (double)M,
                   (monotonic_sec() - c0) * 1000.0);
            first_chunk_logged = true;
        }

        kernel_tf<<<tf_blocks, threads>>>(P, top_bit, gpu_K, d_List2, d_xL2, d_Found, d_NFound);

        // Copy only the 4-byte NFound counter back to host
        CUDA_CHECK(cudaMemcpyAsync(h_NFound_pinned, d_NFound, sizeof(uint32_t), cudaMemcpyDeviceToHost));
        CUDA_CHECK(cudaStreamSynchronize(0));

        if (*h_NFound_pinned > 0) {
            uint32_t nf = (*h_NFound_pinned < MAX_FOUND_PER_CHUNK) ? *h_NFound_pinned : MAX_FOUND_PER_CHUNK;
            CUDA_CHECK(cudaMemcpy(h_Found_pinned, d_Found, nf * sizeof(uint128_c), cudaMemcpyDeviceToHost));

            for (uint32_t i = 0; i < nf; i++) {
                u128 fk = (((u128)h_Found_pinned[i].Hi) << 64) | h_Found_pinned[i].Lo;
                u128 fq = fk * (u128)P * 2 + 1;

                char s_fk[64], s_fq[64];
                u128_to_str(fk, s_fk);
                u128_to_str(fq, s_fq);

                bool ok = verify_mersenne_factor_host(P, fq);
                printf("# %" PRIu64 " kfactor %s -> factor %s (%.2f bits) [CPU verify: %s]\n",
                       P, s_fk, s_fq, k_to_bit(P, fk), ok ? "OK" : "FAIL!");
                fflush(stdout);

                if (ok && total_found_k < 1024) {
                    found_k[total_found_k++] = fk;
                }
            }
        }

        chunk_count++;
        double now = monotonic_sec();
        double elapsed = now - report_start;

        // Print progress every ~10 seconds
        if (elapsed >= 10.0) {
            u128 tested_K = (K + M) - last_K;
            u128 rem_K = (K2 > K) ? (K2 - K) : 0;

            double rate_k_per_sec = (double)tested_K / elapsed;
            double rem_sec = (rate_k_per_sec > 0.0) ? ((double)rem_K / rate_k_per_sec) : 0.0;
            double ms_per_call = (elapsed * 1000.0) / (double)chunk_count;
            double ghzd_per_day = 86400.0 * est_ghz_days(tested_K) / elapsed;
            double rem_ghzd = est_ghz_days(rem_K);

            char s_curk[64];
            u128_to_str(K, s_curk);
            printf("# K: %s/%s (%.2f bits), ms/call: %.2f, %.1f GHz-d/d, ETA: %.0fs (%.2f GHz-days)\n",
                   s_curk, s_k2, k_to_bit(P, K), ms_per_call, ghzd_per_day, rem_sec, rem_ghzd);
            fflush(stdout);

            report_start = now;
            chunk_count = 0;
            last_K = K + M;
        }

        if (K > K2) {
            break;
        }
        K += (u128)M;
    }

    double total_sec = monotonic_sec() - run_start;
    printf("# Completed range in %.2f seconds.\n", total_sec);

    // ------------------------------------------------------------------------
    // Format & Write Mersenne.ca JSON Result (matching gvtf.go doLog)
    // ------------------------------------------------------------------------
    double final_bitlo = k_to_bit(P, K1);
    if (final_bitlo <= 1.0) {
        K1 = 1;
        final_bitlo = 1.0;
    }
    double final_bithi = k_to_bit(P, K);

    // Sort kfactors and filter composite multiples
    qsort(found_k, total_found_k, sizeof(u128), cmp_u128);
    u128 raw_factors[1024];
    u128 prime_factors[1024];
    int n_prime_factors = 0;

    for (int i = 0; i < total_found_k; i++) {
        u128 f = found_k[i] * (u128)P * 2 + 1;
        raw_factors[i] = f;
        if (!is_probable_prime_u128(f)) {
            char sf[64];
            u128_to_str(f, sf);
            printf("# %s is composite\n", sf);
        }
        bool comp_mult = false;
        for (int j = 0; j < i; j++) {
            if (raw_factors[j] != 0 && (f % raw_factors[j]) == 0) {
                comp_mult = true;
                break;
            }
        }
        if (!comp_mult) {
            // Also deduplicate identical factors
            if (n_prime_factors == 0 || prime_factors[n_prime_factors - 1] != f) {
                prime_factors[n_prime_factors++] = f;
            }
        }
    }

    time_t now_utc = time(NULL);
    struct tm tm_utc;
    gmtime_r(&now_utc, &tm_utc);
    char ts_buf[32];
    strftime(ts_buf, sizeof(ts_buf), "%Y-%m-%d %H:%M:%S", &tm_utc);

    char s_begink[64], s_endk[64];
    u128_to_str(K1, s_begink);
    u128_to_str(K, s_endk);

    char json_line[8192];
    int pos = snprintf(json_line, sizeof(json_line),
        "{\"timestamp\":\"%s\",\"exponent\":%" PRIu64 ",\"worktype\":\"TF\",\"status\":\"%s\","
        "\"bitlo\":%lld,\"bithi\":%lld,\"begink\":%s,\"endk\":%s,\"rangecomplete\":true,",
        ts_buf, P, (n_prime_factors > 0) ? "F" : "NF",
        (long long)llround(final_bitlo), (long long)floor(final_bithi),
        s_begink, s_endk);

    if (n_prime_factors > 0) {
        pos += snprintf(json_line + pos, sizeof(json_line) - pos, "\"factors\":[");
        for (int i = 0; i < n_prime_factors; i++) {
            char sf[64];
            u128_to_str(prime_factors[i], sf);
            pos += snprintf(json_line + pos, sizeof(json_line) - pos, "%s\"%s\"", (i > 0) ? "," : "", sf);
        }
        pos += snprintf(json_line + pos, sizeof(json_line) - pos, "],");
    }

    snprintf(json_line + pos, sizeof(json_line) - pos,
        "\"program\":{\"name\":\"cutf\",\"version\":\"0.1\"},\"user\":\"%s\",\"computer\":\"%s\"}",
        username, hostname);

    printf("%s\n", json_line);

    FILE *fp = fopen("results.txt", "a");
    if (fp) {
        fprintf(fp, "%s\n", json_line);
        fclose(fp);
    }

    // Cleanup
    CUDA_CHECK(cudaFreeHost(h_NFound_pinned));
    CUDA_CHECK(cudaFreeHost(h_Found_pinned));
    CUDA_CHECK(cudaFree(d_List));
    CUDA_CHECK(cudaFree(d_List2));
    CUDA_CHECK(cudaFree(d_Xx));
    CUDA_CHECK(cudaFree(d_xLl));
    CUDA_CHECK(cudaFree(d_xL2));
    CUDA_CHECK(cudaFree(d_NFound));
    CUDA_CHECK(cudaFree(d_Found));

    return 0;
}
