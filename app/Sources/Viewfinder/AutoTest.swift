import AppKit
import CaptureCore
import Foundation

extension CameraModel {
    /// Scripted run for hardware testing (`--autotest <folder>`): exercises the same model methods
    /// the buttons call. Fires three real shots: a capture-mode stack (open marker, two photos,
    /// close marker) into `destination`, then one exploring-mode shot.
    func runAutoTest(destination: URL) {
        Task { @MainActor in
            func log(_ s: String) { print("AUTOTEST: \(s)") }
            func waitFor(_ what: String, timeout: Double = 90, _ cond: () -> Bool) async -> Bool {
                let end = Date().addingTimeInterval(timeout)
                while Date() < end { if cond() { return true }; try? await Task.sleep(nanoseconds: 100_000_000) }
                log("TIMEOUT waiting for \(what)")
                return false
            }
            func finish(_ ok: Bool) { log(ok ? "PASS" : "FAIL"); NSApp.terminate(nil) }

            try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            guard await waitFor("camera connection", timeout: 120, { self.state == .connected }) else { return finish(false) }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            log("connected; \(statsLine)")

            settings.mode = .capture
            settings.destinationPath = destination.path
            settings.photoDescription = "autotest stack"

            // A marker is stamped just after the previous photo's time, so it needs one photo first.
            toggleStack()
            log("stack toggle before any photo -> error shown: \(errorMessage != nil)  stackOpen=\(stackOpen)")
            errorMessage = nil

            let spacing = 8.0  // seconds between shots; the camera ignores presses while it is still busy writing
            func shootChecked(_ label: String) async -> Bool {
                errorMessage = nil
                log("\(label): pressing")
                shoot()
                guard await waitFor("\(label) to fire", timeout: 20, { !self.awaitingCapture }) else { return false }
                if let e = errorMessage { log("\(label) DID NOT FIRE: \(e)"); return false }
                log("\(label): camera reported the exposure")
                return true
            }

            var lastCount = 0
            func deliveredCount() -> Int {
                ((try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? []).filter { !$0.hasPrefix(".") }.count
            }

            guard await shootChecked("shot 1 (capture, clock learning)") else { return finish(false) }
            // Done when its ARW and sidecar are there and its camera time is known (the opening marker is stamped after it).
            guard await waitFor("shot 1 delivery", {
                self.shotsInFlight == 0 && deliveredCount() >= lastCount + 2 && self.settings.lastCameraTime != nil
            }) else { return finish(false) }
            lastCount = deliveredCount()
            log("shot 1 delivered: \(lastMessage); last camera time: \(settings.lastCameraTime?.exifDateTime ?? "none")")

            log("open stack")
            toggleStack()
            guard stackOpen else { log("STACK DID NOT OPEN: \(errorMessage ?? "no error shown")"); return finish(false) }
            guard await waitFor("opening marker", { deliveredCount() >= lastCount + 2 }) else { return finish(false) }
            lastCount = deliveredCount()
            log("\(lastMessage)")

            try? await Task.sleep(nanoseconds: UInt64(spacing * 1e9))
            guard await shootChecked("shot 2") else { return finish(false) }
            guard await waitFor("shot 2 delivery", { self.shotsInFlight == 0 }) else { return finish(false) }
            try? await Task.sleep(nanoseconds: UInt64(spacing * 1e9))
            guard await shootChecked("shot 3") else { return finish(false) }
            log("close stack requested while \(shotsInFlight) photo(s) in flight (marker must wait)")
            toggleStack()
            guard !stackOpen else { log("STACK DID NOT CLOSE: \(errorMessage ?? "no error shown")"); return finish(false) }
            // Each photo and marker is an ARW plus its sidecar.
            guard await waitFor("two photos and the closing marker", timeout: 120, {
                deliveredCount() >= lastCount + 6 && self.shotsInFlight == 0
            }) else { return finish(false) }
            lastCount = deliveredCount()
            log("stack delivered: \(lastMessage)")

            try? await Task.sleep(nanoseconds: UInt64(spacing * 1e9))
            settings.mode = .exploring
            let before = lastDelivered
            guard await shootChecked("exploring shot") else { return finish(false) }
            guard await waitFor("exploring delivery", { self.shotsInFlight == 0 && self.lastDelivered != before }) else { return finish(false) }
            log("exploring delivered to \(lastDelivered?.path ?? "?")")

            log("errors: \(errorMessage ?? "none")")
            finish(errorMessage == nil)
        }
    }
}

extension CameraModel {
    /// Hardware test for presses the camera ignores (`--shuttertest <folder> [count]`): `count` capture-mode presses
    /// with the magnifier off, then `count` with it on, each waiting for the photo, at whatever exposure the camera
    /// is set to. Photos go to `destination`. Prints one line per press and a summary; the app log has the property
    /// changes around each press.
    func runShutterTest(destination: URL, count: Int) {
        Task { @MainActor in
            func log(_ s: String) { print("SHUTTERTEST: \(s)"); Log.file.write("SHUTTERTEST: \(s)") }
            func waitFor(_ timeout: Double, _ cond: () -> Bool) async -> Bool {
                let end = Date().addingTimeInterval(timeout)
                while Date() < end { if cond() { return true }; try? await Task.sleep(nanoseconds: 100_000_000) }
                return false
            }
            func pause(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

            try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            guard await waitFor(120, { self.state == .connected && !self.magnifierRatios.isEmpty }) else {
                log("no connection"); NSApp.terminate(nil); return
            }
            await pause(2)
            settings.mode = .capture
            settings.destinationPath = destination.path
            settings.photoDescription = "shutter test"
            tapHalfPressBeforeShot = ProcessInfo.processInfo.environment["SHUTTERTEST_TAP"] == "1"
            log("connected: \(exposureLine)\(tapHalfPressBeforeShot ? "; tapping the half-press before each press" : "")")

            // SHUTTERTEST_LENR=off: turn Long Exposure NR (0x1f4: 1 off, 2 on) off for the test, then put it back.
            let lenrCode: UInt32 = 0x1f4
            let lenrBefore = cameraProperty(lenrCode)
            if ProcessInfo.processInfo.environment["SHUTTERTEST_LENR"] == "off" {
                do { try setCameraProperty(lenrCode, value: 1) } catch { log("could not turn Long Exposure NR off: \(error)") }
                await pause(1)
                log("Long Exposure NR was \(lenrBefore.map { String($0) } ?? "?"), now \(cameraProperty(lenrCode).map { String($0) } ?? "?")")
            }
            // SHUTTERTEST_GAPS="10,30,60": plain presses only, waiting that many seconds after each one in turn.
            let gaps = (ProcessInfo.processInfo.environment["SHUTTERTEST_GAPS"] ?? "")
                .split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            var results: [String] = []
            for magnified in gaps.isEmpty ? [false, true] : [false] {
                for n in 1...(gaps.isEmpty ? count : gaps.count + 1) {
                    let label = "\(magnified ? "magnified" : "plain") \(n)"
                    if magnified {
                        setMagnifier(ratio: magnifierRatios[0])
                        await pause(2)
                    } else if magnifierRatio != 0 {
                        setMagnifier(ratio: 0)
                        await pause(2)
                    }
                    errorMessage = nil
                    let start = Date()
                    log("\(label): pressing (\(exposureLine))")
                    shoot()
                    // The press gives up by itself (see captureTimeoutSeconds), so this only guards against a hang.
                    _ = await waitFor(200) { !self.awaitingCapture }
                    let secs = String(format: "%.1f", Date().timeIntervalSince(start))
                    let outcome = errorMessage == nil ? "fired after \(secs) s" : "DID NOT FIRE (\(secs) s): \(errorMessage!)"
                    log("\(label): \(outcome)")
                    results.append("\(label): \(errorMessage == nil ? "ok" : "MISSED")")
                    _ = await waitFor(200) { self.shotsInFlight == 0 }
                    let gap = gaps.isEmpty ? 3 : (n <= gaps.count ? gaps[n - 1] : 0)
                    if !gaps.isEmpty && n <= gaps.count { log("waiting \(Int(gap)) s") }
                    await pause(gap)
                }
            }
            if magnifierRatio != 0 { setMagnifier(ratio: 0) }
            if let lenrBefore, cameraProperty(lenrCode) != lenrBefore {
                try? setCameraProperty(lenrCode, value: lenrBefore)
                await pause(1)
                log("Long Exposure NR put back to \(lenrBefore), reads \(cameraProperty(lenrCode).map { String($0) } ?? "?")")
            }
            log("summary: " + results.joined(separator: ", "))
            log(results.allSatisfy { $0.hasSuffix("ok") } ? "PASS" : "FAIL")
            await pause(1)
            NSApp.terminate(nil)
        }
    }
}
