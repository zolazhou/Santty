use super::*;
pub(super) fn model(kind: &Kind, v: &Value) -> Option<NativeAgentModelInfo> {
    let raw = v.get("id").or_else(|| v.get("modelId"))?.as_str()?;
    let pi = matches!(kind, Kind::PiRPC);
    let provider = v["provider"].as_str();
    let id = if pi {
        format!("{}/{raw}", provider?)
    } else {
        raw.to_owned()
    };
    let options = if pi {
        [
            ("off", "Off"),
            ("minimal", "Minimal"),
            ("low", "Low"),
            ("medium", "Medium"),
            ("high", "High"),
            ("xhigh", "XHigh"),
        ]
        .into_iter()
        .map(|(id, label)| NativeAgentReasoningOption {
            variantModelID: None,
            id: id.into(),
            label: label.into(),
        })
        .collect()
    } else {
        v["supportedReasoningEfforts"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|r| {
                let id = r["reasoningEffort"].as_str()?;
                Some(NativeAgentReasoningOption {
                    variantModelID: None,
                    id: id.into(),
                    label: id.into(),
                })
            })
            .collect()
    };
    Some(NativeAgentModelInfo {
        id,
        displayName: v["displayName"]
            .as_str()
            .or(v["name"].as_str())
            .unwrap_or(raw)
            .into(),
        detail: if pi {
            provider
        } else {
            v["description"].as_str()
        }
        .map(str::to_owned),
        reasoningOptions: options,
        defaultReasoningID: if pi {
            Some("medium")
        } else {
            v["defaultReasoningEffort"].as_str()
        }
        .map(str::to_owned),
    })
}
