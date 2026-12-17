# Reset evidence and prediction

Quota graphs distinguish three kinds of information:

- **Reported reset:** a dashed vertical rule at a deadline actually returned by the provider. A passed deadline does not prove a refill.
- **Usage dropped:** a teal tick at the first lower reading, with the interval between the two readings shaded. Its cause and exact time remain unknown. Earlier account readings remain separate; unidentified provider history cannot establish an account refill.
- **Personal outlook:** supported cadence compared with the reported deadline. It shows estimated quota left at reset, a possible gap between exhaustion and reset, or the end of the supported forecast. Remaining pace is quota percentage points divided by remaining hours, a budget reference rather than a measured token rate.

Hover or use arrow keys on a graph to inspect markers. The Resets and Outlook controls open on hover and pin on click. These contextual graph controls remain popovers at every density; expanded calendar and provider details keep their existing layout.

All-plans sparklines use the same reset evidence for their selected limit. Reset markers are display-only: no implied refill is added to combined capacity, quota balances, forecast training, or alerts. Existing freshness, identity, and coverage requirements remain in force.

## Public predictors reviewed, September 2026

[CodexBar](https://github.com/steipete/CodexBar/blob/913e5615546813e58359e6a8f9967842caa04a7e/Sources/CodexBarCore/UsagePace.swift) and [CodexResets](https://github.com/maximpri/CodexResets/blob/c27d8f12b2d3cf612ba54772d304f942db385ba3/src/report.mjs) compare personal consumption with reset deadlines. AI Meter adopts the useful presentation: sustainable pace, exhaustion versus reset, and explicit evidence requirements. It retains its own covered-history model and does not import probability or confidence labels from these projects.

[Reset Tracker](https://codexresettracker.com/#faq) predicts discretionary global resets using recent inter-event gaps and a memoryless assumption. Its Atom feed mixes reset and credit announcements, and entry publication timestamps can be ingestion times rather than event occurrence times. AI Meter links to the predictor instead of deriving odds from this incomplete feed.

[Reset Observatory](https://github.com/gussuri/codex-reset-observatory#public-api) exposes public probabilities and feed health. Its target includes global resets and broad banked-credit grants. Its [published governance](https://github.com/gussuri/codex-reset-observatory/blob/bdbca7e91449421ce456c7af350bc5ff1957abcd/docs/probability/published-model-governance.md) records manual adoption and an unmet prospective evaluation gate. AI Meter links to the source and keeps these community estimates separate from personal schedules and available credits.

No external predictor is polled in the background. Source pages open only when selected. No third-party model code or event dataset was copied.
