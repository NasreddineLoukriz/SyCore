# SyCore — Copilot Instructions

## What this project is

SyCore is an end-to-end encrypted storage layer for apps. The client encrypts
before sending; the server stores sealed boxes and a list of who may open them.
The server is designed so that it cannot read the content it stores; it can
still deny service, replay rows, or lie about the identity directory. See
`THREAT_MODEL.md`.

**The asymmetry is the design:** all cryptography lives in the Dart client, and
the server contains none. A test fails the build if cryptography is added to the
server.

## Repository map

- **`spec/SPEC.md`** — the normative wire format. Read this first.
- **`vectors/v1.json`** — conformance vectors; CI requires a clean regeneration.
- **`server/`** — blind FastAPI server: six endpoints, SQLite, zero crypto.
  - `sycore_server/store.py` — schema, policy, authorization.
  - `sycore_server/main.py` — the six routes.
  - `tests/test_api.py` — the contract plus a scan proving zero crypto.
- **`packages/sycore_core/`** — crypto, envelope, vault, group, jahr (29 tests).
- **`packages/sycore_client/`** — the SDK: vault, hosn, samam, jahr, operator.
- **`apps/sycore_app/`** — Flutter desktop app, five screens, English + Arabic.
- **`examples/`** — `client_demo.dart` (against a live server) and `demo.dart`
  (offline proof).
- **`tools/gen_vectors.py`** — regenerates the vectors.
- **`docs/`** — design notes, engine documents, and the original decision log.

## Architectural rules

1. **No crypto in the server.** Ever. The zero-crypto test enforces this.
2. **Engines are wrap-counts, not server modules.** Vault = 1 wrap, HOSN = 2,
   SAMAM = 1+N, JAHR = 0 + signature. There is no `hosn.py` and no
   `if engine == ...` in the server.
3. **`wraps` lives outside the ciphertext.** That is what lets a blind server
   authorize a read without decrypting.
4. **Every AEAD call carries AAD** binding ciphertext to tenant, domain,
   resource, owner, version, and recipient.
5. **Metadata is visible by design** (owner, time, size, recipient graph).
   Content is not. This is stated in `SPEC.md` §10, not hidden.
6. **The spec is normative.** If code and spec disagree, the spec wins; update
   the vectors with `tools/gen_vectors.py`.

## Working with the code

- Python: type hints, FastAPI, SQLite. Tests with `pytest`.
- Dart: null safety, `flutter test` / `dart test`.
- Commit style: conventional commits (`feat:`, `fix:`, `docs:`, `chore:`).
- Do not commit secrets, `.env` files, keys, or local vaults (`.sycore/`).

## Licensing

Apache-2.0 — see `LICENSE`, `NOTICE`, `CLA.md`, and `TRADEMARK.md`.
Contributions are accepted under the terms of `CLA.md`.
