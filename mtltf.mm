// --- START OF FILE mtltf.mm ---
// Compile:
//   clang++ -O3 -std=c++17 -fobjc-arc -framework Metal -framework Foundation mtltf.mm -o mtltf

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <inttypes.h>
#include <math.h>
#include <time.h>
#include <unistd.h>

#define M 446185740U // 4 * 3 * 5 * 7 * 11 * 13 * 17 * 19 * 23
#define MnLen 26
#define ListN 72990720U
#define MAX_MN 135745657U
#define MAX_FOUND_PER_CHUNK 64
#define TG_SIZE 256U

static const uint32_t h_Mn[MnLen] = {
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

// Shared POD structs between Host C++ and Metal Shading Language (4-byte aligned fields)
struct u128_pod {
    uint32_t d0, d1, d2, d3;
};

struct Sieve1Params {
    uint32_t p_mod4;
    uint32_t kill_rem[512]; // Indexed directly by small prime q <= 487
};

struct ChunkUniforms {
    uint32_t p_lo;
    uint32_t p_hi;
    int32_t  top_bit;
    uint32_t s2_limit;
    u128_pod base_K;
    uint32_t kmod[MnLen];
};

struct ChunkState {
    uint32_t indirectArgs[3]; // Offset 0: threadgroupsPerGrid (X, Y, Z)
    uint32_t pad0;
    uint32_t xL2;             // Offset 16: survivor count from Sieve 2
    uint32_t nFound;          // Offset 20: factor count from TF
    uint32_t pad1[2];
    u128_pod found[MAX_FOUND_PER_CHUNK];
};

// ============================================================================
// Embedded Metal Shading Language (MSL) Kernel Source
// ============================================================================

static const char *kMetalShaderBody = R"MSL(
#include <metal_stdlib>
using namespace metal;

struct u128_pod {
    uint d0, d1, d2, d3;
};

struct Sieve1Params {
    uint p_mod4;
    uint kill_rem[512];
};

struct ChunkUniforms {
    uint     p_lo;
    uint     p_hi;
    int      top_bit;
    uint     s2_limit;
    u128_pod base_K;
    uint     kmod[26];
};

struct ChunkState {
    uint        indirectArgs[3];
    uint        pad0;
    atomic_uint xL2;
    atomic_uint nFound;
    uint        pad1[2];
    u128_pod    found[MAX_FOUND_PER_CHUNK];
};

// Uniform, divergence-safe SIMD-group append
inline void simd_append(device uint *list, device atomic_uint *counter, uint val, bool keep) {
    uint flag = keep ? 1u : 0u;
    uint total = simd_sum(flag);
    if (total == 0u) return;

    uint prefix = simd_prefix_exclusive_sum(flag);
    uint base = 0u;
    if (simd_is_first()) {
        base = atomic_fetch_add_explicit(counter, total, memory_order_relaxed);
    }
    base = simd_broadcast_first(base);
    if (keep) {
        list[base + prefix] = val;
    }
}

// ============================================================================
// 4x32-bit Limb Montgomery Arithmetic (Native AGX 32x32+64 ALU Friendly)
// ============================================================================

inline bool geq128(u128_pod A, u128_pod B) {
    if (A.d3 != B.d3) return A.d3 > B.d3;
    if (A.d2 != B.d2) return A.d2 > B.d2;
    if (A.d1 != B.d1) return A.d1 > B.d1;
    return A.d0 >= B.d0;
}

inline u128_pod sub128(u128_pod A, u128_pod B) {
    long b = (long)A.d0 - (long)B.d0;
    u128_pod R;
    R.d0 = (uint)b; b = (b >> 32) + (long)A.d1 - (long)B.d1;
    R.d1 = (uint)b; b = (b >> 32) + (long)A.d2 - (long)B.d2;
    R.d2 = (uint)b; b = (b >> 32) + (long)A.d3 - (long)B.d3;
    R.d3 = (uint)b;
    return R;
}

// Compute Q = 2 * P * k + 1 (where P is 64-bit, k is 128-bit, Q < 2^127)
inline u128_pod calc_Q_full(uint p0, uint p1, u128_pod k) {
    ulong acc = (ulong)k.d0 * (ulong)p0;
    uint m0 = (uint)acc; acc >>= 32;

    acc += (ulong)k.d1 * (ulong)p0;
    uint m1 = (uint)acc; acc >>= 32;

    acc += (ulong)k.d2 * (ulong)p0;
    uint m2 = (uint)acc; acc >>= 32;

    acc += (ulong)k.d3 * (ulong)p0;
    uint m3 = (uint)acc;

    acc = (ulong)m1 + (ulong)k.d0 * (ulong)p1;
    m1 = (uint)acc; acc >>= 32;

    acc += (ulong)m2 + (ulong)k.d1 * (ulong)p1;
    m2 = (uint)acc; acc >>= 32;

    acc += (ulong)m3 + (ulong)k.d2 * (ulong)p1;
    m3 = (uint)acc;

    u128_pod Q;
    Q.d0 = (m0 << 1) | 1u;
    Q.d1 = (m1 << 1) | (m0 >> 31);
    Q.d2 = (m2 << 1) | (m1 >> 31);
    Q.d3 = (m3 << 1) | (m2 >> 31);
    return Q;
}

// 32-bit inverse mod 2^32 (Newton-Raphson), returns -q0^{-1} mod 2^32
// Starting with (3*q0)^2 gives 5 exact bits -> 3 iterations -> 40 (>= 32) bits!
inline uint MontN0Prime32(uint q0) {
    uint x = (3u * q0) ^ 2u;
    x *= 2u - q0 * x;
    x *= 2u - q0 * x;
    x *= 2u - q0 * x;
    return 0u - x;
}

inline u128_pod MontDouble(u128_pod A, u128_pod Q) {
    uint top = A.d3 >> 31;
    A.d3 = (A.d3 << 1) | (A.d2 >> 31);
    A.d2 = (A.d2 << 1) | (A.d1 >> 31);
    A.d1 = (A.d1 << 1) | (A.d0 >> 31);
    A.d0 = (A.d0 << 1);

    if (top != 0u || geq128(A, Q)) {
        A = sub128(A, Q);
    }
    return A;
}

// Compute oneBar = 2^128 mod Q using integer clz + modular doublings
inline u128_pod MontOne_Fast(u128_pod Q) {
    int bitlen;
    if (Q.d3 != 0u)      bitlen = 128 - (int)clz(Q.d3);
    else if (Q.d2 != 0u) bitlen = 96  - (int)clz(Q.d2);
    else if (Q.d1 != 0u) bitlen = 64  - (int)clz(Q.d1);
    else                 bitlen = 32  - (int)clz(Q.d0);

    int shift = bitlen - 1; // 2^shift < Q < 2^(shift + 1)
    u128_pod R = {0u, 0u, 0u, 0u};
    uint limb = (uint)(shift >> 5);
    uint bit  = 1u << (shift & 31);
    if (limb == 0u)      R.d0 = bit;
    else if (limb == 1u) R.d1 = bit;
    else if (limb == 2u) R.d2 = bit;
    else                 R.d3 = bit;

    int steps = 128 - shift;
    for (int i = 0; i < steps; i++) {
        R = MontDouble(R, Q);
    }
    return R;
}

// Fused 128-bit Squaring (10 muls) + 4-Limb Montgomery Reduction (16 muls)
inline u128_pod MontSqReduce4(u128_pod A, u128_pod Q, uint n0prime) {
    // 1. Off-diagonal cross products (6 multiplies)
    ulong acc = (ulong)A.d0 * (ulong)A.d1;
    uint c1 = (uint)acc; acc >>= 32;

    acc += (ulong)A.d0 * (ulong)A.d2;
    uint c2 = (uint)acc; acc >>= 32;

    acc += (ulong)A.d0 * (ulong)A.d3;
    uint c3 = (uint)acc;
    uint c4 = (uint)(acc >> 32);

    acc = (ulong)c3 + (ulong)A.d1 * (ulong)A.d2;
    c3 = (uint)acc; acc >>= 32;

    acc += (ulong)c4 + (ulong)A.d1 * (ulong)A.d3;
    c4 = (uint)acc;
    uint c5 = (uint)(acc >> 32);

    acc = (ulong)c5 + (ulong)A.d2 * (ulong)A.d3;
    c5 = (uint)acc;
    uint c6 = (uint)(acc >> 32);

    // Double cross terms
    uint d7 = c6 >> 31;
    uint d6 = (c6 << 1) | (c5 >> 31);
    uint d5 = (c5 << 1) | (c4 >> 31);
    uint d4 = (c4 << 1) | (c3 >> 31);
    uint d3 = (c3 << 1) | (c2 >> 31);
    uint d2 = (c2 << 1) | (c1 >> 31);
    uint d1 = (c1 << 1);

    // Add diagonal squares (4 multiplies) -> 256-bit T = (t7..t0)
    ulong sq0 = (ulong)A.d0 * (ulong)A.d0;
    ulong sq1 = (ulong)A.d1 * (ulong)A.d1;
    ulong sq2 = (ulong)A.d2 * (ulong)A.d2;
    ulong sq3 = (ulong)A.d3 * (ulong)A.d3;

    uint t0 = (uint)sq0;
    acc = (sq0 >> 32) + (ulong)d1;
    uint t1 = (uint)acc; acc >>= 32;

    acc += (ulong)(uint)sq1 + (ulong)d2;
    uint t2 = (uint)acc; acc >>= 32;

    acc += (sq1 >> 32) + (ulong)d3;
    uint t3 = (uint)acc; acc >>= 32;

    acc += (ulong)(uint)sq2 + (ulong)d4;
    uint t4 = (uint)acc; acc >>= 32;

    acc += (sq2 >> 32) + (ulong)d5;
    uint t5 = (uint)acc; acc >>= 32;

    acc += (ulong)(uint)sq3 + (ulong)d6;
    uint t6 = (uint)acc; acc >>= 32;

    acc += (sq3 >> 32) + (ulong)d7;
    uint t7 = (uint)acc;

    // 2. 4-limb Montgomery Reduction (carry + limb + m*q <= 2^64 - 1, overflow-impossible)
    uint m, c_hi;

    // Limb 0
    m = t0 * n0prime;
    acc = ((ulong)t0 + (ulong)m * (ulong)Q.d0) >> 32;
    acc += (ulong)t1 + (ulong)m * (ulong)Q.d1; t1 = (uint)acc; acc >>= 32;
    acc += (ulong)t2 + (ulong)m * (ulong)Q.d2; t2 = (uint)acc; acc >>= 32;
    acc += (ulong)t3 + (ulong)m * (ulong)Q.d3; t3 = (uint)acc; acc >>= 32;
    acc += (ulong)t4;                          t4 = (uint)acc; c_hi = (uint)(acc >> 32);

    // Limb 1
    m = t1 * n0prime;
    acc = ((ulong)t1 + (ulong)m * (ulong)Q.d0) >> 32;
    acc += (ulong)t2 + (ulong)m * (ulong)Q.d1; t2 = (uint)acc; acc >>= 32;
    acc += (ulong)t3 + (ulong)m * (ulong)Q.d2; t3 = (uint)acc; acc >>= 32;
    acc += (ulong)t4 + (ulong)m * (ulong)Q.d3; t4 = (uint)acc; acc >>= 32;
    acc += (ulong)t5 + (ulong)c_hi;            t5 = (uint)acc; c_hi = (uint)(acc >> 32);

    // Limb 2
    m = t2 * n0prime;
    acc = ((ulong)t2 + (ulong)m * (ulong)Q.d0) >> 32;
    acc += (ulong)t3 + (ulong)m * (ulong)Q.d1; t3 = (uint)acc; acc >>= 32;
    acc += (ulong)t4 + (ulong)m * (ulong)Q.d2; t4 = (uint)acc; acc >>= 32;
    acc += (ulong)t5 + (ulong)m * (ulong)Q.d3; t5 = (uint)acc; acc >>= 32;
    acc += (ulong)t6 + (ulong)c_hi;            t6 = (uint)acc; c_hi = (uint)(acc >> 32);

    // Limb 3
    m = t3 * n0prime;
    acc = ((ulong)t3 + (ulong)m * (ulong)Q.d0) >> 32;
    acc += (ulong)t4 + (ulong)m * (ulong)Q.d1; t4 = (uint)acc; acc >>= 32;
    acc += (ulong)t5 + (ulong)m * (ulong)Q.d2; t5 = (uint)acc; acc >>= 32;
    acc += (ulong)t6 + (ulong)m * (ulong)Q.d3; t6 = (uint)acc; acc >>= 32;
    acc += (ulong)t7 + (ulong)c_hi;            t7 = (uint)acc; uint t8 = (uint)(acc >> 32);

    u128_pod R = {t4, t5, t6, t7};
    if (t8 != 0u || geq128(R, Q)) {
        R = sub128(R, Q);
    }
    return R;
}

// ============================================================================
// Metal Compute Kernels
// ============================================================================

kernel void kernel_sieve1(
    constant Sieve1Params &s1  [[buffer(0)]],
    device uint *List          [[buffer(1)]],
    device atomic_uint *xLl    [[buffer(2)]],
    device atomic_uint *Xx     [[buffer(3)]],
    uint gid                   [[thread_position_in_grid]])
{
    bool in_bounds = (gid < M_VAL);
    uint i = in_bounds ? gid : 0u;

    #define KILLED(q) ((i % (q##u)) == s1.kill_rem[q])

    uint qa7 = (((s1.p_mod4 * (i & 3u)) << 1) | 1u) & 7u;
    bool y = (qa7 == 3u) || (qa7 == 5u) || KILLED(3) ||
             KILLED(5)  || KILLED(7)  || KILLED(11) || KILLED(13) ||
             KILLED(17) || KILLED(19) || KILLED(23);

    simd_append(List, xLl, i, in_bounds && !y);

    if (in_bounds && i < MAX_MN_VAL) {
        uint word = i >> 5;
        uint bit  = 1u << (i & 31);

        #define SET_XX(idx, cond) \
            if (i < MN_VAL_##idx) { \
                if (cond) atomic_fetch_or_explicit(&Xx[XX_OFF_##idx + word], bit, memory_order_relaxed); \
            }

        SET_XX(2,  KILLED(29)  || KILLED(31)  || KILLED(37)  || KILLED(41)  || KILLED(43));
        SET_XX(3,  KILLED(47)  || KILLED(53)  || KILLED(59)  || KILLED(61));
        SET_XX(4,  KILLED(67)  || KILLED(71)  || KILLED(73)  || KILLED(79));
        SET_XX(5,  KILLED(83)  || KILLED(89)  || KILLED(97)  || KILLED(101));
        SET_XX(6,  KILLED(103) || KILLED(107) || KILLED(109) || KILLED(113));
        SET_XX(7,  KILLED(127) || KILLED(131) || KILLED(137));
        SET_XX(8,  KILLED(149) || KILLED(151) || KILLED(157));
        SET_XX(9,  KILLED(163) || KILLED(167) || KILLED(173));
        SET_XX(0,  KILLED(179) || KILLED(181) || KILLED(191));
        SET_XX(1,  KILLED(193) || KILLED(197) || KILLED(199));
        SET_XX(10, KILLED(211) || KILLED(223) || KILLED(227));
        SET_XX(11, KILLED(229) || KILLED(233) || KILLED(239));
        SET_XX(12, KILLED(241) || KILLED(251) || KILLED(257));
        SET_XX(13, KILLED(139) || KILLED(263) || KILLED(269));
        SET_XX(14, KILLED(271) || KILLED(277) || KILLED(281));
        SET_XX(15, KILLED(283) || KILLED(293) || KILLED(307));
        SET_XX(16, KILLED(311) || KILLED(313) || KILLED(317));
        SET_XX(17, KILLED(331) || KILLED(337) || KILLED(347));
        SET_XX(18, KILLED(349) || KILLED(353) || KILLED(359));
        SET_XX(19, KILLED(367) || KILLED(373) || KILLED(379));
        SET_XX(20, KILLED(383) || KILLED(389) || KILLED(397));
        SET_XX(21, KILLED(401) || KILLED(409) || KILLED(419));
        SET_XX(22, KILLED(421) || KILLED(431) || KILLED(433));
        SET_XX(23, KILLED(439) || KILLED(443) || KILLED(449));
        SET_XX(24, KILLED(457) || KILLED(461) || KILLED(463));
        SET_XX(25, KILLED(467) || KILLED(479) || KILLED(487));

        #undef SET_XX
    }
    #undef KILLED
}

kernel void kernel_sieve2(
    constant ChunkUniforms &u  [[buffer(0)]],
    device const uint *List    [[buffer(1)]],
    device const uint *Xx      [[buffer(2)]],
    device uint *List2         [[buffer(3)]],
    device ChunkState *state   [[buffer(4)]],
    uint gid                   [[thread_position_in_grid]])
{
    bool in_bounds = (gid < u.s2_limit);
    uint o = in_bounds ? List[gid] : 0u;
    bool cc = in_bounds;

    #define CHECK_MN(IDX) \
        { \
            uint ix = (o + u.kmod[IDX]) % MN_VAL_##IDX; \
            if ((Xx[XX_OFF_##IDX + (ix >> 5)] & (1u << (ix & 31))) != 0u) { \
                cc = false; \
                break; \
            } \
        }

    if (cc) {
        do {
            // Ordered from highest elimination rate to lowest for early exit & SLC locality
            CHECK_MN(2)
            CHECK_MN(3)
            CHECK_MN(4)
            CHECK_MN(5)
            CHECK_MN(6)
            CHECK_MN(7)
            CHECK_MN(8)
            CHECK_MN(9)
            CHECK_MN(0)
            CHECK_MN(1)
            CHECK_MN(13)
            CHECK_MN(10)
            CHECK_MN(11)
            CHECK_MN(12)
            CHECK_MN(14)
            CHECK_MN(15)
            CHECK_MN(16)
            CHECK_MN(17)
            CHECK_MN(18)
            CHECK_MN(19)
            CHECK_MN(20)
            CHECK_MN(21)
            CHECK_MN(22)
            CHECK_MN(23)
            CHECK_MN(24)
            CHECK_MN(25)
        } while (false);
    }

    #undef CHECK_MN

    simd_append(List2, &state->xL2, o, cc);
}

kernel void kernel_prep_tf_indirect(device ChunkState *state [[buffer(0)]]) {
    uint n = atomic_load_explicit(&state->xL2, memory_order_relaxed);
    state->indirectArgs[0] = (n + (TG_SIZE_VAL - 1u)) / TG_SIZE_VAL;
    state->indirectArgs[1] = 1u;
    state->indirectArgs[2] = 1u;
}

kernel void kernel_tf(
    constant ChunkUniforms &u  [[buffer(0)]],
    device const uint *List2   [[buffer(1)]],
    device ChunkState *state   [[buffer(2)]],
    uint gid                   [[thread_position_in_grid]])
{
    uint limit = atomic_load_explicit(&state->xL2, memory_order_relaxed);
    if (gid >= limit) return;

    uint o = List2[gid];

    ulong c = (ulong)u.base_K.d0 + (ulong)o;
    u128_pod k;
    k.d0 = (uint)c; c = (c >> 32) + (ulong)u.base_K.d1;
    k.d1 = (uint)c; c = (c >> 32) + (ulong)u.base_K.d2;
    k.d2 = (uint)c;
    k.d3 = u.base_K.d3 + (uint)(c >> 32);

    if ((k.d0 | k.d1 | k.d2 | k.d3) == 0u) return;

    u128_pod Q = calc_Q_full(u.p_lo, u.p_hi, k);
    u128_pod oneBar = MontOne_Fast(Q);
    uint n0prime = MontN0Prime32(Q.d0);

    // Top bit of P is always 1: start A at 2 in Montgomery form (MontDouble(oneBar))
    u128_pod A = MontDouble(oneBar, Q);
    ulong P = ((ulong)u.p_hi << 32) | (ulong)u.p_lo;

    for (int b = u.top_bit - 1; b >= 0; b--) {
        A = MontSqReduce4(A, Q, n0prime);
        if ((P >> b) & 1ul) {
            A = MontDouble(A, Q);
        }
    }

    // 2^P mod Q == 1 <=> A == oneBar
    if (A.d0 == oneBar.d0 && A.d1 == oneBar.d1 && A.d2 == oneBar.d2 && A.d3 == oneBar.d3) {
        uint idx = atomic_fetch_add_explicit(&state->nFound, 1u, memory_order_relaxed);
        if (idx < MAX_FOUND_PER_CHUNK) {
            state->found[idx] = k;
        }
    }
}
)MSL";

// ============================================================================
// Host Utilities (__uint128_t formatting, verification, & Mersenne JSON log)
// ============================================================================

typedef unsigned __int128 u128;

static inline u128_pod to_u128_pod(u128 v) {
    return u128_pod{
        (uint32_t)v,
        (uint32_t)(v >> 32),
        (uint32_t)(v >> 64),
        (uint32_t)(v >> 96)
    };
}

static inline u128 from_u128_pod(u128_pod p) {
    return ((u128)p.d0) |
           (((u128)p.d1) << 32) |
           (((u128)p.d2) << 64) |
           (((u128)p.d3) << 96);
}

static void u128_to_str(u128 v, char *buf) {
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

static u128 str_to_u128(const char *s) {
    u128 res = 0;
    while (*s >= '0' && *s <= '9') {
        res = res * 10 + (u128)(*s - '0');
        s++;
    }
    return res;
}

static u128 k_from_bit(uint64_t P, unsigned int bit) {
    if (bit <= 1) return 1;
    u128 k = ((u128)1) << (bit - 1);
    return k / (u128)P;
}

static double k_to_bit(uint64_t P, u128 K) {
    if (K <= 1) return 1.0;
    double q = (double)K * (double)P * 2.0 + 1.0;
    return log2(q);
}

static double est_ghz_days(u128 delta_K) {
    return (double)delta_K / 2465155716822.9;
}

static u128 mulmod128_host(u128 a, u128 b, u128 m) {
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

static bool verify_mersenne_factor_host(uint64_t P, u128 Q) {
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

static bool is_probable_prime_u128(u128 n) {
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

// Compute unique residue r in [0, q-1] where 2*P*r + 1 == 0 (mod q) for prime q
static uint32_t kill_rem_for_prime(uint64_t P, uint32_t q) {
    uint32_t a = (uint32_t)(((P % (uint64_t)q) * 2ULL) % (uint64_t)q);
    if (a == 0) return 0xFFFFFFFFU; // q divides P -> 2*P*i + 1 == 1 (mod q), never 0
    uint32_t inv = 1, base = a, exp = q - 2;
    while (exp > 0) {
        if (exp & 1U) inv = (inv * base) % q;
        base = (base * base) % q;
        exp >>= 1;
    }
    return (q - inv) % q;
}

static int cmp_u128(const void *a, const void *b) {
    u128 va = *(const u128 *)a;
    u128 vb = *(const u128 *)b;
    return (va > vb) - (va < vb);
}

static double monotonic_sec() {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static void print_usage(const char *prog) {
    printf("Usage: %s [options]\n", prog);
    printf("  -exponent <P>    Mersenne exponent to test (default: 4112322971)\n");
    printf("  -bitlo <bits>    Starting bit level (default: 0 -> k=1)\n");
    printf("  -bithi <bits>    Ending bit level (default: 68)\n");
    printf("  -k1 <k>          Explicit starting K value (if -bitlo is 0)\n");
    printf("  -devn <id>       Metal GPU device index (default: 0)\n");
    printf("  -username <str>  Username for JSON output\n");
    printf("  -host <str>      Hostname for JSON output\n");
}

// ============================================================================
// Main Driver
// ============================================================================

int main(int argc, char **argv) {
    @autoreleasepool {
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

        if (P <= 23 || !is_probable_prime_u128((u128)P)) {
            fprintf(stderr, "Error: Exponent %" PRIu64 " must be a prime > 23!\n", P);
            return EXIT_FAILURE;
        }
        if (bithi >= 127) {
            fprintf(stderr, "Error: bithi (%u) must be < 127 for 128-bit Montgomery arithmetic.\n", bithi);
            return EXIT_FAILURE;
        }

        u128 K1 = (bitlo == 0) ? str_to_u128(k1_str) : k_from_bit(P, bitlo);
        if (K1 == 0) K1 = 1;
        u128 K2 = k_from_bit(P, bithi);

        // Align starting K down to M boundary (matching gvtf.go & cutf.cu)
        u128 K = (K1 / (u128)M) * (u128)M;

        // Guard against explicit huge -k1 exceeding 127-bit Q
        u128 max_test_K = ((K > K2) ? K : K2) + (u128)(2 * M);
        u128 max_safe_K = ((((u128)1) << 127) - 2) / ((u128)P * 2);
        if (max_test_K > max_safe_K) {
            fprintf(stderr, "Error: K range exceeds 127-bit factor limit for 128-bit Montgomery math.\n");
            return EXIT_FAILURE;
        }

        // --------------------------------------------------------------------
        // Initialize Metal Device, Shader Library & Compute Pipelines
        // --------------------------------------------------------------------
        NSArray<id<MTLDevice>> *devices = MTLCopyAllDevices();
        id<MTLDevice> device = nil;
        if (devices && [devices count] > 0) {
            if (devn < 0 || (NSUInteger)devn >= [devices count]) {
                fprintf(stderr, "Error: Metal device index %d out of range (found %lu)\n",
                        devn, (unsigned long)[devices count]);
                return EXIT_FAILURE;
            }
            device = devices[devn];
        } else {
            device = MTLCreateSystemDefaultDevice();
        }
        if (!device) {
            fprintf(stderr, "Error: Failed to initialize Metal GPU device.\n");
            return EXIT_FAILURE;
        }

        char s_k1[64], s_k2[64];
        u128_to_str(K1, s_k1);
        u128_to_str(K2, s_k2);

        printf("# Using GPU [%d]: %s (Unified Memory: %s)\n",
               devn, [[device name] UTF8String], [device hasUnifiedMemory] ? "Yes" : "No");
        printf("# Testing M%" PRIu64 " from bit %.2f to %u (K: %s .. %s)\n",
               P, k_to_bit(P, K1), bithi, s_k1, s_k2);
        fflush(stdout);

        // Compute packed Xx word offsets and generate compile-time constants header for MSL
        uint32_t h_XxOffset[MnLen];
        size_t total_xx_words = 0;
        NSMutableString *mslSource = [NSMutableString stringWithCapacity:32768];
        [mslSource appendFormat:@"#define M_VAL %uu\n", M];
        [mslSource appendFormat:@"#define MAX_MN_VAL %uu\n", MAX_MN];
        [mslSource appendFormat:@"#define MAX_FOUND_PER_CHUNK %uu\n", MAX_FOUND_PER_CHUNK];
        [mslSource appendFormat:@"#define TG_SIZE_VAL %uu\n", TG_SIZE];

        for (int j = 0; j < MnLen; j++) {
            h_XxOffset[j] = (uint32_t)total_xx_words;
            total_xx_words += 1 + (size_t)(h_Mn[j] / 32U);
            [mslSource appendFormat:@"#define MN_VAL_%d %uu\n", j, h_Mn[j]];
            [mslSource appendFormat:@"#define XX_OFF_%d %uu\n", j, h_XxOffset[j]];
        }
	[mslSource appendString:@(kMetalShaderBody)];

        NSError *err = nil;
        MTLCompileOptions *compileOpts = [[MTLCompileOptions alloc] init];
        id<MTLLibrary> library = [device newLibraryWithSource:mslSource options:compileOpts error:&err];
        if (!library) {
            fprintf(stderr, "Metal shader compilation failed:\n%s\n",
                    [[err localizedDescription] UTF8String]);
            return EXIT_FAILURE;
        }

        auto makePSO = [&](NSString *fnName) -> id<MTLComputePipelineState> {
            id<MTLFunction> fn = [library newFunctionWithName:fnName];
            if (!fn) {
                fprintf(stderr, "Error: Missing Metal kernel '%s'\n", [fnName UTF8String]);
                exit(EXIT_FAILURE);
            }
            NSError *psoErr = nil;
            id<MTLComputePipelineState> pso = [device newComputePipelineStateWithFunction:fn error:&psoErr];
            if (!pso) {
                fprintf(stderr, "Error creating pipeline '%s': %s\n",
                        [fnName UTF8String], [[psoErr localizedDescription] UTF8String]);
                exit(EXIT_FAILURE);
            }
            return pso;
        };

        id<MTLComputePipelineState> psoSieve1 = makePSO(@"kernel_sieve1");
        id<MTLComputePipelineState> psoSieve2 = makePSO(@"kernel_sieve2");
        id<MTLComputePipelineState> psoPrepTF = makePSO(@"kernel_prep_tf_indirect");
        id<MTLComputePipelineState> psoTF     = makePSO(@"kernel_tf");

        id<MTLCommandQueue> cmdQueue = [device newCommandQueue];

        // --------------------------------------------------------------------
        // Allocate Unified Memory Buffers (MTLResourceStorageModeShared)
        // --------------------------------------------------------------------
        size_t list_bytes = (size_t)ListN * sizeof(uint32_t);
        size_t xx_bytes   = total_xx_words * sizeof(uint32_t); // ~130 MiB packed

        MTLResourceOptions sharedOpt = MTLResourceStorageModeShared;
        id<MTLBuffer> bufList = [device newBufferWithLength:list_bytes options:sharedOpt];
        id<MTLBuffer> bufXx   = [device newBufferWithLength:xx_bytes   options:sharedOpt];
        id<MTLBuffer> bufXLl  = [device newBufferWithLength:sizeof(uint32_t) options:sharedOpt];

        // Double-buffered slots for zero-stall CPU/GPU pipelining
        id<MTLBuffer> bufList2[2];
        id<MTLBuffer> bufUniforms[2];
        id<MTLBuffer> bufState[2];
        for (int s = 0; s < 2; s++) {
            bufList2[s]    = [device newBufferWithLength:list_bytes options:sharedOpt];
            bufUniforms[s] = [device newBufferWithLength:sizeof(ChunkUniforms) options:sharedOpt];
            bufState[s]    = [device newBufferWithLength:sizeof(ChunkState) options:sharedOpt];
        }

        if (!bufList || !bufXx || !bufXLl || !bufList2[0] || !bufList2[1]) {
            fprintf(stderr, "Error: Failed to allocate Metal buffers.\n");
            return EXIT_FAILURE;
        }

        // --------------------------------------------------------------------
        // Setup & Phase 1 Sieve
        // --------------------------------------------------------------------
        double t0 = monotonic_sec();
        memset([bufXx contents], 0, xx_bytes);
        *(uint32_t *)[bufXLl contents] = 0;

        Sieve1Params s1Params;
        memset(&s1Params, 0xFF, sizeof(s1Params));
        s1Params.p_mod4 = (uint32_t)(P & 3ULL);
        for (uint32_t q = 3; q <= 487; q += 2) {
            if (is_probable_prime_u128((u128)q)) {
                s1Params.kill_rem[q] = kill_rem_for_prime(P, q);
            }
        }

        {
            id<MTLCommandBuffer> cmd = [cmdQueue commandBuffer];
            id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
            [enc setComputePipelineState:psoSieve1];
            [enc setBytes:&s1Params length:sizeof(s1Params) atIndex:0];
            [enc setBuffer:bufList offset:0 atIndex:1];
            [enc setBuffer:bufXLl  offset:0 atIndex:2];
            [enc setBuffer:bufXx   offset:0 atIndex:3];

            NSUInteger tgs = (M + TG_SIZE - 1) / TG_SIZE;
            [enc dispatchThreadgroups:MTLSizeMake(tgs, 1, 1)
                threadsPerThreadgroup:MTLSizeMake(TG_SIZE, 1, 1)];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];

            if ([cmd status] == MTLCommandBufferStatusError) {
                fprintf(stderr, "Error in Sieve 1 GPU execution: %s\n",
                        [[[cmd error] localizedDescription] UTF8String]);
                return EXIT_FAILURE;
            }
        }

        uint32_t h_xLl = *(uint32_t *)[bufXLl contents];
        printf("# Setup & Sieve 1 for M%" PRIu64 " took %.2f ms (survivors: %u, Xx table: %.1f MiB)\n",
               P, (monotonic_sec() - t0) * 1000.0, h_xLl, (double)xx_bytes / (1024.0 * 1024.0));
        fflush(stdout);

        if (h_xLl != ListN) {
            fprintf(stderr, "Error: Sieve 1 count %u != expected %u\n", h_xLl, ListN);
            return EXIT_FAILURE;
        }

        // --------------------------------------------------------------------
        // Main Double-Buffered Sieve 2 + Trial Factoring Loop
        // --------------------------------------------------------------------
        int top_bit = 63 - __builtin_clzll(P);
        NSUInteger s2_tgs = (h_xLl + TG_SIZE - 1) / TG_SIZE;

        u128 found_k[1024];
        int total_found_k = 0;

        u128 last_K = K;
        u128 last_tested_K = K; // last chunk K actually submitted (K <= K2)
        int64_t chunk_count = 0;
        double report_start = monotonic_sec();
        double run_start = report_start;
        bool first_chunk_logged = false;

        id<MTLCommandBuffer> inFlightCmd[2] = {nil, nil};
        u128 slot_K[2] = {0, 0};
        uint64_t step = 0;

        auto completeSlot = [&](int s) {
            if (!inFlightCmd[s]) return;
            [inFlightCmd[s] waitUntilCompleted];
            if ([inFlightCmd[s] status] == MTLCommandBufferStatusError) {
                fprintf(stderr, "CUDA/Metal GPU Error on chunk: %s\n",
                        [[[inFlightCmd[s] error] localizedDescription] UTF8String]);
                exit(EXIT_FAILURE);
            }
            inFlightCmd[s] = nil;

            ChunkState *st = (ChunkState *)[bufState[s] contents];
            if (st->nFound > 0) {
                uint32_t nf = (st->nFound < MAX_FOUND_PER_CHUNK) ? st->nFound : MAX_FOUND_PER_CHUNK;
                for (uint32_t i = 0; i < nf; i++) {
                    u128 fk = from_u128_pod(st->found[i]);
                    u128 fq = fk * (u128)P * 2 + 1;

                    char s_fk[64], s_fq[64];
                    u128_to_str(fk, s_fk);
                    u128_to_str(fq, s_fq);

                    bool ok = verify_mersenne_factor_host(P, fq);
                    if (!ok) {
                        printf("# %" PRIu64 " kfactor %s -> factor %s (%.2f bits) [CPU verify: FAIL!]\n",
                               P, s_fk, s_fq, k_to_bit(P, fk));
                        fflush(stdout);
                        continue;
                    }
                    if (!is_probable_prime_u128(fq)) {
                        printf("# %" PRIu64 " kfactor %s -> factor %s (%.2f bits) [composite, skipping]\n",
                               P, s_fk, s_fq, k_to_bit(P, fk));
                        fflush(stdout);
                        continue;
                    }
                    printf("# %" PRIu64 " kfactor %s -> factor %s (%.2f bits) [CPU verify: OK]\n",
                           P, s_fk, s_fq, k_to_bit(P, fk));
                    fflush(stdout);

                    if (total_found_k < 1024) {
                        found_k[total_found_k++] = fk;
                    }
                }
            }

            u128 done_K = slot_K[s];
            chunk_count++;
            double now = monotonic_sec();
            double elapsed = now - report_start;

            if (elapsed >= 10.0) {
                u128 tested_K = (done_K + (u128)M) - last_K;
                u128 rem_K = (K2 > done_K) ? (K2 - done_K) : 0;

                double rate_k_per_sec = (double)tested_K / elapsed;
                double rem_sec = (rate_k_per_sec > 0.0) ? ((double)rem_K / rate_k_per_sec) : 0.0;
                double ms_per_call = (elapsed * 1000.0) / (double)chunk_count;
                double ghzd_per_day = 86400.0 * est_ghz_days(tested_K) / elapsed;
                double rem_ghzd = est_ghz_days(rem_K);

                char s_curk[64];
                u128_to_str(done_K, s_curk);
                printf("# K: %s/%s (%.2f bits), ms/call: %.2f, %.1f GHz-d/d, ETA: %.0fs (%.2f GHz-days)\n",
                       s_curk, s_k2, k_to_bit(P, done_K), ms_per_call, ghzd_per_day, rem_sec, rem_ghzd);
                fflush(stdout);

                report_start = now;
                chunk_count = 0;
                last_K = done_K + (u128)M;
            }
        };

        while (K <= K2) {
            @autoreleasepool {
                int slot = (int)(step & 1ULL);
                completeSlot(slot);

                // Populate Unified Memory uniforms & reset counters directly from CPU
                ChunkUniforms *u = (ChunkUniforms *)[bufUniforms[slot] contents];
                u->p_lo     = (uint32_t)P;
                u->p_hi     = (uint32_t)(P >> 32);
                u->top_bit  = top_bit;
                u->s2_limit = h_xLl;
                u->base_K   = to_u128_pod(K);
                for (int j = 0; j < MnLen; j++) {
                    u->kmod[j] = (uint32_t)(K % (u128)h_Mn[j]);
                }

                ChunkState *st = (ChunkState *)[bufState[slot] contents];
                st->xL2    = 0;
                st->nFound = 0;
                slot_K[slot] = K;

                if (!first_chunk_logged) {
                    // Time Sieve 2 standalone on the very first chunk (matching cutf.cu log)
                    double c0 = monotonic_sec();
                    id<MTLCommandBuffer> cmdS2 = [cmdQueue commandBuffer];
                    id<MTLComputeCommandEncoder> enc1 = [cmdS2 computeCommandEncoder];

                    [enc1 setComputePipelineState:psoSieve2];
                    [enc1 setBuffer:bufUniforms[slot] offset:0 atIndex:0];
                    [enc1 setBuffer:bufList           offset:0 atIndex:1];
                    [enc1 setBuffer:bufXx             offset:0 atIndex:2];
                    [enc1 setBuffer:bufList2[slot]    offset:0 atIndex:3];
                    [enc1 setBuffer:bufState[slot]    offset:0 atIndex:4];
                    [enc1 dispatchThreadgroups:MTLSizeMake(s2_tgs, 1, 1)
                         threadsPerThreadgroup:MTLSizeMake(TG_SIZE, 1, 1)];

                    [enc1 memoryBarrierWithScope:MTLBarrierScopeBuffers];

                    [enc1 setComputePipelineState:psoPrepTF];
                    [enc1 setBuffer:bufState[slot] offset:0 atIndex:0];
                    [enc1 dispatchThreadgroups:MTLSizeMake(1, 1, 1)
                         threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                    [enc1 endEncoding];

                    [cmdS2 commit];
                    [cmdS2 waitUntilCompleted];

                    uint32_t h_xL2 = st->xL2;
                    printf("# Block: %u, first sieve: %u, second sieve: %u (%.2f%%) (%.2f ms)\n",
                           M, h_xLl, h_xL2, 100.0 * (double)h_xL2 / (double)M,
                           (monotonic_sec() - c0) * 1000.0);
                    fflush(stdout);
                    first_chunk_logged = true;

                    // Submit TF asynchronously so chunk 1 overlaps immediately
                    id<MTLCommandBuffer> cmdTF = [cmdQueue commandBuffer];
                    id<MTLComputeCommandEncoder> enc2 = [cmdTF computeCommandEncoder];
                    [enc2 setComputePipelineState:psoTF];
                    [enc2 setBuffer:bufUniforms[slot] offset:0 atIndex:0];
                    [enc2 setBuffer:bufList2[slot]    offset:0 atIndex:1];
                    [enc2 setBuffer:bufState[slot]    offset:0 atIndex:2];
                    [enc2 dispatchThreadgroupsWithIndirectBuffer:bufState[slot]
                                            indirectBufferOffset:0
                                           threadsPerThreadgroup:MTLSizeMake(TG_SIZE, 1, 1)];
                    [enc2 endEncoding];
                    [cmdTF commit];
                    inFlightCmd[slot] = cmdTF;
                } else {
                    // Full async pipeline: Encoder 1 (Sieve2 + IndirectPrep) -> Encoder 2 (TF)
                    id<MTLCommandBuffer> cmd = [cmdQueue commandBuffer];

                    id<MTLComputeCommandEncoder> enc1 = [cmd computeCommandEncoder];
                    [enc1 setComputePipelineState:psoSieve2];
                    [enc1 setBuffer:bufUniforms[slot] offset:0 atIndex:0];
                    [enc1 setBuffer:bufList           offset:0 atIndex:1];
                    [enc1 setBuffer:bufXx             offset:0 atIndex:2];
                    [enc1 setBuffer:bufList2[slot]    offset:0 atIndex:3];
                    [enc1 setBuffer:bufState[slot]    offset:0 atIndex:4];
                    [enc1 dispatchThreadgroups:MTLSizeMake(s2_tgs, 1, 1)
                         threadsPerThreadgroup:MTLSizeMake(TG_SIZE, 1, 1)];

                    [enc1 memoryBarrierWithScope:MTLBarrierScopeBuffers];

                    [enc1 setComputePipelineState:psoPrepTF];
                    [enc1 setBuffer:bufState[slot] offset:0 atIndex:0];
                    [enc1 dispatchThreadgroups:MTLSizeMake(1, 1, 1)
                         threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                    [enc1 endEncoding];

                    // Separate encoder ensures indirect buffer writes drain before front-end fetch
                    id<MTLComputeCommandEncoder> enc2 = [cmd computeCommandEncoder];
                    [enc2 setComputePipelineState:psoTF];
                    [enc2 setBuffer:bufUniforms[slot] offset:0 atIndex:0];
                    [enc2 setBuffer:bufList2[slot]    offset:0 atIndex:1];
                    [enc2 setBuffer:bufState[slot]    offset:0 atIndex:2];
                    [enc2 dispatchThreadgroupsWithIndirectBuffer:bufState[slot]
                                            indirectBufferOffset:0
                                           threadsPerThreadgroup:MTLSizeMake(TG_SIZE, 1, 1)];
                    [enc2 endEncoding];

                    [cmd commit];
                    inFlightCmd[slot] = cmd;
                }

                last_tested_K = K;
                step++;
                K += (u128)M;
            }
        }

        // Drain both pipeline slots in submission order
        completeSlot((int)(step & 1ULL));
        completeSlot((int)((step + 1ULL) & 1ULL));

        double total_sec = monotonic_sec() - run_start;
        printf("# Completed range in %.2f seconds.\n", total_sec);

        // --------------------------------------------------------------------
        // Format & Write Mersenne.ca JSON Result (matching gvtf.go & cutf.cu)
        // --------------------------------------------------------------------
        double final_bitlo = k_to_bit(P, K1);
        if (final_bitlo <= 1.0) {
            K1 = 1;
            final_bitlo = 1.0;
        }
        double final_bithi = k_to_bit(P, last_tested_K);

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
                continue;
            }
            bool comp_mult = false;
            for (int j = 0; j < i; j++) {
                if (raw_factors[j] != 0 && (f % raw_factors[j]) == 0) {
                    comp_mult = true;
                    break;
                }
            }
            if (!comp_mult) {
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
        u128_to_str(last_tested_K, s_endk);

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
            "\"program\":{\"name\":\"mtltf\",\"version\":\"0.1\"},\"user\":\"%s\",\"computer\":\"%s\"}",
            username, hostname);

        printf("%s\n", json_line);

        FILE *fp = fopen("results.txt", "a");
        if (fp) {
            fprintf(fp, "%s\n", json_line);
            fclose(fp);
        }
    }
    return 0;
}
