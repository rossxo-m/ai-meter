# Subscription plan prices

The initial catalog was verified on 2026-10-09. A targeted 2026-10-24 refresh rechecked the OpenAI Pro tiers, Claude Pro/Team and Cursor current/legacy plan distinctions. On 2026-12-31 the Claude pricing page listed Max at $100 (5x Pro) and a separate Ultra plan at $200 (10x Pro per week), and no longer listed Max 20x. The app has no Claude Ultra price yet, so that plan shows no list price. Google dollar amounts did not render in the refresh environment and remain dated 2026-10-09; no new verification is claimed. Each app price entry retains its own verification date. Values are US USD list prices before tax. Monthly billing and annual monthly equivalents are separate; trials, promotions, usage credits, overage and negotiated prices are excluded. This is a dated catalog, not an invoice or a live pricing feed.

| Provider | Plan | Monthly billing | Annual monthly equivalent |
|---|---|---:|---:|
| OpenAI | Free | $0 | — |
| OpenAI | Go | $8 | — |
| OpenAI | Plus | $20 | — |
| OpenAI | Pro 100 / Codex Pro Lite | $100 | — |
| OpenAI | Pro 200 | $200 | — |
| OpenAI | Pro 500 | $500 | — |
| OpenAI | Business Standard | $25/seat | $20/seat |
| OpenAI | Business Premium | $125/seat | $100/seat |
| OpenAI | Enterprise / Edu | Custom | Custom |
| Claude | Free | $0 | — |
| Claude | Pro | $20 | $200/year divided by 12 ($16.67) |
| Claude | Max 5x | $100 | Monthly only |
| Claude | Max 20x (no longer listed) | $200 | Monthly only |
| Claude | Ultra (not in the app yet) | $200 | Monthly only |
| Claude | Team Standard | $25/seat | $20/seat |
| Claude | Team Premium | $125/seat | $100/seat |
| Claude | Enterprise | Annual only | $20/seat plus API usage |
| Cursor (legacy) | Hobby | $0 | — |
| Cursor (legacy) | Pro | $20 | $16 |
| Cursor (legacy) | Pro+ | $60 | $48 |
| Cursor (legacy) | Ultra | $200 | $160 |
| Cursor (legacy) | Teams Standard | $40/user | $32/user |
| Cursor (legacy) | Teams Premium | $120/user | $96/user |
| Cursor / The X Subscription | Plus | $8 | $80/year divided by 12 ($6.67) |
| Cursor / The X Subscription | Premium | $30 | $300/year divided by 12 ($25) |
| Cursor / The X Subscription | Super | $100 | $1,000/year divided by 12 ($83.33) |
| Cursor / The X Subscription | Ultra | $200 | $2,000/year divided by 12 ($166.67) |
| Cursor / The X Subscription | Teams | $30, $100 or $200/seat | Seat-specific; unknown here |
| Cursor | Enterprise | Custom | Custom |
| Google / Antigravity | Individual | $0 | — |
| Google | AI Plus | $4.99 | Available; exact USD annual rate unverified |
| Google / Antigravity | AI Pro | $19.99 | $199.99/year divided by 12 ($16.67) |
| Google / Antigravity | AI Ultra 5x | $99.99 | Monthly only |
| Google / Antigravity | AI Ultra 20x | $199.99 | Monthly only |

OpenAI Go is $8/month in the US; region-specific prices differ. OpenAI Business requires at least two paid seats; Claude Team supports 2–150 members. Google bundles can be shared with up to five others and are not business seat prices. AI Plus is not an Antigravity paid quota upgrade. Antigravity business access is through eligible Gemini Enterprise plans; its published starting price is insufficient to establish one universal subscription price.

## Sources

- [OpenAI Go](https://openai.com/index/introducing-chatgpt-go/), [OpenAI Pro tiers](https://help.openai.com/en/articles/9793128-about-chatgpt-pro-tiers), [Plus / Codex](https://openai.com/codex/), [Business seats](https://help.openai.com/en/articles/8980713-sign-up-for-chatgpt-business).
- [Claude pricing](https://claude.com/pricing), [Max](https://support.claude.com/en/articles/11049741-what-is-the-max-plan), [Team](https://support.claude.com/en/articles/9267247-get-started-with-the-team-plan).
- [Cursor plan table](https://cursor.com/help/account-and-billing/pricing), [monthly/yearly pricing controls](https://cursor.com/pricing).
- [Google US AI plans](https://one.google.com/intl/en_us/about/google-ai-plans/), [Google One yearly plans](https://one.google.com/about/plans?hl=en-US), [Antigravity pricing](https://www.antigravity.google/pricing).

## App behavior

`PlanPricing` stores monthly and annual rates separately, with a per-entry verification date. Cursor Pro, Pro+ and Teams Standard/Premium identify legacy tiers. Plus, Premium and Super identify The X Subscription. Generic Cursor Ultra has a common $200 monthly rate but no single annual rate: generation is unreported. Explicit Legacy Ultra and X Ultra aliases distinguish those annual rates. Existing legacy subscribers keep their plan until switching or cancelling; a refresh date does not establish when their plan changed. Generic Teams and enterprise contracts remain unknown. A generic Max, Google Ultra, or unspecified team seat does not identify a price; enterprise/metered contracts remain unknown. Codex price aliases preserve the existing reported and cached plan labels while pricing Pro Lite at $100, Pro at $200 and Pro Max at $500, following [OpenAI's status-label mapping](https://github.com/openai/codex/blob/4bad6d78e9b50f9fa8bd941f1db012ed491ad2da/codex-rs/tui/src/subscription.rs).

Activity logs for Claude and Codex do not establish the account paying for their usage. Their API value remains available, but a combined history is not divided by one current subscription. Provider-reported Cursor cost stays separate from token equivalents. Historical activity is not divided by a currently reported plan price: billing frequency, promotions, past plan changes and historical account ownership are not established by that label. Missing priced usage never enters a comparison as zero. Cursor bonus multiples compare total usage value with its included usage allowance, which can differ from the subscription price; the label says “× included”.

API token prices live in the separate model capability catalog. Updating subscription prices does not update model token rates or convert API value into a bill.

## Model API prices

The 2026-10-24 primary-source audit updates `docs/model-capabilities.json` and its identical Windows resource. Capability `as_of`, scores and non-price benchmarks remain unchanged. Price benchmarks retain `value`, `source`, `verified_at`, `context` and any `recheck` note through decoding. Model `pricing` adds the equivalent-price basis and independently sourced effective bounds; `pricing_verification` describes the targeted audit. An unchanged previous bundled catalog is recognized by a complete baseline comparison; actual custom fields and explicit overrides preserve user ownership.

The default is **current published equivalent**: selected tokens are repriced using the currently applicable published rates. This is neither historical billed spend, a charge to a subscription, nor savings. Missing model/category rates stay unpriced. Composer 2.5 uses the explicitly identified **Cursor published additional-usage equivalent**, not a first-party API price. Internal `codex-auto-review`, `grok-bot-default` and `grok-bot-automation` have no established official exact-ID API price and are unpriced. OpenAI says ChatGPT-authenticated auto-review safety checks do not count toward plan usage; that does not establish an API-equivalent rate.

The audit corrects GPT-5.6 Sol from $5/$30 to its published $4/$20 short-context promotional input/output rates, and Gemini 3.6 Flash from $1.50/$7.50 to $0.75/$3.75. GPT-6.1 Sol keeps its published $0.10 cache-read minimum rather than borrowing GPT-6 Sol's $0.20 rate. Prices are USD per million tokens.

A `_min`/`_max` pair preserves uncertainty that aggregate logs cannot resolve:

- OpenAI Standard: prompts up to 272K input tokens use short-context rates; larger prompts double input/cache rates and multiply output by 1.5. Writes span 30-minute and 12-hour retention. The resulting GPT-6.1 Sol input/output/read/write ranges are $2–4/$10–15/$0.10–0.20/$2.50–10.
- Claude: cache writes span 5-minute and 1-hour retention. Haiku 5.5 also changes every rate when request prompt length exceeds 100,000 tokens, counting cache reads and writes. Other catalog Claude 4.6+ models use standard prices across their full context window.
- Grok 4.7/4.6 Standard: input/output/read range from $2/$6/$0.50 below 200K prompt tokens to $4/$12/$1 at or above the threshold. Cache writes have no published price.

These remain Standard/global equivalents. Fast/Ultrafast/Priority premiums, Batch/Flex discounts, regional modifiers, tool calls and cache-storage duration charges are separate and cannot be reconstructed from these aggregates.

## Effective periods and historical lookup

Model matching checks an exact canonical ID first, then an unambiguous exact alias, then a fallback with a valid Gregorian `-YYYYMMDD` or `-YYYY-MM-DD` suffix. An exact unpriced or dated ID cannot inherit another model's rates. Ambiguous aliases and invalid dates remain unpriced.

`ModelCapabilities.priceQuote(for:basis:on:)` separates `.currentPublished` from `.historicalPublished`, returns per-rate evidence, and supports ISO civil-day period selection. Windows transports the same metadata and selects it in `resolveModelPrice`. `price(for:)` remains the current-published compatibility API. Provider documentation establishes civil dates, not an exact time or timezone for the transition.

Historical lookup requires an explicitly sourced `effective_from`. Verification is an observation date and never supplies that start. Existing rates generally have unknown starts, so their historical lookup is unavailable. The catalog records only the documented Gemini boundary: 3.6, 3.7 and 3.8 Flash introductory input/output prices apply through December 31, 2026; $1.50/$7.50 applies from January 1, 2027. For 3.6/3.8 the read rate changes from $0.075 to $0.15. The baseline has exclusive `effective_to: 2027-01-01`; the subsequent period has `effective_from: 2027-01-01`. No introductory start is invented.

The 2026-10-29 capability refresh adds GPT-6.1 Terra (short/long-context ranges like GPT-6.1 Sol), Mythos 5.1 (Fable 5.1 rates) and Gemini 4 Argon, all verified 2026-10-29 against the OpenAI, Anthropic and Google pages. Gemini 4 Argon's $2/$10/$0.10 input/output/cache rates apply through November 30, 2026; $4/$20/$0.20 applies from December 1, 2026 (exclusive `effective_to: 2026-12-01`). Existing rows were cross-checked against the same pages, found unchanged, and keep their 2026-10-24 dates. The outgoing 2026-10-24 bundle is retained as a recognized baseline. `pricing.breaks` records sourced long-prompt thresholds for reference (Haiku 5.5 5x above 100,000 prompt tokens; OpenAI GPT-6.x/5.6 rows 2x input/cache and 1.5x output above 272K; Grok 4.6/4.7 $4/$1/$12 at 200k or more); repricing still uses the existing min/max ranges, so breaks change no computed value.

The 2026-12-31 price update adds Claude Opus 5.6, Sonnet 5.6, Fable 5.2 and Mythos 5.2 from the Anthropic pricing page. They are not rated yet, so they are priced but never recommended. The older Claude rows matched the same page and keep their dates. Cursor's fast Grok variants now have their own rows without a price, because their higher rate could not be confirmed at source; they no longer use the standard Grok price. `pricing_verification.verified_at` is 2026-12-31 and its context records that scope: OpenAI, Google, xAI and Cursor prices were not rechecked. The capability date stays 2026-10-29. The outgoing bundle is retained as the 2026-11-04 baseline.

GPT-5.6 Sol's `guaranteed_through: 2026-11-21` records the provider's “at least through” statement. It is not an expiry, and no subsequent rate is inferred. Overlapping or malformed price periods fail closed. Account switches and plan changes do not establish a new model price period.

Primary sources verified 2026-10-24: [OpenAI pricing](https://developers.openai.com/api/docs/pricing) (the [Markdown view](https://developers.openai.com/api/docs/pricing.md) includes collapsed model/context rows), [Anthropic pricing](https://platform.claude.com/docs/en/about-claude/pricing), [Google API pricing](https://ai.google.dev/gemini-api/docs/pricing), [Gemini 3.7 launch pricing and boundary](https://blog.google/innovation-and-ai/models-and-research/gemini-models/introducing-gemini-3-7-flash/), [xAI pricing](https://docs.x.ai/developers/pricing), [Cursor model prices](https://cursor.com/docs/models-and-pricing), and [OpenAI auto-review plan treatment](https://help.openai.com/en/articles/11369540-using-codex-with-your-chatgpt-plan).
