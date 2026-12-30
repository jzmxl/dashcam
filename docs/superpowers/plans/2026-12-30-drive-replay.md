# Drive Replay Implementation Plan

**Goal:** replay a drive on a 3D map with its clip, speed and battery, in three switchable looks.

**Architecture:** the maths (smooth track, road matching, trips, car readings) lives in `Kit` and is tested on Linux. The app adds one replay screen fed by a clock: the drive player when there is footage, a plain timer when there isn't.

**Tech stack:** Swift, MapKit, SceneKit for the car, AVFoundation. No new dependencies.

**Spec:** ../specs/2026-12-30-drive-replay-design.md

## Global constraints
- iOS 16 or later. Read-only towards Home Assistant. Short, plain copy.

## Review focus
- Parked with GPS wander: the car stands still and distance doesn't grow.
- A loop that starts and ends at home: the shared part still keeps 250 m from both.
- Directions refused, throttled or wrong (other carriageway): a curve is drawn, never a detour.
- Home Assistant without battery or engine readings, or a tracker that isn't a car: the replay works, those readings are hidden.
- Gaps in the route, and a drive with only two positions.

### Task 1: Engine (`Kit/Sources/DashKit/Replay.swift`, `Kit/Tests/DashKitTests/ReplayTests.swift`)
- [x] `RoadLine.curve(_: Route) -> RoadLine`; `Track(_: RoadLine)`; `Track.moment(_: Date) -> Moment` (lat, lon, heading, speed, metres). Tests: passes through every fix, never runs backwards, stands still while parked, speed within 10% on a steady road.
- [x] `RoadMatcher.match(_: Route, limit:, ask:) async -> RoadLine`. Tests: follows a right angle, refuses a detour, stays inside its limit.
- [x] `Trips.split(_: [Fix]) -> [Route]`. Tests: five still minutes splits, a red light doesn't, wander alone is no trip.
- [x] `CarLog.battery(at:)`, `petrol(at:)`, `petrolSpans(_:_:)`; `HomeAssistant.visit(_:from:to:) -> Visit`. Tests against `fakehome.py`, with and without readings.
- [x] `Track.shareable(_ metres: Double) -> ClosedRange<Date>?`. Tests: loop from home, short drive is nil.

### Task 2: Replay screen (`App/Sources/Replay*.swift`)
- [x] `ReplayModel` (clock, track, readings, jumps), `ReplayMap` (map, camera, car, tall line), `ReplayScreen` (looks, timeline), `OldDrives`. Buttons in `DriveScreen` and `DrivesView`.
- [x] Pictures of every look in `pictures.yml`.

### Task 3: Share as video (`App/Sources/ReplayShare.swift`)
- [x] Draws each frame of the look on screen into a 720 by 1280 MP4 and adds it to Saved.

### Task 4: Whole-branch check, merge, .ipa
