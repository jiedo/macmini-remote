import Foundation
import CoreGraphics
import AppKit
import ObjectiveC

/// Manages automatic display topology switching on Mac mini:
/// - Remote landscape mode: Dell primary @ 0° landscape 1280×720 HiDPI (2560×1440 pixels), Xiaomi mirrored to Dell.
/// - Remote portrait mode: Dell primary @ 90° portrait 720×1280 HiDPI (1440×2560 pixels), Xiaomi mirrored to Dell.
/// - Local mode (client disconnected): Un-mirrored dual portrait — Dell left @ 90° 1080×1920 HiDPI (2160×3840), Xiaomi right @ 270° 1080×1920 HiDPI (2160×3840).
final class DisplayProfileController {
    enum Mode: String {
        case unknown
        case remoteMirrored720p
        case remoteMirrored720pPortrait
        case localDualPortrait1080p
    }

    private let queue = DispatchQueue(label: "com.macminiremote.displayprofile", qos: .userInitiated)
    private var activeGeneration: UInt64 = 0
    private var monitorPanelLoaded = false

    private(set) var currentMode: Mode = .unknown

    /// Apply remote mirrored 1280×720 HiDPI landscape profile (idempotent: skips reconfiguration if already matched).
    func applyRemoteMirroredProfile(completion: ((Bool, String) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            self.activeGeneration &+= 1
            let gen = self.activeGeneration
            let result = self.performApplyRemoteMirrored(generation: gen)
            if result.0 {
                self.currentMode = .remoteMirrored720p
            }
            completion?(result.0, result.1)
        }
    }

    /// Apply remote mirrored 720×1280 HiDPI portrait profile (idempotent: skips reconfiguration if already matched).
    func applyRemoteMirroredPortraitProfile(completion: ((Bool, String) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            self.activeGeneration &+= 1
            let gen = self.activeGeneration
            let result = self.performApplyRemoteMirroredPortrait(generation: gen)
            if result.0 {
                self.currentMode = .remoteMirrored720pPortrait
            }
            completion?(result.0, result.1)
        }
    }

    /// Restore local dual-portrait layout: Dell left (90°, 1080×1920 HiDPI), Xiaomi right (270°, 1080×1920 HiDPI).
    func restoreLocalDualPortraitProfile(completion: ((Bool, String) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            self.activeGeneration &+= 1
            let gen = self.activeGeneration
            let result = self.performRestoreLocalDualPortrait(generation: gen)
            if result.0 {
                self.currentMode = .localDualPortrait1080p
            }
            completion?(result.0, result.1)
        }
    }

    // MARK: - Remote Mode: Dell Primary 0° 1280×720 HiDPI + Xiaomi Mirrored

    private func performApplyRemoteMirrored(generation: UInt64) -> (Bool, String) {
        // If displays were just woken on client connect, wait briefly for link training before reconfiguring.
        for _ in 0..<7 {
            let online = listOnlineDisplays()
            let anyAsleep = online.contains { CGDisplayIsAsleep($0.id) != 0 }
            if !online.isEmpty && !anyAsleep {
                break
            }
            Thread.sleep(forTimeInterval: 0.20)
            guard generation == activeGeneration else { return (false, "已取消") }
        }

        let displays = listOnlineDisplays()
        guard !displays.isEmpty else {
            return (false, "未检测到在线显示器")
        }

        let (dell, others) = resolveDellAndOthers(from: displays)
        guard let dell else {
            return (false, "未找到主显示器")
        }

        // Idempotent check: already Dell primary, 0° landscape, 1280×720 HiDPI (2560×1440), and all others mirrored to Dell.
        if isAlreadyRemoteMirrored(dellID: dell.id, otherIDs: others.map(\.id)) {
            let dockChanged = setDockOrientationIfNeeded(.right)
            if dockChanged {
                Thread.sleep(forTimeInterval: 0.30)
                guard generation == activeGeneration else { return (false, "已取消") }
            }
            fitFocusedWindow(.leftHalf, on: dell.id)
            print("[DisplayProfile] Already in remote 1280x720 HiDPI mirrored mode; skipping.")
            return (true, "显示器已是远程 1280×720 镜像模式")
        }

        // Step 1: If any display is mirrored to the wrong master, stop mirroring before changing orientation.
        let needsUnmirror = displays.contains { d in
            let master = CGDisplayMirrorsDisplay(d.id)
            return master != kCGNullDirectDisplay && master != dell.id
        }
        if needsUnmirror {
            stopAllMirroring(displayIDs: displays.map(\.id))
            Thread.sleep(forTimeInterval: 0.30)
            guard generation == activeGeneration else { return (false, "已取消") }
        }

        // Step 2: Ensure Dell (and any secondary displays before mirroring) are at 0° landscape.
        var rotatedAny = false
        for targetID in [dell.id] + others.map(\.id) {
            if setOrientationIfNeeded(displayID: targetID, degrees: 0) {
                rotatedAny = true
            }
        }
        if rotatedAny {
            Thread.sleep(forTimeInterval: 0.40)
            guard generation == activeGeneration else { return (false, "已取消") }
        }

        var targetMode = findBestMode(
            displayID: dell.id,
            logicalWidth: 1280,
            logicalHeight: 720,
            preferredPixelWidth: 2560,
            preferredPixelHeight: 1440
        )
        if targetMode == nil {
            Thread.sleep(forTimeInterval: 0.35)
            guard generation == activeGeneration else { return (false, "已取消") }
            targetMode = findBestMode(
                displayID: dell.id,
                logicalWidth: 1280,
                logicalHeight: 720,
                preferredPixelWidth: 2560,
                preferredPixelHeight: 1440
            )
        }

        // Step 3: Set Dell as primary (0,0), mirror others onto Dell, and switch Dell to 1280×720 HiDPI (2560×1440).
        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let config = configRef else {
            return (false, "无法开启显示器配置事务")
        }

        CGConfigureDisplayOrigin(config, dell.id, 0, 0)

        for other in others {
            CGConfigureDisplayMirrorOfDisplay(config, other.id, dell.id)
        }

        if let mode = targetMode {
            CGConfigureDisplayWithDisplayMode(config, dell.id, mode, nil)
        } else {
            print("[DisplayProfile] Warning: 1280x720 HiDPI mode not found for display \(dell.id)")
        }

        let err = CGCompleteDisplayConfiguration(config, .permanently)
        if err != .success {
            CGCancelDisplayConfiguration(config)
            return (false, "应用远程显示配置失败 (CGError \(err.rawValue))")
        }

        // After mirroring, macOS may occasionally override the mirror set's mode; verify and re-apply 1280×720 HiDPI if needed.
        Thread.sleep(forTimeInterval: 0.30)
        guard generation == activeGeneration else { return (false, "已取消") }
        if !isModeMatching(displayID: dell.id, logicalW: 1280, logicalH: 720, pixelW: 2560, pixelH: 1440) {
            if let mode = findBestMode(
                displayID: dell.id,
                logicalWidth: 1280,
                logicalHeight: 720,
                preferredPixelWidth: 2560,
                preferredPixelHeight: 1440
            ) {
                var retryCfg: CGDisplayConfigRef?
                if CGBeginDisplayConfiguration(&retryCfg) == .success, let cfg = retryCfg {
                    CGConfigureDisplayWithDisplayMode(cfg, dell.id, mode, nil)
                    _ = CGCompleteDisplayConfiguration(cfg, .permanently)
                }
            }
        }

        _ = setDockOrientationIfNeeded(.right)
        Thread.sleep(forTimeInterval: 0.35)
        guard generation == activeGeneration else { return (false, "已取消") }
        fitFocusedWindow(.leftHalf, on: dell.id)
        print("[DisplayProfile] Applied remote mode: Dell(\(dell.name)) 0° 1280x720 HiDPI + \(others.count) mirrored.")
        return (true, "已切换为远程 1280×720 横屏镜像")
    }

    // MARK: - Remote Portrait Mode: Dell Primary 90° 720×1280 HiDPI + Xiaomi Mirrored

    private func performApplyRemoteMirroredPortrait(generation: UInt64) -> (Bool, String) {
        for _ in 0..<7 {
            let online = listOnlineDisplays()
            let anyAsleep = online.contains { CGDisplayIsAsleep($0.id) != 0 }
            if !online.isEmpty && !anyAsleep {
                break
            }
            Thread.sleep(forTimeInterval: 0.20)
            guard generation == activeGeneration else { return (false, "已取消") }
        }

        let displays = listOnlineDisplays()
        guard !displays.isEmpty else {
            return (false, "未检测到在线显示器")
        }

        let (dell, others) = resolveDellAndOthers(from: displays)
        guard let dell else {
            return (false, "未找到主显示器")
        }

        if isAlreadyRemoteMirroredPortrait(dellID: dell.id, otherIDs: others.map(\.id)) {
            let dockChanged = setDockOrientationIfNeeded(.bottom)
            if dockChanged {
                Thread.sleep(forTimeInterval: 0.30)
                guard generation == activeGeneration else { return (false, "已取消") }
            }
            fitFocusedWindow(.maximize, on: dell.id)
            print("[DisplayProfile] Already in remote 720x1280 HiDPI portrait mirrored mode; skipping.")
            return (true, "显示器已是远程 720×1280 竖屏镜像")
        }

        // Step 1: Stop existing mirroring before rotating displays so orientation applies cleanly.
        let hasMirrored = displays.contains { CGDisplayIsInMirrorSet($0.id) != 0 }
        if hasMirrored {
            stopAllMirroring(displayIDs: displays.map(\.id))
            Thread.sleep(forTimeInterval: 0.35)
            guard generation == activeGeneration else { return (false, "已取消") }
        }

        // Step 2: Rotate Dell (and any secondary displays before mirroring) to 90° portrait.
        var rotatedAny = false
        for targetID in [dell.id] + others.map(\.id) {
            if setOrientationIfNeeded(displayID: targetID, degrees: 90) {
                rotatedAny = true
            }
        }
        if rotatedAny {
            Thread.sleep(forTimeInterval: 0.45)
            guard generation == activeGeneration else { return (false, "已取消") }
        }

        var targetMode = findBestPortrait720pMode(displayID: dell.id)
        if targetMode == nil {
            Thread.sleep(forTimeInterval: 0.35)
            guard generation == activeGeneration else { return (false, "已取消") }
            targetMode = findBestPortrait720pMode(displayID: dell.id)
        }

        // Step 3: Set Dell as primary (0,0), mirror others onto Dell, and switch Dell to 720×1280 HiDPI (1440×2560).
        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let config = configRef else {
            return (false, "无法开启显示器配置事务")
        }

        CGConfigureDisplayOrigin(config, dell.id, 0, 0)

        for other in others {
            CGConfigureDisplayMirrorOfDisplay(config, other.id, dell.id)
        }

        if let mode = targetMode {
            CGConfigureDisplayWithDisplayMode(config, dell.id, mode, nil)
        } else {
            print("[DisplayProfile] Warning: 720x1280 HiDPI portrait mode not found for display \(dell.id)")
        }

        let err = CGCompleteDisplayConfiguration(config, .permanently)
        if err != .success {
            CGCancelDisplayConfiguration(config)
            return (false, "应用远程竖屏配置失败 (CGError \(err.rawValue))")
        }

        // Verify mirror set kept the portrait 720p HiDPI mode; re-apply once if overridden by macOS.
        Thread.sleep(forTimeInterval: 0.30)
        guard generation == activeGeneration else { return (false, "已取消") }
        if let desired = targetMode,
           !isModeMatching(displayID: dell.id, logicalW: desired.width, logicalH: desired.height, pixelW: desired.pixelWidth, pixelH: desired.pixelHeight) {
            if let retryMode = findBestPortrait720pMode(displayID: dell.id) {
                var retryCfg: CGDisplayConfigRef?
                if CGBeginDisplayConfiguration(&retryCfg) == .success, let cfg = retryCfg {
                    CGConfigureDisplayWithDisplayMode(cfg, dell.id, retryMode, nil)
                    _ = CGCompleteDisplayConfiguration(cfg, .permanently)
                }
            }
        }

        _ = setDockOrientationIfNeeded(.bottom)
        Thread.sleep(forTimeInterval: 0.35)
        guard generation == activeGeneration else { return (false, "已取消") }
        fitFocusedWindow(.maximize, on: dell.id)
        print("[DisplayProfile] Applied remote portrait mode: Dell(\(dell.name)) 90° 720x1280 HiDPI + \(others.count) mirrored.")
        return (true, "已切换为远程 720×1280 竖屏镜像")
    }

    // MARK: - Local Mode: Dell Left 90° + Xiaomi Right 270° @ 1080×1920 HiDPI (2160×3840)

    private func performRestoreLocalDualPortrait(generation: UInt64) -> (Bool, String) {
        let initialDisplays = listOnlineDisplays()
        guard !initialDisplays.isEmpty else {
            return (false, "未检测到在线显示器")
        }

        // Step 1: Stop all mirroring so both displays are independent.
        let hasMirrored = initialDisplays.contains { CGDisplayIsInMirrorSet($0.id) != 0 }
        if hasMirrored {
            stopAllMirroring(displayIDs: initialDisplays.map(\.id))
            Thread.sleep(forTimeInterval: 0.40)
            guard generation == activeGeneration else { return (false, "已取消") }
        }

        // Re-query online displays after un-mirroring to get accurate names & IDs.
        let displays = listOnlineDisplays()
        let (dell, others) = resolveDellAndOthers(from: displays)
        guard let dell else {
            return (false, "未找到 Dell 主显示器")
        }
        let xiaomi = resolveXiaomi(from: others)

        // Step 2: Rotate Dell to 90° and Xiaomi to 270°.
        var rotatedAny = false
        if setOrientationIfNeeded(displayID: dell.id, degrees: 90) {
            rotatedAny = true
        }
        if let xiaomi {
            if setOrientationIfNeeded(displayID: xiaomi.id, degrees: 270) {
                rotatedAny = true
            }
        }
        if rotatedAny {
            Thread.sleep(forTimeInterval: 0.50)
            guard generation == activeGeneration else { return (false, "已取消") }
        }

        // Step 3: Set 1080×1920 HiDPI (2160×3840 physical — default 1920×1080 rotated) and position Dell left, Xiaomi right.
        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let config = configRef else {
            return (false, "无法开启显示器恢复事务")
        }

        var dellLogicalWidth: Int32 = 1080
        if let dellMode = findBestPortrait1080pMode(displayID: dell.id) {
            CGConfigureDisplayWithDisplayMode(config, dell.id, dellMode, nil)
            dellLogicalWidth = Int32(dellMode.width)
        } else {
            dellLogicalWidth = Int32(max(Int(CGDisplayBounds(dell.id).width), 1080))
        }

        if let xiaomi {
            if let xiaomiMode = findBestPortrait1080pMode(displayID: xiaomi.id) {
                CGConfigureDisplayWithDisplayMode(config, xiaomi.id, xiaomiMode, nil)
            }
        }

        // Dell on the left as main display (0, 0); Xiaomi directly to its right at (dellWidth, 0).
        CGConfigureDisplayOrigin(config, dell.id, 0, 0)
        if let xiaomi {
            CGConfigureDisplayOrigin(config, xiaomi.id, dellLogicalWidth, 0)
        }

        let err = CGCompleteDisplayConfiguration(config, .permanently)
        if err != .success {
            CGCancelDisplayConfiguration(config)
            return (false, "恢复本地双竖屏配置失败 (CGError \(err.rawValue))")
        }

        _ = setDockOrientationIfNeeded(.bottom)
        print("[DisplayProfile] Restored local dual-portrait mode: Dell(\(dell.name)) 90° left + Xiaomi(\(xiaomi?.name ?? "none")) 270° right @ 1080x1920 HiDPI.")
        return (true, "已恢复本地双竖屏布局 (Dell 90° 左 / 小米 270° 右)")
    }

    // MARK: - Display Discovery & Matching

    private struct OnlineDisplay {
        let id: CGDirectDisplayID
        let name: String
    }

    private func listOnlineDisplays() -> [OnlineDisplay] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            return []
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else {
            return []
        }
        let mpNames = fetchMPDisplayNames()
        let nsNames = fetchNSScreenNames()
        return ids.prefix(Int(count)).map { did in
            let name = mpNames[did] ?? nsNames[did] ?? "Display-\(did)"
            return OnlineDisplay(id: did, name: name)
        }
    }

    private func resolveDellAndOthers(from displays: [OnlineDisplay]) -> (dell: OnlineDisplay?, others: [OnlineDisplay]) {
        let mainID = CGMainDisplayID()
        let dell = displays.first(where: { $0.name.localizedCaseInsensitiveContains("dell") })
            ?? displays.first(where: { $0.id == mainID })
            ?? displays.first
        guard let dell else { return (nil, []) }
        let others = displays.filter { $0.id != dell.id }
        return (dell, others)
    }

    private func resolveXiaomi(from candidates: [OnlineDisplay]) -> OnlineDisplay? {
        if let exact = candidates.first(where: { d in
            let lower = d.name.lowercased()
            return lower.contains("xiaomi") || lower.contains("redmi") || lower.contains("mi ") || lower == "mi" || lower.contains("xmi")
        }) {
            return exact
        }
        return candidates.first
    }

    private func isAlreadyRemoteMirrored(dellID: CGDirectDisplayID, otherIDs: [CGDirectDisplayID]) -> Bool {
        guard CGMainDisplayID() == dellID else { return false }
        if let orient = getOrientation(displayID: dellID), orient != 0 {
            return false
        }
        guard isModeMatching(displayID: dellID, logicalW: 1280, logicalH: 720, pixelW: 2560, pixelH: 1440) else {
            return false
        }
        for otherID in otherIDs {
            if CGDisplayMirrorsDisplay(otherID) != dellID {
                return false
            }
        }
        return true
    }

    private func isAlreadyRemoteMirroredPortrait(dellID: CGDirectDisplayID, otherIDs: [CGDirectDisplayID]) -> Bool {
        guard CGMainDisplayID() == dellID else { return false }
        if let orient = getOrientation(displayID: dellID), orient != 90 {
            return false
        }
        guard isModeMatching(displayID: dellID, logicalW: 720, logicalH: 1280, pixelW: 1440, pixelH: 2560) else {
            return false
        }
        for otherID in otherIDs {
            if CGDisplayMirrorsDisplay(otherID) != dellID {
                return false
            }
        }
        return true
    }

    private func isModeMatching(displayID: CGDirectDisplayID, logicalW: Int, logicalH: Int, pixelW: Int, pixelH: Int) -> Bool {
        guard let mode = CGDisplayCopyDisplayMode(displayID) else { return false }
        return mode.width == logicalW && mode.height == logicalH
            && mode.pixelWidth == pixelW && mode.pixelHeight == pixelH
    }

    private func stopAllMirroring(displayIDs: [CGDirectDisplayID]) {
        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let config = configRef else { return }
        for did in displayIDs {
            if CGDisplayIsInMirrorSet(did) != 0 {
                CGConfigureDisplayMirrorOfDisplay(config, did, kCGNullDirectDisplay)
            }
        }
        if CGCompleteDisplayConfiguration(config, .permanently) != .success {
            CGCancelDisplayConfiguration(config)
        }
    }

    // MARK: - Display Mode Selection

    private func findBestPortrait720pMode(displayID: CGDirectDisplayID) -> CGDisplayMode? {
        if let exact = findBestMode(
            displayID: displayID,
            logicalWidth: 720,
            logicalHeight: 1280,
            preferredPixelWidth: 1440,
            preferredPixelHeight: 2560
        ) {
            return exact
        }
        if let mid = findBestMode(
            displayID: displayID,
            logicalWidth: 900,
            logicalHeight: 1600,
            preferredPixelWidth: 1800,
            preferredPixelHeight: 3200
        ) {
            return mid
        }
        return findBestPortrait1080pMode(displayID: displayID)
    }

    private func findBestPortrait1080pMode(displayID: CGDirectDisplayID) -> CGDisplayMode? {
        // When rotated 90° or 270°, 1920×1080 default HiDPI is 1080×1920 logical (2160×3840 physical).
        if let portrait = findBestMode(
            displayID: displayID,
            logicalWidth: 1080,
            logicalHeight: 1920,
            preferredPixelWidth: 2160,
            preferredPixelHeight: 3840
        ) {
            return portrait
        }
        // Fallback if display remained landscape
        return findBestMode(
            displayID: displayID,
            logicalWidth: 1920,
            logicalHeight: 1080,
            preferredPixelWidth: 3840,
            preferredPixelHeight: 2160
        )
    }

    private func findBestMode(
        displayID: CGDirectDisplayID,
        logicalWidth: Int,
        logicalHeight: Int,
        preferredPixelWidth: Int,
        preferredPixelHeight: Int
    ) -> CGDisplayMode? {
        let options: [CFString: Any] = [
            kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue as Any
        ]
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options as CFDictionary) as? [CGDisplayMode] else {
            return nil
        }

        let desktopModes = modes.filter { $0.isUsableForDesktopGUI() }
        let pool = desktopModes.isEmpty ? modes : desktopModes

        // Priority 1: Exact logical + exact HiDPI pixel dimensions (highest refresh rate)
        let exactHiDPI = pool.filter {
            $0.width == logicalWidth && $0.height == logicalHeight
                && $0.pixelWidth == preferredPixelWidth && $0.pixelHeight == preferredPixelHeight
        }
        if let best = exactHiDPI.max(by: { $0.refreshRate < $1.refreshRate }) {
            return best
        }

        // Priority 2: Exact logical + any HiDPI (pixelWidth > width)
        let anyHiDPI = pool.filter {
            $0.width == logicalWidth && $0.height == logicalHeight && $0.pixelWidth > $0.width
        }
        if let best = anyHiDPI.max(by: { $0.refreshRate < $1.refreshRate }) {
            return best
        }

        // Priority 3: Exact logical dimensions regardless of scaling
        let anyLogical = pool.filter {
            $0.width == logicalWidth && $0.height == logicalHeight
        }
        return anyLogical.max(by: { $0.refreshRate < $1.refreshRate })
    }

    // MARK: - Dock Position (Landscape -> Right, Portrait -> Bottom)

    private enum DockOrientation: Int32 {
        case bottom = 2
        case left = 3
        case right = 4

        var defaultsValue: String {
            switch self {
            case .bottom: return "bottom"
            case .left: return "left"
            case .right: return "right"
            }
        }
    }

    @discardableResult
    private func setDockOrientationIfNeeded(_ target: DockOrientation) -> Bool {
        typealias GetOrientationFn = @convention(c) (UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?) -> Int32
        typealias SetOrientationFn = @convention(c) (Int32, Int32) -> Int32

        if let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY),
           let getSym = dlsym(handle, "CoreDockGetOrientationAndPinning"),
           let setSym = dlsym(handle, "CoreDockSetOrientationAndPinning") {
            let getFn = unsafeBitCast(getSym, to: GetOrientationFn.self)
            let setFn = unsafeBitCast(setSym, to: SetOrientationFn.self)

            var currentOrientation: Int32 = 0
            var currentPinning: Int32 = 2 // kCoreDockPinningMiddle
            let getErr = getFn(&currentOrientation, &currentPinning)
            if getErr == 0 && currentOrientation == target.rawValue {
                return false
            }
            let pinning = (getErr == 0 && currentPinning > 0) ? currentPinning : 2
            let setErr = setFn(target.rawValue, pinning)
            if setErr == 0 {
                print("[DisplayProfile] Set Dock orientation -> \(target.defaultsValue)")
                return true
            }
            print("[DisplayProfile] CoreDockSetOrientationAndPinning failed (OSStatus \(setErr)); falling back to defaults.")
        }

        // Fallback: update com.apple.dock preference and restart Dock
        let writeProc = Process()
        writeProc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        writeProc.arguments = ["write", "com.apple.dock", "orientation", "-string", target.defaultsValue]
        try? writeProc.run()
        writeProc.waitUntilExit()

        let killProc = Process()
        killProc.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        killProc.arguments = ["Dock"]
        try? killProc.run()
        killProc.waitUntilExit()
        print("[DisplayProfile] Set Dock orientation via defaults -> \(target.defaultsValue)")
        return true
    }

    // MARK: - Focused Window Fit (Landscape -> Left Half, Portrait -> Maximize, non-fullscreen)

    private enum WindowLayoutMode: String {
        case maximize
        case leftHalf
    }

    private func fitFocusedWindow(_ mode: WindowLayoutMode, on displayID: CGDirectDisplayID) {
        guard AXIsProcessTrusted() else {
            print("[DisplayProfile] Accessibility not granted; skipping focused window fit.")
            return
        }

        let frontApp: NSRunningApplication? = {
            if Thread.isMainThread {
                return NSWorkspace.shared.frontmostApplication
            }
            return DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication }
        }()
        guard let app = frontApp else { return }
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return
        }

        guard let targetRect = computeVisibleAXRect(for: displayID, mode: mode) else {
            return
        }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let windowElement = resolveFocusedWindow(for: appElement) else {
            return
        }

        // Skip windows already in native macOS fullscreen Space
        var fullScreenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(windowElement, "AXFullScreen" as CFString, &fullScreenRef) == .success,
           let isFullScreen = fullScreenRef as? Bool, isFullScreen {
            return
        }

        // Temporarily disable AXEnhancedUserInterface if set (prevents slow animated / clamped resize on Chromium/Electron)
        var enhancedRef: CFTypeRef?
        let hadEnhancedUI: Bool
        if AXUIElementCopyAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, &enhancedRef) == .success,
           let enabled = enhancedRef as? Bool, enabled {
            hadEnhancedUI = true
            AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        } else {
            hadEnhancedUI = false
        }
        defer {
            if hadEnhancedUI {
                AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            }
        }

        var origin = targetRect.origin
        var size = targetRect.size
        guard let posVal = AXValueCreate(.cgPoint, &origin),
              let sizeVal = AXValueCreate(.cgSize, &size) else {
            return
        }

        // Set size -> position -> size so apps that clamp position/size against screen edges settle accurately.
        AXUIElementSetAttributeValue(windowElement, kAXSizeAttribute as CFString, sizeVal)
        AXUIElementSetAttributeValue(windowElement, kAXPositionAttribute as CFString, posVal)
        AXUIElementSetAttributeValue(windowElement, kAXSizeAttribute as CFString, sizeVal)

        print("[DisplayProfile] Fitted focused window (\(app.localizedName ?? "unknown")) -> \(mode.rawValue) \(Int(targetRect.origin.x)),\(Int(targetRect.origin.y)) \(Int(targetRect.width))x\(Int(targetRect.height))")
    }

    private func resolveFocusedWindow(for appElement: AXUIElement) -> AXUIElement? {
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let ref = focusedRef {
            return (ref as! AXUIElement)
        }
        var mainRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXMainWindowAttribute as CFString, &mainRef) == .success,
           let ref = mainRef {
            return (ref as! AXUIElement)
        }
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let windows = windowsRef as? [AXUIElement],
           let first = windows.first {
            return first
        }
        return nil
    }

    /// Returns the target window frame in Accessibility (top-left origin) coordinates, respecting menu bar and Dock.
    private func computeVisibleAXRect(for displayID: CGDirectDisplayID, mode: WindowLayoutMode) -> CGRect? {
        let fetch: () -> CGRect? = {
            let screens = NSScreen.screens
            guard let primaryScreen = screens.first(where: { $0.frame.origin == .zero }) ?? screens.first else {
                return nil
            }
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            let targetScreen = screens.first(where: {
                ($0.deviceDescription[key] as? NSNumber)?.uint32Value == displayID
            }) ?? primaryScreen

            let primaryHeight = primaryScreen.frame.height
            let vis = targetScreen.visibleFrame
            guard vis.width > 0, vis.height > 0 else { return nil }

            let axX = vis.origin.x
            let axY = primaryHeight - (vis.origin.y + vis.size.height)
            let axH = vis.size.height
            let axW: CGFloat
            switch mode {
            case .maximize:
                axW = vis.size.width
            case .leftHalf:
                axW = floor(vis.size.width / 2.0)
            }
            return CGRect(x: axX, y: axY, width: axW, height: axH)
        }

        if Thread.isMainThread {
            return fetch()
        }
        return DispatchQueue.main.sync(execute: fetch)
    }

    // MARK: - MonitorPanel.framework Runtime Bridge (Apple Silicon Rotation)

    private func ensureMonitorPanelLoaded() -> Bool {
        if monitorPanelLoaded { return true }
        if dlopen("/System/Library/PrivateFrameworks/MonitorPanel.framework/MonitorPanel", RTLD_LAZY) != nil {
            monitorPanelLoaded = true
            return true
        }
        print("[DisplayProfile] Failed to load MonitorPanel.framework")
        return false
    }

    private func createMPDisplayMgr() -> NSObject? {
        guard ensureMonitorPanelLoaded(),
              let mgrClass = NSClassFromString("MPDisplayMgr") as? NSObject.Type else {
            return nil
        }
        return mgrClass.init()
    }

    private func findMPDisplay(manager: NSObject, displayID: CGDirectDisplayID) -> NSObject? {
        let sel = NSSelectorFromString("displayWithID:")
        guard let method = class_getInstanceMethod(type(of: manager), sel) else {
            return nil
        }
        typealias Fn = @convention(c) (AnyObject, Selector, Int32) -> Unmanaged<NSObject>?
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        return fn(manager, sel, Int32(bitPattern: displayID))?.takeUnretainedValue()
    }

    private func getOrientation(displayID: CGDirectDisplayID) -> Int32? {
        guard let mgr = createMPDisplayMgr(),
              let disp = findMPDisplay(manager: mgr, displayID: displayID) else {
            return nil
        }
        let sel = NSSelectorFromString("orientation")
        guard let method = class_getInstanceMethod(type(of: disp), sel) else {
            return nil
        }
        typealias Fn = @convention(c) (AnyObject, Selector) -> Int32
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        return fn(disp, sel)
    }

    /// Returns true if orientation was actually changed.
    private func setOrientationIfNeeded(displayID: CGDirectDisplayID, degrees: Int32) -> Bool {
        guard let mgr = createMPDisplayMgr(),
              let disp = findMPDisplay(manager: mgr, displayID: displayID) else {
            print("[DisplayProfile] MPDisplay not found for displayID \(displayID)")
            return false
        }

        let orientSel = NSSelectorFromString("orientation")
        if let orientMethod = class_getInstanceMethod(type(of: disp), orientSel) {
            typealias GetFn = @convention(c) (AnyObject, Selector) -> Int32
            let getFn = unsafeBitCast(method_getImplementation(orientMethod), to: GetFn.self)
            let current = getFn(disp, orientSel)
            if current == degrees {
                return false
            }
        }

        let canSel = NSSelectorFromString("canChangeOrientation")
        if let canMethod = class_getInstanceMethod(type(of: disp), canSel) {
            typealias CanFn = @convention(c) (AnyObject, Selector) -> Bool
            let canFn = unsafeBitCast(method_getImplementation(canMethod), to: CanFn.self)
            if !canFn(disp, canSel) {
                print("[DisplayProfile] Display \(displayID) reports canChangeOrientation == false")
                return false
            }
        }

        let setSel = NSSelectorFromString("setOrientation:")
        guard let setMethod = class_getInstanceMethod(type(of: disp), setSel) else {
            return false
        }
        typealias SetFn = @convention(c) (AnyObject, Selector, Int32) -> Void
        let setFn = unsafeBitCast(method_getImplementation(setMethod), to: SetFn.self)
        setFn(disp, setSel, degrees)
        print("[DisplayProfile] Set display \(displayID) orientation -> \(degrees)°")
        return true
    }

    private func fetchMPDisplayNames() -> [CGDirectDisplayID: String] {
        var result: [CGDirectDisplayID: String] = [:]
        guard let mgr = createMPDisplayMgr() else { return result }
        let displaysSel = NSSelectorFromString("displays")
        guard let method = class_getInstanceMethod(type(of: mgr), displaysSel) else { return result }
        typealias DisplaysFn = @convention(c) (AnyObject, Selector) -> Unmanaged<NSArray>?
        let fn = unsafeBitCast(method_getImplementation(method), to: DisplaysFn.self)
        guard let arr = fn(mgr, displaysSel)?.takeUnretainedValue() as? [NSObject] else {
            return result
        }

        let idSel = NSSelectorFromString("displayID")
        let nameSel = NSSelectorFromString("displayName")
        for obj in arr {
            guard let idMethod = class_getInstanceMethod(type(of: obj), idSel),
                  let nameMethod = class_getInstanceMethod(type(of: obj), nameSel) else {
                continue
            }
            typealias IDFn = @convention(c) (AnyObject, Selector) -> Int32
            typealias NameFn = @convention(c) (AnyObject, Selector) -> Unmanaged<NSString>?
            let did = UInt32(bitPattern: unsafeBitCast(method_getImplementation(idMethod), to: IDFn.self)(obj, idSel))
            if let name = unsafeBitCast(method_getImplementation(nameMethod), to: NameFn.self)(obj, nameSel)?.takeUnretainedValue() as String?,
               !name.isEmpty {
                result[did] = name
            }
        }
        return result
    }

    private func fetchNSScreenNames() -> [CGDirectDisplayID: String] {
        var map: [CGDirectDisplayID: String] = [:]
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        let collect = {
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[key] as? NSNumber {
                    map[CGDirectDisplayID(num.uint32Value)] = screen.localizedName
                }
            }
        }
        if Thread.isMainThread {
            collect()
        } else {
            DispatchQueue.main.sync(execute: collect)
        }
        return map
    }
}
