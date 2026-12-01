import Testing
import Foundation
@testable import PhotoImporter

/// A folder as the source: e.g. 1:1 copies of cards dumped to a portable
/// drive while travelling, imported later into the usual folder structure.
@Suite("Folder source", .serialized)
@MainActor
struct FolderSourceTests {
    private func tempDir(_ tag: String) -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("pi-\(tag)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func write(_ name: String, in dir: URL, date: Date) throws {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("bytes of \(name)".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: date, .creationDate: date], ofItemAtPath: url.path)
    }

    private func waitUntil(_ what: String, seconds: Double = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline {
                Issue.record("timed out waiting for \(what)")
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @Test func scanSkipsExcludedFoldersAndReportsProgress() throws {
        let root = tempDir("scan")
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 1...250 { try write("DCIM/100CANON/IMG_\(i).JPG", in: root, date: day) }
        try write("imported/2023/IMG_000001.JPG", in: root, date: day)
        var reports: [Int] = []
        let found = PhotoScanner.scan(at: root, excluding: [root.appendingPathComponent("imported").path]) { reports.append($0) }
        #expect(found.count == 250)
        #expect(!found.contains { $0.path.path.contains("/imported/") })
        #expect(reports == [100, 200])
    }

    /// The whole flow through the view model, like the window drives it.
    @Test func folderImportsLikeACard() async throws {
        let keys = ["formState.v1", "options.v1", AppViewModel.sourceFolderKey]
        let saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        let savedCloud = CloudKVStore.shared.data(forKey: "options.v1")
        defer {
            for (k, v) in zip(keys, saved) { UserDefaults.standard.set(v, forKey: k) }
            CloudKVStore.shared.set(savedCloud, forKey: "options.v1")
        }

        // Two card copies in one travel folder, plus things that must be
        // left alone: a text file and an earlier import inside the folder.
        let trip = tempDir("trip")
        let monday = Date(timeIntervalSince1970: 1_752_480_000)   // 2025-07-14 UTC
        let tuesday = Date(timeIntervalSince1970: 1_752_566_400)  // 2025-07-15 UTC
        try write("card1/DCIM/100CANON/IMG_0001.JPG", in: trip, date: monday)
        try write("card1/DCIM/100CANON/IMG_0001.CR3", in: trip, date: monday)
        try write("card2/DCIM/100APPLE/IMG_0002.HEIC", in: trip, date: tuesday)
        try write("card2/DCIM/100APPLE/IMG_0002.AAE", in: trip, date: tuesday)
        try write("card2/notes.txt", in: trip, date: tuesday)
        let dest = trip.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        let vm = AppViewModel.makeDefault()
        vm.rules = [
            TemplateRule(fileType: .all, template: "{card.label}/{date:YYYY-MM-DD}/{file.name}"),
            TemplateRule(fileType: .raw, template: ""),
            TemplateRule(fileType: .video, template: ""),
        ]
        vm.collisionPolicy = .skipSameHash
        vm.verify = true
        vm.deleteAfter = true   // must not apply to a folder
        vm.destination = try #require(FolderRef(url: dest))

        vm.useSourceFolder(trip)
        vm.selectFolder()
        #expect(vm.folderSelected)
        #expect(vm.sourceLabel == trip.lastPathComponent)
        try await waitUntil("the scan") { !vm.scanning && !vm.photos.isEmpty }
        #expect(vm.photos.map { $0.path.lastPathComponent }.sorted() == ["IMG_0001.CR3", "IMG_0001.JPG", "IMG_0002.HEIC"])
        #expect(vm.photos.first { $0.path.lastPathComponent == "IMG_0002.HEIC" }?.companions.count == 1)

        try await waitUntil("import enabled") { vm.canImport }
        vm.startImport()
        try await waitUntil("the import", seconds: 30) { !vm.importing && vm.importResult != nil }
        let result = try #require(vm.importResult)
        #expect(result.primary.failed == 0, "failures: \(result.primary.failures)")
        #expect(result.primary.copied == 4)   // 3 rows + the .AAE
        #expect(vm.deleteConfirm == nil)

        let fm = FileManager.default
        let label = trip.lastPathComponent
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        for (name, day) in [("IMG_0001.JPG", monday), ("IMG_0001.CR3", monday), ("IMG_0002.HEIC", tuesday), ("IMG_0002.AAE", tuesday)] {
            let landed = dest.appendingPathComponent("\(label)/\(fmt.string(from: day))/\(name)")
            #expect(fm.fileExists(atPath: landed.path), "\(name) not at \(landed.path)")
        }
        // Sources untouched.
        #expect(fm.fileExists(atPath: trip.appendingPathComponent("card1/DCIM/100CANON/IMG_0001.JPG").path))
        #expect(fm.fileExists(atPath: trip.appendingPathComponent("card2/DCIM/100APPLE/IMG_0002.AAE").path))

        // A re-scan doesn't offer the copies just imported into Library/,
        // which sits inside the source folder.
        vm.selectFolder()
        try await waitUntil("the re-scan") { !vm.scanning && !vm.photos.isEmpty }
        #expect(vm.photos.count == 3)

        // Remembered for next launch (shown, not auto-selected).
        let relaunched = AppViewModel.makeDefault()
        #expect(relaunched.sourceFolder?.name == label)
        #expect(!relaunched.folderSelected)
        try? fm.removeItem(at: trip)
    }

    @Test func selectingACardOrDeviceClearsTheFolder() throws {
        let saved = UserDefaults.standard.object(forKey: AppViewModel.sourceFolderKey)
        defer { UserDefaults.standard.set(saved, forKey: AppViewModel.sourceFolderKey) }
        let dir = tempDir("sel")
        let vm = AppViewModel.makeDefault()
        vm.useSourceFolder(dir)
        vm.selectFolder()
        #expect(vm.folderSelected)
        vm.selectDevice(CameraDevice(id: "x", name: "iPhone", symbolName: "iphone", status: .idle))
        #expect(!vm.folderSelected)
        #expect(vm.sourceLabel == "")   // the fake device isn't in the device list
    }
}
