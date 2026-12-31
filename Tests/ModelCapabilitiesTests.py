import datetime
import json
import pathlib
import unittest


ROOT = pathlib.Path(__file__).resolve().parent.parent
ANTIGRAVITY_SOURCE = "https://www.antigravity.google/docs/models/"
AS_OF = "2026-10-29"
PRICES_AS_OF = "2026-12-31"
EFFORT_LADDER = ["low", "medium", "high", "xhigh", "max", "ultra"]
BASE_MODEL_FIELDS = {"id", "provider", "display", "aliases", "scores", "benchmarks", "notes", "confidence",
                     "routable", "evidence", "pricing", "availability", "reasoning_effort"}


class ModelCapabilitiesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.catalog = json.loads((ROOT / "docs/model-capabilities.json").read_text(encoding="utf-8"))
        cls.models = {model["id"]: model for model in cls.catalog["models"]}

    def test_platform_catalogs_are_identical_and_ids_are_unique(self):
        self.assertEqual((ROOT / "docs/model-capabilities.json").read_bytes(),
                         (ROOT / "windows/resources/model-capabilities.json").read_bytes())
        self.assertEqual(len(self.models), len(self.catalog["models"]))

    def test_current_ids_preserve_distinct_models_and_history(self):
        for model_id in ("gpt-6.1-sol", "gpt-6-sol", "gpt-6-astra", "gpt-6-luna",
                         "claude-opus-5-5", "claude-sonnet-5-5", "claude-opus-4-6",
                         "claude-sonnet-4-6", "claude-opus-5-5-antigravity",
                         "claude-sonnet-5-5-antigravity", "gpt-5.6-sol", "gemini-3.7-flash"):
            self.assertIn(model_id, self.models)
        for model in self.catalog["models"]:
            if model["id"] != "gpt-6.1-sol":
                self.assertFalse(any("gpt-6.1-sol" in alias.lower() for alias in model["aliases"]))
        self.assertEqual(self.models["gpt-6.1-sol"]["provider"], "codex")
        self.assertTrue(self.models["gpt-6-sol"].get("routable", True))
        for model_id in ("gpt-6.1-terra", "claude-mythos-5-1", "gemini-4-argon", "claude-haiku-5-5"):
            self.assertIn(model_id, self.models)
        self.assertEqual(self.models["gpt-6.1-terra"]["provider"], "codex")
        self.assertEqual(self.models["gemini-4-argon"]["provider"], "antigravity")
        self.assertIn("gemini-4-argon-medium", self.models["gemini-4-argon"]["aliases"])
        # Mythos is its own row now; Fable must not also claim its identity.
        self.assertNotIn("claude-mythos-5-1", self.models["claude-fable-5-1"]["aliases"])
        for model in self.catalog["models"]:
            for alias in model["aliases"]:
                owner = next((other for other in self.models if other.lower() == alias.lower()), model["id"])
                self.assertEqual(owner, model["id"], (model["id"], alias))

    def test_refreshed_rows_are_ranked_and_retired_rows_do_not_route(self):
        for model_id in ("gpt-6.1-sol", "gpt-6.1-terra", "claude-haiku-5-5", "gemini-4-argon"):
            model = self.models[model_id]
            self.assertNotEqual(model["confidence"], "unranked")
            self.assertEqual(set(model["scores"]), set(self.catalog["work_types"]))
            self.assertIsNot(model.get("routable", True), False)
            self.assertTrue(any(b.get("verified_at") == AS_OF and not key.startswith("price_")
                                for key, b in model["benchmarks"].items()), model_id)
        mythos = self.models["claude-mythos-5-1"]
        self.assertIs(mythos["routable"], False)
        self.assertIn("Trusted access only", mythos["evidence"]["context"])
        self.assertEqual(mythos["scores"], self.models["claude-fable-5-1"]["scores"])
        self.assertIs(self.models["claude-haiku-4-5"]["routable"], False)
        flash = self.models["gemini-3.8-flash"]
        self.assertEqual(flash["benchmarks"]["terminal_bench_4_0_vals_avg3"]["value"], 19.7)
        self.assertLess(flash["scores"]["agentic"], self.models["claude-haiku-5-5"]["scores"]["agentic"])

    def test_agentic_scores_follow_the_independent_terminal_bench_order(self):
        rows = [(m["benchmarks"]["terminal_bench_4_0_vals_avg3"]["value"], m["scores"]["agentic"], m["id"])
                for m in self.catalog["models"] if "terminal_bench_4_0_vals_avg3" in m.get("benchmarks", {})]
        self.assertGreaterEqual(len(rows), 11)
        for tb4, agentic, model_id in rows:
            expected = 96 - 0.7 * (65.15 - tb4)
            self.assertLessEqual(abs(agentic - expected), 2.5, model_id)
            b = self.models[model_id]["benchmarks"]["terminal_bench_4_0_vals_avg3"]
            self.assertEqual((b["source"], b["verified_at"]), ("https://www.vals.ai/benchmarks/terminal-bench-4", AS_OF))

    def test_unranked_entries_cannot_acquire_fabricated_scores(self):
        for model_id in ("claude-opus-5-5-antigravity", "claude-sonnet-5-5-antigravity"):
            model = self.models[model_id]
            self.assertEqual(model["confidence"], "unranked")
            self.assertEqual(model["scores"], {})
            self.assertIs(model["routable"], False)
            self.assertEqual(model["evidence"]["verified_at"], self.catalog["as_of"])
            self.assertTrue(model["evidence"]["context"])
            self.assertTrue(model["evidence"]["source"].startswith("https://"))
        for model in self.catalog["models"]:
            for work, score in model["scores"].items():
                self.assertIn(work, self.catalog["work_types"])
                self.assertIsInstance(score, (float, int))
                self.assertTrue(0 <= score <= 100)

    def test_antigravity_availability_is_provider_specific(self):
        for model in self.catalog["models"]:
            if model["provider"] == "antigravity":
                availability = model["availability"]
                self.assertEqual(availability["source"], ANTIGRAVITY_SOURCE)
                self.assertEqual(availability["verified_at"], "2026-11-04" if model["id"] in {"claude-opus-4-6", "claude-sonnet-4-6", "gpt-oss-120b", "gemini-4-argon"} else self.catalog["as_of"])
                self.assertIs(availability["requires_live_model_quota"], True)
                self.assertTrue(availability["eligible_plans"])
        for family in ("opus", "sonnet"):
            current = self.models[f"claude-{family}-5-5-antigravity"]
            self.assertEqual(current["provider"], "antigravity")
            self.assertIn(f"Claude {family.title()} 5.5 (thinking)", current["aliases"])
            self.assertEqual(current["availability"]["eligible_plans"], ["google_ai_pro", "google_ai_ultra", "enterprise"])
            self.assertIs(current["availability"]["pro_requires_non_trial"], True)
            historical = self.models[f"claude-{family}-4-6"]["availability"]
            self.assertNotIn("google_ai_ultra", historical["eligible_plans"])
            self.assertNotIn("enterprise", historical["eligible_plans"])
            self.assertEqual(historical["removal_date"], "2026-11-18")
        self.assertIs(self.models["gemini-3.7-flash"]["routable"], True)
        for model_id in ("gemini-3.1-pro", "gemini-3.6-flash", "gemini-3.7-flash"):
            self.assertEqual(self.models[model_id]["availability"]["eligible_plans"], ["enterprise"])
        argon = self.models["gemini-4-argon"]["availability"]
        self.assertEqual(argon["eligible_plans"], ["google_ai_pro", "google_ai_ultra", "enterprise"])
        self.assertIs(argon["pro_requires_non_trial"], False)
        self.assertIn("eligible premium device", argon["context"])

    def test_refresh_scope_and_benchmark_effort_are_explicit(self):
        self.assertEqual(self.catalog["as_of"], AS_OF)
        self.assertEqual(self.catalog["verification_scope"]["verified_at"], AS_OF)
        self.assertTrue(self.catalog["verification_scope"]["context"])
        opus = self.models["claude-opus-5-5"]["benchmarks"]
        self.assertNotIn("osworld_2_0_partial", opus)
        self.assertEqual(opus["osworld_2_1_partial"]["value"], 81.8)
        self.assertEqual(opus["terminal_bench_4_0"]["effort"], "xhigh")
        self.assertEqual(self.models["claude-sonnet-5-5"]["benchmarks"]["frontiercode_v1_1_max"]["effort"], "max")

    def test_every_price_is_dated_or_flagged_for_recheck(self):
        verified = self.catalog["pricing_verification"]["verified_at"]
        self.assertEqual(verified, PRICES_AS_OF)
        for model in self.catalog["models"]:
            for key, price in (model.get("benchmarks") or {}).items():
                if not key.startswith("price_usd_per_mtok_"):
                    continue
                self.assertTrue(price["source"].startswith("https://"), (model["id"], key))
                dated = price.get("verified_at")
                self.assertTrue((dated and _valid_day(dated) and dated <= verified) or price.get("recheck"), (model["id"], key))
        for model_id in ("gpt-6.1-terra", "claude-mythos-5-1", "gemini-4-argon"):
            for key, price in self.models[model_id]["benchmarks"].items():
                if key.startswith("price_usd_per_mtok_"):
                    self.assertEqual(price["verified_at"], AS_OF, (model_id, key))

    def test_extension_fields_are_declared_and_sourced(self):
        extensions = set(self.catalog["verification_scope"]["extension_fields"])
        self.assertEqual(extensions, {"context_window", "cost_per_task", "effort_sweep"})
        for model in self.catalog["models"]:
            self.assertLessEqual(set(model) - BASE_MODEL_FIELDS, extensions, model["id"])
            for key, entry in model.get("cost_per_task", {}).items():
                self.assertIsInstance(entry["usd_per_task"], (int, float))
                self.assertGreater(entry["usd_per_task"], 0, (model["id"], key))
                self.assertTrue(entry["source"].startswith("https://"), (model["id"], key))
                self.assertEqual(entry["verified_at"], "2026-11-04" if (model["id"], key) == ("gpt-6.1-terra", "vals_terminal_bench_4_0") else AS_OF)
                if key.startswith("aa_intelligence_index_v5_"):
                    self.assertEqual(entry["effort"], key.removeprefix("aa_intelligence_index_v5_"))
                if "effort" in entry:
                    self.assertIn(entry["effort"], EFFORT_LADDER)
            for name, sweep in model.get("effort_sweep", {}).items():
                self.assertTrue(sweep["source"].startswith("https://"))
                self.assertEqual(sweep["verified_at"], AS_OF)
                efforts = [point["effort"] for point in sweep["points"]]
                self.assertGreater(len(efforts), 1, (model["id"], name))
                self.assertEqual(efforts, sorted(efforts, key=EFFORT_LADDER.index), (model["id"], name))
                for point in sweep["points"]:
                    self.assertTrue(0 <= point["score"] <= 100)
                    cost = point.get("usd_per_task", point.get("full_run_usd"))
                    self.assertGreater(cost, 0)
                    if name == "aa_intelligence_index_v5":
                        effort = point["effort"]
                        self.assertEqual(model["cost_per_task"][f"aa_intelligence_index_v5_{effort}"]["usd_per_task"],
                                         point["usd_per_task"])
                        self.assertEqual(model["benchmarks"][f"aa_intelligence_index_v5_{effort}"]["value"], point["score"])
        opus = self.models["claude-opus-5-5"]
        self.assertEqual(opus["cost_per_task"]["vals_terminal_bench_4_0"]["usd_per_task"], 13.2)
        self.assertEqual([p["usd_per_task"] for p in opus["effort_sweep"]["aa_intelligence_index_v5"]["points"]],
                         [0.98, 2.45, 3.46, 6.05, 10.04])

    def test_claude_prices_match_the_verified_pricing_page(self):
        def rates(model_id):
            benchmarks = self.models[model_id]["benchmarks"]
            return {key.removeprefix("price_usd_per_mtok_"): value["value"]
                    for key, value in benchmarks.items() if key.startswith("price_usd_per_mtok_")}
        self.assertEqual(rates("claude-haiku-5-5"), {
            "input_min": 0.1, "input_max": 0.5, "output_min": 0.5, "output_max": 2.5,
            "cache_read_min": 0.01, "cache_read_max": 0.05, "cache_write_min": 0.125, "cache_write_max": 1})
        self.assertEqual(rates("claude-mythos-5-1"), rates("claude-fable-5-1"))
        self.assertEqual(rates("claude-sonnet-5-5")["cache_read"], 0.1)
        self.assertEqual(rates("claude-fable-5-1"),
                         {"input": 10, "output": 50, "cache_read": 0.25, "cache_write_min": 12.5, "cache_write_max": 20})
        for model_id in ("claude-opus-5-5", "claude-opus-5-5-antigravity"):
            self.assertEqual(rates(model_id),
                             {"input": 4, "output": 20, "cache_read": 0.2, "cache_write_min": 5, "cache_write_max": 8})

    def test_new_claude_rows_are_priced_from_the_page_and_unranked(self):
        expected = {"claude-opus-5-6": (4, 20, 0.2, 5, 8), "claude-sonnet-5-6": (2, 10, 0.1, 2.5, 4),
                    "claude-fable-5-2": (8, 40, 0.2, 10, 16), "claude-mythos-5-2": (8, 40, 0.2, 10, 16)}
        kinds = ("input", "output", "cache_read", "cache_write_min", "cache_write_max")
        for model_id, rates in expected.items():
            model = self.models[model_id]
            prices = [model["benchmarks"][f"price_usd_per_mtok_{kind}"] for kind in kinds]
            self.assertEqual(tuple(price["value"] for price in prices), rates, model_id)
            for item in prices + [model["pricing"]]:
                self.assertEqual((item["source"], item["verified_at"]),
                                 ("https://platform.claude.com/docs/en/about-claude/pricing", PRICES_AS_OF), model_id)
            self.assertEqual((model["scores"], model["confidence"], model["routable"]), ({}, "unranked", False), model_id)

    def test_grok_fast_variants_do_not_share_the_standard_price(self):
        for version in ("4.7", "4.6"):
            fast = self.models[f"grok-{version}-fast"]
            self.assertEqual(fast["aliases"], [f"cursor-grok-{version}-high-fast", f"cursor-grok-{version}-xhigh-fast"])
            self.assertFalse(any("fast" in alias for alias in self.models[f"grok-{version}"]["aliases"]))
            self.assertFalse(any(key.startswith("price_usd_per_mtok_") for key in fast["benchmarks"]))
            self.assertTrue(fast["pricing"]["unavailable_reason"])
            self.assertEqual((fast["scores"], fast["confidence"], fast["routable"]), ({}, "unranked", False))

    def test_previous_bundle_is_a_recognized_baseline(self):
        baseline = json.loads((ROOT / "docs/catalog-baselines/2026-10-04.json").read_text(encoding="utf-8"))
        self.assertEqual(baseline["as_of"], "2026-10-04")
        self.assertNotIn("pricing_verification", baseline)
        previous = json.loads((ROOT / "docs/catalog-baselines/2026-10-24.json").read_text(encoding="utf-8"))
        self.assertEqual((previous["as_of"], previous["pricing_verification"]["verified_at"]), ("2026-10-04", "2026-10-24"))
        outgoing = json.loads((ROOT / "docs/catalog-baselines/2026-11-04.json").read_text(encoding="utf-8"))
        self.assertEqual((outgoing["as_of"], outgoing["pricing_verification"]["verified_at"]), (AS_OF, AS_OF))
        names = sorted(path.stem for path in (ROOT / "docs/catalog-baselines").glob("*.json"))
        for source in ("Sources/Routing.swift", "Tests/ProviderTests.swift", "windows/src/routing.rs"):
            text = (ROOT / source).read_text(encoding="utf-8")
            for name in names:
                self.assertTrue(name in text, (source, name))

    def test_capability_refresh_keeps_every_previous_row_and_its_prices(self):
        rows = [model for name in ("2026-10-24", "2026-11-04") for model in
                json.loads((ROOT / f"docs/catalog-baselines/{name}.json").read_text(encoding="utf-8"))["models"]]
        for before in rows:
            after = self.models[before["id"]]
            prices = lambda model: {k: v for k, v in model.get("benchmarks", {}).items() if k.startswith("price_usd_per_mtok_")}
            self.assertEqual(prices(before), prices(after), before["id"])
            without_breaks = lambda model: {k: v for k, v in (model.get("pricing") or {}).items() if k != "breaks"}
            self.assertEqual(without_breaks(before), without_breaks(after), before["id"])

    def test_every_ranked_model_has_a_sourced_context_window(self):
        for model in self.catalog["models"]:
            window = model["context_window"]
            ranked = model.get("routable", True) is not False and model["confidence"] != "unranked"
            api_priced = (model.get("pricing") or {}).get("basis") == "standard_api_equivalent"
            if window["api_tokens"] is None:
                self.assertTrue(window["unavailable_reason"], model["id"])
                self.assertFalse(ranked and api_priced, f"{model['id']} is ranked and API-priced but has no API window")
            else:
                self.assertIsInstance(window["api_tokens"], int)
                self.assertGreater(window["api_tokens"], 0, model["id"])
                self.assertTrue(window["source"].startswith("https://"), model["id"])
            for harness, entry in window.get("harness_tokens", {}).items():
                self.assertGreater(entry["tokens"], 0, (model["id"], harness))
                self.assertTrue(entry.get("source", "").startswith("https://") or entry.get("observed_from"),
                                (model["id"], harness))
        codex = lambda model_id: self.models[model_id]["context_window"]["harness_tokens"]["codex"]["tokens"]
        self.assertEqual([codex(m) for m in ("gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-astra", "gpt-6-luna")],
                         [500000, 500000, 272000, 272000])
        self.assertEqual(self.models["gpt-6.1-sol"]["context_window"]["api_tokens"], 1050000)
        self.assertEqual(self.models["claude-haiku-4-5"]["context_window"]["api_tokens"], 200000)
        self.assertEqual(self.models["gemini-4-argon"]["context_window"]["api_tokens"], 1000000)

    def test_price_breaks_are_sourced_thresholds(self):
        allowed = {"basis", "source", "verified_at", "context", "effective_from", "effective_to", "guaranteed_through",
                   "unavailable_reason", "periods"} | set(self.catalog["verification_scope"]["pricing_extension_fields"])
        for model in self.catalog["models"]:
            pricing = model.get("pricing") or {}
            self.assertLessEqual(set(pricing), allowed, model["id"])
            for item in pricing.get("breaks", []):
                self.assertIn(item["comparison"], ("gt", "gte"))
                self.assertGreater(item["threshold_prompt_tokens"], 0)
                self.assertTrue(item["source"].startswith("https://"))
                self.assertEqual(item["verified_at"], AS_OF)
                self.assertTrue(item.get("multipliers") or item.get("rates"), model["id"])
                self.assertTrue(all(v > 1 for v in item.get("multipliers", {}).values()), model["id"])
                self.assertTrue(all(v > 0 for v in item.get("rates", {}).values()), model["id"])
        brk = lambda model_id: self.models[model_id]["pricing"]["breaks"][0]
        self.assertEqual((brk("claude-haiku-5-5")["threshold_prompt_tokens"], brk("claude-haiku-5-5")["multipliers"]["input"]), (100000, 5))
        self.assertEqual((brk("gpt-6-astra")["threshold_prompt_tokens"], brk("gpt-6-astra")["multipliers"]["input"]), (272000, 2))
        self.assertEqual((brk("grok-4.7")["threshold_prompt_tokens"], brk("grok-4.7")["rates"]["input"]), (200000, 4))

    def test_internal_identifiers_do_not_borrow_api_prices(self):
        for model_id in ("codex-auto-review", "grok-bot-default", "grok-bot-automation", "grok-bot-cua"):
            self.assertFalse(any(k.startswith("price_usd_per_mtok_") for k in self.models[model_id].get("benchmarks", {})))

    def test_source_effective_boundaries_never_infer_a_start(self):
        for model in self.models.values():
            pricing = model.get("pricing", {})
            self.assertNotIn("effective_from", pricing)
            for period in pricing.get("periods", []):
                boundary = "2026-12-01" if model["id"] == "gemini-4-argon" else "2027-01-01"
                self.assertTrue(model["id"].startswith("gemini-3.") or model["id"] == "gemini-4-argon")
                self.assertEqual(period["effective_from"], boundary)
                self.assertEqual(pricing["effective_to"], boundary)
        sol = self.models["gpt-5.6-sol"]
        self.assertEqual(sol["benchmarks"]["price_usd_per_mtok_input_min"]["value"], 4)
        self.assertEqual(sol["pricing"]["guaranteed_through"], "2026-11-21")
        self.assertNotIn("effective_to", sol["pricing"])
        self.assertEqual(self.models["composer-2.5"]["pricing"]["basis"], "cursor_additional_usage_equivalent")


def _valid_day(value):
    try:
        return datetime.date.fromisoformat(value).isoformat() == value
    except ValueError:
        return False


if __name__ == "__main__":
    unittest.main()
