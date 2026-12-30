// Strict double-precision online SOM. Sampling and the order of updates are
// owned by NumPy. Use explicit fused operations only on the R-compatible path.
#include <stddef.h>
#include <stdint.h>
#include <float.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

int som_steps_v2(const float *values, size_t n, size_t d, double *codes,
              size_t side, const int64_t *rows, size_t count,
              size_t first, size_t steps, size_t start_radius, double *schedule) {
    if (side < 2 || side > 20 || !d || d > 1024 || start_radius > side ||
        !steps || first > steps ||
        (count > steps-first && !(schedule && first == steps && count == 1)) ||
        (schedule && !(schedule[0] >= 0 && schedule[0] <= side))) return 0;
    size_t nodes = side * side;
    // SIMD lanes span independent nodes, keeping each distance's original
    // channel order. Transpose once per batch, and publish only on success.
    // Standard training carries the radius and epoch change across batches.
    // Commit state together with the codebook, never on a fallback.
    double threshold = schedule ? schedule[0] : 0;
    double change = schedule ? schedule[2] : 0;
    double distances[400];
    double *columns = malloc(nodes*d*sizeof(double));
    if (!columns) return 0;
    for (size_t a = 0; a < nodes; ++a)
        for (size_t k = 0; k < d; ++k)
            columns[k*nodes+a] = codes[a*d+k];
    for (size_t j = 0; j < count; ++j) {
        if ((uint64_t)rows[j] >= n) goto fallback;
        const float *v = values + rows[j]*d;
        double t = (double)(first+j) / (double)(steps > 1 ? steps-1 : 1);
        size_t radius = (size_t)(start_radius * (1.0 - t));
        double rate = 0.05 - 0.04*t;
        if (schedule) {
            radius = (size_t)threshold;
            threshold = fmax(0, threshold - schedule[1]);
            rate = 0.05 - 0.04*(double)(first+j)/(double)steps;
        }
        size_t winner = 0;
        double best = INFINITY, second = INFINITY;
        memset(distances, 0, nodes*sizeof(double));
        for (size_t k = 0; k < d; ++k) {
            const double *c = columns + k*nodes;
            for (size_t a = 0; a < nodes; ++a) {
                double diff = (double)v[k] - c[a];
                distances[a] = schedule ? fma(diff,diff,distances[a]) : distances[a]+diff*diff;
            }
        }
        for (size_t a = 0; a < nodes; ++a) {
            double dist = schedule ? sqrt(distances[a]) : distances[a];
            if (dist < best) {
                second = best;
                best = dist;
                winner = a;
            } else if (dist < second) second = dist;
        }
        // The standard path compares rounded distances in prototype order.
        if (!isfinite(best) || (!schedule && second-best <= 16.0*d*DBL_EPSILON*best)) goto fallback;
        size_t x = winner / side, y = winner % side;
        size_t left = y > radius ? y-radius : 0;
        size_t right = y+radius < side ? y+radius+1 : side;
        // Only the comparison with 1 at the epoch boundary matters.
        if (schedule && change < 1) {
            for (size_t a = x > radius ? x-radius : 0; a <= x+radius && a < side; ++a)
                for (size_t b = a*side+left; b < a*side+right; ++b)
                    for (size_t k = 0; k < d; ++k)
                        change += fabs((double)v[k] - columns[k*nodes+b]);
        }
        for (size_t k = 0; k < d; ++k) {
            double *c = columns+k*nodes;
            for (size_t a = x > radius ? x-radius : 0; a <= x+radius && a < side; ++a)
                for (size_t b = a*side+left; b < a*side+right; ++b)
                    c[b] = schedule ? fma(rate, (double)v[k] - c[b], c[b]) : c[b] + rate*((double)v[k] - c[b]);
        }
    }
    for (size_t a = 0; a < nodes; ++a)
        for (size_t k = 0; k < d; ++k)
            codes[a*d+k] = columns[k*nodes+a];
    if (schedule) {
        schedule[0] = threshold;
        schedule[2] = change;
    }
    free(columns);
    return 1;
fallback:
    free(columns);
    return 0;
}

// Visit each event once. Vectorize across channels, never across events:
// every group/channel receives the same ordered double additions as bincount.
int cluster_sums(const float *values, size_t n, size_t d,
                 const uint8_t *labels, size_t groups, double *restrict sums) {
    for (size_t i = 0; i < n; ++i)
        if (labels[i] >= groups) return 0;
    for (size_t i = 0; i < n; ++i) {
        double *dest = sums + labels[i]*d;
        const float *row = values + i*d;
        for (size_t k = 0; k < d; ++k) dest[k] += (double)row[k];
    }
    return 1;
}

// Exact radix selection for validated, row-major FCS snapshots. The matching
// uint32 order reverses negative floats and flips the sign bit of positives.
// Use memcpy because DATA can start at an unaligned byte offset.
static inline uint32_t ordered_float(const unsigned char *p) {
    uint32_t bits;
    memcpy(&bits, p, sizeof(bits));
    return bits ^ ((bits >> 31) ? UINT32_MAX : 0x80000000u);
}

// Each target has two adjacent ranks. When they still have the same prefix
// count their common histogram just once. The last two targets, if present,
// are the whole-population 1st and 99th percentiles.
static inline void count_prefix(uint32_t key, unsigned shift, size_t index,
                                const uint32_t *prefix, uint32_t *hist) {
    uint32_t high = key >> (shift + 11);
    size_t bin = (key >> shift) & 2047u;
    if (high == prefix[2*index])
        ++hist[4096*index + bin];
    else if (high == prefix[2*index+1])
        ++hist[4096*index + 2048 + bin];
}

int marker_bins(const unsigned char *data, size_t rows, size_t width,
                const uint32_t *indices, const uint8_t *labels, size_t n,
                const uint32_t *cols, size_t d, size_t groups, int heat,
                unsigned shift, const uint32_t *prefix, uint32_t *hist) {
    if ((!indices && n > rows) || (shift != 22 && shift != 11 && shift != 0)) return 0;
    for (size_t j = 0; j < d; ++j)
        if (cols[j] >= width) return 0;
    for (size_t i = 0; i < n; ++i) {
        size_t row = indices ? indices[i] : i;
        if (row >= rows || labels[i] >= groups) return 0;
        const unsigned char *p = data + 4*(row*width);
        size_t base = labels[i]*d;
        if (shift == 22) {
            for (size_t j = 0; j < d; ++j) {
                uint32_t key = ordered_float(p + 4*cols[j]);
                ++hist[(base+j)*4096 + (key >> 22)];
            }
        } else {
            for (size_t j = 0; j < d; ++j) {
                uint32_t key = ordered_float(p + 4*cols[j]);
                count_prefix(key, shift, base+j, prefix, hist);
                if (heat) {
                    count_prefix(key, shift, groups*d+j, prefix, hist);
                    count_prefix(key, shift, (groups+1)*d+j, prefix, hist);
                }
            }
        }
    }
    return 1;
}

// Match NumPy's uniform-bin index estimate and both edge corrections. The
// caller supplies linspace edges, including the closed upper end of the range.
int uniform_counts(const double *values, size_t n, const double *edges,
                   size_t bins, intptr_t *counts) {
    double left = edges[0], right = edges[bins], span = right - left;
    if (!bins || !(span > 0) || !isfinite(span)) return 0;
    for (size_t i = 0; i < n; ++i) {
        double x = values[i];
        if (!(x >= left && x <= right)) continue;
        size_t j = (size_t)(((x - left) / span) * bins);
        if (j == bins) --j;
        if (x < edges[j]) --j;
        if (j < bins - 1 && x >= edges[j+1]) ++j;
        ++counts[j];
    }
    return 1;
}

// Match the arm64 R FlowSOM reduction order. Revisit every prototype only
// for ambiguous rows (-1). Equal rounded distances keep the first winner.
static double som_distance(const float *row, const double *code, size_t d) {
    double sum = 0;
    for (size_t j = 0; j < d; ++j) {
        double diff = (double)row[j] - code[j];
        sum = fma(diff, diff, sum);
    }
    return sqrt(sum);
}

int som_resolve(const float *x, size_t n, size_t d, const double *codes,
                size_t k, int32_t *ids, double *out) {
    if (!d || !k || k > INT32_MAX || n > SIZE_MAX/d || k > SIZE_MAX/d) return 0;
    for (size_t i = 0; i < n; ++i) {
        const float *row = x + i*d;
        int32_t node = ids[i];
        if (node == -1) {
            double best = INFINITY;
            for (size_t a = 0; a < k; ++a) {
                double dist = som_distance(row, codes + a*d, d);
                if (dist < best) {
                    best = dist;
                    node = (int32_t)a;
                }
            }
            if (node < 0) return 0;
            ids[i] = node;
            if (out) out[i] = best;
        } else if (node < 0 || (size_t)node >= k) {
            return 0;
        } else if (out) {
            out[i] = som_distance(row, codes + (size_t)node*d, d);
        }
    }
    return 1;
}
