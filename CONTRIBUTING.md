# Contributing to ZigXNG

Read [docs/PRINCIPLES.md](docs/PRINCIPLES.md) first. A change is judged by four things: whether the right page comes up, freshness, speed and lightness. The design documents are in Japanese. Issues and pull requests may be in English or Japanese.

By taking part you agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md). Report a vulnerability as [SECURITY.md](SECURITY.md) says, not in an issue.

## Set up

[README.md](README.md#quick-start) lists the tools you need. ZigXNG builds on Linux, macOS and Windows, and CI tests all of them.

```sh
./scripts/fetch-zig-deps.sh --build-no-idn2
./scripts/zig-safe build test         # every test
./scripts/zig-safe build test-core    # one area, see build.zig for the others
```

Never run bare `zig build`. `scripts/zig-safe` runs one build at a time with a 4 GB memory limit.

## Before you open a pull request

```sh
./scripts/zig-safe fmt --check build.zig build.zig.zon src
./scripts/zig-safe build test
```

- Keep one subject per pull request, and add a regression test for a bug fix.
- Tests must not leak memory and must not contact outside sites. Use saved HTML or JSON.
- Return a typed failure when an engine refuses or its page cannot be read. Never report it as zero results.
- Do not shorten the spacing in `src/guard.zig`. It keeps search engines from refusing the user's address.
- `src/shared/` holds copies of files from Zrawl. Change them there, then run `scripts/check-shared --sync`.
- If you change the ranking or the routing, compare before and after with `python3 bench/run.py` on set A. Do not tune against sets B and C.
- Update the documents in the same change. [docs/README.md](docs/README.md) says which document covers what.
- Avoid new dependencies. GPL, LGPL and AGPL code must not enter the binary.
- Never commit cookies, tokens, proxy credentials, databases or personal paths.
