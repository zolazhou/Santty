use serde_json::Value;
pub fn roundtrip<T: serde::de::DeserializeOwned + serde::Serialize>(input: &Value) -> Value {
    let name = std::any::type_name::<T>();
    let decoded: T =
        serde_json::from_value(input.clone()).unwrap_or_else(|e| panic!("{name}: {e}"));
    let output = serde_json::to_value(decoded).unwrap();
    compare(name, input, &output);
    output
}
fn compare(path: &str, a: &Value, b: &Value) {
    match (a, b) {
        (Value::Object(a), Value::Object(b)) => {
            assert_eq!(
                a.keys().collect::<Vec<_>>(),
                b.keys().collect::<Vec<_>>(),
                "{path}"
            );
            for (k, v) in a {
                compare(&format!("{path}.{k}"), v, &b[k]);
            }
        }
        (Value::Array(a), Value::Array(b)) => {
            assert_eq!(a.len(), b.len(), "{path}");
            for (i, v) in a.iter().enumerate() {
                compare(&format!("{path}[{i}]"), v, &b[i])
            }
        }
        (Value::Number(a), Value::Number(b)) if a.is_f64() || b.is_f64() => assert!(
            (a.as_f64().unwrap() - b.as_f64().unwrap()).abs() < 1e-6,
            "{path}"
        ),
        _ => assert_eq!(a, b, "{path}"),
    }
}
