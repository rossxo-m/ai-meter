//! Local workload learning at the same accepted publication boundary as quota reads.
use super::*;
use crate::calibration::{self, Binding, Estimate, Learner};
use std::path::PathBuf;

#[derive(Default)]
pub(super) struct Runtime {
    pub live: AtomicBool,
    pub cursor: Mutex<(u64, calibration::cursor::CursorCollector)>,
    pub antigravity: Mutex<(u64, crate::antigravity::CalibrationSession)>,
    telemetry: Arc<Mutex<calibration::telemetry::TelemetryStore>>,
    server: Mutex<Option<calibration::receiver::NativeTelemetryServer>>,
    writer: Mutex<u64>,
    actions: Mutex<()>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use calibration::{Basis, Counter, Reading as TokenReading, Scope};

    #[test]
    fn wake_rejects_inflight_calibration_without_dropping_valid_quota() {
        let provider = Provider::Antigravity;
        let engine = Engine::new_for_test(test_state());
        let before = engine.lock().calibration_epoch(provider);
        let now = now_secs();
        let id = "antigravity/model-v2/Gemini Flash";
        let report = |at, used| UsageReport {
            plan: Some("Synthetic plan".into()), observed_at: Some(at),
            quota_identity: Some(QuotaIdentity::Antigravity("fixture@example.test".into())),
            entries: vec![Entry { id:id.into(), bucket_id:"antigravity".into(), bucket_name:"Antigravity".into(),
                window:Window::new(Some(used), None, Some(now+3600.0), Some("Gemini Flash".into())) }],
            calibration_mapping: Some("a".repeat(64)),
            calibration_reading: Some(TokenReading {
                scopes:BTreeMap::from([(id.into(),Scope::Model(id.into()))]),
                counters:BTreeMap::from([(id.into(),Counter {total:10,observed_at:at,
                    generation:uuid::Uuid::new_v4(),basis:Basis::InputOutputTokens})]),
                ..Default::default() }), ..Default::default()
        };
        let publish = |epoch, report| engine.publish_local_quota(provider, Ok(report), now,
            Some(epoch), None, |_, _| Err("Synthetic cache write failure".into()), || unreachable!());

        engine.invalidate_calibration_on_resume();
        assert!(!publish(before, report(now - 10.0, 10.0)));
        {
            let state = engine.lock();
            let live = state.meters[&provider].report.as_ref().unwrap();
            assert_eq!(live.entries[0].window.used, Some(10.0));
            assert!(live.calibration_reading.is_none());
            assert_eq!(state.plan_yield(provider, now)[0].state, calibration::EstimateState::Unavailable);
        }
        let after = engine.lock().calibration_epoch(provider);
        assert!(publish(after, report(now - 5.0, 20.0)));
        let state = engine.lock();
        assert!(state.meters[&provider].report.as_ref().unwrap().calibration_reading.is_some());
        let estimate = &state.plan_yield(provider, now_secs())[0];
        assert_eq!(estimate.state, calibration::EstimateState::Learning, "{}", estimate.reason);
    }

    #[test]
    fn failed_preference_save_revokes_only_the_disconnected_provider() {
        use calibration::telemetry::{IngestError, Signal};
        let mut state = test_state();
        state.settings.telemetry_providers = vec![Provider::Claude, Provider::Codex];
        state.settings.local_plan_telemetry = true;
        let engine = Engine::new_for_test(state);
        let epoch = engine.lock().calibration_epoch(Provider::Claude);
        let write_error = |_: &Settings| Err(std::io::Error::new(std::io::ErrorKind::PermissionDenied, "fixture"));
        assert!(engine.update_telemetry_consent(Provider::Claude, false, write_error).is_err());
        {
            let state = engine.lock();
            assert_eq!(state.settings.telemetry_providers, vec![Provider::Codex]);
            assert!(state.settings.local_plan_telemetry);
            assert!(state.telemetry_error.is_some());
            assert_ne!(state.calibration_epoch(Provider::Claude), epoch);
        }
        let now = now_secs();
        {
            let mut telemetry = engine.calibration_runtime.telemetry.lock().unwrap();
            assert_eq!(telemetry.ingest(br#"{"resourceMetrics":[]}"#, Signal::Metrics, now), Err(IngestError::Disabled));
            assert_eq!(telemetry.ingest(br#"{"resourceLogs":[]}"#, Signal::Logs, now), Ok(0));
        }
        let epoch = engine.lock().calibration_epoch(Provider::Claude);
        assert!(engine.update_telemetry_consent(Provider::Claude, true, write_error).is_err());
        let state = engine.lock();
        assert_eq!(state.settings.telemetry_providers, vec![Provider::Codex]);
        assert_eq!(state.calibration_epoch(Provider::Claude), epoch);
    }

    #[test]
    fn a_new_owner_in_the_same_claude_profile_invalidates_old_setup_controls() {
        let provider = Provider::Claude;
        let mut state = test_state();
        let mut selected = |account: &str| {
            let report = UsageReport { account_uuid: Some(account.into()),
                organization_uuid: Some("synthetic-org".into()), ..Default::default() };
            state.meters.insert(provider, Meter { report: Some(report.clone()), ..Default::default() });
            state.claude_logins = vec![ClaudeLogin {
                login: crate::claude::Login { dir: std::env::temp_dir().join("same-fixture-profile"), custom: true },
                identity: None, result: Ok(report), read_at: 0.0, headline: true,
            }].into();
            (state.telemetry_target(provider).unwrap(), state.telemetry_target_token(provider).unwrap())
        };
        let first = selected("account-a");
        let second = selected("account-b");
        assert_eq!(first.0, second.0);
        assert_ne!(first.1, second.1);
    }

    #[test]
    fn accepted_local_metadata_learns_but_failure_pause_and_identity_gap_hide_remaining() {
        let mut state = test_state();
        state.settings.enabled = Some(vec![Provider::Cursor]);
        let generation = uuid::Uuid::new_v4();
        let start = 1_800_000_000.0;
        let mut latest = UsageReport::default();
        for step in 0..=3 {
            let at = start + step as f64 * 300.0;
            latest = UsageReport { plan: Some("Synthetic plan".into()), observed_at: Some(at),
                quota_identity: Some(QuotaIdentity::Cursor("synthetic|owner".into())),
                entries: vec![Entry { id:"cursor/plan".into(), bucket_id:"cursor".into(), bucket_name:"Plan".into(),
                    window:Window::new(Some(step as f64 * 4.0), Some(10080), Some(start+10000.0), None) }],
                calibration_reading: Some(TokenReading {
                    scopes:BTreeMap::from([("cursor/plan".into(),Scope::All)]),
                    counters:BTreeMap::from([("cursor/plan".into(),Counter {total:step*1000,observed_at:at,generation,basis:Basis::InputOutputTokens})]),
                    ..Default::default() }), ..Default::default() };
            state.record_calibration(Provider::Cursor, Some(&latest), at);
        }
        let now = start+900.0;
        state.meters.insert(Provider::Cursor, Meter { report:Some(latest.clone()),updated_at:Some(now),..Default::default() });
        assert_eq!(state.plan_yield(Provider::Cursor,now)[0].remaining_allowance,Some(22000.0));
        state.meters.get_mut(&Provider::Cursor).unwrap().error=Some("Synthetic source failure".into());
        let failed=state.plan_yield(Provider::Cursor,now);
        assert_eq!(failed[0].full_allowance,Some(25000.0));
        assert_eq!(failed[0].remaining_allowance,None);
        state.meters.get_mut(&Provider::Cursor).unwrap().error=None;
        state.settings.calibration_paused.push(Provider::Cursor);
        assert_eq!(state.plan_yield(Provider::Cursor,now)[0].remaining_allowance,None);
        state.settings.calibration_paused.clear();
        state.observe_cursor_identity(Some(QuotaIdentity::Cursor("synthetic|owner".into())),now,1);
        state.meters.insert(Provider::Cursor,Meter {report:Some(latest),updated_at:Some(now),..Default::default()});
        assert_eq!(state.plan_yield(Provider::Cursor,now)[0].remaining_allowance,None,
            "a new identity context needs a new prospective baseline even if the account later matches");
    }
}

fn path() -> PathBuf { app_data_dir().join("plan-calibration-v1.json") }
fn token_path() -> PathBuf { app_data_dir().join("plan-telemetry-token") }

fn token(create: bool) -> Result<String, String> {
    match std::fs::read_to_string(token_path()) {
        Ok(value) if calibration::receiver::valid_token(&value) => Ok(value),
        Err(error) if create && error.kind() == std::io::ErrorKind::NotFound => {
            let value = format!("{}{}", uuid::Uuid::new_v4().simple(), uuid::Uuid::new_v4().simple());
            atomic_write(&token_path(), value.as_bytes()).map_err(|_| "Could not save the local telemetry token")?;
            Ok(value)
        }
        _ => Err("Local telemetry token unavailable; existing configuration was preserved".into()),
    }
}

impl Runtime {
    fn start(&self, create: bool, enabled: &[Provider]) -> Result<(String, bool), String> {
        let value = token(create)?;
        let mut server = self.server.lock().unwrap_or_else(|p| p.into_inner());
        let started = server.is_none();
        if started {
            {
                let mut telemetry = self.telemetry.lock().unwrap_or_else(|p| p.into_inner());
                for provider in [Provider::Claude, Provider::Codex] {
                    telemetry.set_provider_enabled(provider, enabled.contains(&provider));
                }
            }
            *server = Some(calibration::receiver::NativeTelemetryServer::start(&value, &self.telemetry)
                .map_err(|_| "Local telemetry listener unavailable on 127.0.0.1:4319")?);
        }
        Ok((value, started))
    }

    fn stop(&self) {
        self.server.lock().unwrap_or_else(|p| p.into_inner()).take();
    }

    fn reset_native(&self, provider: Provider) {
        if matches!(provider, Provider::Claude | Provider::Codex) {
            self.telemetry.lock().unwrap_or_else(|p| p.into_inner()).reset(provider);
        }
    }
}

impl State {
    pub(super) fn load_calibration(&mut self, now: f64) {
        match Learner::load(&path(), now) {
            Ok(learner) => self.calibration = Arc::new(learner),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {},
            Err(_) => self.calibration_storage_error = Some("Saved calibration could not be read; the existing file is preserved".into()),
        }
    }

    pub(super) fn calibration_epoch(&self, provider: Provider) -> u64 {
        self.calibration_epochs.get(&provider).copied().unwrap_or_default()
    }

    pub(super) fn invalidate_calibration(&mut self, provider: Provider) {
        let epoch = self.calibration_epochs.entry(provider).or_default();
        *epoch = epoch.wrapping_add(1);
        Arc::make_mut(&mut self.calibration).invalidate(provider);
    }

    pub(super) fn calibration_publication(&self, provider: Provider,
        result: Result<UsageReport, ReadError>, epoch: Option<u64>) -> (Result<UsageReport, ReadError>, bool) {
        let current = epoch == Some(self.calibration_epoch(provider));
        let result = result.map(|mut report| {
            if !current { report.calibration_reading = None; }
            report
        });
        (result, current)
    }

    pub(super) fn record_calibration(&mut self, provider: Provider, report: Option<&UsageReport>, now: f64) {
        let learner = Arc::make_mut(&mut self.calibration);
        if self.settings.calibration_paused.contains(&provider) {
            learner.invalidate(provider);
            return;
        }
        let Some(report) = report else { learner.invalidate(provider); return; };
        let binding = Binding::for_report(provider, report, report.native_account_id.as_deref(), report.calibration_mapping.as_deref());
        let reading = report.calibration_reading.clone().unwrap_or_default();
        if binding.is_some() {
            self.calibration_revision = self.calibration_revision.wrapping_add(1);
        }
        learner.observe(provider, report, binding.as_ref(), &reading, now);
    }

    pub(crate) fn plan_yield(&self, provider: Provider, now: f64) -> Vec<Estimate> {
        let Some(meter) = self.meters.get(&provider) else { return vec![]; };
        let Some(report) = &meter.report else { return vec![]; };
        if report.source_device.is_some() || report.quota_source.is_some() { return vec![]; }
        let mut report = report.clone();
        report.source_unavailable |= meter.stale(now) || meter.awaits_universal_reset();
        let binding = Binding::for_report(provider, &report, report.native_account_id.as_deref(), report.calibration_mapping.as_deref());
        self.calibration.estimates(provider, &report, binding.as_ref(), now, self.settings.calibration_paused.contains(&provider))
    }

    fn telemetry_target(&self, provider: Provider) -> Option<PathBuf> {
        if provider == Provider::Codex { return calibration::setup::default_path(provider); }
        if provider != Provider::Claude { return None; }
        let report = self.meters.get(&provider)?.report.as_ref()?;
        let owner = ClaudeOwner::new(report.account_uuid.as_deref(), report.organization_uuid.as_deref())?;
        self.claude_logins.iter().find(|row| row.headline && row.result.as_ref().is_ok_and(|candidate|
            candidate.source_device.is_none() && ClaudeOwner::new(candidate.account_uuid.as_deref(), candidate.organization_uuid.as_deref()) == Some(owner)))
            .map(|row| row.login.dir.join("settings.json"))
    }

    fn telemetry_target_token(&self, provider: Provider) -> Option<String> {
        let path = self.telemetry_target(provider)?;
        let report = self.meters.get(&provider).and_then(|meter| meter.report.as_ref());
        let owner = if provider == Provider::Claude {
            let report = report?;
            crate::burn::claude_series_key(ClaudeOwner::new(report.account_uuid.as_deref(), report.organization_uuid.as_deref())?)
        } else {
            report.and_then(|report| report.native_account_id.clone()).unwrap_or_default()
        };
        Some(crate::view::local_action_token("telemetry-target", &format!("{}:{owner}:{}", provider.id(), path.to_string_lossy())))
    }

    pub(crate) fn calibration_view(&self, now: f64) -> Value {
        let providers: Vec<_> = self.enabled().iter().map(|provider| {
            let estimates = self.plan_yield(*provider, now);
            let combined = (*provider == Provider::Antigravity).then(|| calibration::combined_antigravity(&estimates));
            json!({"id":provider.id(),"name":provider.name(),"paused":self.settings.calibration_paused.contains(provider),
                "connected":self.settings.telemetry_providers.contains(provider),
                "account": self.meters.get(provider).and_then(|meter| meter.report.as_ref()).and_then(|report| report.account.as_ref())
                    .map(|account| if self.settings.hide_emails { crate::util::mask_email(account) } else { account.clone() }),
                "estimates":estimates,"combined":combined,"target":self.telemetry_target_token(*provider),
                "native":matches!(provider,Provider::Claude|Provider::Codex)})
        }).collect();
        json!({"providers":providers,"telemetry_enabled":self.settings.local_plan_telemetry,
            "combined_headline":self.settings.antigravity_combined,"warning":self.calibration_storage_error,
            "telemetry_error":self.telemetry_error})
    }
}

impl Engine {
    pub(super) fn invalidate_calibration_on_resume(&self) {
        let mut state = self.lock();
        for provider in Provider::ALL {
            state.invalidate_calibration(provider);
            self.calibration_runtime.reset_native(provider);
        }
    }

    pub(super) fn attach_native_calibration(&self, provider: Provider, report: &mut UsageReport, epoch: Option<u64>) {
        if !matches!(provider, Provider::Claude | Provider::Codex) { return; }
        let state = self.lock();
        if !self.calibration_runtime.live.load(Ordering::Relaxed)
            || epoch != Some(state.calibration_epoch(provider))
            || !state.settings.telemetry_providers.contains(&provider)
            || state.settings.calibration_paused.contains(&provider) {
            report.calibration_reading = None;
            return;
        }
        let quota_at = *report.observed_at.get_or_insert_with(now_secs);
        let scopes = report.calibration_reading.as_ref().map(|reading| reading.scopes.clone())
            .filter(|scopes| !scopes.is_empty()).unwrap_or_else(|| calibration::telemetry::native_scopes(provider, report));
        report.calibration_reading = Some(self.calibration_runtime.telemetry.lock().unwrap_or_else(|p| p.into_inner())
            .reading(provider, report, report.native_account_id.as_deref(), &scopes, quota_at));
    }

    pub(super) fn start_calibration_receiver(&self) {
        self.calibration_runtime.live.store(true, Ordering::Relaxed);
        let _action = self.calibration_runtime.actions.lock().unwrap_or_else(|p| p.into_inner());
        let enabled = {
            let state = self.lock();
            if !state.settings.local_plan_telemetry { return; }
            state.settings.telemetry_providers.clone()
        };
        let error = self.calibration_runtime.start(false, &enabled).err();
        self.lock().telemetry_error = error;
    }

    pub(super) fn save_calibration(&self) {
        if !self.calibration_runtime.live.load(Ordering::Relaxed) { return; }
        let mut saved_revision = self.calibration_runtime.writer.lock().unwrap_or_else(|p| p.into_inner());
        let (learner, revision) = {
            let state = self.lock();
            if state.calibration_storage_error.is_some() || state.calibration_revision == *saved_revision {
                return;
            }
            (state.calibration.clone(), state.calibration_revision)
        };
        if learner.save(&path()).is_ok() {
            *saved_revision = revision;
        } else {
            self.lock().calibration_storage_error = Some("Could not save calibration; the previous saved estimates were preserved".into());
        }
    }

    /// Apply only the consent that was persisted, except that disconnect always revokes
    /// in-memory consent so an unwritable preference cannot leave ingestion running.
    fn update_telemetry_consent(&self, provider: Provider, connect: bool,
        save: impl FnOnce(&Settings) -> std::io::Result<()>) -> std::io::Result<()> {
        let mut state = self.lock();
        let mut settings = state.settings.clone();
        settings.telemetry_providers.retain(|p| *p != provider);
        if connect { settings.telemetry_providers.push(provider); }
        settings.local_plan_telemetry = !settings.telemetry_providers.is_empty();
        let saved = save(&settings);
        if saved.is_ok() || !connect {
            state.settings = settings;
            state.invalidate_calibration(provider);
            let mut telemetry = self.calibration_runtime.telemetry.lock().unwrap_or_else(|p| p.into_inner());
            telemetry.set_provider_enabled(provider, connect);
            telemetry.reset(provider);
            state.telemetry_error = saved.is_err().then(|| {
                "Telemetry is paused for this provider in this session. Its saved preference could not be changed.".into()
            });
        }
        saved
    }

    fn change_telemetry_connection(&self, provider: Provider, connect: bool, target: Option<&str>) -> Result<(), String> {
        let config = {
            let state = self.lock();
            if target.is_none() || state.telemetry_target_token(provider).as_deref() != target {
                return Err("The selected sign-in changed. Reopen calibration settings.".into());
            }
            state.telemetry_target(provider).ok_or("A verified local sign-in is required")?
        };
        let (token, started) = if connect {
            let enabled = self.lock().settings.telemetry_providers.clone();
            self.calibration_runtime.start(true, &enabled)?
        } else { (token(false)?, false) };
        let operation = if connect { calibration::setup::connect } else { calibration::setup::disconnect };
        let result = (|| {
            if provider == Provider::Claude {
                let capture = self.capture_claude_context(|| self.claude_context());
                self.lock().observe_claude_capture(capture);
            }
            if self.lock().telemetry_target_token(provider).as_deref() != target {
                return Err("The selected sign-in changed. Reopen calibration settings.".into());
            }
            operation(provider, &config, &token).map_err(|error| error.to_string())?;
            self.update_telemetry_consent(provider, connect, Settings::save_checked)
                .map_err(|_| if connect {
                    "The profile was configured, but AI Meter could not save its listener preference. Telemetry consent was unchanged.".into()
                } else {
                    "The profile was disconnected and telemetry is paused for this session. AI Meter could not save that preference for the next launch.".into()
                })
        })();
        if (connect && started && result.is_err()) || !self.lock().settings.local_plan_telemetry {
            self.calibration_runtime.stop();
        }
        result
    }

    /// Explicit panel actions only. A stale target cannot configure another sign-in.
    pub fn calibration_action(&self, provider: Provider, action: &str, target: Option<&str>) -> Result<(), String> {
        let _action = self.calibration_runtime.actions.lock().unwrap_or_else(|p| p.into_inner());
        if matches!(action, "connect" | "disconnect") {
            let result = self.change_telemetry_connection(provider, action == "connect", target);
            self.notify(Change::State);
            return result;
        }
        {
            let mut state = self.lock();
            let mut settings = state.settings.clone();
            match action {
                "pause" => { if !settings.calibration_paused.contains(&provider) { settings.calibration_paused.push(provider); } },
                "resume" => settings.calibration_paused.retain(|p| *p != provider),
                "restart" if state.calibration_storage_error.is_some() => {
                    return Err("Saved calibration is unavailable; preserve and repair its file before restarting learning".into());
                }
                "restart" => {},
                "combined" if provider == Provider::Antigravity => settings.antigravity_combined = true,
                "reported" if provider == Provider::Antigravity => settings.antigravity_combined = false,
                _ => return Err("Unknown calibration action".into()),
            }
            settings.save_checked().map_err(|_| "Could not save calibration settings")?;
            state.settings = settings;
            if matches!(action, "pause" | "resume" | "restart") {
                state.invalidate_calibration(provider);
                self.calibration_runtime.reset_native(provider);
                if action == "restart" {
                    Arc::make_mut(&mut state.calibration).reset(provider);
                    state.calibration_revision = state.calibration_revision.wrapping_add(1);
                }
            }
        }
        self.save_calibration();
        self.notify(Change::State);
        Ok(())
    }
}
