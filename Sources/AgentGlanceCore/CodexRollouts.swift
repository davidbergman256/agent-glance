import Darwin
import Foundation

/// Desktop Codex can write a rollout without ever invoking the user's command hooks.
/// Follow only transcripts Codex has open for writing, including threads resumed on
/// a later day. No directory crawl, database access or login is needed.
public struct CodexRollouts: Sendable {
    struct Writer: Sendable, Hashable {
        let path: String
        let pid: Int32
        let start: Date
    }

    struct Activity: Sendable {
        let id: String
        let writer: Writer
        let date: Date
        let state: TranscriptSignals.TurnState
        /// A whole turn can fit between polls. Preserve its start so a completed
        /// retry clears an old error or question even if we never saw it working.
        var startedAt: Date?
        /// What the turn did last, in the words a Claude row uses ("Running command").
        var status: String? = nil
        /// A question Codex asked and you haven't answered yet (its text).
        var question: String? = nil
    }

    public struct Snapshot: Sendable {
        let activity: [Activity]
        public var hasActivity: Bool { !activity.isEmpty }
        let openPaths: Set<String>
        /// Absence means closed only if we successfully inspected this writer.
        let inspected: Set<Int32>
    }

    private var cursors: [Writer: Cursor] = [:]
    public init() {}

    public mutating func scan() -> Snapshot {
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions")
        var writers: [Writer] = []
        var inspected: Set<Int32> = []
        for pid in SessionProcesses.pids(named: "codex") {
            guard let start = SessionProcesses.startTime(pid: pid),
                  let paths = Self.openPaths(pid: pid, root: root) else { continue }
            inspected.insert(pid)
            writers += paths.map { Writer(path: $0, pid: pid, start: start) }
        }
        return scan(writers: writers, inspected: inspected)
    }

    mutating func scan(writers: [Writer], inspected: Set<Int32>) -> Snapshot {
        var next: [Writer: Cursor] = [:]
        var activity: [Activity] = []
        for writer in writers {
            guard var cursor = cursors[writer] ?? Cursor(path: writer.path) else { continue }
            cursor.update(writer: writer)
            next[writer] = cursor
            if let event = cursor.latest { activity.append(event) }
        }
        cursors = next
        return Snapshot(activity: activity.sorted { $0.date < $1.date },
                        openPaths: Set(writers.map(\.path)), inspected: inspected)
    }

    /// A shared app server keeps several threads open. Read-only viewers don't count.
    static func openPaths(pid: Int32, root: URL) -> Set<String>? {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return nil }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 32)
        let capacity = Int32(fds.count * stride)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, capacity)
        guard used > 0, used < capacity else { return nil }
        // libproc returns physical paths, including /private for /var aliases.
        guard let resolved = realpath(root.path, nil) else { return nil }
        defer { free(resolved) }
        let prefix = String(cString: resolved) + "/"
        var paths: Set<String> = []
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout.size(ofValue: info))
        for fd in fds.prefix(Int(used) / stride) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size,
                  info.pfi.fi_openflags & UInt32(FWRITE) != 0 else { continue }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            guard path.hasPrefix(prefix), path.hasSuffix(".jsonl"),
                  (path as NSString).lastPathComponent.hasPrefix("rollout-") else { continue }
            paths.insert(path)
        }
        return paths
    }

    private struct Cursor: Sendable {
        // Cache non-user threads too, so each subagent's header is read only once.
        let id: String?
        var offset: UInt64 = 0
        var latest: Activity?
        /// Call ids of question tools seen, so their message can be told apart.
        var questionCalls: Set<String> = []
        var question: String?
        var status: String?

        init?(path: String) {
            guard let file = FileHandle(forReadingAtPath: path) else { return nil }
            defer { try? file.close() }
            guard let data = try? file.read(upToCount: 512 * 1024),
                  let line = data.split(separator: 10, maxSplits: 1).first,
                  let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  entry["type"] as? String == "session_meta",
                  let meta = entry["payload"] as? [String: Any],
                  let id = meta["id"] as? String, UUID(uuidString: id) != nil,
                  path.hasSuffix("-" + id + ".jsonl")
            else { return nil }
            let user = meta["source"] is String && (meta["thread_source"] == nil || meta["thread_source"] as? String == "user")
            self.id = user ? id : nil
        }

        mutating func update(writer: Writer) {
            guard id != nil else { return }
            var position = offset
            if !BackgroundTasks.readLines(path: writer.path, offset: &position, firstReadLimit: 2 << 20, chunk: 1 << 20, {
                consume($0, writer: writer)
            }) {
                latest = nil
                offset = 0
                update(writer: writer)
                return
            }
            offset = position
        }

        mutating func consume(_ line: Data, writer: Writer) {
            guard let id else { return }
            let head = line.prefix(160)
            // A question tool's call (its arguments may be encrypted; its call id isn't).
            if head.range(of: Data(#""response_item""#.utf8)) != nil {
                guard line.range(of: Data("request_user_input".utf8)) != nil,
                      let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let payload = entry["payload"] as? [String: Any], payload["type"] as? String == "function_call",
                      let name = payload["name"] as? String, Self.questionTools.contains(name),
                      let call = payload["call_id"] as? String else { return }
                if questionCalls.count > 64 { questionCalls.removeAll() }
                questionCalls.insert(call)
                return
            }
            guard head.range(of: Data(#""event_msg""#.utf8)) != nil,
                  let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  entry["type"] as? String == "event_msg", let payload = entry["payload"] as? [String: Any],
                  let stamp = entry["timestamp"] as? String, let date = ISODate.parse(stamp) else { return }
            if let state = TranscriptSignals.codexTurnState(payload) {
                if state == .unknown {
                    // A new turn: whatever was asked before has been answered.
                    question = nil
                    status = "Thinking"
                }
                latest = Activity(id: id, writer: writer, date: date, state: state,
                                  startedAt: state == .unknown ? date : latest?.startedAt,
                                  status: status, question: question)
            } else if payload["type"] as? String == "item_completed", latest == nil || latest?.state == .unknown {
                let item = payload["item"] as? [String: Any] ?? [:]
                let type = item["type"] as? String
                if type == "UserMessage" {
                    question = nil  // the answer, or a new instruction mid-turn
                } else if type == "AgentMessage", let call = item["id"] as? String, questionCalls.contains(call) {
                    question = Self.text(of: item) ?? "Waiting for your answer"
                }
                if let label = Self.status(of: item) { status = label }
                // A long turn's start can be outside the initial tail. An item is
                // progress within a turn, never completion of the whole turn.
                latest = Activity(id: id, writer: writer, date: date, state: .unknown,
                                  startedAt: latest?.startedAt, status: status, question: question)
            }
        }

        static let questionTools: Set<String> = ["request_user_input", "request_user_input_async"]

        /// The text of an `AgentMessage` item.
        static func text(of item: [String: Any]) -> String? {
            let parts = item["content"] as? [[String: Any]] ?? []
            let text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }

        /// A finished item as a row status, worded like a Claude row's.
        static func status(of item: [String: Any]) -> String? {
            switch item["type"] as? String {
            case "CommandExecution":
                let parsed = (item["parsed_cmd"] as? [[String: Any]])?.first
                switch parsed?["type"] as? String {
                case "read":
                    if let name = parsed?["name"] as? String, !name.isEmpty { return "Reading \(name)" }
                    return "Reading files"
                case "search": return "Searching files"
                case "list_files": return "Listing files"
                default: return "Running command"
                }
            case "FileChange":
                let paths = (item["changes"] as? [String: Any])?.keys.sorted() ?? []
                guard let first = paths.first else { return "Editing files" }
                let name = URL(fileURLWithPath: first).lastPathComponent
                return paths.count == 1 ? "Editing \(name)" : "Editing \(name) and \(paths.count - 1) more"
            case "McpToolCall":
                let app = (item["appName"] as? String) ?? (item["server"] as? String)
                return app.map { "Using \($0)" } ?? "Using a tool"
            case "Extension":
                return (item["kind"] as? String)?.hasPrefix("web.") == true ? "Searching the web" : "Using a tool"
            case "ImageView": return "Viewing an image"
            case "ContextCompaction": return "Compacting context"
            case "Reasoning", "AgentMessage", "UserMessage": return "Thinking"
            default: return nil
            }
        }
    }
}
