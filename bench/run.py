#!/usr/bin/env python3
"""Ask ZigXNG, and RustXNG if given, the same questions and count how high the right page ranks.

  python3 bench/run.py zig-out/bin/zigxng                        # set A, about 10 minutes
  python3 bench/run.py zig-out/bin/zigxng --rustxng PATH --set B

Every search goes out to the real search engines from your own address. The pause between questions keeps them
from refusing it, so do not shorten it. Set A was used to tune the ranking. Sets B and C were each used
once, for the results in docs/BENCHMARK.md. Do not tune against them.
"""
import argparse, json, os, pathlib, re, statistics, subprocess, time, urllib.error, urllib.parse, urllib.request

HERE = pathlib.Path(__file__).resolve().parent
PORTS = {"zigxng": 29611, "rustxng": 29612}


def start(tool, binary):
    args = [binary, "serve"] if tool == "zigxng" else [binary, "--profile", "full"]
    env = {k: v for k, v in os.environ.items() if k != "LD_PRELOAD"}
    process = subprocess.Popen([*args, "--bind", "127.0.0.1", "--port", str(PORTS[tool])],
                               env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(100):
        try:
            urllib.request.urlopen(f"http://127.0.0.1:{PORTS[tool]}/", timeout=1)
            return process
        except urllib.error.HTTPError:
            return process
        except OSError:
            time.sleep(0.05)
    raise SystemExit(f"{tool} did not start")


def ask(tool, query):
    params = {"q": query, "format": "json", "max_results": "10"}
    if tool == "zigxng":
        params["no_cache"] = "1"
    started = time.time()
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{PORTS[tool]}/search?{urllib.parse.urlencode(params)}", timeout=60) as r:
            body = json.load(r)
    except urllib.error.HTTPError as error:
        body = json.loads(error.read() or b"{}")
    return round((time.time() - started) * 1000), body.get("results", [])[:10]


def rank_of(answer, results):
    for i, result in enumerate(results, 1):
        if re.search(answer, re.sub(r"^https?://(www\.)?", "", result["url"])):
            return i
    return 0


def peak_mib(process):
    status = pathlib.Path(f"/proc/{process.pid}/status").read_text()
    return int(re.search(r"VmHWM:\s+(\d+)", status)[1]) / 1024


def report(tool, rows, memory):
    ranks = [r["rank"] for r in rows]
    times = sorted(r["ms"] for r in rows)
    hits = "  ".join(f"@{n} {sum(0 < k <= n for k in ranks)}/{len(ranks)}" for n in (1, 3, 5, 10))
    print(f"{tool:8} {hits}  MRR {sum(1 / k for k in ranks if k) / len(ranks):.3f}  "
          f"median {statistics.median(times):.0f} ms  p95 {times[int(len(times) * 0.95) - 1]} ms  peak {memory:.1f} MiB")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("zigxng")
    parser.add_argument("--rustxng")
    parser.add_argument("--set", choices="ABC", default="A")
    parser.add_argument("--pause", type=float, default=9.0, help="seconds between questions")
    options = parser.parse_args()

    questions = json.loads((HERE / "questions.json").read_text())[options.set]
    binaries = {"zigxng": options.zigxng, **({"rustxng": options.rustxng} if options.rustxng else {})}
    servers = {tool: start(tool, binary) for tool, binary in binaries.items()}
    rows = {tool: [] for tool in servers}
    try:
        for i, question in enumerate(questions):
            started = time.time()
            for tool in (list(servers) if i % 2 else reversed(servers)):
                ms, results = ask(tool, question["query"])
                rows[tool].append({"rank": rank_of(question["answer"], results), "ms": ms})
            print(f"{i + 1:3} {question['group']:6} " + "  ".join(f"{t} {r[-1]['rank'] or '-'}" for t, r in rows.items()) + f"  {question['query']}")
            time.sleep(max(0, options.pause - (time.time() - started)))
        for tool, process in servers.items():
            report(tool, rows[tool], peak_mib(process))
    finally:
        for process in servers.values():
            process.terminate()


if __name__ == "__main__":
    main()
