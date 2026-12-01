# Sanitization Report: OpenWRT_DoH
**Date:** 2026-11-30
**Auditor:** opensource-sanitizer v1.0.0 (re-checked after the router refresh)
**Verdict:** PASS WITH WARNINGS

## Summary

| Category | Status | Findings |
|----------|--------|----------|
| Secrets | PASS | 0 findings |
| PII | PASS | 0 findings |
| Internal References | PASS | 0 findings |
| Dangerous Files | PASS | 0 findings |
| Config Completeness | WARN | 1 finding |
| Git History | PASS | 0 findings |

## Critical Findings (Must Fix Before Release)

None. All critical findings identified in earlier audits (personal device and user identifiers, real hardware MAC addresses and client DUIDs, unredacted DoH query endpoints, internal firewall rule names, multi-commit history, and missing `.env.example`) have been resolved and verified.

## Warnings (Review Before Release)

1. **[CONFIG]** `etc/adguard-rewrite.conf:3-4` — Active configuration file contains literal `"REDACTED"` placeholders (`ADGH_USER="REDACTED"`, `ADGH_PASS="REDACTED"`). Deployers must configure actual credentials before running `etc/adguard-rewrite-sync.sh`.
2. **[CONFIG]** Repository Root — Consider providing a `.gitignore` to ignore `.env`, `.env.local`, and temporary runtime logs (`/tmp/*`, `*.hash`) so that local user configuration isn't accidentally committed in the future. *(Addressed: a `.gitignore` is now included.)*
3. **[GIT]** `.git/logs/` — Local reflog contains references to prior commits before history squashing. While a remote `git push` only transfers the single clean commit (`287c704`), running `git reflog expire --expire=now --all && git prune --expire=now` is recommended if distributing as a raw archive (.zip / .tar.gz) containing the `.git` folder.

## .env.example Audit

- Variables in code but NOT in .env.example: none (all configurable environment and UCI variables `ADGH_URL`, `ADGH_USER`, `ADGH_PASS`, `V6_DOMAIN`, `LAN_IP`, `ADGUARD_URL`, `PROBE_DOMAIN`, `DOH_SERVER`, `CHECK_INTERVAL`, and `FAIL_THRESHOLD` are documented in `.env.example`; internal shell script variables `DOH_LOCK_FILE` and `FAIL_COUNT` are internal process runtime states)
- Variables in .env.example but NOT in code: none

## Redactions Applied to the Published Files

- Private domain replaced with `adgh.example.com`.
- AdGuard Home username and password replaced with `REDACTED`.
- DHCP host names, MAC addresses and DUIDs replaced with generic or dummy values.
- PPPoE username and password, Wi-Fi keys, Wi-Fi SSIDs, the router DUID and the UPnP UUID replaced with `REDACTED`, `SSID-*` or dummy values.
- Firewall redirect names and per-device DoH paths replaced with generic names (the `home` path is kept).

## Recommendation

Project passes critical checks. Review the warnings before release.
