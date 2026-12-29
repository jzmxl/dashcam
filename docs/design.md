# Dashcam app: design

**Why:** watch, cut and save 70mai A810 footage on an iPhone without waiting for whole 4K files, which is what makes the official app slow.

**Look (chosen: a mix of all three concepts):** graphite with sky blue and coral. Drives with a timeline ribbon and a cutter (A), an events inbox with front and rear together (B), live view with "Save last 30 seconds" and a transfers screen (C).

**What makes it fast**
- The camera's Wi-Fi is 2.4 GHz only, about 3 MB/s, and a 4K minute is about 260 MB. So: move fewer bytes.
- Every byte read is kept in a block cache. Watching, cutting and saving share it, so footage already watched saves at once.
- A cut reads the file's index, then fetches only the bytes between two keyframes and writes a new MP4. Nothing is re-encoded.
- Playback goes first; saves fill the gaps. Dropped saves carry on where they stopped.

**Approaches**
- Native app talking straight to the camera (picked): works offline in the car, hardware 4K decoding.
- Web page or Home Assistant relay: a page can't open the camera's live stream, and a relay needs hardware in the car.

**Rules**
- Delete from the camera only after the person confirms that clip, and never one that is still being saved. Nothing automatic deletes from the camera.
- Clear a clip from the iPhone only after its copy on the NAS has been checked, and never a locked one.
- Never pause recording unless the person turns that on, and always turn it back.
- The pairing key, Home Assistant token and NAS sign-in stay in the Keychain. No key, Wi-Fi name or password in this repo, in a report or in a log.

**Not known until it meets a real A810:** real speed with several connections, where the file index sits, the HEVC tag, the live stream's codec. The Check screen reports all four.

**Version 2**
- Routes come from the phone while driving, or from Home Assistant's history of the car. The camera doesn't share its own GPS log.
- Hard braking is worked out from routes the phone recorded. Home Assistant's points are too far apart. Near misses can't be told apart reliably, so they aren't offered.
- Detection, plate reading and blurring run on the phone. Parking clips are labelled person, movement or nothing seen; it is a hint, and nothing is hidden for good.
- Camera settings follow other 70mai models, so each is read back after it is changed.

**Not now:** remote viewing over 4G (70mai's own service).
