# iOS project

- `AEmulatorCore/` — Foundation-only Swift package (portable logic + tests).
- `AEmulatorApp/` — SwiftUI app shell.
- `AEmulatorAppTests/` — app-target smoke tests.
- `project.yml` — [XcodeGen](https://github.com/yonaskolb/XcodeGen) spec.

Generate and open the project on macOS:

```sh
brew install xcodegen
xcodegen generate
open AEmulator.xcodeproj
```

The package alone builds and tests on Linux:

```sh
swift test --package-path AEmulatorCore
```

Note: `ThemePreview`, `LibraryView` and the file import/export use SwiftUI and
UIKit, so they compile only with the iOS SDK. The core package has no Apple-only
dependencies beyond Foundation.
