# Dashcam

An iPhone app for watching, cutting and saving footage from a 70mai A810 over its own Wi-Fi. Not made by or connected with 70mai.

- `Kit/` talks to the camera, caches footage, cuts MP4s without re-encoding and reads the live stream. Plain Swift.
- `App/` is the iPhone app. iOS 16 or later.
  - `App/Shared` and `App/Extras` are the Home Screen widget, which is only in `Dashcam-Extras.ipa`.
- `test/run.sh` runs the engine against a pretend A810 (`test/fakecam.py`), Home Assistant and NAS (`test/fakehome.py`) with made-up footage.

Your pairing key, Home Assistant token and NAS sign-in are kept in the iPhone's Keychain. Nothing personal is in this repo.

Every push to `main` builds an unsigned `Dashcam.ipa`. To put a build under Releases, open Actions, choose the build and press Run workflow. Sign it with your own certificate to install it.

How the camera's requests work was learned from public write-ups: [alu.dog](https://alu.dog/posts/reverse-engineering-the-70mai-android-app/), [70mai-dashcam-sync](https://github.com/davewins/70mai-dashcam-sync) and [DashPic](https://github.com/lcscom/dashpic).
