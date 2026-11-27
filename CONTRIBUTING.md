# Contributing to Caffeinate+

Thank you for contributing to `Caffeinate+`.

## Guidelines

1. **Zero External Dependencies:** Keep the project compilable directly with Apple's `swiftc` and standard macOS frameworks (`SwiftUI`, `AppKit`, `IOKit`, `ServiceManagement`, `UserNotifications`).
2. **Safe Power State Management:** Any feature modifying `pmset -a disablesleep` must ensure system sleep is cleanly restored (`0`) on quit or failure.
3. **Verify Locally Before Opening a PR:**
   ```bash
   zsh -n build.sh
   ./build.sh --no-launch
   ```
4. **No Personal Data:** Do not commit hardcoded usernames, machine identifiers, or local paths.
