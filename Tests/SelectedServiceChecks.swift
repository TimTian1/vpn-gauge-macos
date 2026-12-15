import Darwin
import Foundation

func checkSelectedService(in folder: URL) throws {
    let dir = folder.appendingPathComponent("selected-service", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("service.json")
    let first = Data(#"{"control_port":8081,"secret":"fixture-a"}"#.utf8)
    let second = Data(#"{"control_port":8082,"secret":"fixture-b"}"#.utf8)
    try first.write(to: url)
    expect(ClashMiAccess.SelectedFile(url, expectedURL: url, identity: nil, restoring: true,
                                      start: { _ in false }) == nil,
           "a stored bookmark cannot access even a readable file without restored scope")
    guard let grant = ClashMiAccess.SelectedFile(url, expectedURL: url, identity: nil, restoring: false,
                                                start: { _ in false }),
          let initial = grant.read() else { fatalError("could not read the selected fixture") }
    expect(initial.config?.port == 8081, "user-selected regular file is parsed")

    let writer = try FileHandle(forWritingTo: url)
    try writer.truncate(atOffset: 0)
    let editing = grant.read()
    expect(editing?.identity == initial.identity && editing?.config == nil,
           "an incomplete in-place edit provides no credentials and keeps its file identity")
    try writer.write(contentsOf: second)
    try writer.close()
    let updated = grant.read()
    expect(updated?.config?.port == 8082 && updated?.config?.secret == "fixture-b" &&
           updated?.identity == initial.identity, "in-place credential rotation is visible")

    try checkSubscriptionChanges(in: dir)

    let replacement = dir.appendingPathComponent("replacement.json")
    try first.write(to: replacement)
    expect(rename(replacement.path, url.path) == 0, "atomic fixture replacement")
    expect(grant.read() == nil && readClashMiService(at: url, matching: initial.identity) == nil,
           "both a running grant and a restored identity reject same-path replacement")
    guard let newFile = readClashMiService(at: url, matching: nil) else { fatalError("cannot read replacement fixture") }
    expect(newFile.identity != initial.identity, "a newly authorized file has its own identity")

    let moved = dir.appendingPathComponent("original.json")
    try FileManager.default.moveItem(at: url, to: moved)
    try FileManager.default.createSymbolicLink(at: url, withDestinationURL: moved)
    expect(readClashMiService(at: url, matching: newFile.identity) == nil &&
           readClashMiService(at: url, matching: nil) == nil,
           "selection and restoration both reject a symlink even to the exact previous inode")
}

private func checkSubscriptionChanges(in folder: URL) throws {
    let url = folder.appendingPathComponent("subscription-service.json")
    let suite = "local.vpngauge.test." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    func selection() -> ClashMiAccess.Selection {
        ClashMiAccess.Selection(expectedURL: url, defaults: defaults)
    }
    let initial = Data(#"{"control_port":8081,"secret":"fixture-one"}"#.utf8)
    let updated = Data(#"{"control_port":8082,"secret":"fixture-two"}"#.utf8)
    try initial.write(to: url)
    let live = selection()
    expect(live.remember(url) == nil, "select a fixture with a real read-only bookmark")
    let original = live.read(at: 1)!
    expect(selection().read(at: 2) == original, "restore a valid bookmark after relaunch")

    let replacedSignal = DispatchSemaphore(value: 0)
    let observer = NotificationCenter.default.addObserver(forName: ClashMiAccess.serviceReplaced,
                                                          object: nil, queue: nil) { note in
        if let identity = note.object as? ClashMiFileIdentity, identity == original.serviceIdentity {
            replacedSignal.signal()
        }
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    try updated.write(to: url, options: .atomic)
    let deadline = Date().addingTimeInterval(2)
    while replacedSignal.wait(timeout: .now()) == .timedOut {
        expect(Date() < deadline, "file replacement wakes idle sampling before another poll")
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    let next = live.read(at: 3)
    expect(next?.port == 8082 && next?.secret == "fixture-two" && next?.serviceIdentity != original.serviceIdentity,
           "a same-path change of service file renews the grant and reads current credentials")
    expect(selection().read(at: 4) == next, "the renewed bookmark also works in a new widget session")

    try updated.write(to: url, options: .atomic)
    let restarted = selection()
    guard let replaced = restarted.read(at: 5), let next else {
        fatalError("failed to restore a bookmark replaced while the widget was closed")
    }
    expect(!next.sameController(as: replaced) && next.port == replaced.port && next.secret == replaced.secret,
           "even unchanged credentials cannot retain proxy discovery or an in-flight test across a replacement")

    try FileManager.default.removeItem(at: url)
    expect(restarted.read(at: 6) == nil && restarted.hasSelection, "an absent file cannot permanently revoke the selection")
    try Data("{".utf8).write(to: url)
    expect(restarted.read(at: 7) == nil && restarted.hasSelection, "an incomplete new file supplies no credentials")
    try initial.write(to: url, options: .atomic)
    expect(restarted.read(at: 9)?.port == 8081, "read the complete file after backoff without another selection")

    let originalLocation = folder.appendingPathComponent("moved-service.json")
    try FileManager.default.moveItem(at: url, to: originalLocation)
    try FileManager.default.createSymbolicLink(at: url, withDestinationURL: originalLocation)
    expect(restarted.read(at: 10) == nil && selection().read(at: 11) == nil,
           "a grant must neither follow a moved file nor authorize a symlink")
    try FileManager.default.removeItem(at: url)
    try FileManager.default.linkItem(at: originalLocation, to: url)
    expect(restarted.read(at: 12) == nil && selection().read(at: 13) == nil,
           "an extra hard link cannot be used to replace the selected service")
    try FileManager.default.removeItem(at: url)
    try FileManager.default.removeItem(at: originalLocation)
    try updated.write(to: url)
    expect(restarted.read(at: 20)?.port == 8082, "the original fixed path can recover after a failed replacement")
}
