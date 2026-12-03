# Security policy

SyCore is an **alpha**. It has not been audited. Do not use it for data whose
disclosure would cause serious harm until an independent review has been
completed and the limitations in [`THREAT_MODEL.md`](THREAT_MODEL.md) and
[`spec/SPEC.md` §10](spec/SPEC.md) have been addressed.

## Reporting a vulnerability

Please report suspected vulnerabilities privately, not in a public issue.

- Use GitHub's **Security → Report a vulnerability** flow on
  <https://github.com/NasreddineLoukriz/SyCore>.
- Include the affected component, a minimal reproduction, and the impact you
  believe it has.
- Do not include real user data, keys or passwords in the report.

We will acknowledge a report as soon as possible and coordinate disclosure.
There is no bug bounty at this stage.

## Scope

In scope:

- `packages/sycore_core` — cryptographic primitives, AAD construction,
  envelope and JAHR verification.
- `packages/sycore_client` — key handling, vault storage, authorisation and
  resource-id handling.
- `server/sycore_server` — metadata authorisation, TOFU policy, versioning and
  audit. The server is deliberately blind; key-recovery attacks against the
  server itself are out of scope.
- `spec/SPEC.md` and `vectors/v1.json` — wire-format ambiguities.

Out of scope for this alpha:

- The `X-Sycore-User` demo header, which is explicitly not authentication.
- Denial of service against a local demo server.
- Metadata visibility, which is a documented design choice.

## Safe defaults for integrators

- Treat the server as untrusted for confidentiality of keys; it must never
  receive a password, a vault key, an identity seed or a content key.
- Pin or verify the identity directory out of band. The built-in directory is
  trust-on-first-use and therefore vulnerable to first-registration capture.
- Run the SDK on a device you control; `FileVaultStore` is prototype-grade and
  should be replaced with the OS keystore in a shipping app.
- Keep the server behind TLS and replace the demo header with a real session
  token before exposing it to a network.
