#!/usr/bin/env python3
"""
Neutral head-to-head benchmark runner: ZigXNG vs RustXNG (default configs).
Usage:
  python3 bench/run_bench.py --limit 20 --rustxng /path/to/rustxng
  python3 bench/run_bench.py --limit 100 --zigxng-only
"""
import argparse, json, os, shutil, statistics, subprocess, time, urllib.parse, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_QUERIES = os.path.join(ROOT, "bench", "queries_100.json")
DEFAULT_ZIGXNG = os.path.join(ROOT, "zig-core", "zig-out", "bin", "zigxng")

PRIMARY_HINTS = (
    ".go.jp", ".lg.jp", ".gov", ".edu", ".ac.jp", "wikipedia.org", "arxiv.org",
    "github.com", "stackoverflow.com", "sqlite.org", "python.org", "ziglang.org",
    "rust-lang.org", "boj.or.jp", "nta.go.jp", "nintendo.co.jp", "nintendo.com",
    "openai.com", "anthropic.com", "docs.anthropic.com", "code.claude.com",
    "jr-central.co.jp", "smart-ex.jp", "nature.com", "nih.gov", "ncbi.nlm.nih.gov",
    "doi.org", "mozilla.org", "postgresql.org", "docker.com", "kubernetes.io",
    "curl.se", "rfc-editor.org", "w3.org", "modelcontextprotocol.io", "duckdb.org",
)

def domain_of(u):
    try:
        h = urllib.parse.urlparse(u).netloc.lower()
        return h[4:] if h.startswith("www.") else h
    except Exception:
        return ""

def term_coverage(q, items, top_k=3):
    toks = [t.lower() for t in q.replace("　", " ").split() if len(t) >= 2]
    if not toks or not items:
        return 0.0
    scores = []
    for it in items[:top_k]:
        blob = ((it.get("title") or "") + " " + (it.get("content") or "") + " " + (it.get("url") or "")).lower()
        scores.append(sum(1 for t in toks if t in blob) / len(toks))
    return sum(scores) / len(scores)

def has_primary(items, top_k=5):
    for it in items[:top_k]:
        d = domain_of(it.get("url", ""))
        if any(d.endswith(h) or h in d for h in PRIMARY_HINTS):
            return True
    return False

def query_zigxng(bin_path, state_dir, q):
    t0 = time.perf_counter()
    p = subprocess.Popen(
        [bin_path, "search", "--no-cache", "--state-dir", state_dir, "--max-results", "10", "--explain", "--json", q],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    out = p.stdout.read()
    err = p.stderr.read()
    _, _, rusage = os.wait4(p.pid, 0)
    dt = (time.perf_counter() - t0) * 1000.0
    rss_mb = rusage.ru_maxrss / 1024.0
    try:
        data = json.loads(out.decode("utf-8", errors="replace"))
        results = data.get("results", [])[:10]
        return {
            "ok": True, "ms": round(dt, 1), "rss_mb": round(rss_mb, 2), "count": len(results),
            "category": data.get("query_understanding", {}).get("category", ""),
            "engines_ok": data.get("query_understanding", {}).get("engines_ok", []),
            "unresponsive": data.get("unresponsive_engines", []),
            "results": [{"title": (it.get("title") or "")[:140], "url": it.get("url") or "", "content": (it.get("content") or "")[:240], "engines": it.get("engines") or []} for it in results],
        }
    except Exception as e:
        return {"ok": False, "ms": round(dt, 1), "rss_mb": round(rss_mb, 2), "count": 0, "results": [], "error": str(e), "stderr": err.decode(errors="replace")[:200]}

def query_rustxng(port, q):
    t0 = time.perf_counter()
    url = f"http://127.0.0.1:{port}/search?q={urllib.parse.quote(q)}&format=json"
    try:
        with urllib.request.urlopen(url, timeout=15) as r:
            data = json.loads(r.read().decode("utf-8", errors="replace"))
        dt = (time.perf_counter() - t0) * 1000.0
        results = data.get("results", [])[:10]
        return {
            "ok": True, "ms": round(dt, 1), "count": len(results),
            "unresponsive": data.get("unresponsive_engines", []),
            "results": [{"title": (it.get("title") or "")[:140], "url": it.get("url") or "", "content": (it.get("content") or "")[:240], "engines": it.get("engines") or ([it.get("engine")] if it.get("engine") else [])} for it in results],
        }
    except Exception as e:
        return {"ok": False, "ms": round((time.perf_counter() - t0) * 1000.0, 1), "count": 0, "results": [], "error": str(e)}

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--queries", default=DEFAULT_QUERIES)
    ap.add_argument("--zigxng", default=DEFAULT_ZIGXNG)
    ap.add_argument("--rustxng", default="")
    ap.add_argument("--port", type=int, default=29489)
    ap.add_argument("--limit", type=int, default=100)
    ap.add_argument("--sleep", type=float, default=1.0)
    ap.add_argument("--out", default=os.path.join(ROOT, "bench", "last_run.json"))
    args = ap.parse_args()

    with open(args.queries, encoding="utf-8") as f:
        queries = json.load(f)[:args.limit]

    state_dir = "/tmp/zigxng-bench-state"
    if os.path.exists(state_dir):
        shutil.rmtree(state_dir)
    os.makedirs(state_dir, exist_ok=True)

    rx_proc = None
    if args.rustxng:
        rx_proc = subprocess.Popen([args.rustxng, "-b", "127.0.0.1", "-p", str(args.port)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in range(50):
            try:
                urllib.request.urlopen(f"http://127.0.0.1:{args.port}/", timeout=1)
                break
            except Exception:
                time.sleep(0.1)

    records = []
    try:
        for i, item in enumerate(queries):
            q = item["query"]
            cat = item["category"]
            zx = query_zigxng(args.zigxng, state_dir, q)
            rx = query_rustxng(args.port, q) if rx_proc else None
            rec = {"id": item["id"], "category": cat, "query": q, "zigxng": zx}
            if rx is not None:
                rec["rustxng"] = rx
            records.append(rec)
            rx_s = f" | RX: {rx['count']:2d} ({rx['ms']:5.0f}ms)" if rx else ""
            print(f"[{i+1:3d}/{len(queries)}] {cat:10s} | ZX: {zx['count']:2d} ({zx['ms']:5.0f}ms){rx_s} | {q}", flush=True)
            time.sleep(args.sleep)
    finally:
        if rx_proc:
            rx_proc.terminate()
            rx_proc.wait(timeout=5)

    for tool in (["zigxng", "rustxng"] if rx_proc else ["zigxng"]):
        ms = [r[tool]["ms"] for r in records]
        cnt = [r[tool]["count"] for r in records]
        cov = [term_coverage(r["query"], r[tool]["results"], 3) for r in records]
        prim = sum(1 for r in records if has_primary(r[tool]["results"], 5))
        print(f"\n=== {tool.upper()} ({len(records)} queries) ===")
        print(f"  Hit>=1: {sum(c>=1 for c in cnt)}/{len(records)} | Hit>=5: {sum(c>=5 for c in cnt)}/{len(records)} | AvgCount: {statistics.mean(cnt):.2f}")
        print(f"  Latency: median={statistics.median(ms):.0f}ms | mean={statistics.mean(ms):.0f}ms | max={max(ms):.0f}ms")
        print(f"  Top-3 Term Coverage: {statistics.mean(cov)*100:.1f}% | Primary in Top-5: {prim}/{len(records)}")

    with open(args.out, "w", encoding="utf-8") as f:
        json.dump({"count": len(records), "records": records}, f, ensure_ascii=False, indent=2)
    print("Saved:", args.out)

if __name__ == "__main__":
    main()
