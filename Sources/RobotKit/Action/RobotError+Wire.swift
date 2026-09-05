import Foundation

// MARK: - RobotError wire form

extension RobotError: Codable {

    /// `{"error":"elementNotFound","query":"continue button","searched":812}`.
    ///
    /// Errors travel further than anything else here: into the action log, into a skill's
    /// failure record, into the reasoning gateway's context, and back to a client that has to
    /// branch on them. A named discriminator with named fields is what makes that possible
    /// without knowing Swift.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: AnyCodingKey.self)

        switch self {
        case .permissionDenied(let kind, let detail):
            try container.put("permissionDenied", "error")
            try container.put(kind, "permission")
            try container.put(detail, "detail")
        case .applicationNotFound(let name):
            try container.put("applicationNotFound", "error")
            try container.put(name, "application")
        case .applicationLaunchFailed(let name, let reason):
            try container.put("applicationLaunchFailed", "error")
            try container.put(name, "application")
            try container.put(reason, "reason")
        case .windowNotFound(let title):
            try container.put("windowNotFound", "error")
            try container.put(title, "window")
        case .elementNotFound(let query, let searched):
            try container.put("elementNotFound", "error")
            try container.put(query, "query")
            try container.put(searched, "searched")
        case .ambiguousMatch(let query, let candidates):
            try container.put("ambiguousMatch", "error")
            try container.put(query, "query")
            try container.put(candidates, "candidates")
        case .elementNotActionable(let element, let requested):
            try container.put("elementNotActionable", "error")
            try container.put(element, "element")
            try container.put(requested, "requested")
        case .actionFailed(let element, let action, let reason):
            try container.put("actionFailed", "error")
            try container.put(element, "element")
            try container.put(action, "action")
            try container.put(reason, "reason")
        case .accessibilityAPIError(let code, let detail):
            try container.put("accessibilityAPIError", "error")
            try container.put(code, "code")
            try container.put(detail, "detail")
        case .timeout(let waitingFor, let seconds):
            try container.put("timeout", "error")
            try container.put(waitingFor, "waitingFor")
            try container.put(seconds, "seconds")
        case .conditionNotMet(let condition):
            try container.put("conditionNotMet", "error")
            try container.put(condition, "condition")
        case .processFailed(let command, let exitCode, let stderr):
            try container.put("processFailed", "error")
            try container.put(command, "command")
            try container.put(exitCode, "exitCode")
            try container.put(stderr, "stderr")
        case .adapterUnavailable(let adapter, let reason):
            try container.put("adapterUnavailable", "error")
            try container.put(adapter, "adapter")
            try container.put(reason, "reason")
        case .noExecutorAvailable(let intent):
            try container.put("noExecutorAvailable", "error")
            try container.put(intent, "intent")
        case .menuPathNotFound(let application, let path, let failedAt, let candidates):
            try container.put("menuPathNotFound", "error")
            try container.put(application, "application")
            try container.put(path, "path")
            try container.put(failedAt, "failedAt")
            try container.put(candidates, "candidates")
        case .refusedBySafetyPolicy(let intent, let rule, let detail):
            try container.put("refusedBySafetyPolicy", "error")
            try container.put(intent, "intent")
            try container.put(rule, "rule")
            try container.put(detail, "detail")
        case .rateLimited(let intent, let limit, let window):
            try container.put("rateLimited", "error")
            try container.put(intent, "intent")
            try container.put(limit, "limit")
            try container.put(window, "window")
        case .circuitOpen(let intent, let failures, let retryInSeconds):
            try container.put("circuitOpen", "error")
            try container.put(intent, "intent")
            try container.put(failures, "failures")
            try container.put(retryInSeconds, "retryInSeconds")
        case .targetChanged(let intent, let approved, let now):
            try container.put("targetChanged", "error")
            try container.put(intent, "intent")
            try container.put(approved, "approved")
            try container.put(now, "now")
        case .approvalDenied(let intent, let risk, let reason):
            try container.put("approvalDenied", "error")
            try container.put(intent, "intent")
            try container.put(risk, "risk")
            try container.put(reason, "reason")
        case .cancelled(let reason):
            try container.put("cancelled", "error")
            try container.put(reason, "reason")
        case .paused:
            try container.put("paused", "error")
        case .invalidArgument(let detail):
            try container.put("invalidArgument", "error")
            try container.put(detail, "detail")
        case .reasoningUnavailable(let detail):
            try container.put("reasoningUnavailable", "error")
            try container.put(detail, "detail")
        case .reasoningRejected(let detail):
            try container.put("reasoningRejected", "error")
            try container.put(detail, "detail")
        case .internalError(let detail):
            try container.put("internalError", "error")
            try container.put(detail, "detail")
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: AnyCodingKey.self)

        guard let name = container.tag("error") else {
            self = try RobotError(legacyFrom: decoder)
            return
        }
        func text(_ field: String) throws -> String { try container.optional(String.self, field) ?? "" }

        switch name {
        case "permissionDenied":
            self = .permissionDenied(
                try container.required(RobotPermissionKind.self, "permission"), detail: try text("detail")
            )
        case "applicationNotFound": self = .applicationNotFound(try text("application"))
        case "applicationLaunchFailed":
            self = .applicationLaunchFailed(try text("application"), reason: try text("reason"))
        case "windowNotFound": self = .windowNotFound(try text("window"))
        case "elementNotFound":
            self = .elementNotFound(
                query: try text("query"), searched: try container.optional(Int.self, "searched") ?? 0
            )
        case "ambiguousMatch":
            self = .ambiguousMatch(
                query: try text("query"), candidates: try container.optional([String].self, "candidates") ?? []
            )
        case "elementNotActionable":
            self = .elementNotActionable(element: try text("element"), requested: try text("requested"))
        case "actionFailed":
            self = .actionFailed(element: try text("element"), action: try text("action"), reason: try text("reason"))
        case "accessibilityAPIError":
            self = .accessibilityAPIError(
                code: try container.optional(Int32.self, "code") ?? 0, detail: try text("detail")
            )
        case "timeout":
            self = .timeout(
                waitingFor: try text("waitingFor"), seconds: try container.optional(Double.self, "seconds") ?? 0
            )
        case "conditionNotMet": self = .conditionNotMet(try text("condition"))
        case "processFailed":
            self = .processFailed(
                command: try text("command"),
                exitCode: try container.optional(Int32.self, "exitCode") ?? -1,
                stderr: try text("stderr")
            )
        case "adapterUnavailable":
            self = .adapterUnavailable(try text("adapter"), reason: try text("reason"))
        case "noExecutorAvailable": self = .noExecutorAvailable(intent: try text("intent"))
        case "menuPathNotFound":
            self = .menuPathNotFound(
                application: try text("application"),
                path: try container.optional([String].self, "path") ?? [],
                failedAt: try container.optional(Int.self, "failedAt") ?? 0,
                candidates: try container.optional([String].self, "candidates") ?? []
            )
        case "refusedBySafetyPolicy":
            self = .refusedBySafetyPolicy(
                intent: try text("intent"), rule: try text("rule"), detail: try text("detail")
            )
        case "rateLimited":
            self = .rateLimited(
                intent: try text("intent"),
                limit: try container.optional(Int.self, "limit") ?? 0,
                window: try text("window")
            )
        case "circuitOpen":
            self = .circuitOpen(
                intent: try text("intent"),
                failures: try container.optional(Int.self, "failures") ?? 0,
                retryInSeconds: try container.optional(Double.self, "retryInSeconds") ?? 0
            )
        case "targetChanged":
            self = .targetChanged(
                intent: try text("intent"),
                approved: try text("approved"),
                now: try text("now")
            )
        case "approvalDenied":
            self = .approvalDenied(
                intent: try text("intent"),
                risk: try container.optional(RiskLevel.self, "risk") ?? .medium,
                reason: try text("reason")
            )
        case "cancelled": self = .cancelled(reason: try text("reason"))
        case "paused": self = .paused
        case "invalidArgument": self = .invalidArgument(try text("detail"))
        case "reasoningUnavailable": self = .reasoningUnavailable(try text("detail"))
        case "reasoningRejected": self = .reasoningRejected(try text("detail"))
        case "internalError": self = .internalError(try text("detail"))
        default:
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "unknown error \"\(name)\""
            ))
        }
    }

    private init(legacyFrom decoder: any Decoder) throws {
        let (name, body) = try WireCoding.legacyBody(decoder)
        func field(_ names: String...) -> String {
            for candidate in names {
                if let value = WireCoding.legacyOptionalField(String.self, body, candidate) { return value }
            }
            return ""
        }

        switch name {
        case "permissionDenied":
            self = .permissionDenied(
                (try? WireCoding.legacyField(RobotPermissionKind.self, body, "_0")) ?? .accessibility,
                detail: field("detail")
            )
        case "applicationNotFound": self = .applicationNotFound(field("_0"))
        case "applicationLaunchFailed": self = .applicationLaunchFailed(field("_0"), reason: field("reason"))
        case "windowNotFound": self = .windowNotFound(field("_0"))
        case "elementNotFound":
            self = .elementNotFound(
                query: field("query"), searched: WireCoding.legacyOptionalField(Int.self, body, "searched") ?? 0
            )
        case "ambiguousMatch":
            self = .ambiguousMatch(
                query: field("query"),
                candidates: WireCoding.legacyOptionalField([String].self, body, "candidates") ?? []
            )
        case "elementNotActionable":
            self = .elementNotActionable(element: field("element"), requested: field("requested"))
        case "actionFailed":
            self = .actionFailed(element: field("element"), action: field("action"), reason: field("reason"))
        case "accessibilityAPIError":
            self = .accessibilityAPIError(
                code: WireCoding.legacyOptionalField(Int32.self, body, "code") ?? 0, detail: field("detail")
            )
        case "timeout":
            self = .timeout(
                waitingFor: field("waitingFor"),
                seconds: WireCoding.legacyOptionalField(Double.self, body, "seconds") ?? 0
            )
        case "conditionNotMet": self = .conditionNotMet(field("_0"))
        case "processFailed":
            self = .processFailed(
                command: field("command"),
                exitCode: WireCoding.legacyOptionalField(Int32.self, body, "exitCode") ?? -1,
                stderr: field("stderr")
            )
        case "adapterUnavailable": self = .adapterUnavailable(field("_0"), reason: field("reason"))
        case "noExecutorAvailable": self = .noExecutorAvailable(intent: field("intent"))
        case "menuPathNotFound":
            self = .menuPathNotFound(
                application: field("application"),
                path: WireCoding.legacyOptionalField([String].self, body, "path") ?? [],
                failedAt: WireCoding.legacyOptionalField(Int.self, body, "failedAt") ?? 0,
                candidates: WireCoding.legacyOptionalField([String].self, body, "candidates") ?? []
            )
        case "refusedBySafetyPolicy":
            self = .refusedBySafetyPolicy(
                intent: field("intent"), rule: field("rule"), detail: field("detail")
            )
        case "rateLimited":
            self = .rateLimited(
                intent: field("intent"),
                limit: WireCoding.legacyOptionalField(Int.self, body, "limit") ?? 0,
                window: field("window")
            )
        case "circuitOpen":
            self = .circuitOpen(
                intent: field("intent"),
                failures: WireCoding.legacyOptionalField(Int.self, body, "failures") ?? 0,
                retryInSeconds: WireCoding.legacyOptionalField(Double.self, body, "retryInSeconds") ?? 0
            )
        case "targetChanged":
            self = .targetChanged(
                intent: field("intent"), approved: field("approved"), now: field("now")
            )
        case "approvalDenied":
            self = .approvalDenied(
                intent: field("intent"),
                risk: WireCoding.legacyOptionalField(RiskLevel.self, body, "risk") ?? .medium,
                reason: field("reason")
            )
        case "cancelled": self = .cancelled(reason: field("reason"))
        case "paused": self = .paused
        case "invalidArgument": self = .invalidArgument(field("_0"))
        case "reasoningUnavailable": self = .reasoningUnavailable(field("_0"))
        case "reasoningRejected": self = .reasoningRejected(field("_0"))
        case "internalError": self = .internalError(field("_0"))
        default:
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "unknown legacy error \"\(name)\""
            ))
        }
    }
}
