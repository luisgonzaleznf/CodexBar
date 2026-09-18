---
summary: "NaN Builders provider notes: dashboard-session setup, monthly model quotas, and the credential boundary."
read_when:
  - Adding or modifying the NaN Builders provider
  - Debugging NaN Builders dashboard authentication or quota parsing
  - Updating NaN Builders monthly quota or premium tier display
---

# NaN Builders Provider

CodexBar reads the usage data shown by the [NaN Builders](https://nan.builders) community dashboard at
[cloud.nan.builders](https://cloud.nan.builders). NaN Builders is a paid membership that serves open-weight models
under per-model monthly token allowances; it is operated by Helmcode S.L. Its inference API keys do not expose account
quota, so the provider authenticates with the user's dashboard session instead of an inference key.

Helmcode's enterprise tenant (`cloud.helmcode.com`) is not supported.

## Features

- Per-model monthly token allowances from the dashboard quota response.
- The capped model with the highest utilization as the primary usage window, with other capped models shown as named
  extra windows.
- Reset dates follow each model's `periodEnd`, falling back to the first day of the month after `periodStart`.
- Premium rolling-window tiers (GLM 5.3 premium) are shown only when billing confirms a premium subscription.
- Provider identity remains NaN Builders-only and does not borrow account or plan data from another provider.

## Setup

1. Sign in to [cloud.nan.builders](https://cloud.nan.builders) in Chrome.
2. Open **Settings → Providers** and enable **NaN Builders**.
3. Leave **Cookie source** on **Automatic** and refresh NaN Builders from the app.

Automatic cookie import is Chrome-only and runs only on an explicit app refresh — never for background refreshes,
the CLI, or tests. After a validated refresh the dashboard session is persisted in the cookie cache as cookie records
with path and expiry metadata, so later automatic refreshes — including background refreshes and the bundled CLI —
reuse it without rereading the browser. If automatic import cannot find the active session, switch to **Manual** and
paste either the browser's `Cookie:` request header or a cURL capture from the NaN Builders dashboard. A cURL capture
from any other site is refused rather than sent to NaN Builders.

For CLI use, set the same value in `NAN_BUILDERS_COOKIE`:

```bash
NAN_BUILDERS_COOKIE='nan_session=...' codexbar usage --provider nanbuilders --source web
```

## How it works

The provider is split between a bundled JavaScript provider and a small native adapter.

- `Sources/CodexBarCore/Resources/Plugins/nanbuilders.ts` (transpiled to the committed `nanbuilders.js`) owns the
  HTTP requests and parsing: `GET https://cloud-api.nan.builders/api/usage/quota` (required) and
  `GET https://cloud-api.nan.builders/api/billing` (best-effort, premium entitlement only). Its manifest declares only
  the `cloud-api.nan.builders` origin, no settings, and no browser-cookie capability; the script never sees a cookie.
- `NanBuildersWebFetchStrategy` and `NanBuildersSessionTransport` own the credential:
  - **Selection.** Manual and `NAN_BUILDERS_COOKIE` credentials keep precedence and never read or write the cache.
    In Automatic mode the cached session is tried first, then (user-initiated app refresh only) each Chrome session.
  - **Final-I/O boundary.** The script runs over a transport bound to one candidate session. The transport refuses any
    request that is not HTTPS to `cloud-api.nan.builders` on the default port, replaces any script-supplied `Cookie`
    header, and builds the header per request URL from the session's cookie records, re-applying domain, path,
    secure, and expiry: a cookie scoped to `/api/usage` never reaches `/api/billing`, and an expired cookie is dropped.
    Requests go out through an ephemeral URLSession with no cookie storage that refuses every redirect, including a
    same-origin HTTPS redirect, so a 3xx surfaces to the script as a rejected session instead of being followed with
    the cookie attached.
  - **Validated caching.** An imported session is stored — only its NaN Builders cookie records, in a dedicated cache
    scope — after its quota response succeeds. No generic flat-header cookie reader can replay it.
  - **Rejection recovery.** A 401, 403, or refused redirect on the quota request rejects the session: a cached
    session is evicted before the next candidate is tried, so a rejected session is never replayed; an imported
    session is skipped. A non-credential failure (rate limit, 5xx, parse failure) stops immediately without caching.

With `--verbose` the CLI prints the boundary per request: host, path, and the cookie names sent, with expired,
path-excluded, and other-host cookies listed by name — never values.

The quota response provides `periodStart` and a `models` array. CodexBar maps each positive `cap` against
`tokensUsed`; `creditTokens` is included in the usage detail when present. Each model entry's own `periodEnd` drives
its reset date, falling back to the first day of the month after `periodStart`. Entries carrying a `windowHours`
rolling window belong to the premium tier. They are shown only when `/api/billing` reports `premium == true`; when
billing is unavailable, fails to parse, or omits the flag, they stay hidden, as the dashboard hides tiers that are not
in the plan. `windowHours` must be a whole number of hours from 1 through 8784 (one leap year) before it is projected
to minutes; any other value fails the quota visibly.

These are endpoints used by the current NaN Builders dashboard rather than a versioned public API. Quota parsing
therefore fails visibly if its required response changes. The billing lookup is best-effort so a billing surface
change cannot hide otherwise valid model quota.

## Troubleshooting

- **No dashboard session found:** sign in to cloud.nan.builders in Chrome, then trigger a manual refresh in CodexBar.
- **Session expired:** sign in again, or replace the manually configured Cookie header.
- **Premium tiers are missing:** they appear only when billing confirms a premium subscription; refresh later if the
  billing request failed.
- **The pasted capture is from another site:** copy the cURL capture from a `cloud.nan.builders` or
  `cloud-api.nan.builders` request.
