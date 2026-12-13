// agent-glance-hook --source claude|codex [--socket <path>]
//
// Run by Claude Code and Codex on every hook event. Reads the hook JSON from stdin and
// forwards {"source": ..., "payload": <stdin>} to Agent Glance over a Unix socket.
// It must never affect the agent: it prints nothing, always exits 0, and gives up fast
// when the app isn't running. Darwin only (no Foundation) to keep startup quick.
import Darwin

signal(SIGPIPE, SIG_IGN)

var source = "claude"
var socketPath: String? = nil
var args = CommandLine.arguments.dropFirst().makeIterator()
while let arg = args.next() {
    switch arg {
    case "--source": if let v = args.next(), v == "claude" || v == "codex" { source = v }
    case "--socket": socketPath = args.next()
    default: break
    }
}
if socketPath == nil, let home = getenv("HOME") {
    socketPath = String(cString: home) + "/Library/Application Support/AgentGlance/events.sock"
}

// Read all of stdin (so the agent never sees a broken pipe), keeping up to 8 MB: a larger
// payload is dropped rather than sent cut off.
let maxInput = 8 << 20
var input: [UInt8] = []
var tooLarge = false
var buf = [UInt8](repeating: 0, count: 64 * 1024)
while true {
    let n = read(STDIN_FILENO, &buf, buf.count)
    if n <= 0 { break }
    if input.count + n > maxInput { tooLarge = true; input = [] }
    if !tooLarge { input.append(contentsOf: buf[0..<n]) }
}
while let last = input.last, last == 10 || last == 13 || last == 32 { input.removeLast() }
guard !input.isEmpty, let path = socketPath else { exit(0) }

// The agent process that ran this hook: the nearest ancestor that isn't a shell (hooks run
// through `sh -c`). The app notices from it when a session's process has gone.
func processName(_ pid: pid_t) -> String {
    var name = [UInt8](repeating: 0, count: 64)
    let n = Int(proc_name(pid, &name, UInt32(name.count)))
    return n > 0 ? String(decoding: name.prefix(n), as: UTF8.self) : ""
}
func parent(_ pid: pid_t) -> pid_t {
    var info = proc_bsdinfo()
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return 0 }
    return pid_t(info.pbi_ppid)
}
let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "env", "timeout"]
var agent = getppid()
for _ in 0..<6 where shells.contains(processName(agent)) {
    let up = parent(agent)
    if up <= 1 { break }
    agent = up
}

let fd = socket(AF_UNIX, SOCK_STREAM, 0)
guard fd >= 0 else { exit(0) }
var timeout = timeval(tv_sec: 0, tv_usec: 500_000)
setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
let pathBytes = Array(path.utf8)
guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { exit(0) }
withUnsafeMutableBytes(of: &addr.sun_path) { b in
    b.copyBytes(from: pathBytes)
    b[pathBytes.count] = 0
}
let connected = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard connected == 0 else { close(fd); exit(0) }

let message = Array("{\"source\":\"\(source)\",\"pid\":\(agent),\"payload\":".utf8) + input + [UInt8(ascii: "}")]
var sent = 0
while sent < message.count {
    let n = message[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    if n <= 0 { break }
    sent += n
}
close(fd)
exit(0)
