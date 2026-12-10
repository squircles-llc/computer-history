#include "vector_scan.h"

#include <arm_neon.h>
#include <stdlib.h>
#include <string.h>

// The scan is built on the 8-bit dot product instruction (SDOT), which every Apple
// silicon processor has. There is no second, slower loop for a processor without it.
#if !defined(__ARM_FEATURE_DOTPROD)
#error "The vector scan needs the Arm dot product instructions (FEAT_DotProd)."
#endif

static inline int32_t dot(const int8_t *a, const int8_t *b, size_t dimension) {
    int32x4_t first = vdupq_n_s32(0), second = vdupq_n_s32(0);
    size_t i = 0;
    for (; i + 32 <= dimension; i += 32) {
        first = vdotq_s32(first, vld1q_s8(a + i), vld1q_s8(b + i));
        second = vdotq_s32(second, vld1q_s8(a + i + 16), vld1q_s8(b + i + 16));
    }
    for (; i + 16 <= dimension; i += 16) first = vdotq_s32(first, vld1q_s8(a + i), vld1q_s8(b + i));
    int32_t sum = vaddvq_s32(vaddq_s32(first, second));
    for (; i < dimension; i++) sum += (int32_t)a[i] * (int32_t)b[i];
    return sum;
}

// Restores a heap whose smallest score is at the top, after the top was replaced.
static inline void sink(uint32_t *indices, int32_t *scores, size_t size, size_t place) {
    for (;;) {
        size_t left = 2 * place + 1, right = left + 1, least = place;
        if (left < size && scores[left] < scores[least]) least = left;
        if (right < size && scores[right] < scores[least]) least = right;
        if (least == place) return;
        int32_t score = scores[place]; scores[place] = scores[least]; scores[least] = score;
        uint32_t index = indices[place]; indices[place] = indices[least]; indices[least] = index;
        place = least;
    }
}

size_t vector_scan_nearest_by_dot(const int8_t *rows, size_t first, size_t count, size_t dimension, const int8_t *query,
                                  const uint8_t *allowed, size_t limit, uint32_t *indices, int32_t *scores) {
    if (limit == 0) return 0;
    size_t size = 0;
    for (size_t row = 0; row < count; row++) {
        if (allowed != NULL && !allowed[first + row]) continue;
        int32_t score = dot(rows + row * dimension, query, dimension);
        if (size < limit) {
            indices[size] = (uint32_t)(first + row);
            scores[size] = score;
            size++;
            // Once full, the kept rows are ordered as a heap with the smallest on top.
            if (size == limit) for (size_t place = size / 2; place-- > 0;) sink(indices, scores, size, place);
        } else if (score > scores[0]) {
            indices[0] = (uint32_t)(first + row);
            scores[0] = score;
            sink(indices, scores, size, 0);
        }
    }
    return size;
}

// The dot product of a row of halves with floats: each four halves are widened to floats
// and multiplied and added in one step.
static inline float half_dot(const uint16_t *a, const float *b, size_t dimension) {
    float32x4_t first = vdupq_n_f32(0), second = vdupq_n_f32(0);
    size_t i = 0;
    for (; i + 8 <= dimension; i += 8) {
        first = vfmaq_f32(first, vcvt_f32_f16(vreinterpret_f16_u16(vld1_u16(a + i))), vld1q_f32(b + i));
        second = vfmaq_f32(second, vcvt_f32_f16(vreinterpret_f16_u16(vld1_u16(a + i + 4))), vld1q_f32(b + i + 4));
    }
    float sum = vaddvq_f32(vaddq_f32(first, second));
    for (; i < dimension; i++) {
        uint16_t bits[4] = {a[i], 0, 0, 0};
        sum += vgetq_lane_f32(vcvt_f32_f16(vreinterpret_f16_u16(vld1_u16(bits))), 0) * b[i];
    }
    return sum;
}

// As `sink`, for scores that are floats.
static inline void sink_float(uint32_t *indices, float *scores, size_t size, size_t place) {
    for (;;) {
        size_t left = 2 * place + 1, right = left + 1, least = place;
        if (left < size && scores[left] < scores[least]) least = left;
        if (right < size && scores[right] < scores[least]) least = right;
        if (least == place) return;
        float score = scores[place]; scores[place] = scores[least]; scores[least] = score;
        uint32_t index = indices[place]; indices[place] = indices[least]; indices[least] = index;
        place = least;
    }
}

size_t vector_scan_nearest_by_half_dot(const uint16_t *rows, size_t first, size_t count, size_t dimension, const float *query,
                                       const uint8_t *allowed, size_t limit, uint32_t *indices, float *scores) {
    if (limit == 0) return 0;
    size_t size = 0;
    for (size_t row = 0; row < count; row++) {
        if (allowed != NULL && !allowed[first + row]) continue;
        float score = half_dot(rows + row * dimension, query, dimension);
        if (size < limit) {
            indices[size] = (uint32_t)(first + row);
            scores[size] = score;
            size++;
            if (size == limit) for (size_t place = size / 2; place-- > 0;) sink_float(indices, scores, size, place);
        } else if (score > scores[0]) {
            indices[0] = (uint32_t)(first + row);
            scores[0] = score;
            sink_float(indices, scores, size, 0);
        }
    }
    return size;
}

void vector_scan_distances(const uint64_t *bits, size_t first, size_t count, size_t words, const uint64_t *query,
                           const uint8_t *allowed, uint16_t *distances) {
    for (size_t row = 0; row < count; row++) {
        if (allowed != NULL && !allowed[first + row]) {
            distances[row] = UINT16_MAX;
            continue;
        }
        const uint64_t *candidate = bits + row * words;
        unsigned distance = 0;
        for (size_t word = 0; word < words; word++) distance += (unsigned)__builtin_popcountll(candidate[word] ^ query[word]);
        distances[row] = (uint16_t)distance;
    }
}

size_t vector_scan_nearest_by_distance(const uint16_t *distances, size_t count, size_t limit, uint32_t *indices) {
    if (limit >= count) {
        for (size_t row = 0; row < count; row++) indices[row] = (uint32_t)row;
        return count;
    }
    // How many rows stand at each distance tells the distance at which the limit is reached.
    size_t *histogram = calloc(65536, sizeof(size_t));
    if (histogram == NULL) return 0;
    for (size_t row = 0; row < count; row++) histogram[distances[row]]++;
    size_t below = 0;
    unsigned edge = 0;
    while (below + histogram[edge] < limit) below += histogram[edge++];
    free(histogram);
    size_t atEdge = limit - below, written = 0;
    for (size_t row = 0; row < count && written < limit; row++) {
        if (distances[row] < edge) {
            indices[written++] = (uint32_t)row;
        } else if (distances[row] == edge && atEdge > 0) {
            indices[written++] = (uint32_t)row;
            atEdge--;
        }
    }
    return written;
}

void vector_scan_bits(const int8_t *rows, size_t count, size_t dimension, uint64_t *bits) {
    size_t words = (dimension + 63) / 64;
    memset(bits, 0, count * words * sizeof(uint64_t));
    for (size_t row = 0; row < count; row++) {
        const int8_t *values = rows + row * dimension;
        uint64_t *out = bits + row * words;
        for (size_t i = 0; i < dimension; i++) out[i / 64] |= (uint64_t)(values[i] > 0) << (i % 64);
    }
}
