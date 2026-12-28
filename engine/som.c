// Strict double-precision online SOM. Sampling and the order of updates are
// owned by NumPy. Never change the winner on a tie or fuse operations.
#include <stddef.h>
#include <stdint.h>
#include <float.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

int som_steps(const float *values, size_t n, size_t d, double *codes,
              size_t side, const int64_t *rows, size_t count,
              size_t first, size_t steps, size_t start_radius) {
    if (side < 2 || side > 20 || !d || d > 1024 || start_radius > side ||
        first > steps || count > steps-first) return 0;
    size_t nodes = side * side;
    // SIMD lanes span independent nodes, keeping each distance's original
    // channel order. Transpose once per batch, and publish only on success.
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
        size_t winner = 0;
        double best = INFINITY, second = INFINITY;
        memset(distances, 0, nodes*sizeof(double));
        for (size_t k = 0; k < d; ++k) {
            const double *c = columns + k*nodes;
            for (size_t a = 0; a < nodes; ++a) {
                double diff = (double)v[k] - c[a];
                distances[a] += diff * diff;
            }
        }
        for (size_t a = 0; a < nodes; ++a) {
            double dist = distances[a];
            if (dist < best) {
                second = best;
                best = dist;
                winner = a;
            } else if (dist < second) second = dist;
        }
        // SciPy resolves ambiguous comparisons, including exact ties.
        if (!isfinite(best) || second-best <= 16.0*d*DBL_EPSILON*best) goto fallback;
        size_t x = winner / side, y = winner % side;
        double rate = 0.05 - 0.04*t;
        size_t left = y > radius ? y-radius : 0;
        size_t right = y+radius < side ? y+radius+1 : side;
        for (size_t k = 0; k < d; ++k) {
            double *c = columns+k*nodes;
            for (size_t a = x > radius ? x-radius : 0; a <= x+radius && a < side; ++a)
                for (size_t b = a*side+left; b < a*side+right; ++b)
                    c[b] += rate * ((double)v[k] - c[b]);
        }
    }
    for (size_t a = 0; a < nodes; ++a)
        for (size_t k = 0; k < d; ++k)
            codes[a*d+k] = columns[k*nodes+a];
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
