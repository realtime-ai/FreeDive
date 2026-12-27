import LiveHarness
import Foundation

/// Refines raw VLM normalized coordinates `(x, y)` (0...1000) by snapping slight visual
/// estimation drift onto the exact matching accessibility control when unambiguous.
public enum CoordinateSnapper {
    private static let genericLabels: Set<String> = [
        "按钮", "输入框", "文本框", "链接", "区域", "页面", "页面内容区", "时间线内容区",
        "空白处", "内容区", "列表", "窗口", "图标", "选项",
        "button", "input", "field", "link", "area", "page", "content", "icon", "item", "text"
    ]

    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXSearchField",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXComboBox", "AXTab", "AXMenuItem", "AXDisclosureTriangle", "AXCell"
    ]

    /// Returns the best matching enabled `WindowElement` near `(x, y)` in 0...1000 coordinates,
    /// or `nil` when the click intentionally targets open space or has no clear control nearby.
    public static func snap(x: Int, y: Int, label: String, elements: [WindowElement]) -> WindowElement? {
        guard (0...1000).contains(x), (0...1000).contains(y), !elements.isEmpty else { return nil }
        let enabled = elements.filter(\.enabled)
        guard !enabled.isEmpty else { return nil }

        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // Stage 1: Named snap — if the model named a specific control (e.g. "Post", "发送", "搜索框")
        // and a matching AX control lies within 48 normalized units (~60–110pt), snap to its center.
        let hasSpecificLabel = cleanLabel.count >= 2 && !genericLabels.contains(cleanLabel)
        if hasSpecificLabel {
            var bestNamed: (element: WindowElement, dist: Double)?
            for el in enabled {
                let title = el.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard title.count >= 2 else { continue }
                let matches = (title == cleanLabel) || title.contains(cleanLabel) || cleanLabel.contains(title)
                guard matches else { continue }
                let dist = hypot(Double(el.centerX - x), Double(el.centerY - y))
                let insideExpanded = point(x, y, inside: el, padding: 26)
                guard dist <= 48 || insideExpanded else { continue }
                if bestNamed == nil || dist < bestNamed!.dist {
                    bestNamed = (el, dist)
                }
            }
            if let hit = bestNamed {
                return hit.element
            }
            // The model named a specific visible control (e.g. floating right-click menu item "撤回")
            // that is NOT present in the main window's AX tree. Never hijack that coordinate onto an
            // unrelated underlying main-window button (e.g. "快速会议") via blind proximity snapping.
            return nil
        }

        // Stage 2: Tight proximity snap (only for unlabeled or generic-labeled clicks) — rescue slight
        // ±10..25pt misses on small/medium interactive controls without hijacking blank canvas or popups.
        var candidates: [(element: WindowElement, edgeDist: Double, centerDist: Double)] = []
        for el in enabled {
            guard interactiveRoles.contains(el.role) else { continue }
            guard el.width >= 4, el.height >= 4, el.width <= 240, el.height <= 110 else { continue }
            let eDist = edgeDistance(x: x, y: y, element: el)
            guard eDist <= 12 else { continue }
            let cDist = hypot(Double(el.centerX - x), Double(el.centerY - y))
            guard cDist <= 28 else { continue }
            candidates.append((el, eDist, cDist))
        }
        guard !candidates.isEmpty else { return nil }
        candidates.sort {
            if abs($0.edgeDist - $1.edgeDist) > 1.5 { return $0.edgeDist < $1.edgeDist }
            return $0.centerDist < $1.centerDist
        }
        if candidates.count >= 2,
           candidates[0].edgeDist > 0,
           abs(candidates[0].centerDist - candidates[1].centerDist) < 4 {
            // Ambiguous midpoint between two neighboring buttons: keep raw point rather than guessing.
            return nil
        }
        return candidates[0].element
    }

    private static func point(_ x: Int, _ y: Int, inside el: WindowElement, padding: Int) -> Bool {
        x >= (el.x - padding) && x <= (el.x + el.width + padding) &&
        y >= (el.y - padding) && y <= (el.y + el.height + padding)
    }

    private static func edgeDistance(x: Int, y: Int, element el: WindowElement) -> Double {
        let dx: Int
        if x < el.x { dx = el.x - x }
        else if x > el.x + el.width { dx = x - (el.x + el.width) }
        else { dx = 0 }

        let dy: Int
        if y < el.y { dy = el.y - y }
        else if y > el.y + el.height { dy = y - (el.y + el.height) }
        else { dy = 0 }

        return hypot(Double(dx), Double(dy))
    }
}
