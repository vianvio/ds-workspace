import AppKit
import CoreGraphics
import Foundation
import DSWorkspaceCore

/// Global macOS `CGEventTap` input router:
/// - Always listens for **Double-tap Right Option** to toggle focus between Mac and INMO Future.
/// - When capturing for glasses:
///   - Coalesces mouse movement at 100Hz over Direct LAN UDP (zero TCP/ADB queue stutter).
///   - Translates Mac trackpad two-finger scroll into smooth Android touch-drag gestures
///     (with touchSlop safety + automatic cursor snap-back) OR standard HID wheel.
///   - Supports `Cmd+I` / `Ctrl+Space` native Mac Chinese IME bar streaming UTF-8 straight to glasses.
///   - Supports smart Mac-to-Glasses `Cmd+V` / `Cmd+Shift+V` UTF-8 Chinese clipboard paste.
///   - Safety guarantees: `Ctrl+Esc` emergency release, auto-release on disconnect or app quit.
final class InputCaptureEngine {
    enum ScrollMode: Equatable {
        case nativeVirtualDisplay
        case hidWheel
        case touchDrag
    }

    enum TapStartResult: Equatable {
        case started
        case needsAccessibility
        case tapCreationFailed(listenEventAccess: Bool)
    }

    enum SpatialHotkeyAction {
        case recenter
        case focusGazedPanel
        case pushFarther
        case pullCloser
        case scaleUp
        case scaleDown
        case moveLeft
        case moveRight
        case moveUp
        case moveDown
        case yawLeft
        case yawRight
        case pitchUp
        case pitchDown
        case rollCCW
        case rollCW
        case alignCurvedArc
        case alignFlatWall
        case toggleHandGesture
    }

    var onCaptureChanged: ((Bool) -> Void)?
    var onToggleRequestedWhileDisconnected: (() -> Void)?
    var onChineseInputModeChanged: ((Bool) -> Void)?
    var onQuickStatus: ((String, String?) -> Void)?
    var onSpatialHotkey: ((SpatialHotkeyAction) -> Bool)?

    var mouseSensitivity: Double = 1.0
    var naturalScroll: Bool = true
    var mapCommandToControl: Bool = true
    var scrollMode: ScrollMode = .nativeVirtualDisplay

    private let bridge: AgentBridge
    private let detector = DoubleTapDetector()
    private let touchScroll = TouchScrollSynthesizer()
    private var keyState = HIDKeyboardState()
    private var mouseButtons: UInt8 = 0

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private(set) var isCapturing: Bool = false
    private(set) var isChineseInputMode: Bool = false

    // Fractional accumulators for smooth HID mouse & standard wheel mode
    private var scrollAccumV: Double = 0
    private var scrollAccumH: Double = 0
    private var lastScrollTime: TimeInterval = 0
    private var mouseFracX: Double = 0
    private var mouseFracY: Double = 0

    // Touch-drag scroll pacing, lift guard & clipboard state
    private var scrollGeneration: UInt64 = 0
    private var scrollStartInFlight: Bool = false
    private var pendingFinishAfterStart: Bool = false
    private var pendingFinishWarpBack: Bool = true
    private var deferredScrollDx: Int = 0
    private var deferredScrollDy: Int = 0
    private var lastScrollWheelTime: TimeInterval = 0
    private var scrollIdleWorkItem: DispatchWorkItem?
    private var scrollWarpWorkItem: DispatchWorkItem?
    private var glassesCopiedSinceEntry: Bool = false

    init(bridge: AgentBridge) {
        self.bridge = bridge
    }

    deinit {
        stop()
    }

    var isTapActive: Bool {
        eventTap != nil
    }

    @discardableResult
    func startIfTrusted() -> Bool {
        startWithDiagnostics() == .started
    }

    func startWithDiagnostics() -> TapStartResult {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        if eventTap != nil { return .started }

        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.mouseMoved.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.rightMouseUp.rawValue)
            | (1 << CGEventType.otherMouseDown.rawValue)
            | (1 << CGEventType.otherMouseUp.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.rightMouseDragged.rawValue)
            | (1 << CGEventType.otherMouseDragged.rawValue)
            | (1 << CGEventType.scrollWheel.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let engine = Unmanaged<InputCaptureEngine>.fromOpaque(userInfo).takeUnretainedValue()
            return engine.handleEvent(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return .tapCreationFailed(listenEventAccess: CGPreflightListenEventAccess())
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        eventTap = tap
        runLoopSource = source
        return .started
    }

    func stop() {
        setCapturing(false)
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
    }

    func toggleCapture() {
        if isCapturing {
            setCapturing(false)
        } else {
            guard bridge.isConnected else {
                onToggleRequestedWhileDisconnected?()
                return
            }
            setCapturing(true)
        }
    }

    func setCapturing(_ capture: Bool) {
        if capture == isCapturing { return }
        if !capture && isChineseInputMode {
            setChineseInputMode(false, notifyCursorRestore: false)
        }

        cancelScrollTimers()
        touchScroll.reset()
        isCapturing = capture
        keyState.reset()
        mouseButtons = 0
        scrollAccumV = 0
        scrollAccumH = 0
        mouseFracX = 0
        mouseFracY = 0
        glassesCopiedSinceEntry = false

        bridge.setActiveCapture(capture)
        bridge.sendReleaseAllSync()

        if capture {
            bridge.wakeGlasses()
            CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
            CGDisplayHideCursor(CGMainDisplayID())
        } else {
            CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
            CGDisplayShowCursor(CGMainDisplayID())
        }

        DispatchQueue.main.async { [weak self] in
            self?.onCaptureChanged?(capture)
        }
    }

    func setChineseInputMode(_ enabled: Bool, notifyCursorRestore: Bool = true) {
        if enabled == isChineseInputMode { return }
        if enabled && !bridge.isConnected {
            onToggleRequestedWhileDisconnected?()
            return
        }
        if enabled && !isCapturing {
            // Entering Chinese input from menu bar automatically enters Glasses capture first
            setCapturing(true)
        }

        cancelScrollTimers()
        if touchScroll.isDragging {
            finishTouchScroll(warpBack: false)
        }
        keyState.reset()
        mouseButtons = 0
        bridge.sendReleaseAllSync()

        isChineseInputMode = enabled

        if enabled {
            // Restore Mac cursor while Chinese IME pill is open so user can see candidates
            CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
            CGDisplayShowCursor(CGMainDisplayID())
        } else if isCapturing && notifyCursorRestore {
            // Re-lock cursor back to INMO Future when closing the Chinese IME pill
            CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
            CGDisplayHideCursor(CGMainDisplayID())
        }

        DispatchQueue.main.async { [weak self] in
            self?.onChineseInputModeChanged?(enabled)
        }
    }

    // MARK: - CGEventTap Core Handler

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }
        if type == .tapDisabledByUserInput {
            setCapturing(false)
            return Unmanaged.passUnretained(event)
        }

        let now = ProcessInfo.processInfo.systemUptime

        // 1. Always monitor Double Right Option in all modes (Mac, Glasses, Chinese Input Pill)
        if type == .flagsChanged {
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let rawFlags = event.flags.rawValue
            if detector.handleFlagsChanged(keyCode: keyCode, rawFlags: rawFlags, timestamp: now) == .toggle {
                toggleCapture()
                return nil
            }

            if !isCapturing || isChineseInputMode {
                return Unmanaged.passUnretained(event)
            }

            // Swallow bare Right Option in Glasses mode so Android doesn't open Alt menus
            if keyCode == HIDKeyMap.macVKRightOption {
                return nil
            }
            let mod = HIDKeyMap.hidModifiers(
                fromRawFlags: rawFlags,
                mapCommandToControl: mapCommandToControl,
                suppressRightOption: true
            )
            keyState.setModifiers(mod)
            bridge.sendFrameAfterFlush(keyState.encodeFrame())
            return nil
        }

        // Notify double-tap detector that another key/button happened so Option+key shortcuts never misfire
        switch type {
        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown:
            detector.notifyOtherInput()
        default:
            break
        }

        // Global 6DoF Spatial Hotkeys (Ctrl + Option + Cmd + key) work in any mode.
        // Includes WASD + Q/E aliases alongside Arrows + [/] so macOS/app shortcuts never conflict.
        if type == .keyDown, let handler = onSpatialHotkey {
            let flags = event.flags
            let spatialMods: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
            if flags.contains(spatialMods) {
                let kc = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
                let action: SpatialHotkeyAction?
                switch kc {
                case 15:      action = .recenter        // R
                case 3:       action = .focusGazedPanel // F
                case 33, 12:  action = .pushFarther     // [ or Q
                case 30, 14:  action = .pullCloser      // ] or E
                case 24:      action = .scaleUp         // =
                case 27:      action = .scaleDown       // -
                case 123, 0:  action = .moveLeft        // Left Arrow or A
                case 124, 2:  action = .moveRight       // Right Arrow or D
                case 126, 13: action = .moveUp          // Up Arrow or W
                case 125, 1:  action = .moveDown        // Down Arrow or S
                case 38, 43:  action = .yawLeft         // J or ,
                case 37, 47:  action = .yawRight        // L or .
                case 34:      action = .pitchUp         // I
                case 40:      action = .pitchDown       // K
                case 32:      action = .rollCCW         // U
                case 31:      action = .rollCW          // O
                case 29:      action = .alignCurvedArc     // 0
                case 42:      action = .alignFlatWall      // \
                case 4:       action = .toggleHandGesture  // H
                default:      action = nil
                }
                if let action, handler(action) {
                    return nil
                }
            }
        }

        // 2. If focused on Mac, pass everything straight through untouched
        guard isCapturing else {
            return Unmanaged.passUnretained(event)
        }

        // 3. Emergency escape: Control + Escape always releases immediately back to Mac
        if type == .keyDown {
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags

            if keyCode == HIDKeyMap.macVKEscape && flags.contains(.maskControl) {
                setCapturing(false)
                return nil
            }

            // While Chinese input bar is open, let macOS IME handle typing cleanly;
            // only intercept Double-Right-Option (handled above) and Ctrl+Esc.
            if isChineseInputMode {
                return Unmanaged.passUnretained(event)
            }

            // Cmd+I (keyCode 34) or Ctrl+Space (keyCode 49) -> open Native Mac Chinese IME bar!
            let isCmdI = keyCode == 34 && flags.contains(.maskCommand) && !flags.contains(.maskControl) && !flags.contains(.maskAlternate)
            let isCtrlSpace = keyCode == 49 && flags.contains(.maskControl) && !flags.contains(.maskCommand) && !flags.contains(.maskAlternate)
            if isCmdI || isCtrlSpace {
                setChineseInputMode(true)
                return nil
            }

            // Track copy/cut inside glasses so subsequent Cmd+V uses Android clipboard
            if (keyCode == 8 || keyCode == 7) && flags.contains(.maskCommand) {
                glassesCopiedSinceEntry = true
            }

            // Smart Mac-to-Glasses UTF-8 Clipboard Paste (supports Chinese!):
            // - Cmd+Shift+V always pastes Mac clipboard directly via `cmd input_method commit`
            // - Cmd+V pastes Mac clipboard if user didn't just copy inside glasses
            if keyCode == 9 && flags.contains(.maskCommand) && !flags.contains(.maskControl) && !flags.contains(.maskAlternate) {
                let forceMacPaste = flags.contains(.maskShift)
                if forceMacPaste || !glassesCopiedSinceEntry {
                    if let clip = NSPasteboard.general.string(forType: .string), !clip.isEmpty {
                        finishTouchScrollIfNeeded()
                        bridge.sendCommitText(clip)
                        onQuickStatus?("📋 已粘贴 Mac 剪贴板到眼镜", nil)
                        return nil
                    }
                }
            }
        }

        // While Chinese Input Bar is visible, pass remaining events straight to macOS
        if isChineseInputMode {
            return Unmanaged.passUnretained(event)
        }

        // 4. Route keyboard, mouse, and scroll frames to INMO Future /dev/uhid
        switch type {
        case .keyDown:
            finishTouchScrollIfNeeded()
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let mod = HIDKeyMap.hidModifiers(
                fromRawFlags: event.flags.rawValue,
                mapCommandToControl: mapCommandToControl,
                suppressRightOption: true
            )
            keyState.setModifiers(mod)
            if let usage = HIDKeyMap.hidUsage(forMacKeyCode: keyCode) {
                keyState.keyDown(usage)
            }
            bridge.sendFrameAfterFlush(keyState.encodeFrame())
            return nil

        case .keyUp:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let mod = HIDKeyMap.hidModifiers(
                fromRawFlags: event.flags.rawValue,
                mapCommandToControl: mapCommandToControl,
                suppressRightOption: true
            )
            keyState.setModifiers(mod)
            if let usage = HIDKeyMap.hidUsage(forMacKeyCode: keyCode) {
                keyState.keyUp(usage)
            }
            bridge.sendFrame(keyState.encodeFrame())
            return nil

        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            // Ignore stray 1-finger trackpad motion while a two-finger scroll gesture is active
            if scrollStartInFlight || touchScroll.isDragging {
                return nil
            }

            let rawDx = Double(event.getIntegerValueField(.mouseEventDeltaX)) * mouseSensitivity + mouseFracX
            let rawDy = Double(event.getIntegerValueField(.mouseEventDeltaY)) * mouseSensitivity + mouseFracY

            // Brief post-scroll lift guard: lifting 2 fingers off a MacBook trackpad often
            // emits tiny stray mouseMoved jitter from whichever finger leaves 20ms later.
            if (now - lastScrollWheelTime) < 0.14 && hypot(rawDx, rawDy) < 8.0 {
                return nil
            }

            // Cancel pending scroll snap-back only once user deliberately moves pointer
            scrollWarpWorkItem?.cancel()
            scrollWarpWorkItem = nil

            let ix = Int(rawDx.rounded(.towardZero))
            let iy = Int(rawDy.rounded(.towardZero))
            mouseFracX = rawDx - Double(ix)
            mouseFracY = rawDy - Double(iy)
            if ix != 0 || iy != 0 {
                // Immediate-first + 4ms adaptive UDP mouse stream -> ultra-smooth!
                bridge.queueMouseMove(buttons: mouseButtons, dx: ix, dy: iy)
            }
            return nil

        case .leftMouseDown:
            // Suppress accidental trackpad tap-to-click during/immediately after two-finger scroll
            if scrollStartInFlight || touchScroll.isDragging || (now - lastScrollWheelTime) < 0.12 {
                return nil
            }
            finishTouchScrollIfNeeded()
            mouseButtons |= (1 << 0)
            bridge.sendFrameAfterFlush(DSWProtocol.encodeMouseReport(buttons: mouseButtons, dx: 0, dy: 0))
            return nil

        case .leftMouseUp:
            guard (mouseButtons & (1 << 0)) != 0 else { return nil }
            mouseButtons &= ~(1 << 0)
            bridge.sendFrameAfterFlush(DSWProtocol.encodeMouseReport(buttons: mouseButtons, dx: 0, dy: 0))
            return nil

        case .rightMouseDown:
            // Suppress accidental macOS two-finger secondary-tap right-click right after scrolling
            if scrollStartInFlight || touchScroll.isDragging || (now - lastScrollWheelTime) < 0.14 {
                return nil
            }
            finishTouchScrollIfNeeded()
            mouseButtons |= (1 << 1)
            bridge.sendFrameAfterFlush(DSWProtocol.encodeMouseReport(buttons: mouseButtons, dx: 0, dy: 0))
            return nil

        case .rightMouseUp:
            guard (mouseButtons & (1 << 1)) != 0 else { return nil }
            mouseButtons &= ~(1 << 1)
            bridge.sendFrameAfterFlush(DSWProtocol.encodeMouseReport(buttons: mouseButtons, dx: 0, dy: 0))
            return nil

        case .otherMouseDown:
            finishTouchScrollIfNeeded()
            let btnNum = event.getIntegerValueField(.mouseEventButtonNumber)
            if let mask = mouseBit(forButtonNumber: btnNum) {
                mouseButtons |= mask
                bridge.sendFrameAfterFlush(DSWProtocol.encodeMouseReport(buttons: mouseButtons, dx: 0, dy: 0))
            }
            return nil

        case .otherMouseUp:
            let btnNum = event.getIntegerValueField(.mouseEventButtonNumber)
            if let mask = mouseBit(forButtonNumber: btnNum) {
                mouseButtons &= ~mask
                bridge.sendFrameAfterFlush(DSWProtocol.encodeMouseReport(buttons: mouseButtons, dx: 0, dy: 0))
            }
            return nil

        case .scrollWheel:
            handleScroll(event: event, now: now)
            return nil

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func mouseBit(forButtonNumber number: Int64) -> UInt8? {
        switch number {
        case 2: return 1 << 2 // Middle
        case 3: return 1 << 3 // Back
        case 4: return 1 << 4 // Forward
        default: return nil
        }
    }

    // MARK: - Scroll Handling (Native UnityVD Zero-Click Scroll, HID Wheel & Legacy Touch-Drag)

    private func handleScroll(event: CGEvent, now: TimeInterval) {
        switch scrollMode {
        case .nativeVirtualDisplay:
            handleNativeVirtualDisplayScroll(event: event, now: now)
            return
        case .hidWheel:
            handleHIDWheelScroll(event: event, now: now)
            return
        case .touchDrag:
            break
        }

        // Touch-Drag synthesis for INMO Future launcher & 2D UnityVD panels
        let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        let scrollPhase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
        let momentumPhase = event.getIntegerValueField(.scrollWheelEventMomentumPhase)

        // Ignore macOS momentum tail so Android's native fling glides smoothly
        if momentumPhase != 0 {
            return
        }

        lastScrollWheelTime = now

        // NSEvent.Phase.ended == 4, NSEvent.Phase.cancelled == 8
        if scrollPhase == 4 || scrollPhase == 8 {
            finishTouchScroll(warpBack: true)
            return
        }

        // NSEvent.Phase.mayBegin == 128 (two fingers merely resting on trackpad)
        if scrollPhase == 128 {
            return
        }

        var deltaY: Double
        var deltaX: Double
        if isContinuous {
            deltaY = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
            deltaX = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
            if deltaY == 0 && deltaX == 0 {
                // Fallback to fixed-point delta for very slow two-finger drags
                deltaY = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) * 10.0
                deltaX = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2) * 10.0
            }
        } else {
            deltaY = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1)) * 28.0
            deltaX = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2)) * 28.0
        }

        if deltaX == 0 && deltaY == 0 {
            return
        }

        scrollWarpWorkItem?.cancel()
        scrollWarpWorkItem = nil

        let actions = touchScroll.feed(
            deltaX: deltaX,
            deltaY: deltaY,
            isMomentum: false,
            naturalScroll: naturalScroll
        )
        // Recenter warps mid-scroll must execute immediately so continuous scrolling never skips snap-back
        executeTouchScrollActions(actions, delayWarp: false)
        scheduleScrollIdleFinish()
    }

    private func executeTouchScrollActions(_ actions: [TouchScrollSynthesizer.Action], delayWarp: Bool) {
        guard !actions.isEmpty else { return }

        // Frame-paced gesture start:
        // Send Left-Button DOWN alone first, wait 22ms (> 1 full 60Hz Unity frame so Unity latches
        // downPos at the untouched starting pixel!), then send the 3 slop-breaker moves spaced 16ms apart.
        if actions.first == .pressDown {
            var pacedSteps: [(Int16, Int16)] = []
            for action in actions {
                if case .pacedStartMove(let dx, let dy) = action {
                    pacedSteps.append((dx, dy))
                }
            }

            scrollStartInFlight = true
            pendingFinishAfterStart = false
            pendingFinishWarpBack = true
            deferredScrollDx = 0
            deferredScrollDy = 0

            let gen = scrollGeneration
            let heldButtons = mouseButtons | (1 << 0)
            bridge.sendFrameAfterFlush(DSWProtocol.encodeMouseReport(buttons: heldButtons, dx: 0, dy: 0))

            if pacedSteps.isEmpty {
                scrollStartInFlight = false
                return
            }

            for (idx, step) in pacedSteps.enumerated() {
                let delay = 0.022 + Double(idx) * 0.016
                let isLast = (idx == pacedSteps.count - 1)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.isCapturing, self.scrollGeneration == gen else { return }
                    let btn = self.mouseButtons | (1 << 0)
                    self.bridge.sendFrame(DSWProtocol.encodeMouseReport(buttons: btn, dx: step.0, dy: step.1))

                    if isLast {
                        self.scrollStartInFlight = false
                        if self.deferredScrollDx != 0 || self.deferredScrollDy != 0 {
                            let ddx = Int16(clamping: self.deferredScrollDx)
                            let ddy = Int16(clamping: self.deferredScrollDy)
                            self.deferredScrollDx = 0
                            self.deferredScrollDy = 0
                            self.bridge.sendFrame(DSWProtocol.encodeMouseReport(buttons: btn, dx: ddx, dy: ddy))
                        }
                        if self.pendingFinishAfterStart {
                            let warp = self.pendingFinishWarpBack
                            self.pendingFinishAfterStart = false
                            // Wait 1 full frame after the final slop-breaker move before releasing UP
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                                guard let self, self.isCapturing, self.scrollGeneration == gen else { return }
                                self.finishTouchScrollNow(warpBack: warp)
                            }
                        }
                    }
                }
            }
            return
        }

        for action in actions {
            switch action {
            case .pressDown, .pacedStartMove:
                break
            case .dragMove(let dx, let dy):
                if scrollStartInFlight {
                    deferredScrollDx += Int(dx)
                    deferredScrollDy += Int(dy)
                } else {
                    let heldButtons = mouseButtons | (1 << 0)
                    bridge.queueMouseMove(buttons: heldButtons, dx: Int(dx), dy: Int(dy))
                }
            case .releaseUp:
                bridge.sendFrameAfterFlush(DSWProtocol.encodeMouseReport(buttons: mouseButtons, dx: 0, dy: 0))
            case .warpBack(let dx, let dy):
                if dx == 0 && dy == 0 { continue }
                if delayWarp {
                    let gen = scrollGeneration
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.isCapturing, self.scrollGeneration == gen,
                              !self.touchScroll.isDragging, !self.scrollStartInFlight else { return }
                        self.bridge.sendFrame(DSWProtocol.encodeMouseReport(buttons: self.mouseButtons, dx: dx, dy: dy))
                    }
                    scrollWarpWorkItem?.cancel()
                    scrollWarpWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.022, execute: work)
                } else {
                    bridge.sendFrameAfterFlush(DSWProtocol.encodeMouseReport(buttons: mouseButtons, dx: dx, dy: dy))
                }
            }
        }
    }

    private func scheduleScrollIdleFinish() {
        scrollIdleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.finishTouchScroll(warpBack: true)
        }
        scrollIdleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.13, execute: work)
    }

    private func finishTouchScrollIfNeeded() {
        if touchScroll.isDragging || scrollStartInFlight {
            finishTouchScroll(warpBack: true)
        } else {
            touchScroll.reset()
        }
    }

    private func finishTouchScroll(warpBack: Bool) {
        scrollIdleWorkItem?.cancel()
        scrollIdleWorkItem = nil
        if scrollStartInFlight {
            // Never release Left-Button before the 3-frame slop-break ramp finishes!
            pendingFinishAfterStart = true
            pendingFinishWarpBack = pendingFinishWarpBack && warpBack
            return
        }
        finishTouchScrollNow(warpBack: warpBack)
    }

    private func finishTouchScrollNow(warpBack: Bool) {
        let actions = touchScroll.finish()
        let filtered = warpBack ? actions : actions.filter {
            if case .warpBack = $0 { return false }
            return true
        }
        executeTouchScrollActions(filtered, delayWarp: true)
    }

    private func cancelScrollTimers() {
        scrollGeneration &+= 1
        scrollStartInFlight = false
        pendingFinishAfterStart = false
        deferredScrollDx = 0
        deferredScrollDy = 0
        scrollIdleWorkItem?.cancel()
        scrollIdleWorkItem = nil
        scrollWarpWorkItem?.cancel()
        scrollWarpWorkItem = nil
    }

    private func handleNativeVirtualDisplayScroll(event: CGEvent, now: TimeInterval) {
        let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        let scrollPhase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
        let momentumPhase = event.getIntegerValueField(.scrollWheelEventMomentumPhase)

        // Only update lift-guard timestamp during active physical finger contact (not inertia tail),
        // so users can click immediately during/after inertia without feeling blocked!
        if momentumPhase == 0 {
            lastScrollWheelTime = now
        }

        // Ignore bare two-finger rest phase (mayBegin = 128)
        if scrollPhase == 128 && momentumPhase == 0 {
            return
        }

        let sign: Double = naturalScroll ? 1.0 : -1.0
        var vscroll: Double
        var hscroll: Double

        if isContinuous {
            var dy = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
            var dx = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
            if dy == 0 && dx == 0 {
                dy = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) * 10.0
                dx = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2) * 10.0
            }
            // Convert macOS trackpad points into smooth fractional Android AXIS_VSCROLL/HSCROLL units.
            // Android AXIS_VSCROLL < 0 scrolls down (same sign as macOS pointDeltaAxis1);
            // Android AXIS_HSCROLL > 0 scrolls right (opposite sign of macOS pointDeltaAxis2).
            vscroll = (dy / 12.0) * sign
            hscroll = (-dx / 12.0) * sign
        } else {
            vscroll = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1)) * 1.5 * sign
            hscroll = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2)) * -1.5 * sign
        }

        // Soft axis lock: keep vertical scrolling laser-straight without sideways wobble
        if abs(vscroll) >= abs(hscroll) * 2.0 {
            hscroll = 0
        } else if abs(hscroll) >= abs(vscroll) * 2.0 {
            vscroll = 0
        }

        if vscroll != 0 || hscroll != 0 {
            bridge.queueSmoothScroll(vscroll: vscroll, hscroll: hscroll)
        }
    }

    private func handleHIDWheelScroll(event: CGEvent, now: TimeInterval) {
        let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        let sign: Double = naturalScroll ? 1.0 : -1.0

        if !isContinuous {
            let dv = Int8(clamping: Int(Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1)) * sign))
            let dh = Int8(clamping: Int(Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2)) * -sign))
            if dv != 0 || dh != 0 {
                bridge.sendFrameAfterFlush(DSWProtocol.encodeMouseReport(buttons: mouseButtons, dx: 0, dy: 0, wheelV: dv, wheelH: dh))
            }
            return
        }

        if now - lastScrollTime > 0.18 {
            scrollAccumV = 0
            scrollAccumH = 0
        }
        lastScrollTime = now

        let step: Double = 14.0
        scrollAccumV += Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)) * sign
        scrollAccumH += Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)) * -sign

        var wheelV = 0
        while scrollAccumV >= step { wheelV += 1; scrollAccumV -= step }
        while scrollAccumV <= -step { wheelV -= 1; scrollAccumV += step }

        var wheelH = 0
        while scrollAccumH >= step { wheelH += 1; scrollAccumH -= step }
        while scrollAccumH <= -step { wheelH -= 1; scrollAccumH += step }

        if wheelV != 0 || wheelH != 0 {
            bridge.sendFrameAfterFlush(
                DSWProtocol.encodeMouseReport(
                    buttons: mouseButtons,
                    dx: 0,
                    dy: 0,
                    wheelV: Int8(clamping: wheelV),
                    wheelH: Int8(clamping: wheelH)
                )
            )
        }
    }
}
