# Security Policy

## Supported versions

Fixes go to the latest commit on `main`. Older commits get none.

## Reporting a vulnerability

Do **not** open a public issue. Open the repository's **Security** tab and choose **Report a vulnerability**. Include the commit, the `zigxng` command that shows the problem, and the smallest steps that reproduce it. Remove real cookies, tokens and proxy passwords from the report.

## What ZigXNG protects

- **Local only.** `zigxng serve` accepts only a loopback address for `--bind`. It has no login, so do not put it behind a public proxy without adding one.
- **Your address.** Requests to each engine are spaced out, and an engine that refuses is left alone for a while. `docs/GOOGLE_ESCALATION.md` lists the limits.
- **Cookies and tokens** that engines issue are kept in the state database for a short time. They are dropped when the engine refuses the search.
- **TLS certificates** are always verified. No option turns this off.

## What ZigXNG does not do

- It does not start a browser, solve CAPTCHAs or call solving services. Startpage asks every client for a small proof of work, and ZigXNG computes it up to difficulty 4. It stops at anything harder.
- It does not make the pages it finds safe. Treat titles and snippets as untrusted text, above all when you pass them to an AI agent. When you fetch the pages with Zrawl, use `--public-only`.
- Engines see your queries and your IP address, unless you use `--proxy`.
