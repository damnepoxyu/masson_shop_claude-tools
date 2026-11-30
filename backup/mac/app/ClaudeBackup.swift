// Claude Backup for macOS: a small native app (SwiftUI) around Resources/claude-backup.sh.
// Build: backup/mac/build.sh (universal arm64 + x86_64, macOS 13+).
//
// Command line modes (used by the schedule and by tests):
//   --pick-export        take a fresh claude.ai export from Downloads, then quit (no window)
//   --snapshot <png>     draw the window into a picture, then quit
// Environment:
//   CB_TEST=1            answer every dialog with its first button / default text (automated tests)

import AppKit
import SwiftUI

// MARK: - Paths and small helpers

let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser.path
let stateDir = home + "/Library/Application Support/ClaudeBackup"
let resources = Bundle.main.resourcePath ?? ""
let script = resources + "/claude-backup.sh"
let agentLabel = "com.claudebackup.daily"
let agentPlist = home + "/Library/LaunchAgents/\(agentLabel).plist"
let chatsURL = URL(string: "https://claude.ai/settings/data-privacy-controls")!
let isTest = ProcessInfo.processInfo.environment["CB_TEST"] == "1"
let orange = Color(red: 201 / 255, green: 100 / 255, blue: 66 / 255)

func log(_ message: String) {
    try? fm.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let line = "\(f.string(from: Date())) app: \(message)\n"
    let path = stateDir + "/app.log"
    if let h = FileHandle(forWritingAtPath: path) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        h.closeFile()
    } else {
        try? line.write(toFile: path, atomically: true, encoding: .utf8)
    }
}

@discardableResult
func run(_ launchPath: String, _ args: [String]) -> (code: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: launchPath)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch {
        log("cannot start \(launchPath): \(error)")
        return (-1, "")
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

@discardableResult
func backupScript(_ args: String...) -> (code: Int32, out: String) { run("/bin/bash", [script] + args) }

func readState(_ name: String) -> String {
    ((try? String(contentsOfFile: stateDir + "/" + name, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
}

func writeState(_ name: String, _ value: String) {
    try? fm.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
    try? value.write(toFile: stateDir + "/" + name, atomically: true, encoding: .utf8)
}

func removeState(_ name: String) { try? fm.removeItem(atPath: stateDir + "/" + name) }

// MARK: - Dialogs (AppKit alerts; in tests they answer themselves)

@discardableResult
func alert(_ title: String, _ text: String = "", buttons: [String] = ["OK"]) -> Int {
    log("dialog: \(title)")
    if isTest { return 0 }
    let a = NSAlert()
    a.messageText = title
    a.informativeText = text
    if let icon = NSApp.applicationIconImage { a.icon = icon }
    buttons.forEach { a.addButton(withTitle: $0) }
    NSApp.activate(ignoringOtherApps: true)
    return a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
}

func askText(_ title: String, _ text: String, value: String) -> String? {
    log("dialog: \(title)")
    if isTest { return value }
    let a = NSAlert()
    a.messageText = title
    a.informativeText = text
    if let icon = NSApp.applicationIconImage { a.icon = icon }
    a.addButton(withTitle: "Сохранить")
    a.addButton(withTitle: "Отмена")
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.stringValue = value
    a.accessoryView = field
    a.window.initialFirstResponder = field
    NSApp.activate(ignoringOtherApps: true)
    guard a.runModal() == .alertFirstButtonReturn else { return nil }
    return field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - Install, first run, schedule

/// First start from the download: copy the app into Applications and start it from there.
/// Returns true if this process should quit.
func installIfNeeded() -> Bool {
    let here = Bundle.main.bundleURL
    let path = here.path
    if path.hasPrefix("/Applications/") || path.hasPrefix(home + "/Applications/") { return false }
    if ProcessInfo.processInfo.environment["CB_NO_INSTALL"] == "1" { return false }
    log("started outside Applications: \(path)")
    let answer = alert("Установить Claude Backup в «Программы»?",
                       "Раз в день, вечером, приложение будет само сохранять полный бэкап Claude в папку ClaudeBackups. После установки скачанный файл можно удалить.",
                       buttons: ["Установить", "Отмена"])
    if answer != 0 { return true }
    var targetDir = "/Applications"
    if !fm.isWritableFile(atPath: targetDir) {
        targetDir = home + "/Applications"
        try? fm.createDirectory(atPath: targetDir, withIntermediateDirectories: true)
    }
    let target = URL(fileURLWithPath: targetDir + "/Claude Backup.app")
    // An older copy may be running (update over an installed version): close it first.
    for other in NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
        where other.processIdentifier != ProcessInfo.processInfo.processIdentifier {
        other.terminate()
    }
    do {
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.copyItem(at: here, to: target)
    } catch {
        log("install failed: \(error)")
        alert("Не получилось установить", "Перетащите «Claude Backup» в папку «Программы» вручную и откройте его оттуда.\n\n\(error.localizedDescription)")
        return true
    }
    run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", target.path])
    log("installed into \(target.path)")
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.createsNewApplicationInstance = true
    if isTest { cfg.environment = ["CB_TEST": "1"] }
    let done = DispatchSemaphore(value: 0)
    NSWorkspace.shared.openApplication(at: target, configuration: cfg) { _, err in
        if let err = err { log("cannot open installed app: \(err)") }
        done.signal()
    }
    _ = done.wait(timeout: .now() + 10)
    return true
}

/// Very first start: whose backups are these (the name goes into the file name).
func askNameIfNeeded() {
    if !readState("name").isEmpty { return }
    let guess = backupScript("--status").out
        .split(separator: "\n").first(where: { $0.hasPrefix("name=") })
        .map { String($0.dropFirst(5)) } ?? NSFullUserName()
    let name = askText("Как вас подписывать в названии файла бэкапа?", "Это имя будет в названии каждого файла бэкапа.", value: guess)
    let chosen = (name?.isEmpty == false ? name! : guess)
    writeState("name", chosen.isEmpty ? NSUserName() : chosen)
}

/// The daily schedule: a LaunchAgent that checks every 10 minutes. If the app is deleted,
/// the agent removes itself.
func ensureSchedule() {
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>Label</key><string>\(agentLabel)</string>
      <key>ProgramArguments</key>
      <array>
        <string>/bin/sh</string><string>-c</string>
        <string>if [ -f "$0" ]; then exec /bin/bash "$0"; else rm -f "$1"; launchctl bootout gui/$(id -u)/\(agentLabel); fi</string>
        <string>\(xml(script))</string>
        <string>\(xml(agentPlist))</string>
      </array>
      <key>StartInterval</key><integer>600</integer>
      <key>RunAtLoad</key><true/>
      <key>LowPriorityIO</key><true/>
      <key>Nice</key><integer>10</integer>
      <key>StandardOutPath</key><string>/dev/null</string>
      <key>StandardErrorPath</key><string>\(xml(stateDir))/launchd-errors.log</string>
    </dict>
    </plist>

    """
    let uid = String(getuid())
    let current = (try? String(contentsOfFile: agentPlist, encoding: .utf8)) ?? ""
    if current != plist {
        run("/bin/launchctl", ["bootout", "gui/\(uid)/\(agentLabel)"])
        try? fm.createDirectory(atPath: home + "/Library/LaunchAgents", withIntermediateDirectories: true)
        do { try plist.write(toFile: agentPlist, atomically: true, encoding: .utf8) } catch { log("cannot write agent: \(error)") }
        log("schedule written")
    }
    if run("/bin/launchctl", ["print", "gui/\(uid)/\(agentLabel)"]).code != 0 {
        let r = run("/bin/launchctl", ["bootstrap", "gui/\(uid)", agentPlist])
        log("schedule loaded (code \(r.code))")
    }
}

func xml(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
}

// MARK: - Model

struct Status {
    var values: [String: String] = [:]
    subscript(_ key: String) -> String { values[key] ?? "" }
    func num(_ key: String) -> Int { Int(self[key]) ?? 0 }

    static func load() -> Status {
        var st = Status()
        for line in backupScript("--status").out.split(separator: "\n") {
            if let i = line.firstIndex(of: "=") {
                st.values[String(line[..<i])] = String(line[line.index(after: i)...])
            }
        }
        return st
    }
}

final class Model: ObservableObject {
    @Published var st = Status()
    @Published var now = Date()
    @Published var backingUp = false
    private var ticks = 0
    private var timer: Timer?

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    func refresh() { st = Status.load() }

    private func tick() {
        now = Date()
        ticks += 1
        if ticks % 30 == 0 {
            let requested = st.num("chats_requested") > 0
            DispatchQueue.global().async {
                if requested { backupScript("--pick-export") }
                let fresh = Status.load()
                DispatchQueue.main.async { self.st = fresh }
            }
        }
    }

    var paused: Bool { st["paused"] == "1" }

    var subtitle: String {
        if backingUp || st["running"] == "1" { return "Сейчас делается бэкап…" }
        if paused { return "Бэкапы сами не делаются. Включите переключатель «Автобэкап»." }
        return st["today_done"] == "1" ? "Сегодняшний бэкап уже сделан" : "Сегодняшний бэкап ещё впереди"
    }

    var lastText: String {
        let e = st.num("last_epoch")
        if e <= 0 { return "Ещё не было" }
        return dayText(Date(timeIntervalSince1970: TimeInterval(e))) + " · " + sizeRu(st["last_size"])
    }

    var nextText: String { paused ? "Не будет, пока на паузе" : st["next"] }

    var windowText: String {
        let w = st["window"].isEmpty ? "18:00-22:00" : st["window"]
        return "Каждый день " + w.replacingOccurrences(of: "-", with: "–")
    }

    var folderName: String { (st["dest"] as NSString).lastPathComponent }

    var chatsText: String {
        let p = st.num("chats_picked")
        if p <= 0 { return "Ещё не выгружались" }
        return "В архиве с " + dayText(Date(timeIntervalSince1970: TimeInterval(p))).lowercased()
    }

    var chatsOverdue: Bool { st.num("chats_due") > 0 && Int(now.timeIntervalSince1970) >= st.num("chats_due") }

    var timerText: String {
        let due = st.num("chats_due")
        if due <= 0 { return "" }
        let left = due - Int(now.timeIntervalSince1970)
        if left <= 0 { return "Пора выгрузить чаты" }
        let d = left / 86400, h = left % 86400 / 3600, m = left % 3600 / 60, s = left % 60
        return "Напоминание через " + (d > 0 ? "\(d) д " : "") + String(format: "%02d:%02d:%02d", h, m, s)
    }

    // Actions

    func showLast() {
        let f = st["last_file"]
        if f.isEmpty { alert("Бэкапов пока нет", "Нажмите «Сделать бэкап сейчас», чтобы сделать первый."); return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f)])
    }

    func changeWindow() {
        guard var w = askText("Время бэкапа",
                              "В какой промежуток делать бэкап? Например: 18:00-22:00\n\nБэкап сделается один раз в случайное время внутри промежутка. Если компьютер был выключен всё это время, бэкап сделается сразу при включении.",
                              value: st["window"].isEmpty ? "18:00-22:00" : st["window"]) else { return }
        w = w.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "—", with: "-").replacingOccurrences(of: ".", with: ":")
        let parts = w.split(separator: "-").map { $0.split(separator: ":").compactMap { Int($0) } }
        guard parts.count == 2, parts.allSatisfy({ $0.count == 2 && $0[0] >= 0 && $0[0] <= 23 && $0[1] >= 0 && $0[1] <= 59 }),
              parts[1][0] * 60 + parts[1][1] > parts[0][0] * 60 + parts[0][1] else {
            alert("Не понял время", "Напишите так: 18:00-22:00. Время «до» должно быть позже времени «с».")
            return
        }
        writeState("window", String(format: "%02d:%02d-%02d:%02d", parts[0][0], parts[0][1], parts[1][0], parts[1][1]))
        refresh()
    }

    func changeFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Выбрать"
        p.message = "Куда сохранять бэкапы Claude"
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let url = p.url else { return }
        let path = url.path
        let protected = ["/Desktop", "/Documents", "/Downloads", "/Library/Mobile Documents"].contains { path.hasPrefix(home + $0) } || path.hasPrefix("/Volumes/")
        if protected && alert("Эта папка защищена macOS",
                              "Фоновый бэкап может не суметь туда записать, и тогда сохранит файл в папку ClaudeBackups в вашей домашней папке. Надёжнее выбрать обычную папку в домашней папке.",
                              buttons: ["Выбрать другую", "Всё равно использовать"]) != 1 { return }
        writeState("dest", path)
        refresh()
    }

    func changeName() {
        if let n = askText("Чей бэкап", "Это имя пишется в названии файла бэкапа.", value: st["name"]), !n.isEmpty {
            writeState("name", n)
            refresh()
        }
    }

    func setAuto(_ on: Bool) {
        if on { removeState("paused") } else { writeState("paused", "1") }
        refresh()
    }

    func exportChats() {
        backupScript("--chats-requested")
        NSWorkspace.shared.open(chatsURL)
        alert("Выгрузка обычных чатов",
              "В браузере откроются настройки claude.ai.\n\n1. Нажмите «Export data» (Экспорт данных).\n2. Через некоторое время придёт письмо со ссылкой. Скачайте по ней файл.\n3. Больше ничего делать не нужно: Claude Backup сам найдёт файл в «Загрузках» и положит его в архив.\n\nЕсли macOS спросит, можно ли Claude Backup открыть папку «Загрузки», нажмите «Разрешить».")
        refresh()
    }

    func backupNow() {
        if backingUp { return }
        backingUp = true
        log("backup now")
        DispatchQueue.global().async {
            let r = backupScript("--now")
            DispatchQueue.main.async {
                self.backingUp = false
                self.refresh()
                log("backup now finished with code \(r.code)")
                let file = r.out.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").last.map(String.init) ?? ""
                if r.code == 0 && !file.isEmpty {
                    if alert("Бэкап готов", (file as NSString).lastPathComponent, buttons: ["Показать файл", "OK"]) == 0 {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file)])
                    }
                } else {
                    alert("Не получилось сделать бэкап", "Подробности в файле:\n\(stateDir)/backup.log\n\nОтправьте этот файл тому, кто помогает с настройкой.")
                }
            }
        }
    }

    func openFolder() {
        let d = st["dest"].isEmpty ? home + "/ClaudeBackups" : st["dest"]
        try? fm.createDirectory(atPath: d, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: d))
    }
}

func dayText(_ d: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    let t = f.string(from: d)
    let cal = Calendar.current
    if cal.isDateInToday(d) { return "Сегодня в \(t)" }
    if cal.isDateInYesterday(d) { return "Вчера в \(t)" }
    f.dateFormat = "dd.MM.yyyy"
    return "\(f.string(from: d)) в \(t)"
}

func sizeRu(_ s: String) -> String {
    for (suffix, ru) in [("K", " КБ"), ("M", " МБ"), ("G", " ГБ"), ("B", " Б")] where s.hasSuffix(suffix) {
        return String(s.dropLast()) + ru
    }
    return s
}

// MARK: - Views

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(nsColor: .separatorColor), lineWidth: 0.5))
    }
}

struct Row<Trailing: View>: View {
    let icon: String
    let label: String
    let value: String
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundColor(orange).frame(width: 22)
            Text(label).foregroundColor(.secondary).frame(width: 124, alignment: .leading)
            Text(value).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            trailing
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }
}

extension Row where Trailing == EmptyView {
    init(icon: String, label: String, value: String) {
        self.init(icon: icon, label: label, value: value) { EmptyView() }
    }
}

struct MainView: View {
    @ObservedObject var m: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                    .resizable().frame(width: 60, height: 60)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Image(systemName: m.paused ? "pause.circle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 20)).foregroundColor(m.paused ? .orange : .green)
                        Text(m.paused ? "Автобэкап на паузе" : "Автобэкап включён")
                            .font(.system(size: 19, weight: .bold))
                    }
                    Text(m.subtitle).foregroundColor(.secondary).lineLimit(2)
                }
            }
            .padding(.bottom, 2)

            Card {
                Row(icon: "archivebox", label: "Последний бэкап", value: m.lastText) {
                    Button("Показать") { m.showLast() }.buttonStyle(.link)
                }
                Divider().padding(.horizontal, 12)
                Row(icon: "arrow.right", label: "Следующий", value: m.nextText)
            }

            Card {
                Row(icon: "clock", label: "Время бэкапа", value: m.windowText) {
                    Button("Изменить") { m.changeWindow() }.buttonStyle(.link)
                }
                Divider().padding(.horizontal, 12)
                Row(icon: "folder", label: "Папка", value: m.folderName) {
                    Button("Изменить") { m.changeFolder() }.buttonStyle(.link)
                }
                .help(m.st["dest"])
                Divider().padding(.horizontal, 12)
                Row(icon: "person", label: "Чей бэкап", value: m.st["name"]) {
                    Button("Изменить") { m.changeName() }.buttonStyle(.link)
                }
                Divider().padding(.horizontal, 12)
                Row(icon: "power", label: "Автобэкап", value: "Делать бэкап сам каждый день") {
                    Toggle("", isOn: Binding(get: { !m.paused }, set: { m.setAuto($0) }))
                        .toggleStyle(.switch).labelsHidden()
                }
            }

            Card {
                Row(icon: "bubble.left.and.bubble.right", label: "Обычные чаты", value: m.chatsText)
                Divider().padding(.horizontal, 12)
                HStack(spacing: 10) {
                    Image(systemName: "timer").foregroundColor(.secondary).frame(width: 22)
                    Text(m.timerText).monospacedDigit()
                        .foregroundColor(m.chatsOverdue ? orange : .secondary)
                    Spacer(minLength: 4)
                    Button { m.exportChats() } label: {
                        Label("Выгрузить обычные чаты", systemImage: "square.and.arrow.down")
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 44)
                Text("Чаты с сайта claude.ai хранятся в облаке Anthropic и в автобэкап сами не попадают. Их нужно выгружать вручную, приложение напомнит раз в 2 дня.")
                    .font(.caption).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14).padding(.bottom, 10)
            }

            Button { m.backupNow() } label: {
                Label(m.backingUp ? "Делаю бэкап…" : "Сделать бэкап сейчас", systemImage: "arrow.down.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(orange)
            .controlSize(.large)
            .disabled(m.backingUp)
            .keyboardShortcut(.defaultAction)

            Button { m.openFolder() } label: {
                Label("Открыть папку с бэкапами", systemImage: "folder")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
        }
        .padding(18)
        .frame(width: 540)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct ClaudeBackupApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject var model = Model()

    var body: some Scene {
        WindowGroup("Бэкап Claude") {
            MainView(m: model)
                .onAppear { log("window shown") }
        }
        .windowResizability(.contentSize)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

@main
enum Entry {
    static func main() {
        let args = CommandLine.arguments
        log("start \(Bundle.main.bundlePath) \(args.dropFirst().joined(separator: " "))")

        // Background mode for the schedule: no window.
        if args.contains("--pick-export") {
            backupScript("--pick-export")
            exit(0)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            snapshot(to: args[i + 1])
            exit(0)
        }

        if installIfNeeded() { exit(0) }
        askNameIfNeeded()
        ensureSchedule()
        ClaudeBackupApp.main()
    }

    /// Draws the window content into a PNG (used by automated tests).
    static func snapshot(to path: String) {
        let view = NSHostingView(rootView: MainView(m: Model()))
        view.frame = NSRect(x: 0, y: 0, width: 540, height: view.fittingSize.height)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        log("snapshot written to \(path)")
    }
}
