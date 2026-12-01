import struct StudioMLBridge.RemakeChip
import struct StudioMLBridge.RemakeChordBar
import enum StudioMLBridge.RemakeHookBars
import struct StudioMLBridge.RemakeManifest
import enum StudioMLBridge.RemakeScope

public typealias RemakeScope = StudioMLBridge.RemakeScope
public typealias RemakeHookBars = StudioMLBridge.RemakeHookBars
public typealias RemakeChordBar = StudioMLBridge.RemakeChordBar
public typealias RemakeChip = StudioMLBridge.RemakeChip
public typealias RemakeManifest = StudioMLBridge.RemakeManifest

public enum DAWTargetMode: String, Codable, Sendable {
    case logicPro = "logic_pro"
    case flStudio = "fl_studio"
}
