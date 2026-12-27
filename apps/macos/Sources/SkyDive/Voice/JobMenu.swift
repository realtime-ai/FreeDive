import Foundation

struct LiveTask: Identifiable {
    let id: String
    let title: String
    let state: String
    let delivery: String
    let result: String
    let sources: [URL]
    let category: String
    var active: Bool {
        state != "cancelled" && (state == "running" || ["speaking", "waiting"].contains(delivery))
    }
    init?(_ msg: Message) {
        guard let key = msg["task_id"] as? String else { return nil }
        id = key
        title = msg["title"] as? String ?? "后台任务"
        state = msg["state"] as? String ?? ""
        delivery = msg["delivery"] as? String ?? ""
        category = msg["category"] as? String ?? ""
        result = msg["result"] as? String ?? ""
        sources = (msg["sources"] as? [String] ?? []).compactMap(URL.init(string:))
            .filter { ["http", "https"].contains($0.scheme) && $0.host != nil }
    }
}
