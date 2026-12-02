import XCTest
@testable import VMCore

/// Review of 2 December 2026, the AI-permission findings that live in VMCore: where an AI tool may share
/// from, what a revert does to the access settings, the baseline mark when it cannot be read, and the
/// registry when it cannot be read.
final class AccessHardeningTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("access-\(UUID().uuidString.prefix(8))").resolvingSymlinksInPath()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? fm.removeItem(at: root) }

    private func makeBundle(_ name: String = "Base", in folder: String = "VMs") throws -> VMBundle {
        let dir = root.appendingPathComponent(folder)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return try VMBundle.create(config: VMConfig(name: name, guestOS: .linux, cpuCount: 1, memoryMiB: 1024), in: dir)
    }

    // MARK: H3: folders that hold virtual machines

    func testAnAIToolCannotShareAFolderOfVirtualMachinesWhereverItIs() throws {
        let home = root.appendingPathComponent("home"), library = home.appendingPathComponent("Library/Application Support/Tandem")
        let chosen = home.appendingPathComponent("Fast/VMs"), external = home.appendingPathComponent("Work/Lab.tandemvm")
        for folder in [library, chosen.appendingPathComponent("One.tandemvm/snapshots"), external, home.appendingPathComponent("Work/notes"),
                       home.appendingPathComponent("Fast/Other")] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(at: home.appendingPathComponent("Shortcut"), withDestinationURL: chosen)
        func refusal(_ relative: String) -> String? {
            SharingEdit.aiShareRefusal(path: home.appendingPathComponent(relative).path, home: home, libraryRoot: library, protected: [chosen, external])
        }
        XCTAssertNotNil(refusal("Fast/VMs"), "the folder chosen for virtual machines")
        XCTAssertNotNil(refusal("Fast/VMs/One.tandemvm"), "a VM in it")
        XCTAssertNotNil(refusal("Fast/VMs/One.tandemvm/snapshots"), "a folder inside a VM")
        XCTAssertNotNil(refusal("Fast"), "a folder that contains it")
        XCTAssertNotNil(refusal("Work/Lab.tandemvm"), "a VM registered from elsewhere")
        XCTAssertNotNil(refusal("Work"), "the folder that contains that VM")
        XCTAssertNotNil(refusal("Shortcut"), "a link to the folder of VMs")
        XCTAssertNotNil(refusal("FAST/vms"), "another spelling of the same folder on a case-insensitive disk")
        XCTAssertNil(refusal("Work/notes"), "a neighbour of a VM is an ordinary folder")
        XCTAssertNil(refusal("Fast/Other"))
        // Without the list, the old rule: only the library is refused.
        XCTAssertNil(SharingEdit.aiShareRefusal(path: chosen.path, home: home, libraryRoot: library))
    }

    func testTheLibraryNamesEveryPlaceThatHoldsVirtualMachines() throws {
        let library = try VMLibrary(rootDirectory: root.appendingPathComponent("lib"))
        let chosen = root.appendingPathComponent("chosen")
        try library.setVMsDirectory(chosen)
        let outside = try makeBundle("Outside", in: "elsewhere")
        _ = try library.register(externalBundleAt: outside.url)
        let places = Set(library.protectedLocations.map { $0.standardizedFileURL.path })
        XCTAssertTrue(places.contains(library.rootDirectory.standardizedFileURL.path))
        XCTAssertTrue(places.contains(chosen.standardizedFileURL.path))
        XCTAssertTrue(places.contains(outside.url.standardizedFileURL.path))
    }

    // MARK: M9: the stored path of a share

    func testAnAISharesPathIsStoredWithItsLinksFollowed() throws {
        let real = root.appendingPathComponent("project/sub"), link = root.appendingPathComponent("project/link")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        let stored = SharingEdit.resolvedPath(link.path)
        XCTAssertEqual(stored, real.path)
        // The link is pointed somewhere else afterwards: the stored share still means the folder that was checked.
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        let folder = try SharingEdit.folder(path: stored, name: nil, readOnly: true, taken: [])
        XCTAssertEqual(folder.hostPath, real.path)
        XCTAssertEqual(SharingEdit.resolvedPath(root.appendingPathComponent("project/../project/sub").path), real.path, "dot-dot is resolved too")
    }

    // MARK: H2: tools that cannot ask the person

    func testAPresetAppliedWithoutTheAppNeverWidensWhoMayUseTheVM() {
        var current = SharingProfile.restricted   // commands off
        current.aiTier = .off
        let kept = SharingEdit.withoutWideningAccess(SharingProfile.default, current: current)
        XCTAssertEqual(kept.profile.aiTier, .off)
        XCTAssertEqual(kept.profile.commands, .off)
        XCTAssertEqual(kept.profile.clipboard, .both, "the rest of the preset applies")
        XCTAssertEqual(kept.notes.count, 2, "and the person is told what was held back")

        var open = SharingProfile.default
        open.aiTier = .full
        open.commands = .macUserAndAI
        let narrowed = SharingEdit.withoutWideningAccess(SharingProfile.restricted, current: open)
        XCTAssertEqual(narrowed.profile, .restricted, "narrowing is never held back")
        XCTAssertTrue(narrowed.notes.isEmpty)
        XCTAssertLessThan(CommandAccess.off.rank, CommandAccess.macUser.rank)
        XCTAssertLessThan(CommandAccess.macUser.rank, CommandAccess.macUserAndAI.rank)
    }

    func testTheBaselineIsNotDeletedByAToolThatCannotAsk() throws {
        let one = UUID(), two = UUID()
        XCTAssertNil(SnapshotStore.unattendedDeleteRefusal(target: one, status: .none))
        XCTAssertNil(SnapshotStore.unattendedDeleteRefusal(target: one, status: .marked(two)))
        XCTAssertNotNil(SnapshotStore.unattendedDeleteRefusal(target: one, status: .marked(one)))
        XCTAssertNotNil(SnapshotStore.unattendedDeleteRefusal(target: one, status: .unreadable))
    }

    // MARK: The baseline mark when it cannot be read

    func testABaselineMarkThatCannotBeReadIsNotTakenForNoBaseline() throws {
        let bundle = try makeBundle()
        let store = SnapshotStore(bundle: bundle)
        XCTAssertEqual(store.baselineStatus(), .none)
        let one = try store.create(name: "one", config: bundle.config)
        try store.setBaseline(one.id)
        XCTAssertEqual(store.baselineStatus(), .marked(one.id))
        let mark = bundle.url.appendingPathComponent("snapshots/baseline.json")
        try Data("{ not json".utf8).write(to: mark)
        XCTAssertEqual(store.baselineStatus(), .unreadable)
        XCTAssertNil(store.baseline())
        // A mark whose snapshot has gone missing behind Tandem's back is the same case.
        try store.setBaseline(one.id)
        try fm.removeItem(at: bundle.url.appendingPathComponent("snapshots/\(one.id.uuidString.lowercased())"))
        XCTAssertEqual(store.baselineStatus(), .unreadable)
        try store.setBaseline(nil)
        XCTAssertEqual(store.baselineStatus(), .none, "taking the mark away is how the person clears it")
    }

    // MARK: M8 and low 9: going back to a snapshot

    func testGoingBackKeepsTheFoldersAndNetworkRulesOfNow() throws {
        var bundle = try makeBundle()
        let documents = root.appendingPathComponent("Documents")
        try fm.createDirectory(at: documents, withIntermediateDirectories: true)
        var open = bundle.config.sharing
        open.folders = [SharedFolder(hostPath: documents.path, name: "Documents", readOnly: false)]
        open.aiTier = .full
        bundle.config.sharing = open
        try bundle.save()
        let snapshot = try SnapshotStore(bundle: bundle).create(name: "when it was open", config: bundle.config)
        // Since then the person has stopped sharing the folder and restricted the VM.
        bundle.config.sharing = .restricted
        try bundle.save()
        try SnapshotStore(bundle: bundle).revertKeepingAccess(to: snapshot.id)
        let after = try VMBundle.load(from: bundle.url).config.sharing
        XCTAssertEqual(after, .restricted, "a folder the person stopped sharing does not come back with a snapshot")
        XCTAssertTrue(after.folders.isEmpty)
        XCTAssertFalse(after.network.inbound)
    }

    func testTheSnapshotsAccessIsNeverOnDiskNotEvenWhenTheRevertFailsHalfWay() throws {
        var bundle = try makeBundle()
        var open = bundle.config.sharing
        open.aiTier = .full
        open.commands = .macUserAndAI
        bundle.config.sharing = open
        try bundle.save()
        let store = SnapshotStore(bundle: bundle)
        let snapshot = try store.create(name: "full", config: bundle.config)
        open.aiTier = .observe
        open.commands = .macUser
        bundle.config.sharing = open
        try bundle.save()
        // The VM's own configuration file is read after every item is copied (the file itself, since loading
        // the bundle would take the revert in progress for an interrupted one): it never holds the
        // snapshot's level, because the settings are rewritten in the copy before anything is moved in.
        var seenInBundle: [AITier] = []
        let url = bundle.url
        func levelOnDisk() -> AITier? {
            (try? Data(contentsOf: url.appendingPathComponent(VMBundle.configFileName)))
                .flatMap { try? ConfigCoding.decoder().decode(VMConfig.self, from: $0) }?.sharing.aiTier
        }
        try store.revertKeepingAccess(to: snapshot.id, copy: { source, destination in
            try SnapshotStore.cloneItem(source, destination)
            if let level = levelOnDisk() { seenInBundle.append(level) }
        })
        XCTAssertFalse(seenInBundle.isEmpty)
        XCTAssertFalse(seenInBundle.contains(.full), "the VM never held the snapshot's level while the copies were made")
        // A revert that fails after the copies (here: the last copy) leaves the VM's settings as they were.
        var copies = 0
        XCTAssertThrowsError(try store.revertKeepingAccess(to: snapshot.id, copy: { source, destination in
            copies += 1
            if copies == 2 { throw VMError("the disk is full") }
            try SnapshotStore.cloneItem(source, destination)
        }))
        XCTAssertEqual(levelOnDisk(), .observe)
        XCTAssertEqual(try VMBundle.load(from: url).config.sharing.aiTier, .observe)
        XCTAssertEqual(try VMBundle.load(from: url).config.sharing.commands, .macUser)
    }

    func testASnapshotWhoseSettingsCannotBeReadIsNotGoneBackTo() throws {
        var bundle = try makeBundle()
        let store = SnapshotStore(bundle: bundle)
        let snapshot = try store.create(name: "damaged", config: bundle.config)
        try Data("{".utf8).write(to: bundle.url.appendingPathComponent("snapshots/\(snapshot.id.uuidString.lowercased())/config.json"))
        bundle.config.name = "Still here"
        try bundle.save()
        XCTAssertThrowsError(try store.revertKeepingAccess(to: snapshot.id))
        XCTAssertEqual(try VMBundle.load(from: bundle.url).config.name, "Still here", "the VM was not touched")
        let left = try fm.contentsOfDirectory(atPath: bundle.url.path).filter { $0.hasPrefix(".revert") }
        XCTAssertEqual(left, [], "no half-made copies or journal are left behind")
    }

    func testWhenThePresentSettingsCannotBeReadTheSnapshotsAreNarrowed() throws {
        var bundle = try makeBundle()
        var open = bundle.config.sharing
        open.aiTier = .full
        open.commands = .macUserAndAI
        open.folders = [SharedFolder(hostPath: root.path, name: "Everything", readOnly: false)]
        bundle.config.sharing = open
        try bundle.save()
        let store = SnapshotStore(bundle: bundle)
        let snapshot = try store.create(name: "full", config: bundle.config)
        try Data("{".utf8).write(to: bundle.configURL)   // what the VM allows now is unknown
        try store.revertKeepingAccess(to: snapshot.id)
        let after = try VMBundle.load(from: bundle.url).config.sharing
        XCTAssertEqual(after.aiTier, .off)
        XCTAssertEqual(after.commands, .macUser)
        XCTAssertTrue(after.folders.isEmpty)
        XCTAssertFalse(after.network.inbound)
        XCTAssertEqual(SnapshotStore.accessAfterRevert(current: .restricted, snapshot: open), .restricted, "the present settings win when they are known")
    }

    // MARK: The registry

    func testADamagedRegistryIsNotOverwrittenAsEmpty() throws {
        let library = try VMLibrary(rootDirectory: root.appendingPathComponent("lib"))
        let registry = library.rootDirectory.appendingPathComponent("registry.json")
        let damaged = Data(#"{"externalBundles": ["/Volumes/Disk/Important.tandemvm"], "vmsDirectory": "/Volumes/Disk/VMs" "#.utf8)
        try damaged.write(to: registry)
        let outside = try makeBundle("Outside", in: "elsewhere")
        XCTAssertThrowsError(try library.register(externalBundleAt: outside.url))
        XCTAssertThrowsError(try library.setVMsDirectory(root.appendingPathComponent("other")))
        XCTAssertEqual(library.pruneRegistry(), [])
        XCTAssertEqual(try Data(contentsOf: registry), damaged, "the file is exactly as it was")
        XCTAssertEqual(try Data(contentsOf: library.corruptRegistryURL), damaged, "and a copy was set aside")
        // Once the person repairs it (or removes it), changes work again.
        try fm.removeItem(at: registry)
        _ = try library.register(externalBundleAt: outside.url)
        XCTAssertEqual(library.list().bundles.map(\.config.name), ["Outside"])
    }

    func testRegistryChangesFromSeveralThreadsAreAllKept() throws {
        let library = try VMLibrary(rootDirectory: root.appendingPathComponent("lib"))
        let bundles = try (0..<12).map { try makeBundle("VM \($0)", in: "elsewhere") }
        DispatchQueue.concurrentPerform(iterations: bundles.count) { index in
            // A library object of its own each time, as another process would have.
            _ = try? VMLibrary(rootDirectory: library.rootDirectory).register(externalBundleAt: bundles[index].url)
        }
        XCTAssertEqual(library.list().bundles.count, bundles.count, "no registration was lost to another one's write")
    }
}
