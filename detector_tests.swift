import Foundation

@main
enum DetectorTests {
    static var checks = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        guard condition() else { fatalError(message) }
    }

    static func sample(_ time: Double, _ load: Double, angle: Double = 0) -> MotionSample {
        let g = Vector3(x: sin(angle), y: 0, z: -cos(angle))
        return MotionSample(
            elapsedSinceFirstSampleSeconds: time,
            accelerationG: Vector3(x: (load - 1) * g.x, y: 0, z: (load - 1) * g.z),
            gravityG: g,
            rotationRadiansPerSecond: Vector3(x: 0, y: angle == 0 ? 0 : 15, z: 0),
            attitude: Quaternion(x: 0, y: 0, z: 0, w: 1),
            verticalAccelerationMetersPerSecondSquared: (1 - load) * 9.80665
        )
    }

    static func run(_ samples: [MotionSample]) -> [JumpCandidate] {
        var detector = JumpDetector()
        return samples.compactMap { detector.process($0) }
    }

    static func trace(lowStart: Int = 100, lowEnd: Int = 150, rotating: Bool = false, peak: Double = 3) -> [MotionSample] {
        (0..<250).map { i in
            let load = i >= lowStart && i < lowEnd ? 0.1 : (i == lowEnd ? peak : 1)
            return sample(Double(i) / 100, load, angle: rotating ? Double(i) * 0.15 : 0)
        }
    }

    static func main() throws {
        var altitude = AltitudeMetrics(supported: true)
        let first = AltitudeSample(elapsedSinceFirstSampleSeconds: 1, pressureKilopascals: 100, relativeAltitudeMeters: 0)
        let upper = AltitudeSample(elapsedSinceFirstSampleSeconds: 3, pressureKilopascals: 99.96, relativeAltitudeMeters: 3.4)
        let lower = AltitudeSample(elapsedSinceFirstSampleSeconds: 4, pressureKilopascals: 100.01, relativeAltitudeMeters: -0.2)
        check(altitude.add(first) && altitude.add(upper) && altitude.add(lower), "Record signed altitude samples on the motion timeline")
        check(!altitude.add(upper), "Reject altitude timestamps that move backwards")
        check(!altitude.add(AltitudeSample(elapsedSinceFirstSampleSeconds: 5, pressureKilopascals: .nan, relativeAltitudeMeters: 0)), "Drop invalid pressure")
        let altitudeData = try JSONEncoder().encode(altitude)
        let restoredAltitude = try JSONDecoder().decode(AltitudeMetrics.self, from: altitudeData)
        check(restoredAltitude.count == 3 && restoredAltitude.lowestMeters == -0.2 && restoredAltitude.highestMeters == 3.4 && restoredAltitude.longestIntervalSeconds == 2, "Restore barometer range and interval from checkpoint")

        let still = (0...300).map { sample(Double($0) / 100, 1.02) }
        let calibration = try MotionCalibration.measure(still)
        check(still[0].upwardAcceleration > 0 && calibration.completedAtSeconds == 3,
              "Convert the recorded projection to physical up and calibrate in three seconds")
        let original = still[0].verticalAccelerationMetersPerSecondSquared
        check(abs(calibration.frequencyHz - 100) < 0.001 && abs(calibration.correctedVertical(original, at: 6)) < 1e-9, "Calibrate a stable nonzero baseline")
        check(calibration.correctedVertical(original, at: 3) == original, "Calibration respects the sample boundary")
        var shaking = still
        shaking[100] = sample(1, 1.02, angle: 0.5)
        do { _ = try MotionCalibration.measure(shaking); check(false, "Motion must invalidate calibration") }
        catch MotionCalibration.Failure.movement { check(true, "Reject rotation during the baseline") }
        var calibrationGap = still
        calibrationGap.removeSubrange(100..<110)
        do { _ = try MotionCalibration.measure(calibrationGap); check(false, "A clock gap must invalidate calibration") }
        catch MotionCalibration.Failure.timing { check(true, "Reject gaps even when average sensor rate is high") }

        var waiting = MotionCalibration.Window(minimumDuration: 5, requiresFlatPhone: true)
        var completed: MotionCalibration?
        for i in 0...1401 {
            let reading = i < 900 ? sample(Double(i) / 100, 1.02, angle: 0.4)
                                  : sample(Double(i) / 100, 1.02)
            if case let .ready(calibration) = waiting.append(reading) {
                completed = calibration
                break
            }
        }
        check(completed?.completedAtSeconds == 14, "Calibration keeps waiting beyond the old deadline for five stable seconds")
        var afterGap = MotionCalibration.Window()
        var gapResult: MotionCalibration?
        for i in Array(0...200) + Array(230...531) {
            if case let .ready(calibration) = afterGap.append(sample(Double(i) / 100, 1.02)) {
                gapResult = calibration
                break
            }
        }
        check((gapResult?.completedAtSeconds ?? 0) >= 5.3, "Calibration restarts its measurement window after a timestamp gap")

        let standard = trace()
        let detected = run(standard)
        check(detected.count == 1, "Expected one unloading and return")
        check(abs(detected[0].unloadingSeconds - 0.5) < 1e-9, "Duration is from sensor timestamps")
        let toss = detected[0]
        check(abs((toss.approximateTossHeightMeters(label: .phoneToss) ?? 0) - 0.3064578125) < 1e-9, "Toss estimate uses same-height ballistic model")
        for label in [JumpLabel.unreviewed, .bodyJump, .otherMovement] {
            check(toss.approximateTossHeightMeters(label: label) == nil, "Estimate is restricted to labeled phone tosses")
        }
        let badToss = JumpCandidate(startSeconds: 2, endSeconds: 1, minimumLoadG: 0.1, returnPeakG: 3, maximumRotationRadiansPerSecond: 0)
        check(badToss.approximateTossHeightMeters(label: .phoneToss) == nil, "Invalid time cannot produce height")
        let rotated = run(trace(rotating: true))
        check(rotated.count == 1 && abs(rotated[0].unloadingSeconds - 0.5) < 1e-9, "Rotation invariance")
        check(rotated[0].fastRotation, "Rotation is flagged, not automatically rejected")
        check(run((0..<300).map { sample(Double($0) / 100, 1, angle: Double($0) * 0.1) }).isEmpty, "Rotating gravity alone is not a jump")
        check(run(trace(lowEnd: 112)).isEmpty, "Reject brief unloading")
        check(run(trace(lowEnd: 121)).isEmpty, "Reject sub-220ms event")
        check(run(trace(peak: 1)).isEmpty, "Require a return impulse")
        check(run(trace(lowStart: 0)).isEmpty, "Do not infer takeoff before recording")
        check(run(Array(standard.prefix(145))).isEmpty, "Do not invent landing at EOF")
        var phoneToss = JumpDetector(confirmsPhoneCatch: true)
        let bumpyToss = (0..<300).map { i in
            let load: Double
            if i == 145 || i == 228 { load = 3 }
            else if (100..<228).contains(i) { load = 0.1 }
            else { load = 1 }
            return sample(Double(i) / 100, load, angle: Double(i) * 0.08)
        }
        let tossBeforeCatch = bumpyToss.prefix(240).compactMap { phoneToss.process($0) }
        check(tossBeforeCatch.isEmpty, "A mid-flight spike cannot announce a phone toss")
        let afterCatch = bumpyToss.dropFirst(240).compactMap { phoneToss.process($0) }
        check(afterCatch.count == 1 && abs(afterCatch[0].unloadingSeconds - 1.28) < 1e-9 &&
              abs((LiveJumpEstimate.phoneToss(afterCatch[0])?.heightMeters ?? 0) - 2.0084) < 0.001,
              "Use release to first real catch sample, excluding confirmation latency")
        var distortedToss = JumpDetector(confirmsPhoneCatch: true)
        let partialUnloading = (0..<330).compactMap { i -> JumpCandidate? in
            let load: Double
            switch i {
            case 100..<190: load = 0.1
            case 190..<281: load = 0.45
            case 281: load = 3
            default: load = 1
            }
            return distortedToss.process(sample(Double(i) / 100, load))
        }
        check(partialUnloading.isEmpty, "A short toss followed by a long partial unloading must not be reported as a four-meter toss")
        var heldCatch = JumpDetector(confirmsPhoneCatch: true)
        let briefCatchDip = (0..<240).compactMap { i -> JumpCandidate? in
            let load: Double
            if (60..<150).contains(i) || i == 158 { load = 0.1 }
            else if i == 150 { load = 2 }
            else { load = 1 }
            return heldCatch.process(sample(Double(i) / 100, load))
        }
        check(briefCatchDip.count == 1 && abs(briefCatchDip[0].endSeconds - 1.50) < 1e-9,
              "One noisy sample during a catch does not reopen a finished toss")

        let ridingTrace = (0..<480).map { i -> MotionSample in
            let vertical: Double
            switch i {
            case 100..<134: vertical = 10
            case 134..<334: vertical = -3
            case 334..<358: vertical = 12
            default: vertical = 0
            }
            return sample(Double(i) / 100, 1 + vertical / 9.80665)
        }
        var riding = RidingJumpDetector()
        let beforeLanding = ridingTrace.prefix(342).compactMap { riding.process($0, calibration: nil, moving: false) }
        check(beforeLanding.isEmpty, "Riding jump waits for landing confirmation")
        let ridingJumps = ridingTrace.dropFirst(342).compactMap { riding.process($0, calibration: nil, moving: false) }
        check(ridingJumps.count == 1 && ridingJumps[0].event.minimumLoadG > 0.65 &&
              (1.5...2.3).contains(ridingJumps[0].event.unloadingSeconds), "Detect a supported riding jump without GPS or free fall")
        var gentle = RidingJumpDetector()
        let gentleTrace = (0..<370).map { index -> MotionSample in
            let acceleration: Double
            switch index {
            case 100..<132: acceleration = 8
            case 132..<206: acceleration = -6
            case 206..<269: acceleration = 3
            default: acceleration = 0
            }
            return sample(Double(index) / 100, 1 + acceleration / 9.80665)
        }
        let beforeRecovery = gentleTrace.prefix(269).compactMap { gentle.process($0, calibration: nil, moving: true) }
        let afterRecovery = gentleTrace.dropFirst(269).compactMap { gentle.process($0, calibration: nil, moving: true) }
        check(beforeRecovery.isEmpty && afterRecovery.count == 1,
              "One jump after a sustained gentle brake and stable recovery")

        func shortRide(unloadingCount: Int, landingLoad: Double, startsWithPush: Bool) -> [MotionSample] {
            (0..<320).map { index in
                let load: Double
                if (88..<100).contains(index), startsWithPush { load = 2.8 }
                else if (100..<(100 + unloadingCount)).contains(index) { load = 0.12 }
                else if ((100 + unloadingCount)..<(105 + unloadingCount)).contains(index) { load = landingLoad }
                else { load = 1.0 }
                return sample(Double(index) / 100, load)
            }
        }
        var lateralDetector = RidingJumpDetector()
        let lateralFlight = shortRide(unloadingCount: 48, landingLoad: 2.4, startsWithPush: true)
            .enumerated().compactMap { i, sample -> RidingJumpDetector.Flight? in
                let rotated = MotionSample(elapsedSinceFirstSampleSeconds: sample.elapsedSinceFirstSampleSeconds,
                    accelerationG: Vector3(x: (100..<118).contains(i) ? 1 : 0, y: 0, z: sample.accelerationG.z),
                    gravityG: sample.gravityG, rotationRadiansPerSecond: sample.rotationRadiansPerSecond,
                    attitude: sample.attitude, verticalAccelerationMetersPerSecondSquared: sample.verticalAccelerationMetersPerSecondSquared)
                return lateralDetector.process(rotated, calibration: nil, moving: false)
            }
        check(lateralFlight.count == 1 && abs(lateralFlight[0].event.startSeconds - 1.0) < 0.001 &&
              abs(lateralFlight[0].event.endSeconds - 1.48) < 0.001, "Recover the unloaded onset despite lateral pouch motion")
        var shortRideDetector = RidingJumpDetector()
        let briefJump = shortRide(unloadingCount: 30, landingLoad: 2.4, startsWithPush: true)
        check(briefJump.prefix(140).compactMap { shortRideDetector.process($0, calibration: nil, moving: false) }.isEmpty,
              "A short flight must wait for the landing confirmation")
        let shortResults = briefJump.dropFirst(140).compactMap { shortRideDetector.process($0, calibration: nil, moving: false) }
        check(shortResults.count == 1 && abs(shortResults[0].event.unloadingSeconds - 0.30) < 0.01 &&
              shortResults[0].trajectory.isEmpty, "Save one brief jump without requiring GPS")
        let shortEstimate = LiveJumpEstimate.riding(shortResults[0], altitude: [], gps: [], motionClock: nil)
        check(shortEstimate.assumesLevelLanding == true && abs((shortEstimate.heightMeters ?? 0) - 0.097) < 0.015,
              "Integrate the vertical acceleration of a short jump with a level landing")
        let handheldEstimate = LiveJumpEstimate.riding(shortResults[0], altitude: [], gps: [], motionClock: nil,
                                                      allowLevelLandingEstimate: false)
        check(handheldEstimate.heightMeters == nil && handheldEstimate.assumesLevelLanding == nil &&
              handheldEstimate.airtimeSeconds == shortEstimate.airtimeSeconds,
              "A handheld phone with unknown endpoint heights cannot use the level-landing assumption")
        func pressure(_ time: Double, _ height: Double) -> AltitudeSample {
            AltitudeSample(elapsedSinceFirstSampleSeconds: time, pressureKilopascals: 100, relativeAltitudeMeters: height)
        }
        let differentLevels = [pressure(0.1, 1), pressure(0.8, 1), pressure(1.6, 0), pressure(2.3, 0)]
        check(LiveJumpEstimate.riding(shortResults[0], altitude: differentLevels, gps: [], motionClock: nil).heightMeters == nil,
              "Skip equal-level estimate when pressure confirms a change in level")
        for trace in [
            shortRide(unloadingCount: 12, landingLoad: 2.4, startsWithPush: true),
            shortRide(unloadingCount: 30, landingLoad: 1.1, startsWithPush: true),
            shortRide(unloadingCount: 30, landingLoad: 2.4, startsWithPush: false)
        ] {
            var detector = RidingJumpDetector()
            check(trace.compactMap { detector.process($0, calibration: nil, moving: false) }.isEmpty,
                  "Isolated unloading, weak returns and footstep-like blips are not short jumps")
        }
        var repeatedMovement = RidingJumpDetector()
        var rejectionReasons: [String] = []
        let separatedGestures = (0..<1100).map { index -> MotionSample in
            let time = Double(index) / 100
            let vertical: Double
            switch time {
            case 1..<1.34: vertical = 10
            case 1.34..<4.34: vertical = -3
            case 4.34..<4.54: vertical = 7
            case 6.54..<6.84: vertical = 12
            default: vertical = 0
            }
            return sample(time, 1 + vertical / 9.80665)
        }
        let merged = separatedGestures.compactMap { motion -> RidingJumpDetector.Flight? in
            let result = repeatedMovement.process(motion, calibration: nil, moving: true)
            if let reason = repeatedMovement.lastRejection { rejectionReasons.append(reason) }
            return result
        }
        check(merged.isEmpty && rejectionReasons.contains("trajectoryBelowTakeoff"),
              "An invalid downward trajectory must not join a later gesture into a long flight")
        // Physical height H*sin²(pi*t/T) starts and finishes at rest.
        // Use the sign actually written by iOS for upward acceleration.
        for duration in [2.0, 4.0, 6.0] {
            var hand = HandSimulationDetector()
            var results: [(JumpCandidate, Double)] = []
            for i in 0...Int((duration + 2) * 100) {
                let time = Double(i) / 100
                let phase = time - 1
                let acceleration = phase >= 0 && phase < duration
                    ? 2 * 1.2 * Double.pi * Double.pi / (duration * duration) * cos(2 * Double.pi * phase / duration) : 0
                let bias = 0.03
                if let event = hand.processMotion(sample(time, 1 + (acceleration + bias) / 9.80665)) {
                    check(time >= duration + 1 && time < duration + 2,
                          "Announce after return to the initial level, within a second")
                    results.append(event)
                }
            }
            check(results.count == 1 && abs(results[0].1 - 1.2) < 0.15 &&
                  results[0].0.endSeconds >= duration + 0.95,
                  "Supported lift duration \(duration)s: expected one ~1.2m result, got \(results.map { $0.1 })")
        }

        // Horizontal acceleration and rotation continue before, throughout
        // and after a known vertical excursion.
        for height in [0.6, 1.2, 2.5] {
            for duration in [2.0, 4.0, 6.0] {
                var tracker = MovingHeightDetector()
                let calibration = MotionCalibration(completedAtSeconds: 0, frequencyHz: 100,
                                                    verticalOffset: 0, verticalNoise: 0.01)
                var measurements: [MovingHeightDetector.Measurement] = []
                for index in 0...Int((duration + 4) * 100) {
                    let time = Double(index) / 100
                    let phase = time - 2
                    let ascent = phase >= 0 && phase < duration
                        ? 2 * height * pow(Double.pi / duration, 2) * cos(2 * Double.pi * phase / duration) : 0
                    let vertical = ascent + 0.7 * sin(2 * Double.pi * 1.8 * time)
                    let angle = 0.6 * sin(time)
                    let gravity = Vector3(x: sin(angle), y: 0, z: -cos(angle))
                    let lateral = 0.6 * sin(time * 6)
                    let raw = MotionSample(
                        elapsedSinceFirstSampleSeconds: time,
                        accelerationG: Vector3(x: vertical / 9.80665 * gravity.x + lateral * cos(angle),
                                               y: 0, z: vertical / 9.80665 * gravity.z + lateral * sin(angle)),
                        gravityG: gravity, rotationRadiansPerSecond: Vector3(x: sin(time), y: 0.5, z: 0),
                        attitude: Quaternion(x: 0, y: 0, z: 0, w: 1),
                        verticalAccelerationMetersPerSecondSquared: -vertical)
                    if let measured = tracker.process(raw, calibration: calibration) {
                        let remainingHeight = phase < duration ? height * pow(sin(Double.pi * phase / duration), 2) : 0
                        check(phase > duration * 0.5 && remainingHeight <= 0.10 &&
                              measured.event.startSeconds < measured.apexSeconds &&
                              measured.apexSeconds < measured.event.endSeconds,
                              "Remember the apex and finish within ten centimeters of the initial level while moving")
                        measurements.append(measured)
                    }
                }
                check(measurements.count == 1 && abs(measurements[0].height - height) < 0.2,
                      "Moving phone height \(height), duration \(duration): \(measurements.map(\.height))")
            }
        }

        // A known 0.8 m excursion begins before takeoff. The phone has already
        // risen 0.4 m at takeoff and only the remaining 0.4 m is jump height.
        let bodySamples = (0...500).map { i -> VerticalTrajectory.Sample in
            let t = Double(i) / 100
            let phase = t - 1
            let acceleration = (0..<2).contains(phase) ? 0.4 * Double.pi * Double.pi * cos(Double.pi * phase) : 0
            return .init(time: t, acceleration: acceleration)
        }
        let bodyEvent = JumpCandidate(startSeconds: 1.5, endSeconds: 2.5, minimumLoadG: 0.1,
                                      returnPeakG: 2, maximumRotationRadiansPerSecond: 1)
        let bodyPeak = VerticalTrajectory.flightPeak(bodyEvent, samples: bodySamples)
        check(abs((bodyPeak?.height ?? 0) - 0.4) < 0.04 && abs((bodyPeak?.time ?? 0) - 2) < 0.04,
              "Integrate from the takeoff level to the in-flight apex")
        check(abs((bodyPeak?.pushRise ?? 0) - 0.4) < 0.04, "Separate pre-takeoff extension from airborne height")
        check(VerticalTrajectory.flightPeak(bodyEvent, samples: bodySamples.filter { !(1.8...1.9).contains($0.time) }) == nil,
              "A sensor gap invalidates an anchored trajectory")
        let bodyEstimate = LiveJumpEstimate.riding(.init(event: bodyEvent, trajectory: [], settledHeight: 0,
                                                         residualVelocity: 0, levelLandingHeight: 0.15),
                                                  altitude: [], gps: [], motionClock: nil, motionPeak: bodyPeak)
        check(bodyEstimate.inertialLift == true && bodyEstimate.heightMeters == bodyPeak?.height &&
              bodyEstimate.apexSeconds == bodyPeak?.time && bodyEstimate.airtimeSeconds == 1 &&
              bodyEstimate.isHandLift != true, "One rider event uses the anchored height and actual flight interval")
        // Two smooth legs with known end heights. The analytic velocity and
        // acceleration both vanish at the floor approach, apex and final stop.
        func approachTrace(_ height: Double, landing: Double, lateral: Bool, hold: Double = 0) -> [MotionSample] {
            (0..<700).map { index in
                let t = Double(index) / 100
                let descent = 3 + hold
                let rising = (2..<3).contains(t)
                let u = rising ? t - 2 : min(1, max(0, t - descent))
                let displacement = rising ? height : (descent..<(descent + 1)).contains(t) ? landing - height : 0
                let up = displacement * (60*u - 180*u*u + 120*u*u*u)
                let base = sample(t, 1 + up / 9.80665)
                return MotionSample(elapsedSinceFirstSampleSeconds: t,
                    accelerationG: Vector3(x: lateral && t < 1.8 ? 0.21 * cos(t * 3) : 0, y: 0, z: base.accelerationG.z),
                    gravityG: base.gravityG, rotationRadiansPerSecond: base.rotationRadiansPerSecond,
                    attitude: base.attitude, verticalAccelerationMetersPerSecondSquared: -up)
            }
        }
        func approachFlights(_ trace: [MotionSample], gps: Bool = false) -> [RidingJumpDetector.Flight] {
            var detector = ApproachJumpDetector()
            return trace.compactMap { detector.process($0, calibration: nil, moving: gps) }
        }
        let held = approachFlights(approachTrace(2, landing: 0, lateral: true, hold: 2.45))
        check(held.count == 1, "Allow settling samples to confirm a landing just inside the time limit")
        let heldEstimate = LiveJumpEstimate.riding(held[0], altitude: [], gps: [], motionClock: nil)
        check((4.2...4.6).contains(heldEstimate.reportedAirtime ?? 0) &&
              heldEstimate.airtimeSeconds == heldEstimate.reportedAirtime,
              "Measure the slow edges and plateau once and export the displayed interval")
        let diveTrace = approachTrace(2.5, landing: -0.8, lateral: true)
        let diving = approachFlights(diveTrace)
        check(diving.count == 1 && diving[0].crossedStartLevel &&
              abs((diving[0].approachPeak?.height ?? 0) - 2.5) < 0.08 &&
              (3.60...3.70).contains(diving[0].event.endSeconds),
              "Finish at the descending zero crossing, even if the phone stays 80 cm below it")
        check(approachFlights(Array(diveTrace.prefix(320))).isEmpty, "An apex alone cannot finish a jump")
        check(approachFlights(approachTrace(2.5, landing: -0.8, lateral: false)).isEmpty,
              "Vertical jumping in place cannot supply a horizontal approach")
        check(approachFlights(approachTrace(0.38, landing: 0, lateral: true)).isEmpty &&
              approachFlights(approachTrace(0, landing: 0, lateral: true)).isEmpty,
              "Skip small lifts and horizontal movement alone")
        check(approachFlights(approachTrace(1.2, landing: 0, lateral: false), gps: true).count == 1,
              "A steady GPS approach works without lateral acceleration")
        check(approachFlights(approachTrace(2, landing: 1.1, lateral: true)).isEmpty,
              "Remaining well above launch cannot confirm a return")
        let gappedApproach = diveTrace.filter { !(2.95...3.10).contains($0.elapsedSinceFirstSampleSeconds) }
        check(approachFlights(gappedApproach).isEmpty, "Do not bridge missing motion around the apex")
        var queue = RideJumpQueue()
        for flight in diving + diving { queue.add(flight, gpsApproach: false) }
        check(queue.resolve(through: 3.8, finishing: false, vertical: [], altitude: [], gps: [], motionClock: nil).isEmpty,
              "Hold overlapping candidates until the final observation")
        let mergedReturns = queue.resolve(through: 8, finishing: false, vertical: [], altitude: [], gps: [], motionClock: nil)
        check(mergedReturns.count == 1 && mergedReturns[0].1.crossedStartLevel == true,
              "One accepted result and one announcement per return")
        for (height, accepted) in [(0.499, false), (0.5, true)] {
            var floorQueue = RideJumpQueue()
            var f = diving[0]
            f.approachPeak = .init(height: height, time: 3)
            floorQueue.add(f, gpsApproach: false)
            check(floorQueue.resolve(through: 8, finishing: true, vertical: [], altitude: [], gps: [], motionClock: nil).isEmpty != accepted,
                  "Apply the 0.50 m cutoff before rounding and saving")
        }

        // A repeatable pressure-supported ride with a second lift while still airborne.
        func secondGust(moving: Bool, gap: Bool = false) -> [RidingJumpDetector.Flight] {
            var tracker = ApproachJumpDetector()
            var observations: [AltitudeSample] = []
            var result: [RidingJumpDetector.Flight] = []
            func leg(_ t: Double, from: Double, duration: Double, rise: Double) -> (Double, Double) {
                let u = min(1, max(0, (t - from) / duration))
                let h = rise * u*u*u * (10 - 15*u + 6*u*u)
                let a = rise * (60*u - 180*u*u + 120*u*u*u) / (duration * duration)
                return (h, a)
            }
            func motion(_ t: Double) -> (Double, Double) {
                let a = leg(t, from: 3, duration: 2, rise: 1.25)
                let b = leg(t, from: 6.5, duration: 2, rise: 1.20)
                let c = leg(t, from: 9.5, duration: 3, rise: -2.80)
                return (a.0 + b.0 + c.0, a.1 + b.1 + c.1)
            }
            for i in 0...1650 {
                let t = Double(i) / 100, up = motion(t).1
                let base = sample(t, 1 + up / 9.80665)
                let m = MotionSample(elapsedSinceFirstSampleSeconds: t, accelerationG: .init(x: moving ? 0.15 : 0, y: 0, z: base.accelerationG.z),
                                     gravityG: base.gravityG, rotationRadiansPerSecond: base.rotationRadiansPerSecond,
                                     attitude: base.attitude, verticalAccelerationMetersPerSecondSquared: -up)
                if !(gap && (7...7.2).contains(t)) { _ = tracker.process(m, calibration: nil, moving: false) }
                if i >= 200 && i % 100 == 0 {
                    observations.append(pressure(t - 2, motion(t - 2).0))
                    result += tracker.pressureFlights(observations)
                }
            }
            return result
        }
        let long = secondGust(moving: true)
        check(long.count == 1 && long[0].pressureAssisted && abs((long[0].approachPeak?.height ?? 0) - 2.45) < 0.15 &&
              (7...10).contains(long[0].event.unloadingSeconds), "Keep the second gust and plateau in one flight through return")
        check(secondGust(moving: false).isEmpty && secondGust(moving: true, gap: true).isEmpty,
              "Pressure cannot bypass a missing approach or a discontinuity")

        let historicalSetup = SessionSetup(sport: .groundTest, placement: .hand)
        check(historicalSetup.forRecording.sport == .kite && historicalSetup.forRecording.placement == .chest &&
              historicalSetup.placement == .hand, "Migrate copied settings without changing the historical session")

        var handAtUpperLevel = HandSimulationDetector()
        let ascentOnly = (0...450).map { i in
            let t = Double(i) / 100
            let phase = t - 1
            let acceleration = phase >= 0 && phase < 2 ? 1.2 * Double.pi * Double.pi / 8 * cos(Double.pi * phase / 2) : 0
            return sample(t, 1 + acceleration / 9.80665)
        }
        check(ascentOnly.compactMap { handAtUpperLevel.processMotion($0) }.isEmpty,
              "Stopping on a higher surface cannot close the excursion")

        var rejectHandToss = HandSimulationDetector()
        check(standard.compactMap { rejectHandToss.processMotion($0) }.isEmpty,
              "Sustained free flight is not a supported hand lift")
        var choppyRide = RidingJumpDetector()
        let chop = ridingTrace.enumerated().map { index, original in
            index < 100 ? sample(Double(index) / 100, 1 + 2.8 * sin(Double(index) * 0.19) / 9.80665) : original
        }
        check(chop.compactMap { choppyRide.process($0, calibration: nil, moving: false) }.count == 1,
              "Supported chop provides preparation context without GPS")

        var ridingGap = RidingJumpDetector()
        let brokenRide = ridingTrace.enumerated().filter { !(230..<250).contains($0.offset) }.compactMap {
            ridingGap.process($0.element, calibration: nil, moving: true)
        }
        check(brokenRide.isEmpty && ridingGap.discontinuities == 1, "Do not join takeoff and landing across a sensor gap")
        check(run((0..<250).map { sample(Double($0) / 100, $0 == 100 ? 15 : 1) }).isEmpty, "Impact alone is not a jump")
        let longUnloading: [MotionSample] = (0..<500).map { i in
            let load: Double
            if i >= 50 && i < 400 { load = 0.1 }
            else if i == 400 { load = 3 }
            else { load = 1 }
            return sample(Double(i) / 100, load)
        }
        check(run(longUnloading).isEmpty, "Reject excessively long unloading")

        var gap = standard
        gap.removeSubrange(120..<140)
        check(run(gap).isEmpty, "Never bridge a sensor gap")
        var invalid = standard
        invalid[120] = sample(1.2, .nan)
        check(run(invalid).isEmpty, "Invalid sample breaks the episode")
        var reversed = standard
        reversed[120] = sample(1.0, 0.1)
        check(run(reversed).isEmpty, "Reversed time breaks the episode")
        var duplicate = standard
        duplicate.insert(standard[120], at: 121)
        check(run(duplicate).isEmpty, "Duplicate time breaks the episode")

        let two = standard + standard.map { original in
            sample(original.elapsedSinceFirstSampleSeconds + 2.5,
                   sqrt(pow(original.accelerationG.z + original.gravityG.z, 2)))
        }
        check(run(two).count == 2, "Rearm after recovery")
        var rebound = standard
        for i in 155..<190 { rebound[i] = sample(Double(i) / 100, 0.1) }
        rebound[190] = sample(1.9, 3)
        check(run(rebound).count == 1, "Suppress immediate rebound")
        var jitter = standard
        jitter[120] = sample(1.2, 0.5)
        check(run(jitter).count == 1, "Hysteresis tolerates threshold noise")

        // Summary migration: old metadata remains readable, and new results survive JSON roundtrip.
        let legacy = #"{"id":"11111111-1111-1111-1111-111111111111","startedAt":1000,"gpsEnabledAtStart":false,"status":"finished","durationSeconds":2.5,"motion":{"count":250,"gapsOver100ms":0},"locationCount":0}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        var summary = try decoder.decode(SessionSummary.self, from: Data(legacy.utf8))
        check(summary.jumpAnalysis == nil, "Old sessions decode without detector fields")
        summary.jumpAnalysis = JumpAnalysis(candidates: detected)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let restored = try decoder.decode(SessionSummary.self, from: encoder.encode(summary))
        check(restored.id == summary.id && restored.jumpAnalysis?.candidates.count == 1, "Preserve session identity and results")
        check(restored.review == nil && restored.markers == nil, "Old summaries load without review or markers")

        // Replaying generates fresh event UUIDs: user labels must follow the
        // sensor interval, and never silently transfer to a changed algorithm.
        var review = SessionReview(title: "Тест прогулки", notes: "Телефон свободно в чехле")
        review.setLabel(.phoneToss, for: detected[0], version: JumpDetector.version)
        let replayedCandidate = run(standard)[0]
        check(replayedCandidate.id != detected[0].id, "Replay generates new event UUID")
        check(review.label(for: replayedCandidate, version: JumpDetector.version) == .phoneToss, "Label survives replay")
        check(review.label(for: replayedCandidate, version: "future-version") == .unreviewed, "No label transfer to a new detector")
        review.setLabel(.unreviewed, for: replayedCandidate, version: JumpDetector.version)
        check(review.labels.isEmpty, "User can clear a label")

        // Disk integration verifies that edits/replay don't overwrite one another
        // or mutate the original log, and that results are exported from current metadata.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rider-store-tests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(root: root)
        summary.markers = [SessionMarker(elapsedSeconds: 1.1, kind: .phoneToss)]
        let writer = try store.makeLog(for: summary)
        try writer.writeStart(summary, systemVersion: "synthetic-test")
        writer.close()
        let rawBefore = try Data(contentsOf: store.logURL(for: summary.id))
        try store.saveNotes(title: "  Тест прогулки  ", notes: "Телефон свободно в чехле", for: summary.id)
        try store.saveLabel(.phoneToss, candidateID: detected[0].id, for: summary.id)
        try store.saveAnalysis(JumpAnalysis(candidates: [replayedCandidate]), for: summary.id)
        let stored = try store.history()[0]
        check(stored.review?.title == "Тест прогулки", "Title is trimmed and preserved through replay")
        check(stored.review?.notes == "Телефон свободно в чехле", "Notes preserved through label and replay edits")
        check(stored.review?.label(for: replayedCandidate, version: JumpDetector.version) == .phoneToss, "Stored label survives replay")
        check(stored.markers?.count == 1 && stored.markers?[0].elapsedSeconds == 1.1, "Marker persists through edits")
        check(stored.matches("ПРОГУЛКИ") && stored.matches("чехле"), "Search matches titles and notes case-insensitively")
        check(stored.matches("  ") && !stored.matches("несуществующее"), "Empty search and no-match search")
        let rawAfter = try Data(contentsOf: store.logURL(for: summary.id))
        check(rawBefore == rawAfter, "Review and replay never rewrite raw log")
        let reportData = try SessionReport.data(for: stored)
        let report = try JSONSerialization.jsonObject(with: reportData) as! [String: Any]
        check(report["kind"] as? String == "rider-session-result", "Export has identifiable schema")
        let exported = report["session"] as! [String: Any]
        let exportedReview = exported["review"] as! [String: Any]
        check(exportedReview["title"] as? String == "Тест прогулки", "Export contains latest review")
        check((exported["markers"] as? [[String: Any]])?.count == 1, "Export includes markers")
        check(exported["latitude"] == nil && exported["longitude"] == nil && exported["locations"] == nil, "Report has no raw GPS coordinates")
        let exportedAnalysis = exported["jumpAnalysis"] as! [String: Any]
        check((exportedAnalysis["candidates"] as? [[String: Any]])?.count == 1, "Export contains replay results")
        try store.saveNotes(title: String(repeating: "а", count: 120), notes: String(repeating: "б", count: 4200), for: summary.id)
        let limited = try store.history()[0]
        check(limited.review?.title.count == 100 && limited.review?.notes.count == 4000, "Bound note sizes in storage as well as UI")
        check(limited.review?.label(for: replayedCandidate, version: JumpDetector.version) == .phoneToss, "Changing notes preserves labels")
        do {
            try store.saveLabel(.bodyJump, candidateID: UUID(), for: summary.id)
            fatalError("Unknown candidate must not be silently annotated")
        } catch { checks += 1 }
        let reportURL = try SessionReport.write(stored)
        defer { try? FileManager.default.removeItem(at: reportURL) }
        let savedReport = try Data(contentsOf: reportURL)
        check(savedReport == reportData, "Share file matches the current report snapshot")

        struct Row: Encodable { let type = "motion"; let data: MotionSample }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rider-tests-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        var bytes = Data()
        for s in standard {
            bytes.append(try encoder.encode(Row(data: s)))
            bytes.append(10)
        }
        try bytes.write(to: url)
        let replay = try JumpReplay.analyze(url: url)
        check(replay.candidates.count == detected.count, "Live and file replay agree")
        check(replay.candidates[0].startSeconds == detected[0].startSeconds, "Replay timestamps agree")
        bytes.append(Data("{\"type\":\"motion\",\"data\":".utf8))
        try bytes.write(to: url)
        let truncated = try JumpReplay.analyze(url: url)
        check(truncated.candidates.count == 1 && truncated.discontinuities == 1, "Reboot-truncated tail preserves completed events")

        // The fixtures are generated exclusively from synthetic motion by Python.
        // Real user logs and GPS never leave the user's machine.
        struct Expected: Decodable {
            let startSeconds: Double
            let endSeconds: Double
            let minimumLoadG: Double
            let returnPeakG: Double
            let maximumRotationRadiansPerSecond: Double
        }
        struct Fixture: Decodable {
            let samples: [MotionSample]
            let expected: [Expected]
            let discontinuities: Int
        }
        if CommandLine.arguments.count > 1 {
            let fixtures = try decoder.decode([Fixture].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
            for (index, fixture) in fixtures.enumerated() {
                var detector = JumpDetector()
                let actual = fixture.samples.compactMap { detector.process($0) }
                check(actual.count == fixture.expected.count, "Python/Swift event count, case \(index)")
                check(detector.discontinuities == fixture.discontinuities, "Python/Swift discontinuities, case \(index)")
                for (a, e) in zip(actual, fixture.expected) {
                    check(abs(a.startSeconds - e.startSeconds) < 1e-9 && abs(a.endSeconds - e.endSeconds) < 1e-9, "Python/Swift timing")
                    check(abs(a.minimumLoadG - e.minimumLoadG) < 1e-9 && abs(a.returnPeakG - e.returnPeakG) < 1e-9, "Python/Swift load")
                    check(abs(a.maximumRotationRadiansPerSecond - e.maximumRotationRadiansPerSecond) < 1e-9, "Python/Swift rotation")
                }
            }
        }
        print("PASS: \(checks) detector checks")
    }
}
