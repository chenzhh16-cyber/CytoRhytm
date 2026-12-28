"""Reproducible public-dataset UMAP benchmark comparing CytoRhytm (MLX GPU) vs CPU (umap-learn).

Designed for Apple silicon evaluations on public high-dimensional FCS 3.0/3.1 datasets
(e.g., FlowRepository OMIP-069 40-color PBMC or FlowKit 8-color ICS) and generates
paper-ready Markdown/CSV tables plus a matched FlowJo manual timing protocol.

Example usage:
  # Run on public FCS files (MLX GPU only, or add --cpu-python with umap-learn installed):
  .cytorhytm/bundle-env/bin/python -m examples.benchmark_public_dataset \
      --fcs /path/to/public_fcs_dir \
      --sizes 10000 50000 100000 \
      --repeats 3 \
      --out .cytorhytm/public-bench

  # Quick self-check on synthetic two-tube demo:
  .cytorhytm/bundle-env/bin/python -m examples.benchmark_public_dataset \
      --sizes 10000 --repeats 1 --out .cytorhytm/public-bench-smoke
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import os
import platform
import resource
import subprocess
import sys
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory
from time import perf_counter

import numpy as np
from flowutils import transforms as flow_transforms
from scipy.spatial import cKDTree


def _chip_name() -> str:
    try:
        out = subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip()
        if out:
            return out
    except Exception:
        pass
    return platform.machine()


def _memory_gb() -> float | None:
    try:
        raw = int(subprocess.check_output(["sysctl", "-n", "hw.memsize"], text=True).strip())
        return round(raw / (1024**3), 1)
    except Exception:
        return None


def _peak_rss_mb() -> float:
    # macOS ru_maxrss is in bytes; Linux is in kilobytes.
    rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    if sys.platform == "darwin":
        return rss / (1024 * 1024)
    return rss / 1024.0


def _neighbor_overlap(high_dim: np.ndarray, low_dim: np.ndarray, k: int = 15, n_queries: int = 1024, seed: int = 550) -> float:
    n = len(high_dim)
    q = min(n_queries, n)
    if n <= k + 1:
        return float("nan")
    rng = np.random.default_rng(seed)
    query_idx = rng.choice(n, size=q, replace=False)

    # Exact k-NN in high-dimensional space via chunked squared Euclidean distance
    # (faster and lower memory than cKDTree in 30-50D).
    x_norm = np.einsum("ij,ij->i", high_dim, high_dim)
    high_nn = np.empty((q, k), dtype=np.int32)
    batch = 128
    for start in range(0, q, batch):
        end = min(q, start + batch)
        q_rows = query_idx[start:end]
        q_mat = high_dim[q_rows]
        q_norm = x_norm[q_rows][:, None]
        dists = q_norm + x_norm[None, :] - 2.0 * (q_mat @ high_dim.T)
        for local_i, global_i in enumerate(q_rows):
            dists[local_i, global_i] = np.inf
        part = np.argpartition(dists, kth=k - 1, axis=1)[:, :k]
        high_nn[start:end] = part

    # Exact k-NN in 2D via cKDTree
    tree_2d = cKDTree(low_dim)
    _, low_idx = tree_2d.query(low_dim[query_idx], k=k + 1)
    overlaps = []
    for i, global_i in enumerate(query_idx):
        low_set = [int(idx) for idx in low_idx[i] if int(idx) != int(global_i)][:k]
        overlaps.append(len(set(map(int, high_nn[i])).intersection(low_set)) / float(k))
    return float(np.mean(overlaps))


def _run_worker(args: argparse.Namespace) -> None:
    """Isolated subprocess worker for a single backend fit + peak memory measurement."""
    matrix = np.load(args.matrix_path)
    out_json = Path(args.result_json)
    embed_out = Path(args.embed_out)

    backend = args.worker
    peak_gpu_mb: float | None = None
    backend_version = "unknown"

    if backend == "mlx":
        import mlx.core as mx
        from importlib.metadata import version as pkg_version
        from engine.reduction import embed

        backend_version = f"mlx {pkg_version('mlx')}, mlx-vis {pkg_version('mlx-vis')}"
        if hasattr(mx, "reset_peak_memory"):
            mx.reset_peak_memory()
        xy, elapsed = embed(
            matrix,
            neighbors=args.neighbors,
            epochs=args.epochs,
            min_dist=args.min_dist,
            seed=args.seed,
        )
        if hasattr(mx, "get_peak_memory"):
            peak_gpu_mb = mx.get_peak_memory() / (1024 * 1024)
    elif backend == "umap-learn":
        import umap
        from importlib.metadata import version as pkg_version

        backend_version = f"umap-learn {pkg_version('umap-learn')}"
        model = umap.UMAP(
            n_components=2,
            n_neighbors=args.neighbors,
            n_epochs=args.epochs,
            min_dist=args.min_dist,
            random_state=args.seed,
            low_memory=True,
        )
        t0 = perf_counter()
        xy = np.asarray(model.fit_transform(matrix), dtype="<f4")
        elapsed = perf_counter() - t0
    else:
        raise ValueError(f"Unsupported worker backend: {backend}")

    peak_rss_mb = _peak_rss_mb()
    np.save(embed_out, xy)
    overlap = _neighbor_overlap(matrix, xy, k=args.neighbors) if args.compute_overlap else None

    out_json.write_text(
        json.dumps(
            {
                "backend": backend,
                "backend_version": backend_version,
                "seconds": round(float(elapsed), 4),
                "peak_rss_mb": round(float(peak_rss_mb), 2),
                "peak_gpu_mb": round(float(peak_gpu_mb), 2) if peak_gpu_mb is not None else None,
                "nn_overlap": round(float(overlap), 4) if overlap is not None else None,
            },
            indent=2,
        )
    )


def _collect_fcs_paths(inputs: list[str]) -> list[Path]:
    paths: list[Path] = []
    for raw in inputs:
        p = Path(raw).expanduser().resolve()
        if p.is_dir():
            paths.extend(sorted(p.glob("*.fcs")))
        elif p.is_file() and p.suffix.lower() == ".fcs":
            paths.append(p)
        else:
            raise FileNotFoundError(f"FCS path not found or unsupported: {raw}")
    if not paths:
        raise FileNotFoundError("No .fcs files found in the provided paths.")
    return paths


def _prepare_matrix(
    fcs_paths: list[Path],
    channel_names: list[str] | None,
    transform: str,
    cofactor: float,
) -> tuple[np.ndarray, list[str], list[dict]]:
    from engine.fcs import align, read_sample

    samples = [read_sample(p) for p in fcs_paths]
    panel = align(samples)
    ref_channels = panel.samples[0].channels
    if channel_names:
        selected = [c for c in ref_channels if c.detector in set(channel_names)]
        missing = set(channel_names) - {c.detector for c in selected}
        if missing:
            raise ValueError(f"Requested channels not found: {sorted(missing)}")
    else:
        selected = [c for c in ref_channels if c.role == "signal"]
    if len(selected) < 2:
        raise ValueError("Need at least 2 signal channels for UMAP benchmarking.")

    col_indices = [c.number - 1 for c in selected]
    detectors = [c.detector for c in selected]

    blocks = []
    meta = []
    for sample, perm in zip(panel.samples, panel.columns):
        # Map aligned detector indices back to this sample's physical columns.
        src_cols = [perm[idx] for idx in col_indices]
        arr = np.asarray(sample.acquired[:, src_cols], dtype=np.float64)
        out = np.empty_like(arr, dtype=np.float32)
        for j in range(arr.shape[1]):
            col = arr[:, j]
            if transform == "logicle":
                out[:, j] = flow_transforms.logicle(col, channel_indices=None, t=262144, m=4.5, w=0.5, a=0.0).astype(
                    np.float32
                )
            elif transform == "asinh":
                out[:, j] = np.arcsinh(col / cofactor).astype(np.float32)
            else:
                out[:, j] = col.astype(np.float32)
        blocks.append(out)
        meta.append(
            {
                "name": sample.name,
                "events": int(len(sample.acquired)),
                "sha256": sample.fingerprint,
                "fcs_version": sample.version,
            }
        )

    full = np.concatenate(blocks, axis=0)
    finite_mask = np.isfinite(full).all(axis=1)
    if not finite_mask.all():
        full = full[finite_mask]
    # Standardize per channel across the combined matrix (matching CytoRhytm).
    mean = full.mean(axis=0, dtype=np.float64)
    std = full.std(axis=0, dtype=np.float64)
    std[std == 0] = 1.0
    full = ((full - mean) / std).astype("<f4")
    return full, detectors, meta


def _check_python_has(python_exe: str, module: str) -> bool:
    try:
        res = subprocess.run(
            [python_exe, "-c", f"import {module}"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        return res.returncode == 0
    except OSError:
        return False


def _invoke_isolated(
    python_exe: str,
    backend: str,
    matrix_path: Path,
    tmp_dir: Path,
    tag: str,
    args: argparse.Namespace,
    compute_overlap: bool,
) -> dict:
    res_json = tmp_dir / f"{tag}.json"
    embed_npy = tmp_dir / f"{tag}_embed.npy"
    cmd = [
        python_exe,
        "-m",
        "examples.benchmark_public_dataset",
        "--worker",
        backend,
        "--matrix-path",
        str(matrix_path),
        "--result-json",
        str(res_json),
        "--embed-out",
        str(embed_npy),
        "--neighbors",
        str(args.neighbors),
        "--epochs",
        str(args.epochs),
        "--min-dist",
        str(args.min_dist),
        "--seed",
        str(args.seed),
    ]
    if compute_overlap:
        cmd.append("--compute-overlap")
    env = os.environ.copy()
    env["PYTHONPATH"] = str(Path(__file__).resolve().parents[1])
    proc = subprocess.run(cmd, env=env, capture_output=True, text=True)
    if proc.returncode != 0:
        raise RuntimeError(f"Worker {backend} failed:\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
    return json.loads(res_json.read_text())


def _write_reports(out_dir: Path, summary: dict) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / "benchmark_summary.json").write_text(json.dumps(summary, indent=2))

    rows = summary["results"]
    # CSV export
    with (out_dir / "benchmark_table.csv").open("w", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(
            [
                "Events",
                "Channels",
                "Backend",
                "Median_Seconds",
                "Runs_Seconds",
                "Median_Peak_RSS_MB",
                "Median_Peak_GPU_MB",
                "NN15_Overlap_Pct",
            ]
        )
        for r in rows:
            writer.writerow(
                [
                    r["events"],
                    summary["n_channels"],
                    r["backend"],
                    f"{r['median_seconds']:.3f}",
                    " / ".join(f"{x:.3f}" for x in r["runs_seconds"]),
                    f"{r['median_peak_rss_mb']:.1f}",
                    f"{r['median_peak_gpu_mb']:.1f}" if r["median_peak_gpu_mb"] is not None else "",
                    f"{r['nn_overlap'] * 100:.2f}" if r["nn_overlap"] is not None else "",
                ]
            )

    # Markdown table for manuscript
    md_lines = [
        "# Public Dataset Apple Silicon UMAP Benchmark",
        "",
        f"- **Hardware:** {summary['hardware']['chip']} ({summary['hardware']['memory_gb']} GB Unified Memory), macOS {summary['hardware']['macos']}",
        f"- **Dataset:** {len(summary['samples'])} FCS file(s), {summary['total_events']:,} total events, {summary['n_channels']} signal channels ({summary['transform']} + z-score)",
        f"- **UMAP Parameters:** `n_neighbors={summary['umap']['neighbors']}`, `n_epochs={summary['umap']['epochs']}`, `min_dist={summary['umap']['min_dist']}`, `seed={summary['umap']['seed']}`",
        "",
        "| Events | Backend | Median Time (s) | Individual Runs (s) | Peak RSS (MB) | Peak GPU (MB) | 15-NN Overlap |",
        "| ---: | :--- | ---: | :--- | ---: | ---: | ---: |",
    ]
    for r in rows:
        gpu_str = f"{r['median_peak_gpu_mb']:.1f}" if r["median_peak_gpu_mb"] is not None else "—"
        nn_str = f"{r['nn_overlap'] * 100:.2f}%" if r["nn_overlap"] is not None else "—"
        runs_str = " / ".join(f"{x:.2f}" for x in r["runs_seconds"])
        md_lines.append(
            f"| {r['events']:,} | {r['backend']} | {r['median_seconds']:.2f} | {runs_str} | {r['median_peak_rss_mb']:.1f} | {gpu_str} | {nn_str} |"
        )

    # Speedup summary if both mlx and umap-learn present
    by_size: dict[int, dict[str, dict]] = {}
    for r in rows:
        by_size.setdefault(r["events"], {})[r["backend"]] = r
    speedups = []
    for ev, bmap in sorted(by_size.items()):
        if "mlx" in bmap and "umap-learn" in bmap:
            ratio = bmap["umap-learn"]["median_seconds"] / bmap["mlx"]["median_seconds"]
            speedups.append(f"- **{ev:,} events:** CytoRhytm (MLX GPU) is **{ratio:.2f}×** faster than CPU `umap-learn` ({bmap['mlx']['median_seconds']:.2f} s vs. {bmap['umap-learn']['median_seconds']:.2f} s).")
    if speedups:
        md_lines.extend(["", "## MLX GPU vs. CPU (`umap-learn`) Speedup", *speedups])

    (out_dir / "benchmark_table.md").write_text("\n".join(md_lines) + "\n")

    # Matched FlowJo / GUI comparison recording sheet
    flowjo_lines = [
        "# Matched FlowJo & GUI Comparison Worksheet",
        "",
        "Use the exact same FCS files, channels, and UMAP parameters below on the same Mac to record fair head-to-head timings against FlowJo, Floreada, or CytoWeave.",
        "",
        "## Matched Inputs",
        f"- **Files:** {', '.join(s['name'] for s in summary['samples'])}",
        f"- **Channels ({summary['n_channels']}):** {', '.join(summary['channels'])}",
        f"- **Transform:** `{summary['transform']}`",
        f"- **UMAP settings:** Nearest Neighbors = `{summary['umap']['neighbors']}`, Minimum Distance = `{summary['umap']['min_dist']}`, Epochs = `{summary['umap']['epochs']}`, Seed = `{summary['umap']['seed']}`",
        "",
        "## Timing & Memory Record (fill in after running on the same Mac)",
        "",
        "| Events | Software & Version | Execution Mode | Run 1 (s) | Run 2 (s) | Run 3 (s) | Median (s) | Peak Memory (MB, Activity Monitor) | Notes |",
        "| ---: | :--- | :--- | ---: | ---: | ---: | ---: | ---: | :--- |",
    ]
    for ev in sorted(by_size.keys()):
        mlx_r = by_size[ev].get("mlx")
        if mlx_r:
            flowjo_lines.append(
                f"| {ev:,} | CytoRhytm v0.3.4 (MLX) | Apple Silicon Metal GPU | "
                f"{' | '.join(f'{x:.2f}' for x in (mlx_r['runs_seconds'] + [0, 0, 0])[:3])} | "
                f"{mlx_r['median_seconds']:.2f} | {mlx_r['median_peak_rss_mb']:.1f} (GPU: {mlx_r['median_peak_gpu_mb'] or 0:.1f}) | Automated |"
            )
        cpu_r = by_size[ev].get("umap-learn")
        if cpu_r:
            flowjo_lines.append(
                f"| {ev:,} | umap-learn (CPU) | Apple Silicon CPU | "
                f"{' | '.join(f'{x:.2f}' for x in (cpu_r['runs_seconds'] + [0, 0, 0])[:3])} | "
                f"{cpu_r['median_seconds']:.2f} | {cpu_r['median_peak_rss_mb']:.1f} | Automated |"
            )
        flowjo_lines.append(
            f"| {ev:,} | FlowJo v10.x (UMAP plugin) | CPU (record Rosetta vs arm64) | — | — | — | — | — | Manual stopwatch / log |"
        )
    (out_dir / "flowjo_comparison_template.md").write_text("\n".join(flowjo_lines) + "\n")


def main() -> None:
    parser = argparse.ArgumentParser(description="Public FCS UMAP benchmark: CytoRhytm MLX GPU vs CPU umap-learn.")
    parser.add_argument("--fcs", nargs="+", help="One or more .fcs files or directories. If omitted, uses the synthetic two-tube demo.")
    parser.add_argument("--channels", nargs="+", help="Explicit detector names (default: all signal channels).")
    parser.add_argument("--sizes", nargs="+", type=int, default=[10000, 50000, 100000], help="Event counts to benchmark.")
    parser.add_argument("--repeats", type=int, default=3, help="Timed repeats per size and backend.")
    parser.add_argument("--transform", choices=("logicle", "asinh", "linear"), default="logicle")
    parser.add_argument("--cofactor", type=float, default=150.0, help="Cofactor for asinh transform.")
    parser.add_argument("--neighbors", type=int, default=15)
    parser.add_argument("--epochs", type=int, default=200)
    parser.add_argument("--min-dist", type=float, default=0.1)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--mlx-python", default=sys.executable, help="Python executable with mlx and mlx-vis installed.")
    parser.add_argument("--cpu-python", default=sys.executable, help="Python executable with umap-learn installed.")
    parser.add_argument("--skip-overlap", action="store_true", help="Skip 15-NN overlap calculation.")
    parser.add_argument("--out", default=".cytorhytm/public-benchmark", help="Output directory for JSON/CSV/Markdown reports.")
    # Internal worker arguments
    parser.add_argument("--worker", choices=("mlx", "umap-learn"), help=argparse.SUPPRESS)
    parser.add_argument("--matrix-path", help=argparse.SUPPRESS)
    parser.add_argument("--result-json", help=argparse.SUPPRESS)
    parser.add_argument("--embed-out", help=argparse.SUPPRESS)
    parser.add_argument("--compute-overlap", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()

    if args.worker:
        _run_worker(args)
        return

    with TemporaryDirectory() as tmp:
        tmp_dir = Path(tmp)
        if args.fcs:
            fcs_paths = _collect_fcs_paths(args.fcs)
        else:
            from examples.make_workbench import create

            demo_dir = tmp_dir / "demo"
            create(demo_dir)
            fcs_paths = sorted(demo_dir.glob("*.fcs"))
            print(f"No --fcs provided; running on synthetic demo ({len(fcs_paths)} files).")

        print(f"Loading & preprocessing {len(fcs_paths)} FCS file(s)...", flush=True)
        full_matrix, detectors, sample_meta = _prepare_matrix(fcs_paths, args.channels, args.transform, args.cofactor)
        total_events = len(full_matrix)
        print(f"Prepared matrix: {total_events:,} events x {len(detectors)} channels ({args.transform} + z-score)", flush=True)

        valid_sizes = [s for s in args.sizes if s <= total_events]
        if not valid_sizes:
            valid_sizes = [total_events]
        elif total_events not in valid_sizes and max(args.sizes) > total_events:
            valid_sizes.append(total_events)

        backends: list[tuple[str, str]] = []
        if _check_python_has(args.mlx_python, "mlx_vis"):
            backends.append(("mlx", args.mlx_python))
        else:
            print(f"[WARN] mlx_vis not available in {args.mlx_python}; skipping MLX GPU backend.")

        if _check_python_has(args.cpu_python, "umap"):
            backends.append(("umap-learn", args.cpu_python))
        else:
            print(
                f"[INFO] umap-learn not found in {args.cpu_python}; skipping CPU umap-learn backend.\n"
                "       To include CPU baseline, create a venv with `pip install umap-learn` and pass `--cpu-python <venv>/bin/python`."
            )

        if not backends:
            raise RuntimeError("No UMAP backends available to benchmark.")

        rng = np.random.default_rng(args.seed)
        results = []
        for size in valid_sizes:
            if size < total_events:
                idx = np.sort(rng.choice(total_events, size=size, replace=False))
                sub = np.ascontiguousarray(full_matrix[idx], dtype="<f4")
            else:
                sub = np.ascontiguousarray(full_matrix, dtype="<f4")
            mat_path = tmp_dir / f"matrix_{size}.npy"
            np.save(mat_path, sub)
            mat_sha = hashlib.sha256(sub.tobytes()).hexdigest()[:16]

            for backend, py_exe in backends:
                # Warm-up run (not timed)
                print(f"[{backend}] n={size:,} (sha={mat_sha}) warm-up...", flush=True)
                _invoke_isolated(py_exe, backend, mat_path, tmp_dir, f"{backend}_{size}_warm", args, compute_overlap=False)

                runs_sec, runs_rss, runs_gpu = [], [], []
                nn_overlap = None
                backend_ver = ""
                for r in range(args.repeats):
                    compute_ov = (not args.skip_overlap) and (r == 0)
                    rec = _invoke_isolated(py_exe, backend, mat_path, tmp_dir, f"{backend}_{size}_r{r}", args, compute_overlap=compute_ov)
                    runs_sec.append(rec["seconds"])
                    runs_rss.append(rec["peak_rss_mb"])
                    if rec["peak_gpu_mb"] is not None:
                        runs_gpu.append(rec["peak_gpu_mb"])
                    if rec["nn_overlap"] is not None:
                        nn_overlap = rec["nn_overlap"]
                    backend_ver = rec["backend_version"]
                    print(
                        f"  run {r + 1}/{args.repeats}: {rec['seconds']:.2f} s | "
                        f"peak RSS {rec['peak_rss_mb']:.1f} MB"
                        + (f" | peak GPU {rec['peak_gpu_mb']:.1f} MB" if rec["peak_gpu_mb"] is not None else ""),
                        flush=True,
                    )

                results.append(
                    {
                        "events": size,
                        "matrix_sha256_prefix": mat_sha,
                        "backend": backend,
                        "backend_version": backend_ver,
                        "runs_seconds": runs_sec,
                        "median_seconds": round(median(runs_sec), 4),
                        "median_peak_rss_mb": round(median(runs_rss), 2),
                        "median_peak_gpu_mb": round(median(runs_gpu), 2) if runs_gpu else None,
                        "nn_overlap": nn_overlap,
                    }
                )

        summary = {
            "hardware": {
                "chip": _chip_name(),
                "memory_gb": _memory_gb(),
                "macos": platform.mac_ver()[0],
                "arch": platform.machine(),
            },
            "samples": sample_meta,
            "total_events": total_events,
            "n_channels": len(detectors),
            "channels": detectors,
            "transform": args.transform,
            "umap": {
                "neighbors": args.neighbors,
                "epochs": args.epochs,
                "min_dist": args.min_dist,
                "seed": args.seed,
            },
            "results": results,
        }
        out_dir = Path(args.out)
        _write_reports(out_dir, summary)
        print(f"\nBenchmark complete. Reports written to: {out_dir.resolve()}")
        print((out_dir / "benchmark_table.md").read_text())


if __name__ == "__main__":
    main()
