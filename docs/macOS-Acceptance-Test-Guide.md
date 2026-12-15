# Focus Point Viewer V4 — macOS Acceptance Test Guide

## 1. Background and Objectives

This acceptance test is intended to validate the macOS implementation of two major additions to Focus Point Viewer V4:

- **Focus Mask** — a new feature for the visual assessment of image sharpness.
- **Additional display modes** — support for `Preview Image (Fast)` and `Export Image (Reliable)` on macOS.

Both additions rely on external binary components that are bundled with the plugin. The objective is to provide these features without requiring users to install or configure any additional software.

In addition to validating the new functionality, this acceptance test is intended to establish that:

- The new cross-platform release packaging process produces a fully functional plugin package for macOS.
- Existing plugin functionality remains unaffected by the changes.
- The bundled binary components can be distributed and executed on macOS without requiring technical intervention by the user.
- Any macOS-specific limitations or distribution issues are identified before public release.

### 1.1 Test Approach

Testing is organized into five stages, progressing from basic installation and functionality checks to detailed functional testing and technical investigation.

| Stage | Description |
|---|---|
| 1 | Package integrity and installation |
| 2 | Existing functionality — smoke test |
| 3 | New functionality — smoke test |
| 4 | Detailed functional testing |
| 5 | macOS-specific technical investigation |

Stages 1–3 are intended to establish the fundamental viability of the implementation on macOS. Initial feedback is requested after these stages, before proceeding with more detailed testing. Stages 4 and 5 provide recommended scenarios and topics for further investigation, depending on available time and initial findings.

The two new features are technically independent. If an issue prevents testing one feature, testing of the other may continue.

### 1.2 Scope of Feedback

In addition to functional defects, observations concerning installation, security restrictions, system integration, performance, and usability are welcome.

Where a problem can be resolved through manual intervention, please document the original behavior and the steps required to resolve it. A successful workaround does not necessarily mean that the issue is resolved from an end-user perspective.

Technical assessments and recommendations are particularly welcome, as they may help distinguish implementation defects from macOS-specific behavior or limitations of the Lightroom Classic SDK.

## 2. Overview of Changes

This development version is based on Focus Point Viewer V4 PRE 6 and introduces two major functional additions, along with significant changes to the plugin's technical infrastructure and release packaging process.

Focus Mask has been successfully tested on Windows, where the additional display modes also continue to work as before. The primary objective of this acceptance test is to validate the new macOS implementation.

### 2.1 Focus Mask

Focus Mask is a new feature that complements the camera-recorded focus information with an image-based assessment of sharpness.

While Focus Point Viewer shows where the camera focused or attempted to focus, Focus Mask highlights areas of the actual image that exhibit a high degree of local sharpness-related detail.

The feature is implemented as a separate dialog that can be opened from Focus Point Viewer. It provides controls for processing quality, sensitivity, overlay color, and opacity, as well as the option to display the camera-recorded focus points alongside the sharpness overlay.

**Technical implementation**

- Lightroom generates a full-resolution JPEG export of the selected photo once per Focus Mask session.
- Image analysis and overlay generation are performed by an external Python/OpenCV-based processor.
- The processor is distributed as a self-contained, platform-specific executable with all required runtime dependencies.
- Intermediate images and processing results are cached throughout the dialog session to minimize processing time when changing settings.

The macOS processor is built natively for Apple Silicon using GitHub Actions and PyInstaller. No separate installation of Python, OpenCV, or other dependencies should be required.

### 2.2 Additional Display Modes on macOS

Previous macOS versions of Focus Point Viewer supported only the `Direct View (Live)` display mode, which uses Lightroom's native image display capabilities.

This version introduces the two additional display modes previously available only on Windows:

| Display mode | Image source |
|---|---|
| `Direct View (Live)` | Lightroom's native image display |
| `Preview Image (Fast)` | JPEG preview provided by Lightroom |
| `Export Image (Reliable)` | JPEG image generated through Lightroom's export functionality |

One of the main benefits of the additional display modes on macOS is the ability to render continuous rectangular markers instead of the corner markers used in Direct View.

`Direct View (Live)` remains the default display mode on macOS.

**Technical implementation**

The existing Windows image rendering pipeline has been extended to support macOS.

A custom, minimal distribution of ImageMagick has been built specifically for Apple Silicon, targeting macOS 14 and later. It is included in the plugin package and is designed to operate independently of any locally installed ImageMagick distribution, Homebrew, or other third-party software.

### 2.3 Platform and Component Availability Detection

The introduction of platform-specific binary components required a centralized mechanism for detecting platform capabilities and component availability.

The plugin now checks the operating system, hardware architecture, and availability of the required executables.

On macOS, the two new features require Apple Silicon hardware, macOS 14 or later, and the corresponding bundled binary component.

Focus Mask and the additional display modes are independent of each other. If one binary component is unavailable, this should not affect the availability of the other feature.

On unsupported systems, the corresponding controls remain visible but disabled. Existing plugin functionality, including Direct View, should remain unaffected.

### 2.4 Release Packaging

The plugin continues to be distributed as a single ZIP package containing all required components for Windows and macOS.

However, the release packaging process has been completely redesigned.

The platform-specific binary components are built using GitHub Actions and stored in a permanent local component cache. The final release ZIP is assembled locally on Windows from a committed source revision and the corresponding compatible binary components.

The packaging process explicitly preserves macOS executable permissions and symbolic links, including those within the Python runtime framework bundled with the Focus Mask Processor.

Automated structural validation verifies:

- Component compatibility with the packaged source revision
- ZIP integrity
- File inventory and content hashes
- Presence of required runtime resources
- Preservation of macOS file permissions and symbolic links

The locally generated package has passed these automated checks and an initial Windows acceptance test. However, correct extraction and native execution on macOS have not yet been validated. This is an essential part of the acceptance test.

### 2.5 Areas of Particular Interest

Although the new components have been designed to be self-contained, practical experience with their distribution and execution on macOS is still missing.

Particular areas of interest are:

- Correct restoration of executable permissions and symbolic links during ZIP extraction
- Gatekeeper, quarantine, and other macOS security mechanisms
- Native ARM64 execution
- Resolution of bundled runtime libraries and frameworks
- Invocation of external executables from within Lightroom Classic
- Potential macOS-specific limitations of the Lightroom SDK

Technical observations and recommendations concerning these areas are particularly welcome, even if they do not represent functional defects.

## 3. System Requirements and Test Environment

### 3.1 System Requirements

The new functionality introduced in this development version requires:

- A Mac with an Apple Silicon processor (M1 or later)
- macOS 14 (Sonoma) or later
- Lightroom Classic

These additional requirements apply only to Focus Mask and the two new display modes. Existing plugin functionality should remain available on systems that do not meet these requirements.

No additional software installation should be necessary.

### 3.2 Bundled Binary Components

| Component | Purpose | Architecture |
|---|---|---|
| ExifTool | Metadata extraction (existing component) | Unchanged |
| Focus Mask Processor | Image analysis and overlay generation | ARM64 |
| ImageMagick | Image processing and marker rendering | ARM64 |

The two new components are located in the following directories, relative to the plugin root:

| Component | Location |
|---|---|
| Focus Mask Processor | `bin/FocusMaskProcessor/macos-arm64/` |
| ImageMagick | `bin/ImageMagick/macos-arm64/` |

Both directories contain the respective executable and its required runtime resources. Their directory structures must be preserved.

**Focus Mask Processor**

- CPython 3.12.10
- OpenCV 4.13.0.92 (`opencv-python-headless`)
- NumPy 2.4.4
- PyInstaller 6.17.0 (`onedir` distribution)
- Minimum macOS version: 14.0, as required by bundled libraries (the executable itself targets macOS 11)

**ImageMagick**

- ImageMagick 7.1.2-37, Q16, non-HDRI, static build
- Statically linked JPEG support (libjpeg-turbo 3.1.3)
- OpenMP disabled
- Minimum deployment target: macOS 14.0

Both components are intended to operate independently of any corresponding software already installed on the test system.

### 3.3 Test Environment

Please record the following information before starting the acceptance test:

| Item | Test environment |
|---|---|
| Mac model | |
| Processor | |
| Installed RAM | |
| macOS version | |
| Lightroom Classic version | |
| Lightroom running natively or under Rosetta | |
| Plugin version | |
| Display configuration and resolutions | |
| Package download source | |
| Browser used for download | |
| ZIP extraction tool | |

If Python, OpenCV, ImageMagick, or Homebrew is already installed on the test system, please indicate this as well. There is no need to uninstall existing software for the acceptance test.

### 3.4 Test Preparation

- Download the release ZIP directly from the designated GitHub pre-release using your usual web browser. This reproduces the intended distribution process for end users.
- Extract the package on macOS rather than transferring an already extracted plugin directory from Windows.
- Keep the existing plugin installation available for comparison if needed.
- Initially, do not modify executable permissions, remove quarantine attributes, or apply other system-level workarounds.

The intention is to reproduce the installation experience of a regular plugin user as closely as possible.

If manual intervention becomes necessary, please document the original behavior before proceeding.

Throughout this guide, settings paths refer to `File` → `Plug-in Manager` → `Focus Point Viewer` → `Settings`. To open Focus Point Viewer, select a photo and use `Library` → `Plug-in Extras` → `Show Focus Point`.

## 4. Known Limitations

The following limitations are known at the time of preparing this acceptance test. They should be taken into account when evaluating the test results.

### 4.1 Existing macOS Limitations

**Second Screen — Follow Lightroom**

When running in `Follow Lightroom` mode, refreshing the Focus Point Viewer window causes it to take keyboard focus away from Lightroom.

On Windows, the companion utility `FixSecondScreen` provides a workaround for this Lightroom SDK limitation. No equivalent workaround is currently available on macOS.

This is a known issue in V4 PRE 6 and is unrelated to the new functionality.

**Direct View — Marker Appearance**

Due to limitations of Lightroom's native image display capabilities, Direct View on macOS uses corner markers rather than continuous rectangular markers.

The introduction of `Preview Image (Fast)` and `Export Image (Reliable)` provides alternatives to this rendering method. The behavior of Direct View itself remains unchanged.

### 4.2 Focus Mask

**Interpretation of the sharpness overlay**

Focus Mask identifies areas of the image that exhibit a high degree of local sharpness-related detail. It does not determine the actual plane of focus or evaluate the accuracy of the camera's autofocus system.

High-contrast edges may produce a strong response, while areas with little texture may produce a weak response even when they are in focus.

The results are also influenced by image content, noise, sharpening, and the selected processing quality and sensitivity.

**Photo selection**

The Focus Mask dialog operates on the photo selected when the dialog is opened. Navigating to another photo requires closing the dialog first.

**Processing time**

Initial processing requires a full-resolution JPEG export from Lightroom, followed by image analysis and overlay generation.

Subsequent adjustments benefit from cached processing results. Changing the processing quality or sensitivity may require additional computation.

Processing time and memory consumption depend on the image resolution, selected quality, and available system resources.

**Sensitivity slider**

Image processing is triggered after a short period of inactivity rather than continuously while the slider is being moved. This is intentional and prevents excessive processing during slider adjustments.

### 4.3 Preview Image and Export Image

**Live updates**

Unlike `Direct View (Live)`, the two additional display modes use JPEG images generated or provided by Lightroom. They do not provide continuous live updates while adjustments are being made in Lightroom.

**Preview availability**

The availability and resolution of Lightroom-generated previews depend on Lightroom's internal preview management.

If a suitable preview cannot be obtained, `Preview Image (Fast)` automatically falls back to the export-based rendering method. This may result in a longer processing time.

### 4.4 Platform Support

The two new features are currently supported on Apple Silicon Macs running macOS 14 or later.

Intel-based Macs and earlier macOS versions are outside the scope of this acceptance test for the new functionality.

Observations or suggestions concerning any of these limitations are welcome, particularly where macOS-specific solutions or workarounds may be possible.

## 5. Stage 1 — Package Integrity and Installation

**Objective:** Verify that the release package can be extracted and installed on macOS without requiring manual intervention, and that the bundled binary components are correctly preserved during extraction.

### 5.1 Package Extraction

**Test procedure**

1. Extract the original release ZIP using the standard macOS Archive Utility.
2. Verify that the extracted package contains the `focuspoints.lrplugin` directory.
3. Check that the following executable files are present, relative to the plugin root:
   - `bin/FocusMaskProcessor/macos-arm64/FocusMaskProcessor`
   - `bin/ImageMagick/macos-arm64/bin/magick`

**Expected result**

The ZIP can be extracted without errors or warnings. The plugin directory and both bundled binary components are present.

### 5.2 Executable Permissions and Symbolic Links

**Test procedure**

1. Verify that both executables listed in Section 5.1 have executable permissions.
2. Inspect the symbolic links within the `_internal` directory of the Focus Mask Processor, particularly those within `Python.framework`.
3. Check for broken symbolic links or symbolic links that have incorrectly been extracted as regular files.

**Expected result**

- Both executables have executable permissions.
- All symbolic links are correctly restored and resolve to their intended targets within the bundled distribution.
- No manual correction of file permissions or symbolic links is required.

The release package contains 97 symbolic links within the macOS Focus Mask Processor distribution.

### 5.3 Plugin Installation

**Test procedure**

1. Move the extracted plugin directory to the intended installation location.
2. Add the plugin using Lightroom Classic's Plug-in Manager.
3. Check the plugin status and verify that its settings are accessible.

**Expected result**

- Lightroom recognizes the plugin and loads it successfully.
- The plugin is enabled and its settings are accessible.
- No installation errors or unexpected security warnings occur.

### 5.4 Platform and Component Availability

**Test procedure**

Open the plugin settings in Lightroom's Plug-in Manager and check the following:

- `Settings` → `Focus Mask`: Verify that the Focus Mask settings are enabled.
- `Settings` → `Display` → `Display mode`: Verify that all three display modes are selectable:
  - `Direct View (Live)`
  - `Preview Image (Fast)`
  - `Export Image (Reliable)`

**Expected result**

On a supported test system, all three display modes are selectable and the Focus Mask settings are enabled.

`Direct View (Live)` remains the default display mode for a fresh plugin configuration. An existing valid display mode preference may be retained.

### 5.5 Security and Distribution Observations

Throughout this stage, observe whether macOS imposes any security restrictions on the extracted plugin or its bundled executables.

If a security warning or restriction occurs, please record:

- The operation that triggered it
- The exact warning or error message
- The affected file or component
- Any manual intervention required to proceed

Please document the original behavior before modifying file permissions, removing quarantine attributes, or applying other workarounds.

Security restrictions may also become apparent later, when the bundled executables are first invoked from within Lightroom.

### Stage 1 — Acceptance Criteria

- The release ZIP can be extracted using standard macOS tools.
- Executable permissions and symbolic links are correctly restored.
- The plugin can be installed and enabled in Lightroom Classic.
- Platform and component availability are correctly recognized.
- No manual intervention is required to complete the installation.

If any of these criteria are not met, please report the findings before proceeding with the affected functionality.

## 6. Stage 2 — Existing Functionality

**Objective:** Verify that existing plugin functionality continues to operate as expected following the introduction of the new features and changes to the technical infrastructure.

This stage is intended as a smoke test rather than a comprehensive regression test.

### 6.1 Focus Point Viewer

**Test procedure**

1. Select a photo from a supported camera in Lightroom's Library module.
2. Open Focus Point Viewer using `Direct View (Live)`.
3. Verify that the photo, focus point markers, and metadata are displayed correctly.
4. Navigate to another photo using the plugin's navigation controls.
5. Close Focus Point Viewer.

**Expected result**

Focus Point Viewer operates as in V4 PRE 6, with no obvious changes in image rendering, marker appearance, navigation, or metadata display.

### 6.2 Metadata Viewer

**Test procedure**

1. Select a photo and open Metadata Viewer.
2. Verify that the metadata is displayed.
3. Close Metadata Viewer.

**Expected result**

Metadata Viewer opens and displays metadata without errors.

### 6.3 Straighten Images

**Test procedure**

1. Select a photo taken with a camera that records roll angle information.
2. Invoke `Straighten Images`.
3. Verify that the operation completes as expected.
4. Undo the operation if necessary.

**Expected result**

The Straighten Images functionality operates as in previous versions.

### 6.4 Plugin Settings

**Test procedure**

1. Open the plugin settings in Lightroom's Plug-in Manager.
2. Check that the existing settings are accessible.
3. Change a setting under `Settings` → `Marker Appearance` and verify that the change takes effect in Focus Point Viewer.
4. Restore the original setting.

**Expected result**

Existing settings remain accessible and functional.

### 6.5 Second Screen

This test can be performed on the main display. A secondary display is not required.

**Test procedure**

1. Under `Settings` → `Second Screen`, set Second Screen to `On` and select `Interactive`.
2. Open Focus Point Viewer.
3. Verify that both Focus Point Viewer and Lightroom remain accessible and that the plugin responds to changes in the photo selection in Lightroom.
4. Repeat the test using `Follow Lightroom`.

**Expected result**

Both Second Screen modes operate as in V4 PRE 6.

The known keyboard focus limitation in `Follow Lightroom` mode, described in Section 4.1, is not considered a regression.

### Stage 2 — Acceptance Criteria

- All three major plugin functions can be invoked and operate without errors.
- Existing plugin settings remain accessible and functional.
- Direct View continues to operate as expected.
- No obvious regressions in Second Screen behavior are observed.

Any unexpected behavior should be reported, particularly if it differs from the behavior of V4 PRE 6.

## 7. Stage 3 — New Functionality

**Objective:** Verify that both new features operate on macOS using the bundled binary components, without requiring additional software installation or system configuration.

For the initial tests, use a landscape-oriented photo with recorded focus points, preferably with clearly distinguishable sharp and blurred areas.

Perform these tests in Lightroom's Library module with Second Screen disabled.

### 7.1 Focus Mask — Initial Processing

**Test procedure**

1. Open Focus Point Viewer using `Direct View (Live)`.
2. Click the `Focus Mask` button.
3. Wait for the initial image processing to complete.
4. Inspect the displayed photo and sharpness overlay.

**Expected result**

- The Focus Mask dialog opens successfully.
- Lightroom exports the selected photo and the bundled Focus Mask Processor processes the exported image.
- The photo is displayed with a colored sharpness overlay.
- The overlay highlights areas of the image with sharpness-related detail.
- No processing errors, security warnings, or missing dependency messages occur.

### 7.2 Focus Mask — Basic Interaction

**Test procedure**

With the Focus Mask dialog open:

1. Disable and re-enable `Show Mask`.
2. Adjust `Sensitivity`.
3. Select a different overlay `Color`.
4. Adjust `Opacity`.
5. Enable `Show Focus Points`.
6. Click `Reset to Default`.
7. Close the Focus Mask dialog.

**Expected result**

- The sharpness overlay can be hidden and displayed.
- Sensitivity changes affect the extent of the highlighted areas.
- Color and opacity changes are reflected in the displayed overlay.
- Focus point markers are displayed at the expected positions.
- The dialog controls respond without processing errors.
- Default settings are restored.
- Closing the dialog returns control to Focus Point Viewer.

### 7.3 Preview Image

**Test procedure**

1. Select `Preview Image (Fast)` under `Settings` → `Display` → `Display mode` and open Focus Point Viewer.
2. Inspect the displayed photo and focus point markers.
3. Navigate to another photo.

**Expected result**

- The photo is displayed successfully using the disk-based image rendering pipeline.
- Visible rectangular focus point markers are rendered as continuous rectangles rather than corner markers.
- Marker positions and colors correspond to the camera-recorded focus information and configured marker appearance.
- Navigation to another photo works correctly.
- No ImageMagick-related processing errors or security warnings occur.

### 7.4 Export Image

**Test procedure**

1. Close Focus Point Viewer, select `Export Image (Reliable)` under `Settings` → `Display` → `Display mode`, and reopen Focus Point Viewer.
2. Inspect the displayed photo and focus point markers.
3. Navigate to another photo.

**Expected result**

- Lightroom generates an exported image that is successfully processed by the bundled ImageMagick executable.
- The photo and focus point markers are displayed correctly.
- Navigation to another photo works correctly.
- No export or ImageMagick-related processing errors occur.

### 7.5 Return to Direct View

**Test procedure**

1. Close Focus Point Viewer, select `Direct View (Live)` under `Settings` → `Display` → `Display mode`, and reopen Focus Point Viewer.
2. Inspect the displayed photo and focus point markers.
3. Close and reopen Focus Point Viewer.

**Expected result**

- Focus Point Viewer returns to Lightroom's native image display.
- Rectangular focus point markers are displayed using corner markers.
- Switching between the different rendering pipelines does not cause display errors or unexpected behavior.
- Focus Point Viewer can be closed and reopened normally.

### 7.6 Initial Performance Observations

During the preceding tests, please note any observations concerning:

- Time required to open the Focus Mask dialog and display the initial result.
- Responsiveness when adjusting Focus Mask controls.
- Time required to display photos in Preview Image and Export Image.
- Unexpected delays, excessive resource consumption, or unresponsive dialogs.

Approximate timings and subjective impressions are sufficient at this stage. No formal performance measurements are required.

### Stage 3 — Acceptance Criteria

**Focus Mask**

- The Focus Mask dialog opens and displays a sharpness overlay.
- Basic dialog controls operate as expected.
- Camera-recorded focus point markers can be displayed alongside the sharpness overlay.
- The bundled Focus Mask Processor operates without requiring additional software installation or manual intervention.

**Additional display modes**

- Preview Image and Export Image both display photos and focus point markers correctly.
- Navigation between photos works in both modes.
- Switching back to Direct View works correctly.
- The bundled ImageMagick executable operates without requiring additional software installation or manual intervention.

### Initial Acceptance Test Checkpoint

Please provide initial feedback after completing Stages 1–3, before proceeding with Stage 4. See Section 10 for feedback guidance.

If either of the new features cannot be used successfully, please report the observed behavior, relevant error messages, and any technical findings.

Since the two features are technically independent, testing of one feature may continue even if the other encounters a problem.

## 8. Stage 4 — Detailed Functional Testing

**Objective:** Validate the new functionality under different operating conditions, including image characteristics, plugin settings, dialog behavior, and Lightroom integration.

Proceed with this stage after completing the initial acceptance test checkpoint. The following scenarios are recommendations rather than a mandatory checklist. Select a representative subset according to available time, suitable test images, and initial findings. Additional targeted tests can be agreed upon later if necessary.

### 8.1 Focus Mask

#### 8.1.1 Processing Quality

Test all three processing quality settings using the same photo.

| Quality | Expected behavior |
|---|---|
| `Standard` | Image analysis at approximately the displayed image resolution. |
| `High` | Image analysis at twice the Standard resolution in each dimension, limited by the original export resolution. |
| `Max` | Image analysis at the full export resolution. |

Changing the processing quality may affect the appearance of the sharpness overlay, processing time, and memory consumption.

Switch between previously used quality settings and observe whether cached processing results improve responsiveness.

#### 8.1.2 Overlay Controls

| Test | Expected behavior |
|---|---|
| `Sensitivity` | Increasing sensitivity generally increases the extent of the highlighted areas. |
| `Color` | All six overlay colors (Green, Red, Yellow, Cyan, Magenta, White) are available and displayed correctly. |
| `Opacity` | The transparency of the sharpness overlay changes without affecting the underlying photo or focus point markers. |
| `Show Mask` | The sharpness overlay can be hidden and displayed independently of the focus point markers. |
| `Show Focus Points` | Focus point markers can be hidden and displayed independently of the sharpness overlay. |

Test all four combinations of `Show Mask` and `Show Focus Points`.

Observe the responsiveness of the dialog when changing these settings repeatedly.

#### 8.1.3 Image Characteristics and Geometry

Test Focus Mask with a representative selection of photos.

| Image characteristic | Particular area of interest |
|---|---|
| Landscape orientation | Image and overlay alignment |
| Portrait orientation | Image and overlay alignment, dialog layout |
| Cropped image | Correct positioning of the overlay and focus point markers |
| Rotated image | Correct orientation and marker positioning |
| High-resolution image | Processing time and memory consumption |
| Clearly separated sharp and blurred areas | Plausibility of the sharpness overlay |
| Low-contrast or noisy image | Influence of image characteristics on the sharpness overlay |
| Photo without recorded focus information | Focus Mask operates independently of camera-recorded focus information |

The sharpness overlay must remain aligned with the displayed photo.

Focus point marker positioning should be consistent with Focus Point Viewer, subject to its existing limitations.

#### 8.1.4 Marker Appearance

Change selected settings under `Settings` → `Marker Appearance` and verify their effect on the focus point markers displayed in Focus Mask.

Where suitable test images are available, include:

- In-focus AF-point markers
- User-selected AF-point markers
- Inactive AF-point markers
- Face detection markers
- Subject detection markers

Verify that configured marker colors and visibility settings are respected.

#### 8.1.5 Dialog Settings and Preferences

Test the behavior of `Retain Dialog Changes` under `Settings` → `Focus Mask`.

| Scenario | Expected behavior |
|---|---|
| `Retain Dialog Changes` disabled | Reopening Focus Mask restores the configured default settings. |
| `Retain Dialog Changes` enabled | Changes to quality, sensitivity, color, opacity, and focus point visibility are retained when reopening the dialog. |
| `Show Mask` | The sharpness overlay is enabled whenever the dialog is opened, regardless of the previous dialog state. |
| `Reset to Default` | Restores the configured quality, sensitivity, and color, enables Show Mask, disables Show Focus Points, and restores opacity to 40%. |

The initial plugin defaults are `Standard` quality, sensitivity 5, Green overlay color, and `Retain Dialog Changes` set to `Off`. The configurable defaults are available under `Settings` → `Focus Mask` as `Default Quality`, `Default Sensitivity`, and `Default Color`.

With `Retain Dialog Changes` enabled, verify that resetting the dialog to its default settings also updates the retained settings when the dialog closes.

#### 8.1.6 Dialog Behavior and Lightroom Integration

Test Focus Mask under the following operating conditions:

| Operating condition | Expected behavior |
|---|---|
| Second Screen disabled | Focus Mask opens and closes normally. |
| Second Screen — Interactive | Focus Mask opens and closes normally. |
| Second Screen — Follow Lightroom | Focus Mask opens and closes normally. |
| Direct View | Focus Mask operates correctly. |
| Preview Image | Focus Mask operates correctly. |
| Export Image | Focus Mask operates correctly. |
| Library module | Focus Mask operates correctly. |
| Develop module | Focus Mask operates correctly. |

A secondary display is not required for testing Second Screen behavior.

Pay particular attention to dialog visibility, window stacking, keyboard focus, and the behavior of Focus Point Viewer after closing Focus Mask.

It is not necessary to test every possible combination of these operating conditions.

#### 8.1.7 Repeated Use and Resource Management

Open and close Focus Mask repeatedly, using different photos and processing quality settings.

Observe whether:

- Each session displays the correct photo and corresponding overlays.
- Processing results from a previous session are not incorrectly reused.
- Processing time remains reasonably consistent.
- Memory consumption does not increase excessively over successive sessions.
- Closing Focus Mask returns the plugin to its normal operating state.

### 8.2 Additional Display Modes

#### 8.2.1 Image Rendering and Geometry

Compare the same photos using all three display modes.

Include landscape-oriented, portrait-oriented, cropped, and rotated photos.

Verify that:

- Image orientation and proportions are correct.
- Image sizing is consistent across the display modes.
- Focus point markers are positioned correctly.
- Switching between display modes does not introduce unexpected image or marker alignment changes.

Differences in image sharpness and marker rendering between Direct View and the JPEG-based display modes are expected.

#### 8.2.2 Marker Appearance

Test selected marker appearance settings in Preview Image and Export Image.

Where suitable test images are available, include the different AF-point and detection marker types.

Verify that marker colors, visibility, and appearance correspond to the configured settings.

#### 8.2.3 Preview Acquisition and Export Fallback

Test Preview Image with photos for which Lightroom has suitable previews available.

Also test photos or operating conditions where suitable previews may not be available, particularly when working in the Develop module.

**Expected behavior**

- Preview Image uses a suitable Lightroom-generated JPEG preview when available.
- If a suitable preview cannot be obtained, the plugin automatically falls back to Export Image.
- The fallback does not require user intervention.
- The configured display mode remains Preview Image.

Use the plugin's log file to confirm which image acquisition method was actually used, since a successful visual result alone does not distinguish preview acquisition from export fallback.

#### 8.2.4 Display Mode Selection and Preferences

| Test | Expected behavior |
|---|---|
| Change display mode in the plugin settings | The selected display mode is applied correctly. |
| Keyboard shortcut `D` | Selects Direct View. |
| Keyboard shortcut `V` | Selects Preview Image. |
| Keyboard shortcut `E` | Selects Export Image. |
| Close and reopen Focus Point Viewer | The selected display mode is retained. |
| Restart Lightroom | The selected display mode is retained. |

Test keyboard shortcuts while Focus Point Viewer has keyboard focus.

#### 8.2.5 Lightroom Integration

Test Preview Image and Export Image under the following operating conditions:

- Library module
- Develop module
- Second Screen disabled
- Second Screen — Interactive
- Second Screen — Follow Lightroom

Verify that photo navigation and image refresh behavior remain consistent with the selected operating mode.

The existing macOS keyboard focus limitation in Follow Lightroom is not considered a regression.

A secondary display is not required.

#### 8.2.6 Performance and Repeated Use

Navigate through a representative selection of photos using Preview Image and Export Image.

Observe:

- Time required to display individual photos.
- Responsiveness when navigating between photos.
- Performance differences between Preview Image and Export Image.
- Behavior when switching display modes repeatedly.
- Unexpected delays, errors, or excessive resource consumption.

### Stage 4 — Acceptance Criteria

- Focus Mask operates correctly across the tested processing quality settings, overlay controls, image characteristics, and operating conditions.
- Focus Mask dialog settings and preference retention behave as intended.
- Preview Image and Export Image render photos and markers correctly.
- Preview acquisition and automatic export fallback operate as intended, if tested.
- Display mode selection and preference retention work correctly.
- No significant new issues concerning dialog behavior, Lightroom integration, performance, or resource management are observed.

Evaluate these criteria for the scenarios actually tested. A representative selection of test images and operating conditions is sufficient. Exhaustive testing of every possible combination is not required.

## 9. Stage 5 — macOS-Specific Technical Investigation

**Objective:** Identify potential macOS-specific technical issues, distribution limitations, and opportunities for improvement.

This stage does not define mandatory test cases. The following topics are intended as areas of interest for further investigation if relevant issues or observations arise during testing.

| Area | Topics of interest |
|---|---|
| Distribution and security | Gatekeeper, quarantine attributes, code signing, notarization, executable permissions |
| Runtime dependencies | Resolution of bundled libraries and frameworks, unintended dependencies on locally installed software |
| Process execution | Native ARM64 execution, interaction with Lightroom, invocation of external executables |
| File system | Paths containing spaces, apostrophes, or non-ASCII characters, temporary file handling and cleanup |
| Resource management | Unexpected CPU or memory consumption, orphaned processes, resource cleanup |
| Lightroom SDK | Dialog behavior, window stacking, keyboard focus, platform-specific limitations |

### 9.1 Technical Assessment

Of particular interest is whether the current approach to distributing self-contained binary components is suitable for general distribution to macOS users.

The intended installation experience is the same as for previous plugin versions: download, extract, install, and use the plugin without additional software installation or system configuration.

Any observations suggesting that this objective may not be achievable with the current implementation are particularly valuable.

### 9.2 Recommendations

Suggestions concerning alternative implementation approaches, macOS best practices, or improvements to the build and distribution process are welcome.

These may include recommendations that go beyond resolving an immediate functional issue and contribute to the long-term maintainability of the plugin on macOS.

## 10. Test Feedback

### 10.1 Initial Acceptance Test

Please provide initial feedback after completing Stages 1–3.

A brief summary of the results is sufficient.

| Test area | Result / Observations |
|---|---|
| Package extraction and installation | |
| Executable permissions and symbolic links | |
| Platform and component availability | |
| Existing plugin functionality | |
| Focus Mask | |
| Preview Image | |
| Export Image | |
| Security restrictions or manual intervention | |

Please also provide the test environment information described in Section 3.3.

### 10.2 Reporting Issues

When reporting unexpected behavior, please include the following information where applicable:

- Reference to the relevant test case in this guide
- Description of the observed behavior
- Steps to reproduce the issue
- Error messages or screenshots
- Relevant plugin log output
- Technical findings and any workarounds applied

If an issue can be resolved through manual intervention, please describe both the original behavior and the solution.

### 10.3 Further Testing and Observations

Feedback from Stages 4 and 5 may be provided incrementally.

There is no need to document every successful test individually. A general summary of the areas tested, together with details of any issues or noteworthy observations, is sufficient.

Suggestions for improving functionality, usability, performance, or macOS compatibility are welcome.
