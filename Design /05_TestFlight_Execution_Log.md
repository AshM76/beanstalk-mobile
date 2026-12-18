# Beanstalk — TestFlight & Backend Execution Log

**Company:** Ashaanvi LLC
**App:** Beanstalk (virtual stock-trading & financial-education, Flutter)
**Period covered:** July 2026
**Status as of last entry:** Backend live and hardened on Fly; build 2 (real auth) building for TestFlight upload.

> Scope note: this log covers the TestFlight-enablement and backend-hardening
> work. It does not re-document the earlier demo environment, the Ashaanvi
> website, or the Apple enrollment paperwork, which are covered elsewhere.

---

## 1. Apple Developer account & app identity

- Apple Developer Program (org account, **Ashaanvi LLC**, Team ID **NDRF4GQ9KH**) enrolled and license paid.
- **Bundle ID registered:** `com.ashaanvi.beanstalk` (Explicit), no capabilities enabled yet (push etc. deferred).
- Test target: `com.ashaanvi.beanstalk.RunnerTests`.
- Bundle ID written to `pbxproj` across all Runner configs (commit in `beanstalk-mobile`).
- **App Store Connect record created:** name `Beanstalk$` (the `$` was a workaround for a name-availability conflict — **flagged to rename before App Store review**, fine for TestFlight).
- Test device registered for provisioning: **Ash iPhone 15 Pro**, UDID `00008130-000A64861E08001C`, iOS 26.5.

## 2. Backend — Fly.io hardening (`beanstalk-api`)

All on branch `chore/testflight-prep`.

| Commit | What |
|---|---|
| Fly-safe listen | Gated the Let's Encrypt cert-reading branch behind `isBehindProxyTls` (`FLY_APP_NAME` / `BEANSTALK_TLS_TERMINATION=proxy`). Behind Fly, serves plain HTTP on 8080 and lets Fly terminate TLS. Self-hosted path unchanged. |
| `/health` route | Dependency-free 200 (`{status, version, environment, uptime}`), no BigQuery/Firebase touch. Added to `fly.toml` as an HTTP check. `min_machines_running=1`. |
| Auth enforcement | Legacy auth-bypass now gated behind `BEANSTALK_AUTH_BYPASS` (default **off**). Unauthenticated hits on protected routes → 401. Testers default to `role: 'user'` (isolated); admin only for `BEANSTALK_ADMIN_EMAILS`. |
| Volume snapshot | In-memory store serialized to a Fly volume (`/data`): restore-on-boot, periodic atomic writes (~10s), flush on SIGTERM/SIGINT. Seed runs only on a fresh/empty volume. |
| Token TTL | Raised to 30 days (was 5) for the beta. |

**Environment for the beta:** `BEANSTALK_ENVIRONMENT=demo` — in-memory store + volume snapshot, mock fills, seeded market prices. **Not** BigQuery. Durable BigQuery-backed persistence remains the eventual production step.

### Single-machine constraint
Fly volumes are per-machine. The single volume is itself a hard cap — a second machine can't start without its own volume to mount at `/data`, so Fly can't auto-start a divergent instance. Operational rule: **do not scale count > 1 and do not create a second volume.** (`fly scale count 1`.)

### Deploy — executed & verified (2026-07-21)
1. `fly volumes create beanstalk_data --region sjc --size 1` → vol `vol_r681z6j1ol929xp4`, encrypted, sjc.
2. `fly secrets set BEANSTALK_KEY_TOKEN="$(openssl rand -base64 48)"` → rolling update succeeded. **JWT secret is now load-bearing; re-setting it invalidates all issued tokens.**
3. `fly deploy` → image built & pushed, `/health` → **200** (`environment: demo`).
4. **Persistence proof:** registered `survivetest@example.com` (201), forced a redeploy (machine replacement), logged back in → **200**, same `user_id` and `created_at`. Snapshot/restore confirmed working on real Fly infra, across both graceful (SIGTERM) and hard-kill (SIGKILL, worst case ~10s loss) restarts.

> Note: `survivetest@example.com` is a throwaway left in the store; harmless, wiped on next fresh-volume start.

## 3. Mobile — build config (`beanstalk-mobile`)

Branch `chore/testflight-prep`, 5 commits:
1. **Info.plist prep** — added `ITSAppUsesNonExemptEncryption=false` (clears export-compliance prompt); removed the blanket `NSAppTransportSecurity`/`NSAllowsArbitraryLoads` dict (prod is HTTPS); sharpened camera/photo usage strings. `plutil -lint` OK.
2. **Base-URL consolidation** — single source of truth `lib/config/app_config.dart` (`AppConfig.apiBaseUrl` from `--dart-define=API_BASE_URL`, default `https://beanstalk-api.fly.dev`). `api_service.dart` and `main.dart` read it; stale `localhost:8080` comments fixed. `start-demo.sh` now defaults to the Fly URL.
3. **Bundle ID** — `com.ashaanvi.beanstalk` across all Runner configs.
4. **401 fix + build bump** — global 401 handler (clear token → route to login), guarded against redirect loops and against public login/register triggering it; build → `1.0.0+2`.
5. **Signing team** — `DEVELOPMENT_TEAM = NDRF4GQ9KH` committed for reproducible builds.

## 4. Toolchain saga (the multi-day blocker)

- First `flutter build ipa --release` succeeded (build 1) and uploaded via Transporter — **rejected (409): built with iOS 18.2 SDK; App Store Connect requires iOS 26 SDK+.**
- Root cause: **Xcode 16.2** on the machine (→ iOS 18.2 SDK). Needed **Xcode 26+**.
- Xcode 26 requires **macOS Sequoia 15.6+**; machine was on **Sonoma 14.6.1**.
- Hardware: **2019 13-inch Intel MacBook Pro** (two Thunderbolt 3 ports). Confirmed Sequoia-compatible but **not** Tahoe-compatible → capped at **Xcode 26.0–26.3**. Intel iOS-dev support ends with macOS 27 (Sept 2026).
- Steps executed:
  - Time Machine backup to 2TB external (201GB used).
  - Upgraded to **macOS Sequoia 15.7.7**.
  - Freed disk (233GB drive, was ~27GB free): deleted orphaned `~/Library/Developer/CoreSimulator` (no full Xcode was installed — only Command Line Tools), cleared DerivedData, purged Time Machine local snapshots → ~42GB free.
  - Downloaded **Xcode 26.3 Universal** (Intel), `xcode-select -s`, `xcodebuild -runFirstLaunch`, agreed to license.
  - Installed the separate **iOS 26 platform SDK** via Xcode → Settings → Components.
  - Set signing team (Ashaanvi LLC) in Xcode; registered the test device to clear the "no devices" provisioning error.
- Result: `flutter build ipa --release` archived clean on the iOS 26 SDK. **Build 1 delivered to App Store Connect (1.0.0, processing).**

## 5. Privacy & policy groundwork

- **Beta data-collection doc** committed to `beanstalk-ops` (`documents/policies/04_Beta_Data_Collection.md`).
- **Data actually collected at signup (verified live):** name, email, password (bcrypt, cost 10), plus `avatar_url`, `created_at`. Onboarding age-group/quiz answers stay **on-device**, not transmitted.
- **Third parties:** Anthropic (AI assistant — **question text only**, no identity, no portfolio), Fly.io (hosting). Alpaca is **server-side market data only** — no user data flows there, not a disclosure. OneSignal **not wired** for Beanstalk.
- **Age gate:** 13+ (avoids COPPA).
- **AI provider decision:** Anthropic API (not the Enterprise claude.ai seat, which has no programmatic access). Haiku-class model, server-side key, rate-limited to 3–5 questions/day to stay ~free.
- **Open placeholder:** `privacy@ashaanvi.com` needs to be real/routable before external testers.

## 6. Repos & branches

All work on `chore/testflight-prep`, pushed to GitHub (`AshM76/`):
- `beanstalk-api` (backend) — off `origin/main`.
- `beanstalk-mobile` — off `main`.
- `beanstalk-ops` (root) — off `docs/security-audit`'s parent (`a69b614`) to keep TestFlight work out of the security-audit review.

## 7. Outstanding / next

- [ ] **Build & upload build 2** (`1.0.0+2`, real auth + 401 handler) → attach **build 2**, not build 1, to internal testing (build 1 will fail against enforced-auth backend).
- [ ] **TestFlight Test Information** — feedback email, "What to Test" script. **Remove the "portfolios reset" line** — accounts now persist. Keep the "leaderboard is shared" line.
- [ ] **Beanstalk marketing site + privacy policy** at `beanstalk.ashaanvi.com` (subdomain CNAME on Squarespace DNS; Workspace MX/SPF/DKIM untouched).
- [ ] Make `privacy@ashaanvi.com` real.
- [ ] **Crash reporting** (Crashlytics/Sentry) before external testers.
- [ ] **Rename `Beanstalk$`** before App Store review.
- [ ] **Google Play track** (post-ipa): `applicationId` off `com.example.beanstalk`, keystore + Play App Signing, `AndroidManifest.xml` + `usesCleartextTraffic` audit, target API level, Data safety form, internal testing track; verify the 12-testers-for-14-days rule doesn't apply to the org account.
- [ ] Eventual: BigQuery-backed production persistence.
