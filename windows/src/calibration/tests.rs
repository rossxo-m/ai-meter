use super::*;
use crate::model::{QuotaIdentity, Window};
use serde_json::{json, Value};
use uuid::Uuid;

const NOW: f64 = 1_800_000_000.0;

fn entry(id: &str, used: f64, reset: f64) -> Entry {
    Entry {
        id: id.into(),
        bucket_id: id.split('/').next().unwrap().into(),
        bucket_name: id.into(),
        window: Window::new(Some(used), Some(10_080), Some(reset), None),
    }
}

fn cursor_report(at: f64, used: f64) -> UsageReport {
    UsageReport {
        entries: vec![entry("cursor/plan", used, NOW + 10_000.0)],
        observed_at: Some(at),
        plan: Some("Exact plan".into()),
        quota_identity: Some(QuotaIdentity::Cursor("synthetic|user".into())),
        ..Default::default()
    }
}

fn source(at: f64, total: u64, generation: Uuid) -> Reading {
    Reading {
        scopes: BTreeMap::from([("cursor/plan".into(), Scope::All)]),
        counters: BTreeMap::from([(
            "cursor/plan".into(),
            Counter {
                total,
                observed_at: at,
                generation,
                basis: Basis::InputOutputTokens,
            },
        )]),
        ..Reading::default()
    }
}

fn train() -> (Learner, Binding, UsageReport, Uuid) {
    let mut learner = Learner::default();
    let generation = Uuid::new_v4();
    let binding =
        Binding::for_report(Provider::Cursor, &cursor_report(NOW, 0.0), None, None).unwrap();
    for step in 0..=3 {
        let at = NOW + step as f64 * 300.0;
        let report = cursor_report(at, step as f64 * 4.0);
        learner.observe(
            Provider::Cursor,
            &report,
            Some(&binding),
            &source(at, 1000 * step, generation),
            at,
        );
        let row = &learner.estimates(Provider::Cursor, &report, Some(&binding), at, false)[0];
        assert_eq!(row.observations, step as usize);
        assert_eq!(row.full_allowance, (step == 3).then_some(25_000.0));
    }
    (
        learner,
        binding,
        cursor_report(NOW + 900.0, 12.0),
        generation,
    )
}

#[test]
fn covered_full_estimate_survives_failure_and_restart_but_remaining_does_not() {
    let (mut learner, binding, report, _) = train();
    let now = NOW + 900.0;
    assert_eq!(
        learner.estimates(Provider::Cursor, &report, Some(&binding), now, false)[0]
            .remaining_allowance,
        Some(22_000.0)
    );
    learner.invalidate(Provider::Cursor);
    let failed = &learner.estimates(Provider::Cursor, &report, Some(&binding), now + 1.0, false)[0];
    assert_eq!(failed.full_allowance, Some(25_000.0));
    assert_eq!(failed.remaining_allowance, None);
    let path = std::env::temp_dir().join(format!("ai-meter-calibration-{}.json", Uuid::new_v4()));
    learner.save(&path).unwrap();
    let bytes = std::fs::read_to_string(&path).unwrap();
    for sensitive in [
        "synthetic|user",
        "Exact plan",
        "cursor/plan",
        "baseline",
        "generation",
    ] {
        assert!(!bytes.contains(sensitive));
    }
    let loaded = Learner::load(&path, now + 1.0).unwrap();
    assert_eq!(
        loaded.estimates(Provider::Cursor, &report, Some(&binding), now + 1.0, false)[0]
            .full_allowance,
        Some(25_000.0)
    );
    assert_eq!(
        loaded.estimates(Provider::Cursor, &report, Some(&binding), now + 1.0, false)[0]
            .remaining_allowance,
        None
    );
    assert_eq!(
        loaded.estimates(
            Provider::Cursor,
            &report,
            Some(&binding),
            now + LIFETIME,
            false
        )[0]
        .full_allowance,
        None
    );
    std::fs::remove_file(path).unwrap();
}

#[test]
fn clock_rollback_hides_and_preserves_durable_calibration() {
    let (mut learner, binding, _, generation) = train();
    let provider = Provider::Cursor;
    let latest = NOW + 1_200.0;
    let report = cursor_report(latest, 16.0);
    learner.observe(
        provider,
        &report,
        Some(&binding),
        &source(latest, 4000, generation),
        latest,
    );

    let path = std::env::temp_dir().join(format!("ai-meter-clock-{}.json", Uuid::new_v4()));
    learner.save(&path).unwrap();
    let saved = std::fs::read(&path).unwrap();
    let rolled_back = latest - 60.0;
    let mut reloaded = Learner::load(&path, rolled_back).unwrap();
    for state in [&mut learner, &mut reloaded] {
        // Three of four intervals already qualify at this time. The account is still hidden
        // because the latest saved quota receipt cannot yet be reconciled with the clock.
        let estimates = state.estimates(provider, &report, Some(&binding), rolled_back, false);
        assert_eq!(estimates[0].state, EstimateState::Unavailable);
        assert_eq!(estimates[0].full_allowance, None);
        assert_eq!(estimates[0].remaining_allowance, None);
        assert_eq!(estimates[0].observations, 0);

        let earlier_quota = cursor_report(rolled_back, 1.0);
        state.observe(
            provider,
            &earlier_quota,
            Some(&binding),
            &source(rolled_back, 3900, generation),
            rolled_back,
        );
        state.save(&path).unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), saved);
    }

    let restored = latest + 30.0;
    let mut restarted = Learner::load(&path, restored).unwrap();
    for state in [&mut learner, &mut restarted] {
        let restored_estimates =
            state.estimates(provider, &report, Some(&binding), restored, false);
        assert_eq!(restored_estimates[0].full_allowance, Some(25_000.0));
        assert_eq!(restored_estimates[0].remaining_allowance, None);

        let resumed_quota = cursor_report(restored, 20.0);
        state.observe(
            provider,
            &resumed_quota,
            Some(&binding),
            &source(restored, 5000, generation),
            restored,
        );
        let resumed = state.estimates(provider, &resumed_quota, Some(&binding), restored, false);
        assert_eq!(
            resumed[0].observations, 4,
            "the clock change invalidates the pending interval"
        );
        assert_eq!(resumed[0].remaining_allowance, Some(20_000.0));
    }
    std::fs::remove_file(path).unwrap();
}

#[test]
fn reset_gap_generation_and_peer_do_not_train_or_clear_prior_full_estimate() {
    let (mut learner, binding, _, generation) = train();
    let provider = Provider::Cursor;
    let at = NOW + 1200.0;
    let mut report = cursor_report(at, 1.0);
    report.entries[0].window.resets_at = Some(NOW + 20_000.0);
    learner.observe(
        provider,
        &report,
        Some(&binding),
        &source(at, 3001, generation),
        at,
    );
    assert_eq!(
        learner.estimates(provider, &report, Some(&binding), at, false)[0].observations,
        3
    );
    let at = at + MAX_GAP + 1.0;
    report.observed_at = Some(at);
    report.entries[0].window.used = Some(40.0);
    report.entries[0].window.reported_used = Some(40.0);
    learner.observe(
        provider,
        &report,
        Some(&binding),
        &source(at, 9000, generation),
        at,
    );
    assert_eq!(
        learner.estimates(provider, &report, Some(&binding), at, false)[0].observations,
        3
    );
    let at = at + 300.0;
    report.observed_at = Some(at);
    report.entries[0].window.used = Some(60.0);
    report.entries[0].window.reported_used = Some(60.0);
    learner.observe(
        provider,
        &report,
        Some(&binding),
        &source(at, 10000, Uuid::new_v4()),
        at,
    );
    assert_eq!(
        learner.estimates(provider, &report, Some(&binding), at, false)[0].observations,
        3
    );
    report.source_device = Some("synthetic peer".into());
    assert!(Binding::for_report(provider, &report, None, None).is_none());
    learner.observe(
        provider,
        &report,
        Some(&binding),
        &source(at, 10000, generation),
        at,
    );
    assert_eq!(
        learner.estimates(provider, &report, Some(&binding), at, false)[0].full_allowance,
        None
    );
    report.source_device = None;
    assert_eq!(
        learner.estimates(provider, &report, Some(&binding), at, false)[0].remaining_allowance,
        None
    );
}

#[test]
fn same_reset_quota_correction_clears_old_estimate_even_without_telemetry() {
    let (mut learner, binding, _, _) = train();
    let at = NOW + 1200.0;
    let report = cursor_report(at, 9.0);
    learner.observe(
        Provider::Cursor,
        &report,
        Some(&binding),
        &cursor::scoped(&report),
        at,
    );
    let rows = learner.estimates(Provider::Cursor, &report, Some(&binding), at, false);
    assert_eq!(rows[0].full_allowance, None);
    assert_eq!(rows[0].remaining_allowance, None);
    assert!(rows[0].reason.contains("corrected"));
}

#[test]
fn antigravity_combined_requires_all_weights_and_current_exact_windows() {
    let mut learner = Learner::default();
    let provider = Provider::Antigravity;
    let generation = Uuid::new_v4();
    let ids = ["antigravity/model-v2/A", "antigravity/model-v2/B"];
    let mut report = UsageReport {
        plan: Some("Exact plan".into()),
        quota_identity: Some(QuotaIdentity::Antigravity("synthetic@example.test".into())),
        ..Default::default()
    };
    let mapping = hash(&["exact-aliases"]).unwrap();
    let binding = Binding::for_report(provider, &report, None, Some(&mapping)).unwrap();
    for step in 0..=3 {
        let at = NOW + step as f64 * 300.0;
        report.entries = vec![
            entry(ids[0], 24.0 + 12.0 * step as f64, NOW + 10_000.0),
            entry(ids[1], 8.0 + 4.0 * step as f64, NOW + 20_000.0),
        ];
        report.observed_at = Some(at);
        let mut reading = antigravity::scoped(&report);
        reading.unavailable.clear();
        for (id, total) in ids.into_iter().zip([1200 * step, 1200 * step]) {
            reading.counters.insert(
                id.into(),
                Counter {
                    total,
                    observed_at: at,
                    generation,
                    basis: Basis::InputOutputTokens,
                },
            );
        }
        learner.observe(provider, &report, Some(&binding), &reading, at);
        let combined =
            combined_antigravity(&learner.estimates(provider, &report, Some(&binding), at, false));
        assert_eq!(combined.remaining_percent, (step == 3).then_some(70.0));
    }
    let combined = combined_antigravity(&learner.estimates(
        provider,
        &report,
        Some(&binding),
        NOW + 1600.0,
        false,
    ));
    assert_eq!(combined.calibrated_count, 2);
    assert_eq!(combined.remaining_percent, None);
}

fn payload(value: Value) -> Vec<u8> {
    serde_json::to_vec(&value).unwrap()
}

#[test]
fn cursor_event_metadata_is_prospective_complete_deduplicated_and_bracketed() {
    let mut reader = cursor::CursorCollector::default();
    let token = cursor::session_fingerprint(b"synthetic-token").unwrap();
    let first = cursor_report(NOW, 0.0);
    let r = reader.sample(
        &first,
        &token,
        NOW,
        |_| panic!("no history fetch"),
        || panic!("no bracket without events"),
    );
    assert_eq!(r.counters["cursor/plan"].total, 0);
    let at = NOW + 300.0;
    let second = cursor_report(at, 4.0);
    let make_row = |timestamp: f64| {
        json!({"timestamp": timestamp * 1000.0, "model": "synthetic",
        "kind": "USAGE_EVENT_KIND_INCLUDED_IN_PRO", "tokenUsage":{"inputTokens":"100","outputTokens":10,"totalCents":999}})
    };
    let event = make_row(at - 5.0);
    let r = reader.sample(
        &second,
        &token,
        at,
        |body| {
            assert_eq!(body["startDate"], format!("{:.0}", NOW * 1000.0));
            Ok(payload(
                json!({"totalUsageEventsCount": 2, "usageEventsDisplay": [make_row(NOW),event]}),
            ))
        },
        || Ok(second.clone()),
    );
    assert_eq!(r.counters["cursor/plan"].total, 110);
    let at = NOW + 600.0;
    let third = cursor_report(at, 8.0);
    let mut switched = third.clone();
    switched.quota_identity = Some(QuotaIdentity::Cursor("synthetic|switched".into()));
    let coverage =
        |reader: &mut cursor::CursorCollector, rows: Value, total: usize, after: UsageReport| {
            reader.sample(
                &third,
                &token,
                at,
                |_| {
                    Ok(payload(json!({
                        "totalUsageEventsCount": total, "usageEventsDisplay": rows
                    })))
                },
                || Ok(after),
            )
        };
    let duplicate = make_row(at - 1.0);
    assert!(coverage(
        &mut reader.clone(),
        json!([duplicate, duplicate]),
        2,
        third.clone()
    )
    .counters
    .is_empty());
    assert!(
        coverage(&mut reader.clone(), json!([duplicate]), 2, third.clone())
            .counters
            .is_empty()
    );
    assert!(
        coverage(&mut reader.clone(), json!([duplicate]), 1, switched)
            .counters
            .is_empty()
    );
    let mut outside = duplicate.clone();
    outside["kind"] = json!("USAGE_EVENT_KIND_ON_DEMAND");
    assert!(
        coverage(&mut reader.clone(), json!([outside]), 1, third.clone())
            .counters
            .is_empty()
    );
    let changed_session = cursor::session_fingerprint(b"new-synthetic-token").unwrap();
    let fresh = reader.sample(
        &third,
        &changed_session,
        at,
        |_| panic!("never read prior credential interval"),
        || panic!(),
    );
    assert_eq!(fresh.counters["cursor/plan"].total, 0);
}

fn ag_status(fraction: f64, alias: &str) -> Vec<u8> {
    payload(
        json!({"userStatus":{"email":"synthetic@example.test","planStatus":{"planInfo":{"planName":"Exact"}},
        "cascadeModelConfigData":{"clientModelConfigs":[{"label":"Synthetic High","modelOrAlias":{"model":alias},
            "quotaInfo":{"remainingFraction": fraction,"resetTime":crate::util::iso(NOW+10_000.0)}}]}}}),
    )
}

#[test]
fn antigravity_reads_only_metadata_and_requires_terminal_page_and_stable_bracket() {
    let mut collector = antigravity::AntigravityCollector::default();
    let status = ag_status(0.8, "MODEL_SYNTHETIC");
    let report = crate::antigravity::report(&status).unwrap();
    let (_, mapping, first) = collector.sample(&status, &report, NOW, |path, _| match path {
        antigravity::LIST_PATH => Ok(b"{}".to_vec()),
        crate::antigravity::PATH => Ok(status.clone()),
        _ => panic!("no retrospective metadata"),
    });
    assert!(mapping.is_some());
    assert_eq!(
        first.counters["antigravity/model-v2/Synthetic High"].total,
        0
    );
    let at = NOW + 300.0;
    let now = ag_status(0.76, "MODEL_SYNTHETIC");
    let report = crate::antigravity::report(&now).unwrap();
    let index = payload(
        json!({"trajectorySummaries":{"synthetic":{"trajectoryId":"another-opaque-id",
        "stepCount":1,"lastModifiedTime":crate::util::iso(at-5.0),"createdTime":crate::util::iso(NOW-10.0)}}}),
    );
    let generator = json!({"chatModel":{"model":"MODEL_SYNTHETIC",
        "usage":{"inputTokens":"99","outputTokens":1,"messageId":"raw-message-id","thinkingOutputTokens":999},
        "prompt":"discarded"},"executionId":"synthetic-join","stepIndices":[0]});
    let run =
        |collector: &mut antigravity::AntigravityCollector, final_status: &[u8], terminal: bool| {
            let mut metadata_calls = 0;
            let mut list_calls = 0;
            let result = collector.sample(&now, &report, at, |path, body| match path {
                antigravity::LIST_PATH => {
                    list_calls += 1;
                    Ok(index.clone())
                }
                antigravity::METADATA_PATH => {
                    assert_eq!(body["includeMessages"], false);
                    let offset = body["generatorMetadataOffset"].as_u64().unwrap();
                    metadata_calls += 1;
                    if terminal && offset > 0 {
                        Ok(b"{}".to_vec())
                    } else {
                        Ok(payload(json!({"generatorMetadata":[generator,generator]})))
                    }
                }
                antigravity::STEPS_PATH => {
                    assert_eq!(body["disableRehydration"], true);
                    Ok(payload(
                        json!({"steps":[{"metadata":{"executionId":"synthetic-join",
                        "finishedGeneratingAt":crate::util::iso(at-6.0)},"body":"discarded"}]}),
                    ))
                }
                crate::antigravity::PATH => Ok(final_status.to_vec()),
                _ => panic!("unrecognized RPC"),
            });
            (result, metadata_calls, list_calls)
        };
    let ((_, _, reading), pages, lists) = run(&mut collector.clone(), &now, true);
    assert_eq!(pages, 2);
    assert_eq!(lists, 2);
    assert_eq!(
        reading.counters["antigravity/model-v2/Synthetic High"].total,
        100
    );
    assert!(run(&mut collector.clone(), &now, false)
        .0
         .2
        .counters
        .is_empty());
    assert!(
        run(&mut collector, &ag_status(0.75, "MODEL_SYNTHETIC"), true)
            .0
             .2
            .counters
            .is_empty()
    );
}

fn attribute(key: &str, value: &str) -> Value {
    json!({"key":key,"value":{"stringValue":value}})
}
fn nano(at: f64) -> String {
    format!("{:.0}", at * 1_000_000_000.0)
}

fn codex_log(at: f64, model: &str, auth: &str, event: &str) -> Vec<u8> {
    payload(json!({"resourceLogs":[{"scopeLogs":[{"logRecords":[{
        "timeUnixNano":nano(at),"body":{"stringValue":"ignored"},"attributes":[
        attribute("auth_mode",auth),attribute("event.name","codex.sse_event"),attribute("event.kind",event),
        attribute("user.account_id","native-synthetic"),attribute("conversation.id","ignored-private-identifier"),
        attribute("model",model),attribute("event.timestamp",&crate::util::iso(at).replace("Z", ".000Z")),
        attribute("input_token_count","100"),attribute("output_token_count","20"),attribute("cached_token_count","40")]}]}]}]}))
}

#[test]
fn native_telemetry_only_counts_account_matched_cumulative_and_completed_usage() {
    use telemetry::{Signal, TelemetryStore};
    let mut store = TelemetryStore::default();
    let claude = Provider::Claude;
    let codex = Provider::Codex;
    let uuid = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
    let org = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
    let report = UsageReport {
        account_uuid: Some(uuid.into()),
        organization_uuid: Some(org.into()),
        entries: vec![entry("claude/five_hour", 10.0, NOW + 10000.0)],
        ..Default::default()
    };
    let metric = |at: f64, value: u64, customer: &str| {
        payload(json!({"resourceMetrics":[{"resource":{
        "attributes":[attribute("user.customer_type", customer)]},"scopeMetrics":[{"metrics":[{
        "name":"claude_code.token.usage","sum":{"aggregationTemporality":2,"isMonotonic":true,
        "dataPoints":[{"timeUnixNano":nano(at),"startTimeUnixNano":nano(NOW-100.0),"asInt":value.to_string(),
        "attributes":[attribute("user.account_uuid",uuid),attribute("organization.id",org),
        attribute("session.id","synthetic-session"),attribute("model","claude-sonnet-4-6"),
        attribute("type","input"),attribute("prompt","ignored")]}]}}]}]}]}))
    };
    let read = |store: &mut TelemetryStore, now| {
        store.reading(
            claude,
            &report,
            None,
            &telemetry::native_scopes(claude, &report),
            now,
        )
    };
    assert_eq!(
        store.ingest(&metric(NOW, 2000, "api"), Signal::Metrics, NOW),
        Ok(0)
    );
    assert_eq!(
        store.ingest(&metric(NOW, 2000, "claude_ai"), Signal::Metrics, NOW),
        Ok(1)
    );
    let baseline = read(&mut store, NOW).counters["claude/five_hour"].clone();
    assert_eq!(baseline.total, 0);
    assert_eq!(
        store.ingest(
            &metric(NOW + 60.0, 2300, "claude_ai"),
            Signal::Metrics,
            NOW + 60.0
        ),
        Ok(1)
    );
    let current = read(&mut store, NOW + 60.0).counters["claude/five_hour"].clone();
    assert_eq!(current.generation, baseline.generation);
    assert_eq!(current.total, 300);
    assert_eq!(
        store.ingest(
            &metric(NOW + 120.0, 100, "claude_ai"),
            Signal::Metrics,
            NOW + 120.0
        ),
        Ok(1)
    );
    assert_ne!(
        read(&mut store, NOW + 120.0).counters["claude/five_hour"].generation,
        current.generation
    );
    let log = |auth, event| codex_log(NOW, "synthetic-model", auth, event);
    assert_eq!(
        store.ingest(&log("api", "response.completed"), Signal::Logs, NOW),
        Ok(0)
    );
    assert_eq!(
        store.ingest(&log("chatgpt", "tool.called"), Signal::Logs, NOW),
        Ok(0)
    );
    assert_eq!(
        store.ingest(&log("chatgpt", "response.completed"), Signal::Logs, NOW),
        Ok(1)
    );
    assert_eq!(
        store.ingest(&log("chatgpt", "response.completed"), Signal::Logs, NOW),
        Ok(0)
    );
    let report = UsageReport {
        entries: vec![entry("codex/primary", 1.0, NOW + 10000.0)],
        ..Default::default()
    };
    let scopes = telemetry::native_scopes(codex, &report);
    assert!(store
        .reading(codex, &report, None, &scopes, NOW)
        .counters
        .is_empty());
    assert!(store
        .reading(codex, &report, Some("other-native-id"), &scopes, NOW)
        .counters
        .is_empty());
    let reading = store.reading(codex, &report, Some("native-synthetic"), &scopes, NOW);
    assert_eq!(reading.counters["codex/primary"].total, 80);
    assert_eq!(
        reading.counters["codex/primary"].basis,
        Basis::UncachedInputOutputTokens
    );
}

#[test]
fn delayed_usage_from_another_model_cannot_train_an_interval() {
    use telemetry::{Signal, TelemetryStore};
    let mut store = TelemetryStore::default();
    let mut learner = Learner::default();
    let provider = Provider::Codex;
    let native_id = Some("native-synthetic");
    let log = |at, model| codex_log(NOW + at, model, "chatgpt", "response.completed");
    let mut report = UsageReport {
        plan: Some("Exact plan".into()),
        entries: vec![entry("codex/primary", 1.0, NOW + 10_000.0)],
        observed_at: Some(NOW + 60.0),
        ..UsageReport::default()
    };
    let scopes = telemetry::native_scopes(provider, &report);
    let binding = Binding::for_report(provider, &report, native_id, None).unwrap();
    assert_eq!(
        store.ingest(&log(10.0, "model-b"), Signal::Logs, NOW + 10.0),
        Ok(1)
    );
    assert_eq!(
        store.ingest(&log(60.0, "model-a"), Signal::Logs, NOW + 60.0),
        Ok(1)
    );
    let before = store.reading(provider, &report, native_id, &scopes, NOW + 60.0);
    assert_eq!(before.counters["codex/primary"].total, 160);
    learner.observe(provider, &report, Some(&binding), &before, NOW + 60.0);

    // This export advances B, but its usage predates the already-published quota receipt.
    assert_eq!(
        store.ingest(&log(30.0, "model-b"), Signal::Logs, NOW + 90.0),
        Ok(1)
    );
    assert_eq!(
        store.ingest(&log(120.0, "model-a"), Signal::Logs, NOW + 120.0),
        Ok(1)
    );
    report.entries[0].window.used = Some(5.0);
    report.entries[0].window.reported_used = Some(5.0);
    report.observed_at = Some(NOW + 120.0);
    let after = store.reading(provider, &report, native_id, &scopes, NOW + 120.0);
    assert_eq!(after.counters["codex/primary"].total, 320);
    assert_ne!(
        after.counters["codex/primary"].generation,
        before.counters["codex/primary"].generation
    );
    learner.observe(provider, &report, Some(&binding), &after, NOW + 120.0);
    assert_eq!(
        learner.estimates(provider, &report, Some(&binding), NOW + 120.0, false)[0].observations,
        0
    );
}

#[test]
fn native_scope_has_no_display_alias_or_non_cli_surface_fallback() {
    use telemetry::claude_limit_scope;
    assert_eq!(
        claude_limit_scope(Some(
            &json!({"model":{"id":"claude-sonnet-4-6","display_name":"Sonnet"}})
        )),
        Scope::Model("claude-sonnet-4-6".into())
    );
    assert_eq!(
        claude_limit_scope(Some(&json!({"surface":{"id":"claude_code"}}))),
        Scope::All
    );
    for invalid in [
        json!({"model":{"id":"sonnet"}}),
        json!({"surface":"chat"}),
        json!({"something":"model"}),
    ] {
        assert!(matches!(
            claude_limit_scope(Some(&invalid)),
            Scope::Unsupported(_)
        ));
    }
}
