// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host unit tests for OPDCurtainCore.swift (Plan B 120Hz Curtain Lock physics,
// 6 Mobile Sleep/Battery Iron Rules power state machine, shortcut filter, and 120Hz metrics).

import Foundation

@main
struct CurtainHostTest {
    static var gPass = 0
    static var gFail = 0

    static func check(_ cond: Bool, _ msg: String) {
        if cond {
            gPass += 1
        } else {
            gFail += 1
            fputs("FAIL: \(msg)\n", stderr)
        }
    }

    static func main() {
        // 1. Velocity tracker over trailing 55ms window
        var vt = OPDCurtainVelocityTracker(windowSec: 0.055)
        vt.addSample(timeSec: 1.000, y: 0.0)
        vt.addSample(timeSec: 1.020, y: -20.0)
        vt.addSample(timeSec: 1.040, y: -60.0)
        vt.addSample(timeSec: 1.050, y: -80.0) // trailing 50ms: -80 / 0.05 = -1600 pt/s
        let v = vt.velocityPtPerSec()
        check(v < -1400.0 && v > -1800.0, "velocity tracker computes upward speed ~-1600 pt/s (got \(v))")

        // 2. Physics: rubberBand, dismiss thresholds, and 120Hz spring convergence < 350ms
        check(OPDCurtainPhysics.rubberBandY(-150, screenHeight: 1000) == -150, "upward drag unconstrained")
        check(OPDCurtainPhysics.rubberBandY(200, screenHeight: 1000) > 0 &&
              OPDCurtainPhysics.rubberBandY(200, screenHeight: 1000) <= 36, "downward drag rubber-banded")
        check(OPDCurtainPhysics.shouldCommitDismiss(translationY: -230, velocityY: -50, screenHeight: 1000),
              "distance >= 22% commits dismiss")
        check(OPDCurtainPhysics.shouldCommitDismiss(translationY: -35, velocityY: -900, screenHeight: 1000),
              "fast flick commits dismiss")
        check(!OPDCurtainPhysics.shouldCommitDismiss(translationY: -40, velocityY: -80, screenHeight: 1000),
              "small slow drag bounces back")

        // Simulate 120Hz spring fly-off from y=-120, vy=-1100 on 1008pt screen -> must settle < 350ms
        var x = -120.0
        var vel = -1100.0
        var frames = 0
        let dt120 = 1.0 / 120.0
        while frames < 60 {
            let (nx, nv, settled) = OPDCurtainPhysics.stepSpring(
                position: x, velocity: vel, target: -1032.0,
                stiffness: 380.0, damping: 39.0, dt: dt120, posEpsilon: 12.0, velEpsilon: 60.0
            )
            x = nx; vel = nv; frames += 1
            if settled || x <= -1008.0 * 0.96 { break }
        }
        let elapsedMs = Double(frames) * dt120 * 1000.0
        check(x <= -960.0 && elapsedMs < 350.0, "120Hz spring fly-off completes in <350ms (got \(Int(elapsedMs))ms)")

        // 3. 6 Mobile Sleep & Battery Iron Rules power state machine
        var ps = OPDCurtainPowerState()

        // Lock while screen ON (power key just pressed) -> opaque=true, 0fps, NO immediate scan yet
        let outLock = ps.onLockActivated(screenOff: false, hwEpoch: 10, faceReady: true)
        check(outLock.windowOpaque && !outLock.displayLinkActive && !outLock.liveBlurVisible && !outLock.shouldStartFaceScan,
              "initial lock is opaque, 0fps, and defers scan during power-key press")

        // Iron Rule #2: Screen turns off -> Three Zeros!
        let outOff = ps.onScreenOff(hwEpoch: 10)
        check(outOff.windowOpaque && outOff.staticBlackCover && !outOff.clockTimerActive &&
              !outOff.displayLinkActive && !outOff.liveBlurVisible && outOff.shouldCancelFaceScan,
              "screenOff enforces Three Zeros (0 timer, static black 0fps, cancel camera)")

        // Iron Rule #1: Real hardware wake (screenOff 1->0, epoch 11) -> strictly ONE auto face scan
        let outWake1 = ps.onHardwareWake(hwEpoch: 11, faceReady: true)
        check(outWake1.shouldStartFaceScan && outWake1.windowOpaque && !outWake1.displayLinkActive && outWake1.clockTimerActive,
              "real hardware wake triggers one-shot face scan while keeping opaque 0fps cover")

        // Duplicate wake notification on same epoch -> NEVER re-scans!
        let outWakeDup = ps.onHardwareWake(hwEpoch: 11, faceReady: true)
        check(!outWakeDup.shouldStartFaceScan, "same epoch never triggers duplicate face scan")

        // Face verified -> STILL opaque & 0fps until finger starts dragging!
        let outVer = ps.onFaceVerified()
        check(ps.phase == .faceVerified && outVer.windowOpaque && !outVer.displayLinkActive,
              "verified state stays opaque & 0fps until swipe drag begins")

        // Iron Rule #3 + #5: Drag begins -> flips opaque=false & attaches 120Hz CADisplayLink!
        let outDrag = ps.onSwipeDragBegan()
        check(!outDrag.windowOpaque && outDrag.liveBlurVisible && outDrag.displayLinkActive,
              "drag frame #1 flips opaque=false & activates 120Hz displayLink")

        // Release below threshold -> spring back -> settles -> restores opaque=true & detaches displayLink!
        _ = ps.onSwipeReleased(commitDismiss: false)
        let outBack = ps.onSpringBackCompleted()
        check(ps.phase == .faceVerified && outBack.windowOpaque && !outBack.displayLinkActive && !outBack.liveBlurVisible,
              "spring bounce-back restores opaque=true & 0fps displayLink off")

        // Drag again & commit -> unlock commit failure bounces back safely -> commit succeeds -> dismiss!
        _ = ps.onSwipeDragBegan()
        let outFly = ps.onSwipeReleased(commitDismiss: true)
        check(!outFly.windowOpaque && outFly.displayLinkActive, "fly-off keeps 120Hz active until settled")
        let outFailBounce = ps.onUnlockCommitFailed()
        check(ps.phase == .animatingBack && outFailBounce.displayLinkActive && !outFailBounce.shouldOrderOut,
              "rejected curtain_unlock bounces back instead of uncovering desktop")
        _ = ps.onSpringBackCompleted()
        _ = ps.onSwipeDragBegan()
        _ = ps.onSwipeReleased(commitDismiss: true)
        let outDone = ps.onUnlockedAndDismissed()
        check(ps.phase == .hidden && outDone.shouldOrderOut && !outDone.displayLinkActive && !outDone.clockTimerActive,
              "dismissed curtain orders out with 0fps & 0 timers")

        // Red->Green regression: .pinDrawer -> onBackToCoverSheet -> onFaceVerified (and direct verify from .pinDrawer)
        _ = ps.onLockActivated(screenOff: false, hwEpoch: 20, faceReady: true)
        _ = ps.onShowPinDrawer()
        check(ps.phase == .pinDrawer, "pinDrawer active")
        _ = ps.onBackToCoverSheet()
        check(ps.phase == .lockedCoverSheet, "onBackToCoverSheet restores lockedCoverSheet")
        _ = ps.onFaceVerified()
        check(ps.phase == .faceVerified, "face verify succeeds after returning from pinDrawer")
        _ = ps.onShowPinDrawer()
        _ = ps.onFaceVerified()
        check(ps.phase == .faceVerified, "direct face verify from pinDrawer transitions to faceVerified")
        _ = ps.onUnlockedAndDismissed()

        // 4. Iron Rule #6: Shortcut escape containment
        check(OPDCurtainShortcutFilter.shouldSwallow(keyCode: OPDCurtainShortcutFilter.kVKTab, modifiers: [.command]),
              "Cmd+Tab swallowed")
        check(OPDCurtainShortcutFilter.shouldSwallow(keyCode: OPDCurtainShortcutFilter.kVKSpace, modifiers: [.command]),
              "Cmd+Space swallowed")
        check(OPDCurtainShortcutFilter.shouldSwallow(keyCode: OPDCurtainShortcutFilter.kVKQ, modifiers: [.command]),
              "Cmd+Q swallowed")
        check(OPDCurtainShortcutFilter.shouldSwallow(keyCode: OPDCurtainShortcutFilter.kVKUpArrow, modifiers: [.control]),
              "Ctrl+Up Mission Control swallowed")
        check(OPDCurtainShortcutFilter.shouldSwallow(keyCode: OPDCurtainShortcutFilter.kVKF3, modifiers: []),
              "F3 Mission Control swallowed")
        check(!OPDCurtainShortcutFilter.shouldSwallow(keyCode: 18, modifiers: []),
              "plain digit '1' allowed for PIN entry")

        // 5. 120Hz frame pacing metrics aggregator
        let samples = Array(repeating: 8.33, count: 30) + [8.40, 8.28]
        let m = OPDCurtainMetricsCalc.summarize(frameIntervalsMs: samples)
        check(m.frameCount == 32 && m.droppedFramesOver10Ms == 0 && m.avgFps > 118.0 && m.p99Ms < 8.5,
              "120Hz metrics aggregator computes exact fps & p99")

        // 6. Rotation backdrop shield covers 100% of BOTH portrait (672x1008) & landscape (1008x672)
        //    under BOTH bottom-left and top-left WindowServer re-anchoring (zero desktop flash on rotate!)
        let bgL = OPDCurtainRotationShield.backdropRect(originX: 0, originY: 0, width: 1008, height: 672)
        // Bottom-left anchored after rotating to 672x1008
        check(bgL.minX <= 0 && bgL.maxX >= 1008 && bgL.minY <= 0 && bgL.maxY >= 1008,
              "rotation shield covers full 1008x1008 span from landscape")
        // Top-left anchored after rotating landscape (H=672) -> portrait (H=1008): y shifts by +(1008-672) = +336
        let shiftUp = 1008.0 - 672.0
        check(bgL.minY + shiftUp <= 0 && bgL.maxY + shiftUp >= 1008,
              "rotation shield covers portrait even under top-left WindowServer shift (+336)")
        // Top-left anchored after rotating portrait (H=1008) -> landscape (H=672): y shifts by -(1008-672) = -336
        let bgP = OPDCurtainRotationShield.backdropRect(originX: 0, originY: 0, width: 672, height: 1008)
        check(bgP.minY - shiftUp <= 0 && bgP.maxY - shiftUp >= 672 && bgP.minX <= 0 && bgP.maxX >= 1008,
              "rotation shield covers landscape even under top-left WindowServer shift (-336)")

        print("curtain_host_test: PASS=\(gPass) FAIL=\(gFail)")
        exit(gFail == 0 ? 0 : 1)
    }
}
