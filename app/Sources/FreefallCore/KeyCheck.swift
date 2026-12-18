import Foundation

/// Checks a pasted API key before it is saved to the Keychain: one free
/// request that lists models or describes the key. No screenshot, no prompt,
/// nothing billed. The request goes where the brain will send that key: the
/// company's own API, or the base URL the user set for it (a gateway or a
/// proxy, `FREEFALL_<VENDOR>_BASE_URL` or `[base_urls]` in the brain's
/// config). A base URL the brain itself would refuse never gets the key; the
/// key is then saved without a check and shown as not verified, so a gateway
/// user can always finish setup.
public enum KeyCheck {
    public enum Verdict: Equatable, Sendable {
        /// The company (or the gateway) accepted the key.
        case valid
        /// The company accepted the key but is limiting it (quota or rate).
        case limited
        /// The company refused the key.
        case refused
        /// No answer we can trust (offline, a server error): the user decides.
        case unreachable
        /// Saved without a check: a custom base URL that was not checked, or
        /// a gateway that gave no usable answer.
        case notVerified
        /// Outskill fix: the company answered, but its free request does not
        /// look at the key (NVIDIA's /v1/models answers 200 to any key, or to
        /// none), so only the key's shape was checked. Saved.
        case shapeOnly
        /// Outskill fix: the key does not start the way this company's keys do
        /// (NVIDIA: nvapi-). Not saved unless the user says so.
        case wrongShape

        /// Whether to save without asking again.
        public var saves: Bool { self == .valid || self == .limited || self == .notVerified || self == .shapeOnly }

        public var message: String {
            switch self {
            case .valid: return "Key checked and saved in the Keychain."
            case .limited: return "Key accepted and saved, but the company says it is over its limit or out of credit."
            case .refused: return "The company refused this key. Check it and paste it again."
            case .unreachable: return "Could not check the key (no connection?). Save it anyway, or try again."
            case .notVerified: return "Saved in the Keychain, not verified: your custom base URL could not confirm the key."
            case .shapeOnly:
                return "Saved in the Keychain. The company answered, but it does not confirm keys for free, so only the key's shape was checked. The first request will tell."
            case .wrongShape: return "This does not look like a key from this company (see where to get one below). Check it and paste it again."
            }
        }
    }

    /// The brain's vendor and default base URL for a provider (src/freefall/config.py
    /// DEFAULT_BASE_URLS), the check's path under it and the key's header.
    struct Route {
        let vendor: String
        let base: String
        let path: String
        let headers: (String) -> [String: String]
        /// Outskill fix: how this company's keys start (nil: no rule), and
        /// whether the check request really looks at the key.
        var keyPrefix: String? = nil
        var verifiesKey = true
    }

    static func route(_ provider: String) -> Route? {
        let bearer: (String) -> [String: String] = { ["Authorization": "Bearer \($0)"] }
        switch provider {
        case "OpenAI": return Route(vendor: "openai", base: "https://api.openai.com/v1", path: "/models", headers: bearer)
        case "Anthropic":
            return Route(vendor: "anthropic", base: "https://api.anthropic.com/v1", path: "/models",
                         headers: { ["x-api-key": $0, "anthropic-version": "2023-06-01"] })
        case "Gemini":
            return Route(vendor: "gemini", base: "https://generativelanguage.googleapis.com/v1beta", path: "/models",
                         headers: { ["x-goog-api-key": $0] })
        case "OpenRouter": return Route(vendor: "openrouter", base: "https://openrouter.ai/api/v1", path: "/key", headers: bearer)
        case "DeepSeek": return Route(vendor: "deepseek", base: "https://api.deepseek.com", path: "/models", headers: bearer)
        // Outskill fix: NVIDIA (build.nvidia.com). GET /v1/models with the key
        // as Bearer, like the others, but NVIDIA answers it without looking at
        // the key (checked 17 Dec 2026: 200 with no key and with a fake one),
        // so a 2xx only proves the address; the nvapi- prefix is checked first.
        case "NVIDIA":
            return Route(vendor: "nvidia", base: "https://integrate.api.nvidia.com/v1", path: "/models", headers: bearer,
                         keyPrefix: "nvapi-", verifiesKey: false)
        default: return nil
        }
    }

    /// The brain's vendor name for a provider (`openai`, `anthropic` ...), nil without a key check.
    public static func vendor(provider: String) -> String? { route(provider)?.vendor }

    /// Would the brain send keys to this base URL? The same rule as
    /// `check_base_url` in src/freefall/config.py: http or https with a
    /// host, no credentials in the URL, and cleartext http only to this Mac
    /// (or with FREEFALL_ALLOW_CLEARTEXT_BASE_URL=1).
    public static func brainAllows(baseURL: String, allowCleartext: Bool = false) -> Bool {
        guard let c = URLComponents(string: baseURL), let scheme = c.scheme?.lowercased(),
              let host = c.host, !host.isEmpty, c.user == nil, c.password == nil,
              !(c.percentEncodedHost ?? "").contains("@") else { return false }
        switch scheme {
        case "https": return true
        case "http": return allowCleartext || Disclosure.isLoopback(host: host.hasSuffix(".") ? String(host.dropLast()) : host)
        default: return false
        }
    }

    /// What a check does for this provider and base URL.
    public enum Plan: Equatable {
        /// Send this request (to the company, or to an allowed custom base URL).
        case send(URLRequest, custom: Bool)
        /// Save without sending the key anywhere: a custom base URL the brain would refuse.
        case saveUnchecked
        /// Nothing to check (no key, or a provider without a key).
        case none
    }

    /// `baseURL`: the custom base URL the brain will use for this provider,
    /// nil or empty for the company's own API.
    public static func plan(provider: String, key: String, baseURL: String? = nil,
                            allowCleartext: Bool = false) -> Plan {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty, let r = route(provider) else { return .none }
        let custom = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
        let isCustom = !custom.isEmpty && custom != r.base
        if isCustom && !brainAllows(baseURL: custom, allowCleartext: allowCleartext) { return .saveUnchecked }
        guard let url = URL(string: (isCustom ? custom : r.base) + r.path) else { return .saveUnchecked }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.httpMethod = "GET"
        for (h, v) in r.headers(k) { req.setValue(v, forHTTPHeaderField: h) }
        return .send(req, custom: isCustom)
    }

    /// The check request for a provider's own API (BrainLaunch provider name),
    /// nil when it has no key to check.
    public static func request(provider: String, key: String) -> URLRequest? {
        if case .send(let r, _) = plan(provider: provider, key: key) { return r }
        return nil
    }

    /// The HTTP status of the check -> a verdict. nil = no response at all.
    /// A custom base URL that gives no usable answer (a gateway without a
    /// models list, a server error, no connection) saves the key as not
    /// verified instead of blocking setup; a refusal is still a refusal.
    public static func verdict(status: Int?, custom: Bool = false) -> Verdict {
        guard let status else { return custom ? .notVerified : .unreachable }
        switch status {
        case 200..<300: return .valid
        case 401, 403: return .refused
        case 402, 429: return .limited
        case 400 where !custom: return .refused  // Gemini answers 400 API_KEY_INVALID
        default: return custom ? .notVerified : .unreachable
        }
    }

    /// Runs the check. `send` is the network (URLSession in the app, a stub in tests).
    public static func check(provider: String, key: String, baseURL: String? = nil, allowCleartext: Bool = false,
                             send: (URLRequest) async -> Int?) async -> Verdict {
        // Outskill fix: a key that does not start like this company's keys is
        // never sent anywhere (it may be another company's key).
        if let r = route(provider), let prefix = r.keyPrefix,
           !key.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(prefix) {
            return .wrongShape
        }
        switch plan(provider: provider, key: key, baseURL: baseURL, allowCleartext: allowCleartext) {
        case .none: return .unreachable
        case .saveUnchecked: return .notVerified
        case .send(let r, let custom):
            let v = verdict(status: await send(r), custom: custom)
            // Outskill fix: a 2xx from a check that ignores the key proves only the address.
            if v == .valid, route(provider)?.verifiesKey == false { return .shapeOnly }
            return v
        }
    }
}
