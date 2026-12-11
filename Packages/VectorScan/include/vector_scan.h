// The inner loops of the search over stored vectors: comparisons of one query with many
// rows, written with the processor's vector instructions.
//
// A row of signed bytes is a unit vector with each component times 127. A row of bits has
// one bit for each component, set where the component is above zero, in 64-bit words. A row
// of ranged bytes has each component as its place in its dimension's range, from 0 to 255.

#ifndef VECTOR_SCAN_H
#define VECTOR_SCAN_H

#include <stddef.h>
#include <stdint.h>

// `allowed`, when not NULL, has one byte for each row of the whole store, by index: a row
// whose byte is zero is passed over. NULL allows every row.

// Finds the rows with the highest integer dot product with `query` among the `count` rows
// of `dimension` signed bytes at `rows`. Writes at most `limit` of them to `indices`, each
// as `first` plus its place among the rows, and their dot products to `scores`, in no
// order. Returns how many were written.
size_t vector_scan_nearest_by_dot(const int8_t *rows, size_t first, size_t count, size_t dimension, const int8_t *query,
                                  const uint8_t *allowed, size_t limit, uint32_t *indices, int32_t *scores);

// Finds the rows of `dimension` unsigned bytes at `rows`, among `count`, whose vectors as read back have the highest
// dot product with a query: the bytes times `weights`, `dimension` 32-bit floats, plus `offset`. Writes at most `limit`
// of them to `indices`, each as `first` plus its place among the rows, and their dot products to `scores`, in no
// order. Returns how many were written.
size_t vector_scan_nearest_by_ranged_dot(const uint8_t *rows, size_t first, size_t count, size_t dimension, const float *weights,
                                         float offset, const uint8_t *allowed, size_t limit, uint32_t *indices, float *scores);

// Writes to `distances` the number of bits in which each of the `count` rows of `words`
// 64-bit words at `bits` differs from `query`; a row that is not allowed gets the largest
// distance. The rows are those at `first` and after.
void vector_scan_distances(const uint64_t *bits, size_t first, size_t count, size_t words, const uint64_t *query,
                           const uint8_t *allowed, uint16_t *distances);

// Writes to `indices` the places of the `limit` smallest of `count` distances, in no order.
// Among equal distances at the edge the earlier places are taken. Returns how many were written.
size_t vector_scan_nearest_by_distance(const uint16_t *distances, size_t count, size_t limit, uint32_t *indices);

// Writes the rows of bits for `count` rows of `dimension` signed bytes. A row of bits has
// `(dimension + 63) / 64` words; the bits beyond `dimension` are zero.
void vector_scan_bits(const int8_t *rows, size_t count, size_t dimension, uint64_t *bits);

#endif
