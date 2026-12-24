# Lift Form Checker

iOS posture checker for **squats** and **deadlifts** using Apple's VisionKit.

## Features

- **Side-View Overlay** - Uses Apple's VisionKit to draw an overlay, maps specific joint points and then draws a line between those points.  
  - Knee point is adjusted up slightly to measure top of knee <-> hip instead of strictly knee <-> hip.
- **Squat Form**
  - **Depth**: Compares hip height against the estimated **top of the knee** (turns green once aligned at or below parallel).
  - **Balance & Torso**: Tracks shoulder <-> mid foot points to make sure you are maintaining a good balance through the squat.
- **Deadlift Form**
  - **Bar Alignment**: Tracks that wrists and shoulders are lined up, the wrists are used to assume where the bar position is roughly.
  - **Lockout**: Makes sure that your lockout isn't risking overextension by bending too far back (shoulders are way past hips) or lockout is too soft (shoulders too far infront of hips)
- **Recording**: Supports recording your lift with the overlay so you can review it afterwards.

## Requirements

- **iOS 18.0+**
- **Xcode 16.0+** (Swift 6)
- A **physical iPhone or iPad** for live camera & Vision pose tracking.

## Getting Started

### Option 1: Open directly in Xcode

1. Clone the repository and open `FormChecker.xcodeproj`
2. Select the **FormChecker** target → **Signing & Capabilities** and set your **Team** (and adjust the Bundle Identifier if needed).
3. Select your connected iPhone/iPad and press **Run (`⌘R`)**.
4. Grant **Camera** access when prompted (and **Photos** add-only access the first time you save a recording).

### Option 2: Regenerate the project with `project.yml` (requires XcodeGen)

If you modify `project.yml` or prefer generating the Xcode project from the YAML spec, install [XcodeGen](https://github.com/yonaskolb/XcodeGen) and run:

```bash
brew install xcodegen
xcodegen generate
open FormChecker.xcodeproj
```

> **Note**: Running `xcodegen generate` overwrites `FormChecker.xcodeproj` using the settings in `project.yml` (deployment target, bundle ID, team, and `Info.plist` usage descriptions).  Make sure to adjust the project.yml to match your needs, i.e bundle IDs, team, deployment target(s), etc.

## How to Use:
- Build the app onto your iPhone/iPad.
- Open the app and it'll go right to a camera view.  
- Select your lift, deadlift or squat, and optionally press record.
Do your lift normally, and a live overlay will get drawn to highlight critical parts of the form.  Green means good, red means bad.

## Project Structure

```text
FormChecker/
├── Analysis/
│   ├── FormAnalyzer.swift             # Squat & deadlift rules, side/facing hysteresis, skeleton builder
│   ├── OneEuroFilter.swift            # Speed-adaptive landmark smoothing
│   ├── PoseGeometry.swift             # Aspect-corrected (isotropic) angles, top-of-knee & mid-foot math
│   └── VisionToOverlayTransform.swift # Exact Vision-to-AVCaptureVideoPreviewLayer projection
├── Camera/
│   ├── CaptureSessionManager.swift    # AVCaptureSession, RotationCoordinator & Vision pipeline
│   ├── CameraPreviewView.swift        # AVCaptureVideoPreviewLayer SwiftUI bridge
│   ├── FrameThrottle.swift            # Frame rate limiter
│   └── OverlayVideoRecorder.swift     # GPU-composited AVAssetWriter recorder & Photos saver
├── Models/
│   ├── ExerciseType.swift
│   ├── FormEvaluation.swift
│   └── PoseSnapshot.swift
└── Views/
    ├── LiveFormCheckView.swift        # Full-screen camera, status pill, record button & lift picker
    ├── SkeletonOverlayView.swift      # SwiftUI Canvas green/red skeleton renderer
    └── CameraPermissionView.swift
FormCheckerTests/                      # Geometry, biomechanics, transform & compositor unit tests
```
