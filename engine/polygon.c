// Candidate edges are indexed by height. The actual test uses the original
// doubles, including horizontal edges, shared vertices and self intersections.
#include <math.h>
#include <stddef.h>
#include <stdlib.h>

enum { BANDS = 128 };

static size_t band(double y, double bottom, double span) {
    return (size_t)(((y - bottom) / span) * (BANDS - 1));
}

int polygon_contains(const double *x, const double *y, size_t n,
                     const double *vertices, size_t m, unsigned char *out) {
    // Bound the index and leave extreme inputs to NumPy's overflow checks.
    if (m < 3 || m > 8192) return 0;
    double bottom = vertices[1], top = bottom;
    for (size_t j = 0; j < m; ++j) {
        double a = vertices[2*j], b = vertices[2*j+1];
        if (!(fabs(a) <= 1e150 && fabs(b) <= 1e150)) return 0;
        if (b < bottom) bottom = b;
        if (b > top) top = b;
    }
    double span = top - bottom;
    if (!(span > 0)) return 0;
    size_t counts[BANDS] = {0};
    unsigned short *edges = malloc(BANDS * m * sizeof(*edges));
    if (!edges) return 0;
    for (size_t j = 0; j < m; ++j) {
        double a = vertices[2*j+1], b = vertices[2*((j+1)%m)+1];
        size_t lo = band(fmin(a,b), bottom, span);
        size_t hi = band(fmax(a,b), bottom, span);
        for (size_t k = lo; k <= hi; ++k) edges[k*m + counts[k]++] = j;
    }
    for (size_t i = 0; i < n; ++i) {
        double px = x[i], py = y[i];
        if (!(fabs(px) <= 1e150 && fabs(py) <= 1e150)) {
            free(edges);
            return 0;
        }
        out[i] = 0;
        if (py < bottom || py > top) continue;
        size_t k = band(py, bottom, span);
        for (size_t t = 0; t < counts[k]; ++t) {
            size_t j = edges[k*m + t];
            const double *a = vertices + 2*j, *b = j+1 == m ? vertices : a+2;
            // Keep the same operation order as _polygon. Compile without FMA.
            double cross = (px-a[0])*(b[1]-a[1]) - (py-a[1])*(b[0]-a[0]);
            if (cross == 0 && px >= fmin(a[0],b[0]) && px <= fmax(a[0],b[0])
                           && py >= fmin(a[1],b[1]) && py <= fmax(a[1],b[1])) {
                out[i] = 1;
                break;
            }
            if ((a[1] > py) != (b[1] > py))
                out[i] ^= b[1] > a[1] ? cross < 0 : cross > 0;
        }
    }
    free(edges);
    return 1;
}
