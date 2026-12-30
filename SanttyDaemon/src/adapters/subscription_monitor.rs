//! One meter snapshot per live provider, shared by all attached peers.
use super::*;
use santty_daemon_proto::{SwiftRefDate, UnixSecsF64};
use std::time::{SystemTime, UNIX_EPOCH};
impl Adapter {
    fn needs_agy_cli(&self) -> bool {
        self.antigravity && !self.init["agentCapabilities"]["quota"].is_object()
    }

    pub fn supports_agy_usage(&self) -> bool {
        // Only invoke the dedicated usage subcommand introduced in agy 1.5.22.
        self.needs_agy_cli()
            && self.init["agentInfo"]["version"]
                .as_str()
                .is_some_and(|version| {
                    version
                        .split('.')
                        .take(3)
                        .map_while(|v| v.parse::<u32>().ok())
                        .cmp([1, 5, 22])
                        .is_ge()
                })
    }

    pub async fn refresh_usage(&mut self) -> Result<()> {
        // Hermes pushes usage_update and does not implement quota/status.
        if self.hermes || self.needs_agy_cli() {
            return Ok(());
        }
        let method = match self.kind {
            Kind::CodexAppServer => "account/rateLimits/read",
            Kind::Acp => "quota/status",
            Kind::PiRPC => "get_session_stats",
        };
        self.usage_id = Some(self.send(method, json!({})).await?);
        Ok(())
    }
}
fn date(v: &Value) -> Option<SwiftRefDate> {
    let secs = if let Some(text) = v.as_str() {
        humantime::parse_rfc3339(text)
            .ok()?
            .duration_since(UNIX_EPOCH)
            .ok()?
            .as_secs_f64()
    } else {
        v.as_f64()?
    };
    (secs > 0.).then(|| UnixSecsF64(secs).into())
}
fn duration(s: &str) -> Option<i64> {
    match s {
        "PT5H" | "5h" => Some(300),
        "P1D" => Some(1440),
        "P7D" | "P1W" | "weekly" => Some(10080),
        _ => None,
    }
}
pub fn usage(raw: &Value) -> Option<Event> {
    let checked = UnixSecsF64(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .ok()?
            .as_secs_f64(),
    );
    let mut windows = vec![];
    let mut plan = None;
    if let Some(base) = raw.get("rateLimits") {
        let mut buckets = raw["rateLimitsByLimitId"]
            .as_object()
            .cloned()
            .unwrap_or_default();
        let primary = base["limitId"].as_str().unwrap_or("codex");
        buckets.entry(primary).or_insert_with(|| base.clone());
        for (key, bucket) in buckets.iter().take(64) {
            plan = string(&bucket["planType"]).or(plan);
            for (slot, label) in [("primary", "Primary"), ("secondary", "Secondary")] {
                let meter = &bucket[slot];
                let Some(percent) = meter["usedPercent"].as_f64() else {
                    continue;
                };
                windows.push(UsageWindow {
                    id: format!("{key}/{slot}"),
                    pool: string(&bucket["limitName"]).unwrap_or_else(|| {
                        if key == "codex" {
                            "Codex".into()
                        } else {
                            key.clone()
                        }
                    }),
                    label: label.into(),
                    usedPercent: percent,
                    resetsAt: date(&meter["resetsAt"]),
                    minutes: meter["windowDurationMins"].as_i64(),
                    model: string(&bucket["normalModelSlug"]),
                });
            }
        }
    }
    for pool in raw["pools"].as_array().into_iter().flatten().take(64) {
        let Some(key) = pool["poolId"].as_str() else {
            continue;
        };
        if pool["state"] == "unavailable" {
            continue;
        }
        for meter in pool["meters"]
            .as_array()
            .into_iter()
            .flatten()
            .take(64usize.saturating_sub(windows.len()))
        {
            let Some(id) = meter["meterId"].as_str() else {
                continue;
            };
            let percent = meter["usedPercent"].as_f64().or_else(|| {
                let limit = meter["limit"].as_f64().filter(|x| *x > 0.)?;
                let used = meter["used"]
                    .as_f64()
                    .or_else(|| meter["remaining"].as_f64().map(|r| limit - r))?;
                Some(used / limit * 100.)
            });
            let Some(percent) = percent else { continue };
            let window = meter["window"].as_str().unwrap_or(id);
            windows.push(UsageWindow {
                id: format!("{key}/{id}"),
                pool: pool["label"].as_str().unwrap_or(key).into(),
                label: meter["label"].as_str().unwrap_or(window).into(),
                usedPercent: percent,
                resetsAt: date(&meter["resetsAt"]),
                minutes: duration(window),
                model: None,
            });
        }
    }
    for group in raw["command"]["data"]["groups"]
        .as_array()
        .into_iter()
        .flatten()
        .take(64)
    {
        for b in group["buckets"]
            .as_array()
            .into_iter()
            .flatten()
            .take(64usize.saturating_sub(windows.len()))
        {
            let Some(id) = b["id"].as_str() else { continue };
            let Some(r) = b["remaining_fraction"]
                .as_f64()
                .filter(|r| (0.0..=1.).contains(r))
            else {
                continue;
            };
            let label = b["window"].as_str().unwrap_or(id);
            let model = if id.starts_with("gemini-") {
                Some("gemini".into())
            } else if id.starts_with("3p-") {
                Some("claude/gpt".into())
            } else {
                None
            };
            windows.push(UsageWindow {
                id: id.into(),
                pool: group["name"].as_str().unwrap_or("Antigravity").into(),
                label: label.into(),
                usedPercent: 100. - 100. * r,
                resetsAt: date(&b["reset_time"]),
                minutes: duration(label),
                model,
            })
        }
    }
    windows.retain(|w| {
        w.usedPercent.is_finite()
            && w.resetsAt
                .is_none_or(|r| UnixSecsF64::from(r).0 > checked.0)
    });
    for w in &mut windows {
        w.usedPercent = w.usedPercent.clamp(0., 100.)
    }
    if windows.is_empty() {
        return None;
    }
    Some(Event::SubscriptionUsageUpdated {
        _0: Some(AgentSubscriptionUsage {
            windows,
            plan,
            checkedAt: checked.into(),
        }),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn meters() {
        let acp = json!({"pools":[{"poolId":"p","meters":[{"meterId":"m","limit":20,"remaining":5,"window":"P1W","resetsAt":"2099-01-01T00:00:00Z"}]}]});
        let agy = json!({"command":{"data":{"groups":[{"buckets":[{"id":"gemini-a","remaining_fraction":0.25,"window":"weekly"}]}]}}});
        for raw in [acp, agy] {
            let Some(Event::SubscriptionUsageUpdated { _0: Some(data) }) = usage(&raw) else {
                panic!()
            };
            assert_eq!(data.windows[0].usedPercent, 75.);
            assert_eq!(data.windows[0].minutes, Some(10080));
        }
    }
}
