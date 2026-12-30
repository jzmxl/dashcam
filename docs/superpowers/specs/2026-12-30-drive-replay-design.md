# Drive replay: design

**Why:** relive a drive, and show it to people: where the car was on a 3D map, with the dashcam clip, speed and battery in step.

**Looks (all three, switched on the replay screen at any moment; the last one used is remembered)**
- **Behind the car:** the map fills the screen, the camera follows the car, the clip sits in a corner.
- **Clip and map:** the clip on top, the map below.
- **Whole trip:** the entire route from the side. The line stands taller where the car was faster, blue on battery and coral on petrol. Runs through the trip in under a minute.

**Goals**
- A Replay button on any drive with a route, and an "Old drives" page for trips Home Assistant remembers, with or without footage.
- Old drives show clips that were saved on the phone when they cover that moment.
- Timeline with the speed graph. Jump to stops, events, hard braking and the moment petrol started.
- Share as video: portrait, using the look on screen. Keeps 250 m away from where the drive began and ended.

**Not goals:** a separate app; live tracking; changing anything in Home Assistant.

**What the data allows**
- Home Assistant has a position about every 16 seconds. The car's own speed reading is mostly zero or blank, so speed comes from distance over time and is marked approximate.
- "Engine state" says Running whenever the car is on. Petrol is judged by engine speed above zero, which is read about once a minute.
- The car's own report time is used for each position when Home Assistant has it, so the map lines up with the clip. A "Line up" control covers a camera clock that is off.

**Approaches**
- In the Dashcam app with Apple's map (picked): it already matches clips with routes, the map is free, and it works with a sideloaded app.
- A separate app: would need the camera, routes and saving code all over again.
- A web page: can't play from the camera.

**Rules**
- Positions go only to Apple, for the map and for road directions. Nothing else leaves the phone.
- If Apple can't place part of a route on a road, a smooth curve through the known points is drawn there instead.
- A share that can't keep its distance (a very short drive) is refused, with the reason.
