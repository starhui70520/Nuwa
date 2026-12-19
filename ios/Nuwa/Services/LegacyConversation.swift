import Foundation

/// 模块职责：将旧版/外部导出的 `mapping` 树形对话结构转换为 Nuwa 统一的“父节点先于子节点（parent-before-child）”线性 `chat_sessions` 消息数组表示。
/// 调用链与依赖：上游由历史会话导入与迁移流程（如 `SessionTransferService`）调用；纯 `Foundation` JSON 字典转换，无外部状态依赖。
/// 核心约束：
/// 1. 显式栈迭代 DFS 遍历（不用递归），保持兄弟节点原始顺序并借助 `visited` 集合免疫有环脏数据或超深会话导致的栈溢出。
/// 2. 兼容仅有 `parent`/`parent_id` 而 `children` 为空的导出格式；不可达孤立分支也会按字典序补齐遍历。
/// 3. 历史附件无法获取实体字节时仅归一化保留文件元数据（`id` / `file_name` / `file_size` / `is_image`）。
enum LegacyConversation {
    typealias Object = [String: Any]

    /// 将字符串或 `NSNumber` 节点标识符统一归一化为非空字符串键。
    private static func key(_ value: Any?) -> String? {
        if let id = value as? String, !id.isEmpty { return id }
        return (value as? NSNumber)?.stringValue
    }

    /// 将包含 `mapping` 节点图的旧版会话字典转换为含自增整型 `id`、`parent_id` 与 `current_message_id` 的标准会话对象。
    static func convert(_ source: Object) -> Object? {
        guard let mapping = source["mapping"] as? [String: Object] else { return nil }
        var children: [String: [String]] = [:]
        var listed = Set<String>()
        let keys = mapping.keys.sorted()
        for id in keys {
            let edges = (mapping[id]?["children"] as? [Any] ?? []).compactMap(key)
            children[id] = edges
            listed.formUnion(edges)
        }
        // Some exports have parent links but empty children arrays.
        for id in keys where !listed.contains(id) {
            guard let parent = key(mapping[id]?["parent"] ?? mapping[id]?["parent_id"]),
                  mapping[parent] != nil, parent != id else { continue }
            children[parent, default: []].append(id)
            listed.insert(id)
        }

        let preferred = key(source["current_node"] ?? source["current_message_id"])
        var selected: Int?
        var lastReachable: Int?
        var rows = [Object]()
        var visited = Set<String>()

        func visit(_ start: String, selectByDefault: Bool) {
            var stack: [(String, Int?)] = [(start, nil)]
            while let (id, parent) = stack.popLast() {
                guard let node = mapping[id], visited.insert(id).inserted else { continue }
                var ancestor = parent
                if let message = node["message"] as? Object, var row = normalize(message) {
                    let index = rows.count + 1
                    row["id"] = index
                    row["parent_id"] = parent.map { $0 as Any } ?? NSNull()
                    if row["inserted_at"] == nil { row["inserted_at"] = source["inserted_at"] }
                    rows.append(row)
                    ancestor = index
                    if selectByDefault { lastReachable = index }
                    if let preferred, preferred == id || preferred == key(message["id"]) { selected = index }
                }
                // Iterative traversal keeps the original sibling order and bounds cycles.
                for child in (children[id] ?? []).reversed() { stack.append((child, ancestor)) }
            }
        }

        if mapping["root"] != nil { visit("root", selectByDefault: true) }
        for id in keys where !listed.contains(id) && !visited.contains(id) {
            visit(id, selectByDefault: lastReachable == nil)
        }
        for id in keys where !visited.contains(id) { visit(id, selectByDefault: lastReachable == nil) }

        var result: Object = [:]
        for field in ["title", "inserted_at", "updated_at", "pinned", "pinned_at"] {
            result[field] = source[field]
        }
        result["id"] = key(source["id"])
        result["messages"] = rows
        result["current_message_id"] = selected ?? lastReachable
        return result
    }

    /// 归一化单条原始消息节点的角色（`USER` / `ASSISTANT`）、片段列表（文本、文件元数据、搜索工具调用）及开关标记；无有效内容时返回 `nil`。
    private static func normalize(_ message: Object) -> Object? {
        var fragments = [Object]()
        let role = (message["role"] as? String ?? "").uppercased()
        var user = role == "USER" || role == "REQUEST"
        var search = false
        for var fragment in message["fragments"] as? [Object] ?? [] {
            let type = (fragment["type"] as? String ?? "").uppercased()
            switch type {
            case "REQUEST": user = true
            case "FILE":
                user = true
                let listed = fragment["files"] as? [Object] ?? fragment["content"] as? [Object]
                let files = listed ?? [fragment["file"] as? Object ?? fragment["content"] as? Object ?? fragment]
                fragment["files"] = files.map { file -> Object in
                    var info = Object()
                    info["id"] = key(file["id"])
                    info["file_name"] = file["file_name"] as? String ?? file["name"] as? String ?? "file"
                    info["file_size"] = file["file_size"] ?? file["size"]
                    info["is_image"] = file["is_image"]
                    info["nuwa_exclude_from_memory"] = file["nuwa_exclude_from_memory"]
                    return info
                }
            case "SEARCH", "TOOL", "TOOL_SEARCH", "TOOL_OPEN", "TOOL_FIND":
                search = true
                fragment = tool(fragment, type: type)
            case "RESPONSE", "TEMPLATE_RESPONSE", "THINK", "READ_LINK": break
            default: continue
            }
            fragments.append(fragment)
        }
        if fragments.isEmpty, let text = message["content"] as? String, !text.isEmpty {
            fragments.append(["type": user ? "REQUEST" : "RESPONSE", "content": text])
        }
        guard !fragments.isEmpty else { return nil }
        var row: Object = ["role": user ? "USER" : "ASSISTANT", "fragments": fragments]
        for field in ["status", "inserted_at", "thinking_enabled", "search_enabled"] {
            row[field] = message[field]
        }
        if search { row["search_enabled"] = true }
        return row
    }

    /// 将旧版搜索/浏览/页内查找工具片段归一化为 `TOOL_OPEN`、`TOOL_FIND` 或 `TOOL_SEARCH` 标准结构。
    private static func tool(_ fragment: Object, type: String) -> Object {
        var value = fragment
        if let nested = fragment["content"] as? Object { value.merge(nested) { old, _ in old } }
        let action = (value["action"] as? String ?? value["name"] as? String ?? type).uppercased()
        if ["OPEN", "TOOL_OPEN", "DEEPSEEK_WEB_OPEN"].contains(action) {
            value["type"] = "TOOL_OPEN"
        } else if ["FIND", "TOOL_FIND", "DEEPSEEK_WEB_FIND"].contains(action) {
            value["type"] = "TOOL_FIND"
        } else {
            value["type"] = "TOOL_SEARCH"
            if value["queries"] == nil, let query = value["query"] as? String ?? value["content"] as? String {
                value["queries"] = [query]
            }
            let results = value["results"] as? [Object] ?? value["search_results"] as? [Object] ?? value["content"] as? [Object] ?? []
            value["results"] = results.map { result -> Object in
                var item = result
                if item["title"] == nil { item["title"] = item["url"] }
                return item
            }
        }
        return value
    }
}
