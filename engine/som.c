// Strict double-precision online SOM. Sampling and the order of updates are
// owned by NumPy. Never change the winner on a tie or fuse operations.
#include <stddef.h>
#include <stdint.h>
#include <float.h>
#include <math.h>

int som_steps(const float *values, size_t n, size_t d, double *codes,
              size_t side, const int64_t *rows, size_t count,
              size_t first, size_t steps, size_t start_radius) {
    size_t nodes = side * side;
    for (size_t j = 0; j < count; ++j) {
        if ((uint64_t)rows[j] >= n) return 0;
        const float *v = values + rows[j]*d;
        double t = (double)(first+j) / (double)(steps > 1 ? steps-1 : 1);
        size_t radius = (size_t)(start_radius * (1.0 - t));
        size_t winner = 0;
        double best = INFINITY, second = INFINITY;
        for (size_t a = 0; a < nodes; ++a) {
            double dist = 0;
            const double *c = codes + a*d;
            for (size_t k = 0; k < d; ++k) {
                double diff = (double)v[k] - c[k];
                dist += diff * diff;
            }
            if (dist < best) {
                second = best;
                best = dist;
                winner = a;
            } else if (dist < second) second = dist;
        }
        // Let SciPy decide numerically ambiguous comparisons, including ties.
        if (!isfinite(best) || second-best <= 16.0*d*DBL_EPSILON*best) return 0;
        size_t x = winner / side, y = winner % side;
        double rate = 0.05 - 0.04*t;
        for (size_t a = x > radius ? x-radius : 0; a <= x+radius && a < side; ++a)
            for (size_t b = y > radius ? y-radius : 0; b <= y+radius && b < side; ++b) {
                double *c = codes + (a*side+b)*d;
                for (size_t k = 0; k < d; ++k)
                    c[k] += rate * ((double)v[k] - c[k]);
            }
    }
    return 1;
}
