//! A temporary panel presentation for native visual checks.

use crate::engine::State;
use crate::view::view;
use serde_json::Value;

/// A capture can request a different presentation without changing the engine's preferences.
pub fn view_for_density(state: &State, extra: &Value, density: Option<String>) -> Value {
    match density {
        Some(density) if density != state.settings.density => {
            let mut display = state.clone();
            display.settings.density = density;
            view(&display, extra)
        }
        _ => view(state, extra),
    }
}

#[cfg(test)]
mod visual_density_tests {
    use super::*;
    use crate::model::{Entry, Provider};
    use crate::util::now_secs;

    #[test]
    fn temporary_expanded_density_shapes_the_card_without_changing_saved_density() {
        let now = now_secs();
        let mut state = crate::engine::test_state();
        state.settings.density = "compact".into();
        state.settings.enabled = Some(vec![Provider::Codex]);
        let entry = Entry {
            id: "codex/week".into(), bucket_id: "codex".into(), bucket_name: "Codex".into(),
            window: crate::model::Window::new(Some(30.0), Some(10_080), Some(now + 3_600.0), None),
        };
        let report = crate::model::UsageReport {
            account: Some("first@example.invalid".into()), entries: vec![entry], ..Default::default()
        };
        std::sync::Arc::make_mut(&mut state.accounts).record(&report, now, None);
        let mut second = report.clone();
        second.account = Some("second@example.invalid".into());
        std::sync::Arc::make_mut(&mut state.accounts).record(&second, now, None);
        let mut meter = crate::engine::Meter::default();
        meter.report = Some(report);
        meter.updated_at = Some(now);
        state.meters.insert(Provider::Codex, meter);

        let expanded = view_for_density(&state, &Value::Null, Some("expanded".into()));
        assert_eq!(expanded["settings"]["density"], "expanded");
        assert!(!expanded["cards"][0]["budget"].as_array().unwrap().is_empty());
        assert_eq!(expanded["cards"][0]["accounts"].as_array().unwrap().len(), 2);

        let restored = view_for_density(&state, &Value::Null, None);
        assert_eq!(state.settings.density, "compact");
        assert_eq!(restored["settings"]["density"], "compact");
        assert!(restored["cards"][0]["budget"].is_null());
        assert!(restored["cards"][0]["accounts"].as_array().unwrap().is_empty());
    }
}
