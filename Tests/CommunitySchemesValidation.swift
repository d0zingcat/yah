import Foundation

@main
enum CommunitySchemesValidation {
    private enum ValidationFailure: Error { case assertionFailed }

    static func main() throws {
        let fixture = URL(fileURLWithPath: ".community-schemes-validation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)

        let visible = fixture.appendingPathComponent("visible", isDirectory: true)
        try FileManager.default.createDirectory(at: visible, withIntermediateDirectories: false)
        try Data().write(to: visible.appendingPathComponent("wubi.schema.yaml"))
        try Data().write(to: visible.appendingPathComponent(".hidden.schema.yaml"))
        try FileManager.default.createDirectory(
            at: visible.appendingPathComponent("not-a-file.schema.yaml", isDirectory: true),
            withIntermediateDirectories: false
        )
        try FileManager.default.createSymbolicLink(
            at: visible.appendingPathComponent("linked.schema.yaml"),
            withDestinationURL: visible.appendingPathComponent("wubi.schema.yaml")
        )
        try expect(try CommunitySchemes.schemaIDs(in: visible) == ["wubi"])

        let hiddenOnly = fixture.appendingPathComponent("hidden-only", isDirectory: true)
        try FileManager.default.createDirectory(at: hiddenOnly, withIntermediateDirectories: false)
        try Data().write(to: hiddenOnly.appendingPathComponent(".hidden.schema.yaml"))
        try expect(try CommunitySchemes.schemaIDs(in: hiddenOnly).isEmpty)

        let nonFiles = fixture.appendingPathComponent("non-files", isDirectory: true)
        try FileManager.default.createDirectory(at: nonFiles, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(
            at: nonFiles.appendingPathComponent("directory.schema.yaml", isDirectory: true),
            withIntermediateDirectories: false
        )
        try FileManager.default.createSymbolicLink(
            at: nonFiles.appendingPathComponent("link.schema.yaml"),
            withDestinationURL: visible.appendingPathComponent("wubi.schema.yaml")
        )
        try expect(try CommunitySchemes.schemaIDs(in: nonFiles).isEmpty)

        print("Community scheme validation passed.")
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool) throws {
        guard try condition() else { throw ValidationFailure.assertionFailed }
    }
}
