// Easy Clash: purpose-group and dedicated-mode rule injection.
//
// Called from ProfileActivationCoordinator.applyClientTransforms, the
// last client-side transform before the runtime YAML is handed to the
// kernel, so it applies under every overwrite mode (standard / script
// / custom) without touching the subscription itself.
//
// Behaviour:
//  - The seven purpose groups are appended to `proxy-groups` unless a
//    group of the same name already exists in the profile (then the
//    profile's own group wins and rules target it).
//  - Group members come from mihomo's include-all-proxies /
//    include-all-providers sweep, so every subscription node is
//    pickable per purpose. 国内直连 lists DIRECT first.
//  - Domain rules are prepended to `rules`: ChatGPT / GitHub / 视频
//    always; Claude / Antigravity only while their dedicated mode
//    is on. Prepending puts them ahead of subscription rules and
//    ahead of MATCH.
//  - Returns whether the document changed. Malformed shapes are left
//    untouched rather than rewritten into something unrecognisable.

import Foundation

enum EasyInjection {
    static func apply(to root: inout [String: Any]) -> Bool {
        var changed = false

        // Groups
        var groups = root["proxy-groups"] as? [[String: Any]] ?? []
        let existingNames = Set(groups.compactMap { $0["name"] as? String })
        for def in easyGroups where !existingNames.contains(def.name) {
            var group: [String: Any] = [
                "name": def.name,
                "type": "select",
                "include-all-proxies": true,
                "include-all-providers": true,
                "url": def.testURL,
                "interval": 300,
            ]
            if def.name == "国内直连" {
                group["proxies"] = ["DIRECT"]
            }
            groups.append(group)
            changed = true
        }
        if changed {
            root["proxy-groups"] = groups
        }

        // Rules
        var injected: [String] = []
        for def in easyGroups {
            let routed = def.alwaysRouted
                || (!def.serviceId.isEmpty && EasyModeStore.enabled(serviceId: def.serviceId))
            guard routed else { continue }
            injected.append(contentsOf: def.domains.map {
                "DOMAIN-SUFFIX,\($0),\(def.name)"
            })
        }
        if !injected.isEmpty {
            let existing = root["rules"] as? [String] ?? []
            let fresh = injected.filter { !existing.contains($0) }
            if !fresh.isEmpty {
                root["rules"] = fresh + existing
                changed = true
            }
        }

        return changed
    }

    /// Whether dedicated-mode rules need to land in `rules` right now.
    /// The large-rules fast path in the activation coordinator keeps
    /// the rules section out of the parsed document; when this is
    /// true that path must be skipped so rules are really injected.
    static var needsRuleInjection: Bool {
        EasyModeStore.claude || EasyModeStore.antigravity
            || easyGroups.contains { $0.alwaysRouted && !$0.domains.isEmpty }
    }
}
