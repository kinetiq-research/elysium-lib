# Security Policy

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues, pull requests, or discussions.**

If you discover a security vulnerability in `elysium-lib`, report it privately using one of the following channels:

1. **GitHub Private Vulnerability Reporting** (preferred): use **Security → Advisories → Report a vulnerability** on this repository.
2. **Email:** [security@kinetiq.xyz](mailto:security@kinetiq.xyz)

For sensitive reports or proof-of-concept exploits, encrypt your email using our PGP key:

- **PGP Public Key:** [https://kinetiq.xyz/.well-known/pubkey.asc](https://kinetiq.xyz/.well-known/pubkey.asc)
- **Fingerprint:** `3196 9B4A AD6E 9CF9 0A07 54FF 8859 D4DB 733E 8B24`
- **Signed `security.txt`:** [https://kinetiq.xyz/.well-known/security.txt](https://kinetiq.xyz/.well-known/security.txt)
- **Disclosure Policy & Safe Harbor:** [https://kinetiq.xyz/.well-known/policy.txt](https://kinetiq.xyz/.well-known/policy.txt)

Please include as much of the following as possible:

- Affected contracts, libraries, or functions and commit/version reference
- A clear description of the vulnerability and potential impact
- Reproduction steps or a Foundry proof-of-concept test
- Any suggested mitigation, if known

We will acknowledge reports promptly and coordinate disclosure once a fix is verified.

## Audits & Disclaimer

`elysium-lib` is experimental software and has not been formally audited as a standalone library. Published Kinetiq protocol audits listed at [kinetiq.xyz/docs/audits](https://kinetiq.xyz/docs/audits) apply only to the specific commits and deployments scoped in each report and do not imply that `elysium-lib` or third-party integrations built with it are audited.

Contracts, libraries, and examples in this repository are provided strictly on an **"AS IS"** basis under the [MIT License](LICENSE) without warranty or liability of any kind. Integrators are solely responsible for independently reviewing, testing, and auditing their own contracts and integration invariants before deploying to mainnet.
