// Easy Clash home sections: dedicated modes, exit IP, purpose
// groups, real-connection tests, Claude registration precheck.
//
// Copy standard: labels, status, values only. No explanatory
// subtitles, no translated-from-English mode names.

import ClashClientUI
import SwiftUI

struct EasyHomeSection: View {
    @ObservedObject var command: ClashCommandClient
    let isConnected: Bool
    let restartTunnel: () -> Void

    @State private var claudeMode = EasyModeStore.claude
    @State private var antigravityMode = EasyModeStore.antigravity
    @State private var ipInfo: EasyIpInfo?
    @State private var ipError: String?
    @State private var checkingIp = false
    @State private var testGroupName = "Claude"
    @State private var testResults: [EasyConnectResult] = []
    @State private var testing = false
    @State private var testError: String?

    var body: some View {
        VStack(spacing: ClashTheme.Spacing.section) {
            dedicatedModesCard
            exitIpCard
            groupsCard
            realConnectCard
            precheckCard
        }
        .task {
            if ipInfo == nil { await refreshIp() }
        }
    }

    // MARK: Dedicated modes

    private var dedicatedModesCard: some View {
        ClashOverviewCard {
            VStack(alignment: .leading, spacing: ClashTheme.Spacing.row) {
                cardTitle("专用模式")
                modeRow(
                    title: "Claude",
                    serviceId: "claude",
                    isOn: Binding(
                        get: { claudeMode },
                        set: { setMode(serviceId: "claude", value: $0) }
                    )
                )
                Divider()
                modeRow(
                    title: "Antigravity",
                    serviceId: "antigravity",
                    isOn: Binding(
                        get: { antigravityMode },
                        set: { setMode(serviceId: "antigravity", value: $0) }
                    )
                )
            }
        }
        .accessibilityIdentifier("easy.card.modes")
    }

    private func modeRow(title: String, serviceId: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: ClashTheme.Spacing.row) {
            Text(verbatim: title)
                .font(.body)
            regionBadge(serviceId: serviceId)
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
        }
    }

    @ViewBuilder
    private func regionBadge(serviceId: String) -> some View {
        if let ipInfo {
            switch easyRegionSupported(serviceId: serviceId, countryCode: ipInfo.countryCode) {
            case .some(true):
                badge("\(ipInfo.regionLabel) · 支持", tint: .green)
            case .some(false):
                badge("\(ipInfo.regionLabel) · 不支持", tint: .red)
            case .none:
                badge("\(ipInfo.regionLabel) · 未知", tint: .secondary)
            }
        }
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .font(.caption)
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.12), in: Capsule())
    }

    private func setMode(serviceId: String, value: Bool) {
        if serviceId == "claude" {
            claudeMode = value
            EasyModeStore.claude = value
        } else {
            antigravityMode = value
            EasyModeStore.antigravity = value
        }
        // Rules are injected at config build time; a running tunnel
        // must restart to pick the change up.
        if isConnected {
            restartTunnel()
            Task {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                await refreshIp()
            }
        }
    }

    // MARK: Exit IP

    private var exitIpCard: some View {
        ClashOverviewCard {
            VStack(alignment: .leading, spacing: ClashTheme.Spacing.row) {
                HStack {
                    cardTitle("出口 IP")
                    Spacer()
                    Button {
                        Task { await refreshIp() }
                    } label: {
                        if checkingIp {
                            ProgressView()
                        } else {
                            Text(verbatim: "检测")
                        }
                    }
                    .disabled(checkingIp)
                }
                if let ipInfo {
                    valueRow("IP", ipInfo.ip)
                    valueRow("地区", ipInfo.regionLabel)
                    if let isp = ipInfo.isp {
                        valueRow("ISP", isp)
                    }
                    let score = easyScoreIp(ipInfo, serviceId: "claude")
                    valueRow("Claude 评分", "\(score.score)")
                    ForEach(score.deductions, id: \.self) { line in
                        Text(verbatim: line)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    if !score.unknowns.isEmpty {
                        Text(verbatim: "未知：\(score.unknowns.joined(separator: "、"))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let ipError {
                    Text(verbatim: ipError)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                } else {
                    Text(verbatim: "未检测")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityIdentifier("easy.card.exit-ip")
    }

    private func refreshIp() async {
        checkingIp = true
        defer { checkingIp = false }
        switch await easyFetchExitIp() {
        case .ok(let info):
            ipInfo = info
            ipError = nil
        case .fail(let message):
            ipError = message
        }
    }

    // MARK: Purpose groups

    private var groupsCard: some View {
        ClashOverviewCard {
            VStack(alignment: .leading, spacing: ClashTheme.Spacing.row) {
                cardTitle("出口分组")
                ForEach(easyGroups) { def in
                    HStack(spacing: ClashTheme.Spacing.row) {
                        Text(verbatim: def.name)
                            .font(.body)
                        Spacer()
                        Text(verbatim: groupCurrentNode(def.name) ?? "未映射")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .accessibilityIdentifier("easy.card.groups")
    }

    /// Current selection per group, read from the kernel's /proxies
    /// snapshot. nil (rendered 未映射) when the tunnel is down or the
    /// group is absent — never a fabricated node name.
    private func groupCurrentNode(_ name: String) -> String? {
        guard let data = command.proxiesData,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let proxies = root["proxies"] as? [String: Any],
              let group = proxies[name] as? [String: Any],
              let now = group["now"] as? String, !now.isEmpty else { return nil }
        return now
    }

    private func groupMembers(_ name: String) -> [String] {
        guard let data = command.proxiesData,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let proxies = root["proxies"] as? [String: Any],
              let group = proxies[name] as? [String: Any],
              let all = group["all"] as? [String] else { return [] }
        return all
    }

    // MARK: Real-connection test

    private var realConnectCard: some View {
        ClashOverviewCard {
            VStack(alignment: .leading, spacing: ClashTheme.Spacing.row) {
                HStack {
                    cardTitle("真连接测试")
                    Spacer()
                    Button {
                        Task { await runBatchTest() }
                    } label: {
                        if testing {
                            ProgressView()
                        } else {
                            Text(verbatim: "测试")
                        }
                    }
                    .disabled(testing || !isConnected)
                }
                Picker("", selection: $testGroupName) {
                    ForEach(easyGroups.filter { !$0.serviceId.isEmpty }) { def in
                        Text(verbatim: def.name).tag(def.name)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if !isConnected {
                    Text(verbatim: "未连接")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if let testError {
                    Text(verbatim: testError)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                }
                ForEach(testResults) { result in
                    Button {
                        Task {
                            _ = await command.select(group: testGroupName, name: result.node)
                        }
                    } label: {
                        HStack(spacing: ClashTheme.Spacing.row) {
                            Text(verbatim: result.node)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                            if let status = result.httpStatus {
                                Text(verbatim: "\(status)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let totalMs = result.totalMs {
                                Text(verbatim: "\(totalMs) ms")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            badge(result.verdict.label, tint: verdictTint(result.verdict))
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .accessibilityIdentifier("easy.card.real-connect")
    }

    private func verdictTint(_ verdict: EasyVerdict) -> Color {
        switch verdict {
        case .ok: return .green
        case .regionBlocked, .nodeDown: return .red
        case .challenge, .unreachable: return .orange
        case .unknown: return .secondary
        }
    }

    /// Switch the group through each member in turn and request the
    /// service for real; restore the original selection afterwards.
    /// Sequential on purpose — parallel switching corrupts attribution.
    private func runBatchTest() async {
        guard let def = easyGroups.first(where: { $0.name == testGroupName }) else { return }
        let members = groupMembers(def.name)
        guard !members.isEmpty else {
            testError = "分组未注入或无节点"
            testResults = []
            return
        }
        guard let mixedPort = command.runningListenerPorts?.mixedPort, mixedPort > 0 else {
            testError = "未连接内核"
            testResults = []
            return
        }
        testing = true
        testError = nil
        defer { testing = false }

        let original = groupCurrentNode(def.name)
        var results: [EasyConnectResult] = []
        for name in members.prefix(12) {
            guard await command.select(group: def.name, name: name) else {
                results.append(EasyConnectResult(
                    node: name, verdict: .nodeDown, httpStatus: nil,
                    tlsMs: nil, totalMs: nil, detail: "切换失败"
                ))
                continue
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
            results.append(await easyRealConnect(
                nodeLabel: name, url: def.testURL, mixedPort: mixedPort
            ))
            testResults = sorted(results)
        }
        if let original {
            _ = await command.select(group: def.name, name: original)
        }
        testResults = sorted(results)
    }

    private func sorted(_ results: [EasyConnectResult]) -> [EasyConnectResult] {
        results.sorted {
            if $0.verdict.rawValue != $1.verdict.rawValue {
                return $0.verdict.rawValue < $1.verdict.rawValue
            }
            return ($0.totalMs ?? Int.max) < ($1.totalMs ?? Int.max)
        }
    }

    // MARK: Claude registration precheck

    private var precheckCard: some View {
        let items = easyClaudeRegistrationPrecheck(ipInfo)
        return ClashOverviewCard {
            VStack(alignment: .leading, spacing: ClashTheme.Spacing.row) {
                HStack {
                    cardTitle("Claude 注册预检")
                    Spacer()
                    badge(
                        easyPrecheckAllPass(items) ? "可尝试" : "未通过",
                        tint: easyPrecheckAllPass(items) ? .green : .orange
                    )
                }
                ForEach(items) { item in
                    HStack(spacing: ClashTheme.Spacing.row) {
                        Text(verbatim: item.label)
                            .font(.subheadline)
                        Spacer()
                        Text(verbatim: item.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        badge(item.state, tint: precheckTint(item.state))
                    }
                }
            }
        }
        .accessibilityIdentifier("easy.card.precheck")
    }

    private func precheckTint(_ state: String) -> Color {
        switch state {
        case "通过": return .green
        case "不通过": return .red
        case "未接入": return .orange
        default: return .secondary
        }
    }

    // MARK: Shared

    private func cardTitle(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.title2.weight(.semibold))
    }

    private func valueRow(_ label: String, _ value: String) -> some View {
        HStack(spacing: ClashTheme.Spacing.row) {
            Text(verbatim: label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Text(verbatim: value)
                .font(.subheadline)
                .lineLimit(1)
        }
    }
}
