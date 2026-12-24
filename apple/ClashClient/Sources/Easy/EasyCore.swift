// Easy Clash: purpose groups, dedicated modes, exit-IP scoring,
// real-connection tests, Claude registration precheck.
//
// Ported from the ClashMi fork (easy-clash-ios, Dart) onto the
// ProjectClash native base. Principles kept intact:
//  - Unknown signals are never fabricated: no deduction, listed unknown.
//  - A region the target service does not support deducts 50: a clean
//    IP in the wrong country still gets blocked.
//  - Lookup / injection failure is an explicit error, never a guess.
//
// iOS note: per-app routing is not available to third-party apps
// (NetworkExtension has no per-app exclusion API outside managed/MDM
// deployments). Purpose groups therefore map to domain rules only;
// there is deliberately no fake per-app switch in the UI.

import Foundation

// MARK: - Groups and service presets

struct EasyGroupDef: Identifiable {
    let name: String
    let serviceId: String
    let domains: [String]
    let testURL: String
    /// Rules for this group are always prepended. Claude / Antigravity
    /// are gated by their dedicated-mode toggles instead.
    let alwaysRouted: Bool

    var id: String { name }
}

// Domain lists are deliberately narrow. Antigravity in particular must
// not swallow all of google.com / accounts.google.com, or Google login
// for every other app gets dragged into the group. Lists need periodic
// re-verification against the services' actual endpoints.
let easyGroups: [EasyGroupDef] = [
    EasyGroupDef(
        name: "Claude", serviceId: "claude",
        domains: ["claude.ai", "anthropic.com", "claude.com"],
        testURL: "https://claude.ai/", alwaysRouted: false
    ),
    EasyGroupDef(
        name: "Antigravity", serviceId: "antigravity",
        domains: [
            "antigravity.google",
            "cloudcode-pa.googleapis.com",
            "daily-cloudcode-pa.googleapis.com",
            "generativelanguage.googleapis.com",
        ],
        testURL: "https://antigravity.google/", alwaysRouted: false
    ),
    EasyGroupDef(
        name: "ChatGPT", serviceId: "chatgpt",
        domains: ["chatgpt.com", "openai.com", "oaistatic.com", "oaiusercontent.com"],
        testURL: "https://chatgpt.com/", alwaysRouted: true
    ),
    EasyGroupDef(
        name: "GitHub", serviceId: "github",
        domains: ["github.com", "githubusercontent.com", "githubassets.com"],
        testURL: "https://github.com/", alwaysRouted: true
    ),
    EasyGroupDef(
        name: "日常", serviceId: "", domains: [],
        testURL: "https://www.gstatic.com/generate_204", alwaysRouted: false
    ),
    EasyGroupDef(
        name: "视频", serviceId: "",
        domains: ["youtube.com", "googlevideo.com", "netflix.com", "nflxvideo.net"],
        testURL: "https://www.youtube.com/", alwaysRouted: true
    ),
    EasyGroupDef(
        name: "国内直连", serviceId: "", domains: [],
        testURL: "https://www.baidu.com/", alwaysRouted: false
    ),
]

func easyGroup(serviceId: String) -> EasyGroupDef? {
    easyGroups.first { $0.serviceId == serviceId }
}

// MARK: - Dedicated mode store

enum EasyModeStore {
    private static let claudeKey = "easy.mode.claude"
    private static let antigravityKey = "easy.mode.antigravity"

    private static var defaults: UserDefaults { GlobalConfig.appGroupDefaults }

    static var claude: Bool {
        get { defaults.bool(forKey: claudeKey) }
        set { defaults.set(newValue, forKey: claudeKey) }
    }

    static var antigravity: Bool {
        get { defaults.bool(forKey: antigravityKey) }
        set { defaults.set(newValue, forKey: antigravityKey) }
    }

    static func enabled(serviceId: String) -> Bool {
        switch serviceId {
        case "claude": return claude
        case "antigravity": return antigravity
        default: return false
        }
    }
}

// MARK: - Region support

// true = officially usable, false = officially not supported,
// absent = unknown (rendered 未知, never guessed).
// Key case: Hong Kong supports Antigravity but not Claude / ChatGPT.
// Data as of 2026; re-verify against official pages before release.
let easyRegionSupport: [String: [String: Bool]] = [
    "claude": [
        "HK": false, "TW": true, "JP": true, "SG": true, "US": true,
        "KR": true, "CN": false, "GB": true, "DE": true, "AU": true,
        "CA": true,
    ],
    "antigravity": [
        "HK": true, "TW": true, "JP": true, "SG": true, "US": true,
        "KR": true, "CN": false, "GB": true, "DE": true, "AU": true,
        "CA": true,
    ],
    "chatgpt": [
        "HK": false, "TW": true, "JP": true, "SG": true, "US": true,
        "KR": true, "CN": false, "GB": true, "DE": true, "AU": true,
        "CA": true,
    ],
]

let easyRegionNames: [String: String] = [
    "HK": "香港", "TW": "台湾", "JP": "日本", "SG": "新加坡",
    "US": "美国", "KR": "韩国", "CN": "中国大陆", "GB": "英国",
    "DE": "德国", "AU": "澳大利亚", "CA": "加拿大",
]

func easyRegionSupported(serviceId: String, countryCode: String?) -> Bool? {
    guard let countryCode, !countryCode.isEmpty,
          let table = easyRegionSupport[serviceId] else { return nil }
    return table[countryCode.uppercased()]
}

// MARK: - Exit IP

struct EasyIpInfo {
    let ip: String
    let countryCode: String?
    let country: String?
    let city: String?
    let isp: String?
    /// datacenter | mobile | unknown
    let connectionType: String
    let isProxy: Bool?
    let source: String

    var regionLabel: String {
        let code = countryCode?.uppercased()
        let name = code.flatMap { easyRegionNames[$0] } ?? country ?? code
        guard let name else { return "未知" }
        if let city, !city.isEmpty { return "\(name) · \(city)" }
        return name
    }
}

struct EasyIpScore {
    let score: Int
    let deductions: [String]
    let unknowns: [String]
}

func easyScoreIp(_ info: EasyIpInfo, serviceId: String? = nil) -> EasyIpScore {
    var deductions: [String] = []
    var unknowns: [String] = []
    var points = 0
    func deduct(_ p: Int, _ reason: String) {
        points += p
        deductions.append("-\(p) \(reason)")
    }

    switch info.connectionType {
    case "datacenter": deduct(25, "机房 IP")
    case "mobile": deduct(5, "移动网络 IP")
    default: unknowns.append("连接类型")
    }
    if let isProxy = info.isProxy {
        if isProxy { deduct(35, "公开代理 IP") }
    } else {
        unknowns.append("公开代理")
    }
    // DNS / WebRTC / IPv6 leak probes are not wired yet: unknown,
    // not silently treated as clean.
    unknowns.append(contentsOf: ["DNS 泄漏", "WebRTC 泄漏", "IPv6 泄漏"])

    if let serviceId {
        switch easyRegionSupported(serviceId: serviceId, countryCode: info.countryCode) {
        case .some(false):
            deduct(50, "\(info.regionLabel)：地区不支持")
        case .none:
            unknowns.append("地区支持")
        case .some(true):
            break
        }
    }
    return EasyIpScore(
        score: max(0, min(100, 100 - points)),
        deductions: deductions,
        unknowns: unknowns
    )
}

enum EasyIpResult {
    case ok(EasyIpInfo)
    case fail(String)
}

/// Real public-IP lookup. With the tunnel up the request leaves
/// through it, so this reports the exit IP. Fallback chain
/// ipwho.is -> ip-api.com; total failure is an explicit error.
func easyFetchExitIp() async -> EasyIpResult {
    var attempts: [String] = []
    for provider in ["ipwho.is", "ip-api.com"] {
        do {
            let info = provider == "ipwho.is"
                ? try await easyFetchIpwho()
                : try await easyFetchIpApi()
            if let info { return .ok(info) }
            attempts.append("\(provider) 无数据")
        } catch {
            attempts.append("\(provider) \(type(of: error))")
        }
    }
    return .fail("查询失败：\(attempts.joined(separator: "；"))")
}

private func easyGetJson(_ url: String) async throws -> [String: Any]? {
    guard let endpoint = URL(string: url) else { return nil }
    var request = URLRequest(url: endpoint)
    request.timeoutInterval = 8
    request.setValue("EasyClash/0.1", forHTTPHeaderField: "User-Agent")
    let (data, response) = try await URLSession.shared.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return try JSONSerialization.jsonObject(with: data) as? [String: Any]
}

private func easyFetchIpwho() async throws -> EasyIpInfo? {
    guard let json = try await easyGetJson("https://ipwho.is/"),
          json["success"] as? Bool != false,
          let ip = json["ip"] as? String, !ip.isEmpty else { return nil }
    let connection = json["connection"] as? [String: Any]
    return EasyIpInfo(
        ip: ip,
        countryCode: json["country_code"] as? String,
        country: json["country"] as? String,
        city: json["city"] as? String,
        isp: connection?["isp"] as? String,
        connectionType: "unknown",
        isProxy: nil,
        source: "ipwho.is"
    )
}

private func easyFetchIpApi() async throws -> EasyIpInfo? {
    let url = "http://ip-api.com/json/?fields=status,country,countryCode,city,isp,proxy,hosting,mobile,query"
    guard let json = try await easyGetJson(url),
          json["status"] as? String == "success",
          let ip = json["query"] as? String, !ip.isEmpty else { return nil }
    let connectionType: String
    if json["hosting"] as? Bool == true {
        connectionType = "datacenter"
    } else if json["mobile"] as? Bool == true {
        connectionType = "mobile"
    } else {
        connectionType = "unknown"
    }
    return EasyIpInfo(
        ip: ip,
        countryCode: json["countryCode"] as? String,
        country: json["country"] as? String,
        city: json["city"] as? String,
        isp: json["isp"] as? String,
        connectionType: connectionType,
        isProxy: json["proxy"] as? Bool,
        source: "ip-api.com"
    )
}

// MARK: - Real-connection test

enum EasyVerdict: Int {
    case ok
    case nodeDown
    case unreachable
    case regionBlocked
    case challenge
    case unknown

    var label: String {
        switch self {
        case .ok: return "正常"
        case .nodeDown: return "节点不通"
        case .unreachable: return "服务不可达"
        case .regionBlocked: return "地区不支持"
        case .challenge: return "触发验证"
        case .unknown: return "未知"
        }
    }
}

struct EasyConnectResult: Identifiable {
    let node: String
    let verdict: EasyVerdict
    let httpStatus: Int?
    /// TLS handshake time is not separable through URLSession's proxy
    /// path; always nil here rather than estimated.
    let tlsMs: Int?
    let totalMs: Int?
    let detail: String?

    var id: String { node }
}

func easyClassify(status: Int?, bodyLower: String) -> EasyVerdict {
    guard let status else { return .unknown }
    if bodyLower.contains("not available in your")
        || bodyLower.contains("unsupported_country")
        || bodyLower.contains("地区不支持") {
        return .regionBlocked
    }
    if bodyLower.contains("challenge")
        || bodyLower.contains("verify you are human")
        || bodyLower.contains("captcha") {
        return .challenge
    }
    if (200..<400).contains(status) { return .ok }
    if status == 403 { return .challenge }
    if status >= 500 { return .unreachable }
    return .unknown
}

/// Real request to `url` through the local mixed port, i.e. through
/// whichever node the relevant group currently selects. This is a
/// service reachability test, not a ping.
func easyRealConnect(nodeLabel: String, url: String, mixedPort: Int32) async -> EasyConnectResult {
    guard mixedPort > 0, let endpoint = URL(string: url) else {
        return EasyConnectResult(
            node: nodeLabel, verdict: .nodeDown, httpStatus: nil,
            tlsMs: nil, totalMs: nil, detail: "未连接内核"
        )
    }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.connectionProxyDictionary = [
        kCFNetworkProxiesHTTPEnable as String: true,
        kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
        kCFNetworkProxiesHTTPPort as String: Int(mixedPort),
        kCFNetworkProxiesHTTPSEnable as String: true,
        kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
        kCFNetworkProxiesHTTPSPort as String: Int(mixedPort),
    ]
    configuration.timeoutIntervalForRequest = 12
    configuration.timeoutIntervalForResource = 12
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }

    var request = URLRequest(url: endpoint)
    request.setValue("EasyClash/0.1", forHTTPHeaderField: "User-Agent")
    request.setValue("text/html", forHTTPHeaderField: "Accept")

    let start = Date()
    do {
        let (data, response) = try await session.data(for: request)
        let totalMs = Int(Date().timeIntervalSince(start) * 1000)
        let status = (response as? HTTPURLResponse)?.statusCode
        let body = String(decoding: data.prefix(16384), as: UTF8.self).lowercased()
        return EasyConnectResult(
            node: nodeLabel,
            verdict: easyClassify(status: status, bodyLower: body),
            httpStatus: status, tlsMs: nil, totalMs: totalMs, detail: nil
        )
    } catch let error as URLError where error.code == .timedOut {
        return EasyConnectResult(
            node: nodeLabel, verdict: .unreachable, httpStatus: nil,
            tlsMs: nil,
            totalMs: Int(Date().timeIntervalSince(start) * 1000),
            detail: "超时"
        )
    } catch let error as URLError
        where [.cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet]
            .contains(error.code) {
        return EasyConnectResult(
            node: nodeLabel, verdict: .nodeDown, httpStatus: nil,
            tlsMs: nil,
            totalMs: Int(Date().timeIntervalSince(start) * 1000),
            detail: error.localizedDescription
        )
    } catch {
        return EasyConnectResult(
            node: nodeLabel, verdict: .unknown, httpStatus: nil,
            tlsMs: nil,
            totalMs: Int(Date().timeIntervalSince(start) * 1000),
            detail: String(describing: type(of: error))
        )
    }
}

// MARK: - Claude registration precheck

struct EasyPrecheckItem: Identifiable {
    let label: String
    /// 通过 | 不通过 | 未接入 | 未知
    let state: String
    let detail: String

    var id: String { label }
}

/// Diagnostic only. Passing every item means "可尝试", never a promise
/// that registration succeeds, and nothing here bypasses verification.
/// DNS / IPv6 / WebRTC / timezone-language probes are not wired yet,
/// so the verdict cannot currently reach 可尝试.
func easyClaudeRegistrationPrecheck(_ info: EasyIpInfo?) -> [EasyPrecheckItem] {
    guard let info else {
        return [EasyPrecheckItem(label: "出口 IP", state: "未知", detail: "未检测")]
    }
    let supported = easyRegionSupported(serviceId: "claude", countryCode: info.countryCode)
    let score = easyScoreIp(info, serviceId: "claude")
    let scoreDetail = score.deductions.isEmpty
        ? "\(score.score) 分"
        : "\(score.score) 分 · \(score.deductions.joined(separator: " · "))"
    return [
        EasyPrecheckItem(
            label: "出口地区",
            state: supported == nil ? "未知" : (supported! ? "通过" : "不通过"),
            detail: info.regionLabel
        ),
        EasyPrecheckItem(
            label: "住宅 / 机房",
            state: info.connectionType == "unknown"
                ? "未知"
                : (info.connectionType == "datacenter" ? "不通过" : "通过"),
            detail: info.connectionType
        ),
        EasyPrecheckItem(
            label: "代理 / VPN 风险",
            state: info.isProxy == nil ? "未知" : (info.isProxy! ? "不通过" : "通过"),
            detail: info.isProxy == nil ? "数据源无此信号" : "\(info.isProxy!)"
        ),
        EasyPrecheckItem(label: "DNS 出口一致", state: "未接入", detail: "探针未接"),
        EasyPrecheckItem(label: "IPv6 泄漏", state: "未接入", detail: "探针未接"),
        EasyPrecheckItem(label: "WebRTC 泄漏", state: "未接入", detail: "探针未接"),
        EasyPrecheckItem(label: "时区 / 语言一致", state: "未接入", detail: "探针未接"),
        EasyPrecheckItem(
            label: "综合评分",
            state: score.deductions.isEmpty ? "通过" : "不通过",
            detail: scoreDetail
        ),
    ]
}

func easyPrecheckAllPass(_ items: [EasyPrecheckItem]) -> Bool {
    items.allSatisfy { $0.state == "通过" }
}
