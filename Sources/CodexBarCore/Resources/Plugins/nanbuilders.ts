type NanBuildersModelQuota = {
  model?: unknown;
  cap?: unknown;
  tokensUsed?: unknown;
  creditTokens?: unknown;
  periodEnd?: unknown;
  windowHours?: unknown;
};

type NanBuildersQuotaPayload = {
  periodStart?: unknown;
  models?: unknown;
};

type NanBuildersParsedQuota = {
  model: string;
  cap: number;
  tokensUsed: number;
  creditTokens: number | null;
  periodEnd: string | null;
  windowHours: number | null;
};

// The dashboard session travels only through the native adapter's transport: it selects the
// credential, filters cookies per request path and expiry, refuses redirects, and caches the
// session after a successful quota response. This script owns the HTTP requests and parsing.
defineProvider({
  id: "nanbuilders",
  name: "NaN Builders",
  endpoints: ["https://cloud-api.nan.builders"],
  settings: [],

  async fetchUsage(ctx) {
    const apiOrigin = "https://cloud-api.nan.builders";
    const dashboardOrigin = "https://cloud.nan.builders";
    // Rolling tiers use short windows (4 hours today); a window past one leap year is not a quota window.
    const maximumWindowHours = 366 * 24;
    const headers = {
      Origin: dashboardOrigin,
      Referer: `${dashboardOrigin}/dashboard`,
      "User-Agent":
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36",
    };

    function errorMessage(error: unknown): string {
      return (error as Error)?.message || String(error);
    }

    function parseFailure(detail: string): Error {
      return ctx.fail.parseFailure(`Could not parse NaN Builders usage: ${detail}`);
    }

    function wholeNumber(value: unknown, field: string): number {
      if (typeof value !== "number" || !Number.isSafeInteger(value)) {
        throw parseFailure(`${field} must be a whole number`);
      }
      return value;
    }

    function optionalWholeNumber(value: unknown, field: string): number | null {
      if (value === null || value === undefined) return null;
      return wholeNumber(value, field);
    }

    function optionalString(value: unknown, field: string): string | null {
      if (value === null || value === undefined) return null;
      if (typeof value !== "string") throw parseFailure(`${field} must be a string`);
      return value;
    }

    // Validates the window before it is projected to minutes: only a positive whole number of hours
    // up to one leap year is a rolling window; anything else fails the quota visibly.
    function windowHours(value: unknown, model: string): number | null {
      if (value === null || value === undefined) return null;
      if (typeof value !== "number" || !Number.isSafeInteger(value) || value <= 0 || value > maximumWindowHours) {
        throw parseFailure(
          `windowHours for ${model} must be a whole number of hours from 1 through ${maximumWindowHours}`,
        );
      }
      return value;
    }

    function parseQuota(bodyText: string): { periodStart: string; models: NanBuildersParsedQuota[] } {
      let payload: NanBuildersQuotaPayload;
      try {
        payload = JSON.parse(bodyText) as NanBuildersQuotaPayload;
      } catch (error) {
        void error;
        throw parseFailure("response was not valid JSON");
      }
      if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
        throw parseFailure("expected an object");
      }
      if (typeof payload.periodStart !== "string") throw parseFailure("periodStart must be a string");
      if (!Array.isArray(payload.models)) throw parseFailure("models must be an array");
      const models = payload.models.map((raw: unknown, index: number) => {
        if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
          throw parseFailure(`models[${index}] must be an object`);
        }
        const entry = raw as NanBuildersModelQuota;
        if (typeof entry.model !== "string" || entry.model.trim() === "") {
          throw parseFailure(`models[${index}].model must be a non-empty string`);
        }
        const model = entry.model.trim();
        return {
          model,
          cap: wholeNumber(entry.cap, `cap for ${model}`),
          tokensUsed: wholeNumber(entry.tokensUsed, `tokensUsed for ${model}`),
          creditTokens: optionalWholeNumber(entry.creditTokens, `creditTokens for ${model}`),
          periodEnd: optionalString(entry.periodEnd, `periodEnd for ${model}`),
          windowHours: windowHours(entry.windowHours, model),
        };
      });
      return { periodStart: payload.periodStart, models };
    }

    // Billing is best effort and only decides premium entitlement: true, false, or unknown (null).
    async function premiumEntitlement(): Promise<boolean | null> {
      let response: CodexBarHTTPTextResponse;
      try {
        response = await ctx.http.get(`${apiOrigin}/api/billing`, { headers });
      } catch (error) {
        ctx.log(`NaN Builders billing unavailable (non-fatal): ${errorMessage(error)}`);
        return null;
      }
      if (response.status !== 200) {
        ctx.log(`NaN Builders billing unavailable (non-fatal): HTTP ${response.status}`);
        return null;
      }
      try {
        const payload = JSON.parse(response.bodyText) as { subscription?: { premium?: unknown } | null };
        const premium = payload?.subscription?.premium;
        return typeof premium === "boolean" ? premium : null;
      } catch (error) {
        void error;
        ctx.log("Could not parse optional NaN Builders billing; premium entitlement is unknown.");
        return null;
      }
    }

    function nextMonthStart(periodStart: string): Date | undefined {
      const match = /^(\d{4})-(\d{2})-(\d{2})/.exec(periodStart);
      if (!match) return undefined;
      const year = Number(match[1]);
      const month = Number(match[2]);
      const day = Number(match[3]);
      if (month < 1 || month > 12 || day < 1 || day > 31) return undefined;
      // Date.UTC takes a zero-based month, so the one-based month is already the next month.
      return ctx.date.unixMillis(Date.UTC(year, month, 1));
    }

    function resetDate(periodEnd: string | null, fallback: Date | undefined): Date | undefined {
      if (periodEnd === null) return fallback;
      try {
        return ctx.date.iso(periodEnd);
      } catch (error) {
        void error;
        return fallback;
      }
    }

    function tokens(value: number): string {
      return ctx.format.number(value, { maximumFractionDigits: 0 });
    }

    let quotaResponse: CodexBarHTTPTextResponse;
    try {
      quotaResponse = await ctx.http.get(`${apiOrigin}/api/usage/quota`, { headers });
    } catch (error) {
      throw ctx.fail.networkFailure(`NaN Builders network error: ${errorMessage(error)}`);
    }
    const status = quotaResponse.status;
    if ((status >= 300 && status < 400) || status === 401 || status === 403) {
      throw ctx.fail.authenticationExpired(
        "NaN Builders dashboard session expired. Sign in again at cloud.nan.builders.",
      );
    }
    if (status === 429) {
      throw ctx.fail.rateLimited("NaN Builders rate limit exceeded. Usage will refresh on the next cycle.");
    }
    if (status >= 500) {
      throw ctx.fail.providerUnavailable(`NaN Builders dashboard API returned HTTP ${status}.`);
    }
    if (status !== 200) {
      throw ctx.fail.apiFailure(`NaN Builders dashboard API returned HTTP ${status}.`);
    }

    const quota = parseQuota(quotaResponse.bodyText);
    const premium = await premiumEntitlement();
    const fallbackReset = nextMonthStart(quota.periodStart);

    const metered = quota.models
      // Rolling-window tiers are premium: the dashboard marks them "NOT IN YOUR PLAN" otherwise, so they
      // show only when billing confirms a premium subscription, never when entitlement is unknown.
      .filter((entry) => entry.windowHours === null || premium === true)
      // A non-positive cap is unlimited and has no meaningful percentage.
      .filter((entry) => entry.cap > 0)
      .map((entry) => ({ entry, percent: Math.min(100, Math.max(0, (entry.tokensUsed / entry.cap) * 100)) }))
      .sort((lhs, rhs) => {
        if (lhs.percent !== rhs.percent) return rhs.percent - lhs.percent;
        const left = lhs.entry.model.toLowerCase();
        const right = rhs.entry.model.toLowerCase();
        return left < right ? -1 : left > right ? 1 : 0;
      });

    const windows = metered.map(({ entry, percent }) => {
      let detail = `${entry.model} · ${tokens(entry.tokensUsed)} / ${tokens(entry.cap)} tokens`;
      if (entry.creditTokens !== null && entry.creditTokens > 0) {
        detail += ` · ${tokens(entry.creditTokens)} credit-funded`;
      }
      const window: CodexBarRateWindow = {
        usedPercent: percent,
        resetsAt: resetDate(entry.periodEnd, fallbackReset),
        resetDescription: detail,
      };
      if (entry.windowHours !== null) window.windowMinutes = entry.windowHours * 60;
      return { id: `nanbuilders-${entry.model}`, title: entry.model, window };
    });

    const extraWindows = windows.slice(1);
    return {
      primary: windows.length > 0 ? windows[0].window : undefined,
      extraWindows: extraWindows.length > 0 ? extraWindows : undefined,
      identity: { loginMethod: "Dashboard session" },
      dataConfidence: "exact",
    };
  },
});
