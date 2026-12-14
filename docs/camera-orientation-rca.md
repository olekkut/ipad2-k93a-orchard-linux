# Live Hardware Root-Cause Analysis: Dual-Camera 180° Inversion on `iPad2,4` (`k93a`)

## Verified Clean Display / Qt6 / GPU Stack
Live hardware probing on physical Apple iPad 2 (Mid 2012, `iPad2,4`, `1024×768` native landscape Home-Left panel, `PowerVR SGX543MP2`) eliminated every display and compositor layer:
1. `labwc` (`wlroots 0.20`) emits exact `wl_output.geometry` transforms (`normal=0`, `90=1`, `180=2`, `270=3`) on cold start and rotation.
2. `Qt6Wayland` (`6.12.1`) maps them accurately to `QScreen::orientation()` (`2`, `1`, `8`, `4`) and emits `orientationChanged` dynamically.
3. `QQuickVideoOutput.orientation = 180` on live `apple_sgx` (`PowerVR SGX543MP2`) rotates camera textures cleanly by 180° (live pixel-grab diff: `ROT180 = 1.76` vs `SAME = 16.55`).

## Two Distinct Root Causes Proven
1. **Kernel (`apple-h4isp`):** At identical `Transform: 180` (Landscape Home-Right), the front camera (`/dev/video1`, OV7739) was upright while the rear camera (`/dev/video0`, OV9726) was 180° upside down. Because `+180 == -180 (mod 360)`, the rear sensor physically outputs 180° rotated relative to the front sensor while `apple-h4isp.c` hardcoded `V4L2_CID_CAMERA_SENSOR_ROTATION = 0` for both.
   - **Fix:** Per-camera DT rotation properties (`apple,rear-rotation = <180>`, `apple,front-rotation = <0>`) plus runtime module overrides, paired with the extracted iOS 8.4.1 `h4isp-setfile-{9726,7739}.bin` calibration files.
2. **Camera App (`OrchardLinux/camera` / `omacam`):** `windowRotation()` computed `(deviceRotation + outputTransform) % 360` with a `+` sign for both rear and front cameras. For a front-facing camera, rotating the tablet 90° CCW turns the sensor in the opposite sense (`(deviceRotation - outputTransform) % 360`), causing a 180° vertical inversion in Portrait (`+270` vs `-270 = 90`).
   - **Fix:** Add `bool front = false` to `windowRotation()` and pass `m_cameras[m_current].front()` from `Controller::updateRotation()`. Verified with 41/41 ARMv7 QTests and live on physical `iPad2,4` across all orientations.
