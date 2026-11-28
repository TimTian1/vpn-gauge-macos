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

    let replacement = dir.appendingPathComponent("replacement.json")
    try first.write(to: replacement)
    expect(rename(replacement.path, url.path) == 0, "atomic fixture replacement")
    expect(grant.read() == nil && readClashMiService(at: url, matching: initial.identity) == nil,
           "both a running grant and a restored identity reject same-path replacement")
    guard let newFile = readClashMiService(at: url, matching: nil) else { fatalError("cannot read replacement fixture") }
    expect(newFile.identity != initial.identity, "explicit reselection can bind the new file")

    let moved = dir.appendingPathComponent("original.json")
    try FileManager.default.moveItem(at: url, to: moved)
    try FileManager.default.createSymbolicLink(at: url, withDestinationURL: moved)
    expect(readClashMiService(at: url, matching: newFile.identity) == nil &&
           readClashMiService(at: url, matching: nil) == nil,
           "selection and restoration both reject a symlink even to the exact previous inode")
}
