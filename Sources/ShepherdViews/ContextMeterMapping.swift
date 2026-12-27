import Foundation
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

// The context meter's derived values as ShepherdUI's components take them, on the Mac and on iPhone and iPad.

extension SHContextRingState {
    public init(_ ring: NativeContextMeter.Ring) {
        switch ring {
        case .empty: self = .empty
        case .compacting: self = .compacting
        case .estimated: self = .estimated
        case .fill(let fraction, let tone): self = .fill(fraction, SHContextTone(tone))
        }
    }
}

extension SHContextTone {
    public init(_ tone: NativeContextMeter.Tone) {
        switch tone {
        case .calm: self = .calm
        case .warning: self = .warning
        case .critical: self = .critical
        }
    }
}

extension SHContextDetailsModel.ItemKind {
    public init(_ kind: NativeContextItem.Kind) {
        switch kind {
        case .file: self = .file
        case .command: self = .command
        case .tool: self = .tool
        }
    }
}

extension SHContextDetailsModel.Variant {
    public init(_ variant: NativeContextDetails.Variant) {
        switch variant {
        case .empty: self = .empty
        case .simple: self = .simple
        case .split: self = .split
        case .almostFull: self = .almostFull
        case .compacted: self = .compacted
        case .compacting(let started): self = .compacting(startedAt: Date(timeIntervalSince1970: started / 1000))
        }
    }
}

extension SHContextDetailsModel.Part {
    public init(_ part: NativeContextDetails.Part) {
        switch part {
        case .system: self = .system
        case .instructions: self = .instructions
        case .messages: self = .messages
        case .toolResults: self = .toolResults
        case .toolCalls: self = .toolCalls
        case .reasoning: self = .reasoning
        case .images: self = .images
        case .other: self = .other
        }
    }
}
