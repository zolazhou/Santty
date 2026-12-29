use super::*;

const LEVELS: [&str; 6] = ["Off", "Minimal", "Low", "Medium", "High", "XHigh"];

fn split_variant(model: &mut NativeAgentModelInfo) -> Option<NativeAgentReasoningOption> {
    if !model.reasoningOptions.is_empty() {
        return None;
    }
    let (base, suffix) = model.id.rsplit_once(['-', '_'])?;
    if base.is_empty() {
        return None;
    }
    let label = LEVELS
        .into_iter()
        .find(|l| l.eq_ignore_ascii_case(suffix))?;
    let id = label.to_ascii_lowercase();
    let name = model.displayName.trim();
    let lower = name.to_ascii_lowercase();
    if let Some(prefix) = lower
        .strip_suffix(&format!("({id})"))
        .or_else(|| lower.strip_suffix(&format!(" {id}")))
    {
        model.displayName = name[..prefix.len()].trim_end().into();
    }
    let base = base.to_owned();
    Some(NativeAgentReasoningOption {
        id,
        label: label.into(),
        variantModelID: Some(std::mem::replace(&mut model.id, base)),
    })
}

pub fn group_variants(models: Vec<NativeAgentModelInfo>) -> Vec<NativeAgentModelInfo> {
    let mut grouped = Vec::new();
    let mut families = HashMap::new();
    for mut model in models {
        let variant = split_variant(&mut model);
        let index = *families.entry(model.id.clone()).or_insert_with(|| {
            grouped.push(model);
            grouped.len() - 1
        });
        let options = &mut grouped[index].reasoningOptions;
        if let Some(option) = variant
            && !options.iter().any(|o| o.id == option.id)
        {
            options.push(option);
        }
    }
    for family in &mut grouped {
        let options = &mut family.reasoningOptions;
        if !options.iter().any(|o| o.variantModelID.is_some()) {
            continue;
        }
        options.sort_by_key(|o| LEVELS.iter().position(|&l| l == o.label));
        family.defaultReasoningID = options
            .iter()
            .find(|o| o.id == "medium")
            .or_else(|| options.iter().find(|o| o.id == "high"))
            .or_else(|| options.first())
            .map(|o| o.id.clone());
    }
    grouped
}

pub(super) struct Selection<'a> {
    pub id: &'a str,
    pub effort: Option<&'a str>,
    pub wire: &'a str,
}

pub(super) fn resolve<'a>(
    models: &'a [NativeAgentModelInfo],
    id: &str,
    effort: Option<&str>,
) -> Option<Selection<'a>> {
    for model in models {
        let options = &model.reasoningOptions;
        let legacy = options
            .iter()
            .find(|o| o.variantModelID.as_deref() == Some(id));
        if model.id != id && legacy.is_none() {
            continue;
        }
        let selected = effort
            .and_then(|e| options.iter().find(|o| o.id.eq_ignore_ascii_case(e.trim())))
            .or(legacy)
            .or_else(|| {
                options
                    .iter()
                    .find(|o| Some(&o.id) == model.defaultReasoningID.as_ref())
            })
            .or_else(|| options.first());
        return Some(Selection {
            id: &model.id,
            effort: selected.map(|o| o.id.as_str()),
            wire: selected
                .and_then(|o| o.variantModelID.as_deref())
                .unwrap_or(&model.id),
        });
    }
    None
}

pub(super) fn acp(
    session: &mut Value,
    selected: &mut Option<String>,
    config: &mut Option<String>,
) -> Value {
    let models = &mut session["models"];
    *selected = string(&models["currentModelId"]).or_else(|| string(&models["current_model_id"]));
    for key in ["availableModels", "available_models"] {
        if models[key].as_array().is_some_and(|list| !list.is_empty()) {
            return models[key].take();
        }
    }
    // Some ACP servers only advertise a model configuration option.
    for option in session["configOptions"]
        .as_array_mut()
        .into_iter()
        .flatten()
    {
        if ["category", "id"].iter().any(|key| {
            option[*key]
                .as_str()
                .is_some_and(|s| s.eq_ignore_ascii_case("model"))
        }) && option["options"]
            .as_array()
            .is_some_and(|list| !list.is_empty())
        {
            *config = Some(string(&option["id"]).unwrap_or_else(|| "model".into()));
            *selected = string(&option["currentValue"]).or_else(|| selected.take());
            return option["options"].take();
        }
    }
    Value::Null
}

// ACP thought levels describe the current model. A model switch may replace or remove them.
pub(super) fn thought_level(config: &Value, model: &mut NativeAgentModelInfo) -> Option<String> {
    let option = config.as_array()?.iter().find(|o| {
        o["category"] == "thought_level" || o["id"] == "effort" || o["id"] == "thought_level"
    })?;
    let key = string(&option["id"])?;
    model.reasoningOptions = option["options"]
        .as_array()?
        .iter()
        .filter_map(|o| {
            let id = string(&o["value"])?;
            Some(NativeAgentReasoningOption {
                label: string(&o["name"]).unwrap_or_else(|| id.clone()),
                id,
                variantModelID: None,
            })
        })
        .collect();
    model.defaultReasoningID = model
        .reasoningOptions
        .iter()
        .find(|o| o.id == option["currentValue"])
        .or_else(|| model.reasoningOptions.first())
        .map(|o| o.id.clone());
    Some(key)
}

fn pi_levels(v: &Value) -> Vec<NativeAgentReasoningOption> {
    if v["reasoning"] == false {
        return vec![];
    }
    let map = &v["thinkingLevelMap"];
    LEVELS
        .into_iter()
        .chain(["Max"])
        .filter_map(|label| {
            let id = label.to_ascii_lowercase();
            // Pi omits ordinary supported levels, but explicitly opts into XHigh and Max.
            match map.get(&id) {
                Some(Value::Null) => return None,
                None if id == "max" || (id == "xhigh" && !v["reasoning"].is_null()) => return None,
                _ => {}
            }
            Some(NativeAgentReasoningOption {
                id,
                label: label.into(),
                variantModelID: None,
            })
        })
        .collect()
}

pub(super) fn model(kind: &Kind, v: &Value) -> Option<NativeAgentModelInfo> {
    let raw = match kind {
        Kind::Acp => v["modelId"]
            .as_str()
            .or(v["model_id"].as_str())
            .or(v["value"].as_str())
            .or(v["id"].as_str())?,
        Kind::CodexAppServer if v["hidden"] == true => return None,
        _ => v["id"]
            .as_str()
            .or(v["modelId"].as_str())
            .or(v["model"].as_str())?,
    };
    if raw.is_empty() {
        return None;
    }
    let pi = matches!(kind, Kind::PiRPC);
    let provider = v["provider"].as_str();
    let id = if pi {
        format!("{}/{raw}", provider?)
    } else {
        raw.to_owned()
    };
    let options = if pi {
        pi_levels(v)
    } else {
        v["supportedReasoningEfforts"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|r| {
                let id = r["reasoningEffort"]
                    .as_str()
                    .or(r.as_str())
                    .filter(|id| !id.is_empty())?;
                Some(NativeAgentReasoningOption {
                    variantModelID: None,
                    id: id.into(),
                    label: LEVELS
                        .into_iter()
                        .find(|label| label.eq_ignore_ascii_case(id))
                        .unwrap_or(id)
                        .into(),
                })
            })
            .collect()
    };
    let default = if pi {
        Some("medium")
    } else {
        v["defaultReasoningEffort"].as_str()
    };
    let default_id = options
        .iter()
        .find(|o| Some(o.id.as_str()) == default)
        .or_else(|| options.first())
        .map(|o| o.id.clone());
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
        defaultReasoningID: default_id,
    })
}
