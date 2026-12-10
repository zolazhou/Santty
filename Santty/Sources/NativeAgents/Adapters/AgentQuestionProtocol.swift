import Foundation

/// Wire-level parsing and encoding helpers for structured interactive questions across
/// ACP (`elicitation/create`, `session/request_user_input`), Codex App Server
/// (`item/tool/requestUserInput`, `mcpServer/elicitation/request`), and Pi RPC
/// (`extension_ui_request` for `select` / `input` / `editor`).
enum AgentQuestionProtocol {
    enum SchemaFieldType: Sendable, Equatable {
        case string
        case boolean
        case integer
        case number
        case stringArray
    }

    struct ParsedElicitation: Sendable, Equatable {
        let request: AgentQuestionRequest
        let fieldTypes: [String: SchemaFieldType]
    }

    // MARK: - Codex `item/tool/requestUserInput` & Structured Questions

    static func parseStructuredQuestions(
        requestID: String,
        params: AgentJSONValue?
    ) -> AgentQuestionRequest? {
        guard let params else { return nil }
        let rawQuestions = params["questions"]?.arrayValue ?? []
        guard !rawQuestions.isEmpty else { return nil }

        let toolCallID = params["itemId"]?.stringValue
            ?? params["callId"]?.stringValue
            ?? params["toolCallId"]?.stringValue
            ?? params["tool_call_id"]?.stringValue
        let overallTitle = trimmedNonEmpty(
            params["prompt"]?.stringValue
                ?? params["title"]?.stringValue
                ?? params["message"]?.stringValue
        )

        var items: [AgentQuestionItem] = []
        items.reserveCapacity(rawQuestions.count)

        for (index, raw) in rawQuestions.enumerated() {
            let id = trimmedNonEmpty(raw["id"]?.stringValue) ?? "question_\(index + 1)"
            let header = trimmedNonEmpty(raw["header"]?.stringValue)
            let prompt = trimmedNonEmpty(
                raw["question"]?.stringValue
                    ?? raw["prompt"]?.stringValue
                    ?? raw["title"]?.stringValue
                    ?? raw["message"]?.stringValue
            ) ?? header ?? "Question \(index + 1)"

            let allowsOther = raw["isOther"]?.boolValue
                ?? raw["is_other"]?.boolValue
                ?? raw["allowOther"]?.boolValue
                ?? raw["allow_other"]?.boolValue
                ?? false
            let isSecret = raw["isSecret"]?.boolValue
                ?? raw["is_secret"]?.boolValue
                ?? false
            let isMultiSelect = raw["isMultiSelect"]?.boolValue
                ?? raw["is_multi_select"]?.boolValue
                ?? raw["multiSelect"]?.boolValue
                ?? raw["multi_select"]?.boolValue
                ?? false
            let isRequired = raw["required"]?.boolValue ?? raw["isRequired"]?.boolValue ?? false
            let placeholder = trimmedNonEmpty(raw["placeholder"]?.stringValue)
            let defaultValue = trimmedNonEmpty(raw["default"]?.stringValue ?? raw["defaultValue"]?.stringValue)

            let rawOptions = raw["options"]?.arrayValue ?? []
            var options: [AgentQuestionOption] = []
            for (optIdx, opt) in rawOptions.enumerated() {
                if let str = trimmedNonEmpty(opt.stringValue) {
                    options.append(AgentQuestionOption(id: str, label: str, description: nil))
                    continue
                }
                let label = trimmedNonEmpty(
                    opt["label"]?.stringValue
                        ?? opt["title"]?.stringValue
                        ?? opt["name"]?.stringValue
                        ?? opt["value"]?.stringValue
                )
                guard let label else { continue }
                let optionID = trimmedNonEmpty(
                    opt["value"]?.stringValue
                        ?? opt["id"]?.stringValue
                ) ?? label
                let description = trimmedNonEmpty(opt["description"]?.stringValue)
                let resolvedID = optionID.isEmpty ? "opt_\(optIdx + 1)" : optionID
                options.append(AgentQuestionOption(id: resolvedID, label: label, description: description))
            }

            let inputKind: AgentQuestionInputKind
            if options.isEmpty {
                inputKind = .text
            } else if isMultiSelect {
                inputKind = .multiSelect
            } else {
                inputKind = .singleSelect
            }

            items.append(AgentQuestionItem(
                id: id,
                header: header == prompt ? nil : header,
                prompt: prompt,
                inputKind: inputKind,
                options: options,
                allowsOther: allowsOther && !options.isEmpty,
                isSecret: isSecret,
                isRequired: isRequired,
                placeholder: placeholder,
                defaultValue: defaultValue
            ))
        }

        guard !items.isEmpty else { return nil }
        return AgentQuestionRequest(
            id: requestID,
            toolCallID: toolCallID,
            title: overallTitle,
            questions: items
        )
    }

    /// Encodes `ToolRequestUserInputResponse` (`{ "answers": { "<questionId>": { "answers": [...] } } }`).
    static func encodeCodexUserInputResponse(_ resolution: AgentQuestionResolution) -> AgentJSONValue {
        switch resolution {
        case .cancelled:
            return .object(["answers": .object([:])])
        case let .answered(answers):
            var map: [String: AgentJSONValue] = [:]
            for answer in answers {
                var wireValues = answer.selectedOptionIDs
                if let custom = trimmedNonEmpty(answer.customText) {
                    if !wireValues.contains(custom) {
                        wireValues.append(custom)
                    }
                }
                guard !wireValues.isEmpty else { continue }
                map[answer.questionID] = .object([
                    "answers": .array(wireValues.map { .string($0) }),
                ])
            }
            return .object(["answers": .object(map)])
        }
    }

    // MARK: - ACP `elicitation/create` & Codex `mcpServer/elicitation/request` (Form Mode)

    static func parseFormElicitation(
        requestID: String,
        params: AgentJSONValue?
    ) -> ParsedElicitation? {
        guard let params else { return nil }
        // Codex wraps elicitation details under `params.request`; ACP puts them directly under `params`.
        let payload = params["request"]?.objectValue != nil ? params["request"]! : params
        let mode = (payload["mode"]?.stringValue ?? payload["type"]?.stringValue)?.lowercased()
        if let mode, mode != "form" {
            return nil
        }

        let schema = payload["requestedSchema"] ?? payload["requested_schema"]
        guard let properties = schema?["properties"]?.objectValue, !properties.isEmpty else {
            return nil
        }

        let requiredSet = Set((schema?["required"]?.arrayValue ?? []).compactMap(\.stringValue))
        let message = trimmedNonEmpty(payload["message"]?.stringValue ?? params["message"]?.stringValue)
        let toolCallID = params["toolCallId"]?.stringValue
            ?? params["tool_call_id"]?.stringValue
            ?? params["itemId"]?.stringValue

        // Order fields deterministically: explicit `order`/`x-order` first, then required fields, then key name.
        let sortedKeys = properties.keys.sorted { lhs, rhs in
            let lOrder = properties[lhs]?["x-order"]?.intValue ?? properties[lhs]?["order"]?.intValue
            let rOrder = properties[rhs]?["x-order"]?.intValue ?? properties[rhs]?["order"]?.intValue
            if let lOrder, let rOrder, lOrder != rOrder {
                return lOrder < rOrder
            }
            if (lOrder != nil) != (rOrder != nil) {
                return lOrder != nil
            }
            let lReq = requiredSet.contains(lhs)
            let rReq = requiredSet.contains(rhs)
            if lReq != rReq {
                return lReq && !rReq
            }
            return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }

        var items: [AgentQuestionItem] = []
        var fieldTypes: [String: SchemaFieldType] = [:]

        for key in sortedKeys {
            guard let prop = properties[key] else { continue }
            let propTitle = trimmedNonEmpty(prop["title"]?.stringValue)
            let propDesc = trimmedNonEmpty(prop["description"]?.stringValue)
            let isRequired = requiredSet.contains(key)
            let propType = prop["type"]?.stringValue?.lowercased()
            let format = prop["format"]?.stringValue?.lowercased()

            let prompt: String
            let header: String?
            if sortedKeys.count == 1, let message {
                prompt = message
                header = (propTitle != nil && propTitle != message) ? propTitle : nil
            } else if let propTitle {
                prompt = propTitle
                header = nil
            } else if let propDesc {
                prompt = propDesc
                header = key
            } else {
                prompt = key
                header = nil
            }

            let parsedField = parseSchemaField(
                key: key,
                prop: prop,
                propType: propType,
                format: format,
                fallbackPlaceholder: propDesc
            )
            fieldTypes[key] = parsedField.fieldType
            items.append(AgentQuestionItem(
                id: key,
                header: header,
                prompt: prompt,
                inputKind: parsedField.inputKind,
                options: parsedField.options,
                allowsOther: false,
                isSecret: parsedField.isSecret,
                isRequired: isRequired,
                placeholder: parsedField.placeholder,
                defaultValue: parsedField.defaultValue
            ))
        }

        guard !items.isEmpty else { return nil }
        let request = AgentQuestionRequest(
            id: requestID,
            toolCallID: toolCallID,
            title: sortedKeys.count > 1 ? message : nil,
            questions: items
        )
        return ParsedElicitation(request: request, fieldTypes: fieldTypes)
    }

    static func encodeElicitationResponse(
        _ resolution: AgentQuestionResolution,
        fieldTypes: [String: SchemaFieldType]
    ) -> AgentJSONValue {
        switch resolution {
        case .cancelled:
            return .object(["action": .string("cancel")])
        case let .answered(answers):
            var content: [String: AgentJSONValue] = [:]
            for answer in answers where !answer.isEmpty {
                let fieldType = fieldTypes[answer.questionID] ?? .string
                switch fieldType {
                case .boolean:
                    let raw = (answer.selectedOptionIDs.first ?? answer.customText ?? "").lowercased()
                    if raw == "true" || raw == "yes" || raw == "1" {
                        content[answer.questionID] = .bool(true)
                    } else if raw == "false" || raw == "no" || raw == "0" {
                        content[answer.questionID] = .bool(false)
                    }
                case .integer:
                    let raw = trimmedNonEmpty(answer.customText) ?? answer.selectedOptionIDs.first ?? ""
                    if let intVal = Int64(raw) {
                        content[answer.questionID] = .int(intVal)
                    } else if !raw.isEmpty {
                        content[answer.questionID] = .string(raw)
                    }
                case .number:
                    let raw = trimmedNonEmpty(answer.customText) ?? answer.selectedOptionIDs.first ?? ""
                    if let dblVal = Double(raw) {
                        content[answer.questionID] = .double(dblVal)
                    } else if !raw.isEmpty {
                        content[answer.questionID] = .string(raw)
                    }
                case .stringArray:
                    var values = answer.selectedOptionIDs
                    if let custom = trimmedNonEmpty(answer.customText), !values.contains(custom) {
                        values.append(custom)
                    }
                    content[answer.questionID] = .array(values.map { .string($0) })
                case .string:
                    if let custom = trimmedNonEmpty(answer.customText) {
                        content[answer.questionID] = .string(custom)
                    } else if let first = answer.selectedOptionIDs.first {
                        content[answer.questionID] = .string(first)
                    }
                }
            }
            if content.isEmpty {
                return .object(["action": .string("cancel")])
            }
            return .object([
                "action": .string("accept"),
                "content": .object(content),
            ])
        }
    }

    // MARK: - Pi RPC `extension_ui_request` (`select`, `input`, `editor`)

    static func parsePiUIQuestion(
        requestID: String,
        method: String,
        payload: AgentJSONValue
    ) -> AgentQuestionRequest? {
        switch method {
        case "select":
            let title = trimmedNonEmpty(payload["title"]?.stringValue) ?? "Select an option"
            let rawOptions = payload["options"]?.arrayValue ?? []
            var options: [AgentQuestionOption] = []
            for entry in rawOptions {
                if let str = trimmedNonEmpty(entry.stringValue) {
                    options.append(AgentQuestionOption(id: str, label: str, description: nil))
                } else if let label = trimmedNonEmpty(
                    entry["label"]?.stringValue ?? entry["title"]?.stringValue ?? entry["value"]?.stringValue
                ) {
                    let id = trimmedNonEmpty(entry["value"]?.stringValue ?? entry["id"]?.stringValue) ?? label
                    let desc = trimmedNonEmpty(entry["description"]?.stringValue)
                    options.append(AgentQuestionOption(id: id, label: label, description: desc))
                }
            }
            guard !options.isEmpty else { return nil }
            let item = AgentQuestionItem(
                id: "selection",
                prompt: title,
                inputKind: .singleSelect,
                options: options
            )
            return AgentQuestionRequest(id: requestID, questions: [item])

        case "input", "editor":
            let title = trimmedNonEmpty(payload["title"]?.stringValue) ?? "Input required"
            let placeholder = trimmedNonEmpty(payload["placeholder"]?.stringValue)
            let prefill = payload["prefill"]?.stringValue
            let item = AgentQuestionItem(
                id: "input",
                prompt: title,
                inputKind: .text,
                options: [],
                placeholder: placeholder,
                defaultValue: prefill
            )
            return AgentQuestionRequest(id: requestID, questions: [item])

        default:
            return nil
        }
    }

    static func encodePiUIResponse(
        requestID: String,
        resolution: AgentQuestionResolution
    ) -> AgentJSONValue {
        switch resolution {
        case .cancelled:
            return .object([
                "type": .string("extension_ui_response"),
                "id": .string(requestID),
                "cancelled": .bool(true),
            ])
        case let .answered(answers):
            guard let first = answers.first, !first.isEmpty else {
                return .object([
                    "type": .string("extension_ui_response"),
                    "id": .string(requestID),
                    "cancelled": .bool(true),
                ])
            }
            let value = first.customText ?? first.selectedOptionIDs.first ?? first.formattedDisplayText
            return .object([
                "type": .string("extension_ui_response"),
                "id": .string(requestID),
                "value": .string(value),
            ])
        }
    }

    // MARK: - Private Schema Helpers

    private struct ParsedSchemaField {
        let fieldType: SchemaFieldType
        let inputKind: AgentQuestionInputKind
        let options: [AgentQuestionOption]
        let isSecret: Bool
        let placeholder: String?
        let defaultValue: String?
    }

    private static func parseSchemaField(
        key: String,
        prop: AgentJSONValue,
        propType: String?,
        format: String?,
        fallbackPlaceholder: String?
    ) -> ParsedSchemaField {
        // 1. Titled single-select via `oneOf: [{ const, title, description? }]`
        if let oneOf = prop["oneOf"]?.arrayValue, !oneOf.isEmpty {
            let options = parseChoiceEntries(oneOf)
            if !options.isEmpty {
                return ParsedSchemaField(
                    fieldType: .string,
                    inputKind: .singleSelect,
                    options: options,
                    isSecret: false,
                    placeholder: nil,
                    defaultValue: prop["default"]?.stringValue
                )
            }
        }

        // 2. Untitled or `enumNames`-titled single-select via `enum`
        if let enumValues = prop["enum"]?.arrayValue, !enumValues.isEmpty {
            let enumNames = prop["enumNames"]?.arrayValue ?? []
            var options: [AgentQuestionOption] = []
            for (idx, val) in enumValues.enumerated() {
                guard let id = val.stringValue else { continue }
                let label = (idx < enumNames.count ? enumNames[idx].stringValue : nil) ?? id
                options.append(AgentQuestionOption(id: id, label: label, description: nil))
            }
            if !options.isEmpty {
                return ParsedSchemaField(
                    fieldType: .string,
                    inputKind: .singleSelect,
                    options: options,
                    isSecret: false,
                    placeholder: nil,
                    defaultValue: prop["default"]?.stringValue
                )
            }
        }

        // 3. Multi-select array (`type: "array"` with `items.oneOf` / `items.anyOf` / `items.enum`)
        if propType == "array", let itemsObj = prop["items"] {
            let choiceEntries = itemsObj["oneOf"]?.arrayValue ?? itemsObj["anyOf"]?.arrayValue ?? []
            var options = parseChoiceEntries(choiceEntries)
            if options.isEmpty, let enumVals = itemsObj["enum"]?.arrayValue {
                options = enumVals.compactMap(\.stringValue).map {
                    AgentQuestionOption(id: $0, label: $0, description: nil)
                }
            }
            if !options.isEmpty {
                return ParsedSchemaField(
                    fieldType: .stringArray,
                    inputKind: .multiSelect,
                    options: options,
                    isSecret: false,
                    placeholder: nil,
                    defaultValue: nil
                )
            }
        }

        // 4. Boolean -> Yes / No single-select
        if propType == "boolean" {
            let defaultStr: String? = prop["default"]?.boolValue.map { $0 ? "true" : "false" }
            return ParsedSchemaField(
                fieldType: .boolean,
                inputKind: .singleSelect,
                options: [
                    AgentQuestionOption(id: "true", label: "Yes", description: nil),
                    AgentQuestionOption(id: "false", label: "No", description: nil),
                ],
                isSecret: false,
                placeholder: nil,
                defaultValue: defaultStr
            )
        }

        // 5. Numeric / text input
        let fieldType: SchemaFieldType
        let defaultVal: String?
        switch propType {
        case "integer":
            fieldType = .integer
            defaultVal = prop["default"]?.intValue.map(String.init) ?? prop["default"]?.stringValue
        case "number":
            fieldType = .number
            defaultVal = prop["default"]?.doubleValue.map { String($0) } ?? prop["default"]?.stringValue
        default:
            fieldType = .string
            defaultVal = prop["default"]?.stringValue
        }

        return ParsedSchemaField(
            fieldType: fieldType,
            inputKind: .text,
            options: [],
            isSecret: format == "password",
            placeholder: fallbackPlaceholder ?? key,
            defaultValue: defaultVal
        )
    }

    private static func parseChoiceEntries(_ entries: [AgentJSONValue]) -> [AgentQuestionOption] {
        entries.compactMap { entry -> AgentQuestionOption? in
            guard let constVal = entry["const"]?.stringValue ?? entry["value"]?.stringValue else {
                return nil
            }
            let title = trimmedNonEmpty(entry["title"]?.stringValue ?? entry["label"]?.stringValue) ?? constVal
            let description = trimmedNonEmpty(entry["description"]?.stringValue)
            return AgentQuestionOption(id: constVal, label: title, description: description)
        }
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
