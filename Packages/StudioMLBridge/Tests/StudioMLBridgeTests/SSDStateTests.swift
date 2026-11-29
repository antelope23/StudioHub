import Foundation
@testable import StudioMLBridge
import Testing

@Test func ssdOnlyBlocksUnmountOfTheRenderVolumeAndEjectOfItsWholeDisk() throws {
    var disk = SSDStateMachine()
    let root = URL(fileURLWithPath: "/Volumes/Studio/WorkerData", isDirectory: true)
    #expect(disk.status == .offline)
    #expect(throws: StudioMLBridgeError.ssdOffline) { try disk.beginRender() }

    disk.observe(.init(deviceName: "disk6s1", wholeDiskNames: ["disk6", "disk5"], isMounted: false, rootURL: nil))
    #expect(disk.status == .unmounted)
    disk.observe(.init(deviceName: "disk6s1", wholeDiskNames: ["disk6", "disk5"], isMounted: true, rootURL: root))
    #expect(disk.status == .online(rootURL: root))
    #expect(disk.allowsUnmount("disk6s1"))

    #expect(try disk.beginRender() == root)
    #expect(!disk.allowsUnmount("disk6s1"))
    #expect(!disk.allowsEject("disk6"))
    #expect(!disk.allowsEject("disk5"))
    #expect(disk.allowsUnmount("disk6s2"))
    #expect(disk.allowsEject("disk7"))
    #expect(throws: StudioMLBridgeError.busy) { try disk.beginRender() }
    disk.endRender()
    #expect(disk.allowsUnmount("disk6s1"))
    #expect(disk.allowsEject("disk6"))
}

@Test func disappearingSSDInterruptsRenderAndCanRemountAtANewPath() throws {
    var disk = SSDStateMachine()
    let oldRoot = URL(fileURLWithPath: "/Volumes/Studio", isDirectory: true)
    let newRoot = URL(fileURLWithPath: "/Volumes/Studio 1", isDirectory: true)
    disk.observe(.init(deviceName: "disk6s1", wholeDiskNames: ["disk6", "disk5"], isMounted: true, rootURL: oldRoot))
    try disk.beginRender()

    let ignored = disk.disappear("disk7")
    #expect(!ignored)
    #expect(disk.status == .online(rootURL: oldRoot))
    let interrupted = disk.disappear("disk5")
    #expect(interrupted)
    #expect(disk.status == .offline)
    let repeated = disk.disappear("disk6s1")
    #expect(!repeated)

    disk.observe(.init(deviceName: "disk8s1", wholeDiskNames: ["disk8"], isMounted: true, rootURL: newRoot))
    let stale = disk.disappear("disk6")
    #expect(!stale)
    #expect(disk.allowsUnmount("disk8s1"))
    #expect(throws: StudioMLBridgeError.busy) { try disk.beginRender() }
    disk.endRender()
    #expect(try disk.beginRender() == newRoot)
    #expect(!disk.allowsUnmount("disk8s1"))
}

@Test func losingMountPathInterruptsRenderEvenIfMediaIsStillAttached() throws {
    var disk = SSDStateMachine()
    let root = URL(fileURLWithPath: "/Volumes/Studio", isDirectory: true)
    disk.observe(.init(deviceName: "disk6s1", wholeDiskNames: ["disk6"], isMounted: true, rootURL: root))
    try disk.beginRender()
    let interrupted = disk.observe(.init(deviceName: "disk6s1", wholeDiskNames: ["disk6"], isMounted: false, rootURL: nil))
    #expect(interrupted)
    #expect(disk.status == .unmounted)
}
