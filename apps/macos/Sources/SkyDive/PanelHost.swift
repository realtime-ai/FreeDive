import AppKit
import Carbon.HIToolbox

final class FloatingPanel: NSPanel {
    /// Optional live constraint applied when macOS moves the panel via `isMovableByWindowBackground`.
    var frameConstrainer: ((NSRect) -> NSRect)?

    override var canBecomeKey: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if let frameConstrainer {
            return frameConstrainer(frameRect)
        }
        return frameRect
    }
}

/// Register just the shortcut, without tapping other keyboard events.
final class PanelShortcut {
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?
    let action: () -> Void
    init?(_ action: @escaping () -> Void) {
        self.action = action
        var event = EventTypeSpec(eventClass:OSType(kEventClassKeyboard),eventKind:UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _,event,pointer in
            guard let event,let pointer else { return OSStatus(eventNotHandledErr) }
            var received = EventHotKeyID()
            guard GetEventParameter(event,EventParamName(kEventParamDirectObject),EventParamType(typeEventHotKeyID),
                                    nil,MemoryLayout<EventHotKeyID>.size,nil,&received) == noErr,
                  received.signature == 0x534B5944,received.id == 1 else { return OSStatus(eventNotHandledErr) }
            Unmanaged<PanelShortcut>.fromOpaque(pointer).takeUnretainedValue().action()
            return noErr
        },1,&event,Unmanaged.passUnretained(self).toOpaque(),&handler)
        guard status == noErr, RegisterEventHotKey(UInt32(kVK_Space),UInt32(optionKey | shiftKey),
            EventHotKeyID(signature:0x534B5944,id:1),GetApplicationEventTarget(),0,&key) == noErr else { return nil }
    }
    deinit {
        if let key { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
    }
}
