# Sanitization Report: OpenWRT_DoH

**Verdict:** PASS WITH WARNINGS
**Scope:** all tracked files and the full git history (a single commit).

| Category | Status | Notes |
|---|---|---|
| Secrets | PASS | No credentials, tokens or keys. `ADGH_USER` / `ADGH_PASS` are `REDACTED` placeholders. |
| PII | PASS | Device names are generic (`client-N`); MAC addresses and DUIDs are dummy values; no real IPv6 prefix or addresses. |
| Internal references | PASS | The private domain is `adgh.example.com`; per-device DoH paths and firewall rule names are generic. |
| Dangerous files | PASS | No `.env`, keys or credential files. |
| Configuration completeness | WARN | `etc/adguard-rewrite.conf` ships with `REDACTED` placeholders that deployers must fill in. |
| Git history | PASS | Single squashed commit. |

## Redactions applied to the published files

- Private domain replaced with `adgh.example.com`.
- AdGuard Home username and password replaced with `REDACTED`.
- DHCP host names, MAC addresses and DUIDs replaced with generic or dummy values.
- Firewall redirect names and per-device DoH paths replaced with generic names (the `home` path is kept).
