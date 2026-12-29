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
- Never delete anything on the camera.
- Never pause recording unless the person turns that on, and always turn it back.
- The pairing key stays in the Keychain. No key, Wi-Fi name or password in this repo, in a report or in a log.

**Not known until it meets a real A810:** real speed with several connections, where the file index sits, the HEVC tag, the live stream's codec. The Check screen reports all four.

**Not now:** maps (this model doesn't share its GPS log), remote viewing over 4G (70mai's own service), settings, deleting.
