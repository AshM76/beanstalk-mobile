# Push Notifications — status

**State: ✅ VERIFIED WORKING (Dec 18, 2026).** Real push delivered to a locked
iPhone running TestFlight build 1.0.0+14, via FCM → production APNs.

## What was broken (two independent faults)

1. **App side — dropped APNs token** (Saathi culprit #1): iOS handed the app
   its APNs token before Flutter initialized Firebase, and the token was lost;
   `getAPNSToken()` stayed null forever. Fixed by the Saathi pattern:
   `AppDelegate.swift` retains the token natively and exposes
   `apnsStatus`/`applyApnsToken` over `MethodChannel('app/push')`;
   `push_service.dart` re-applies it in a bounded retry loop after Firebase
   init. Profile → Settings shows a plain-language status line
   ("Notifications are on for this phone", or the exact iOS error).
2. **Firebase side — APNs key on the wrong app / wrong slot**: the Firebase
   project (`beanstalk-vtrading`) contains a legacy Apple app
   `com.beanstalk.vtrading` and the real `com.ashaanvi.beanstalk`. The APNs
   key was configured on the legacy entry; the real app had none. Uploading
   key `3ZU8P9DBAX` (Team `NDRF4GQ9KH`) to `com.ashaanvi.beanstalk` fixed
   nothing at first because it landed in the **Development** slot only —
   TestFlight uses **production** APNs. FCM returned
   `messaging/third-party-auth-error: Invalid APNs credential` until the key
   was also uploaded to the **Production** slot. Delivery then worked
   immediately (no rebuild, no redeploy).

## Current configuration (the working state)

- Firebase console → Beanstalk-VTrading → Cloud Messaging → Apple app
  configuration → `com.ashaanvi.beanstalk`: APNs auth key `3ZU8P9DBAX`
  (Team `NDRF4GQ9KH`) in **both** Development and Production slots.
  The `.p8` lives in `~/Downloads/AuthKey_3ZU8P9DBAX.p8` (gitignored copies ok).
- The legacy `com.beanstalk.vtrading` Firebase app is unused — don't configure
  against it.
- Server sends via firebase-admin with `FIREBASE_*` Fly secrets;
  `apns-topic` = `com.ashaanvi.beanstalk` (default in
  `notifications.controller.js`, override with `IOS_BUNDLE_ID`).
- Token registry self-cleans on invalid-token FCM errors. Note:
  `third-party-auth-error` is NOT a token error and is not cleaned — it means
  the APNs key/slot config regressed.

## Debug scaffolding — removed

The temporary unauthenticated `debug-report` endpoint, the `debug-tokens`
endpoint (API branch `temp/push-debug-endpoints`) and the app's DIAG
phone-home reporting were removed after verification; `main` is deployed
without them. The status line in Profile → Settings remains — it's the
permanent, user-visible diagnostic.

## Handy test recipe

```bash
B=https://beanstalk-api.fly.dev
TOK=$(curl -s -X POST $B/api/auth/login -H 'Content-Type: application/json' \
  -d '{"email":"<email>","password":"<password>"}' | python3 -c 'import sys,json;print(json.load(sys.stdin)["token"])')
curl -s -X POST $B/api/notifications/test -H "Authorization: Bearer $TOK" \
  -H 'Content-Type: application/json' -d '{}'   # push to your own device(s)
```

Lock the phone first — a foreground app hides the banner. If a send fails with
`third-party-auth-error`, re-check the Production key slot in Firebase.
Android remains untested on-device (same server path; needs its own test).
