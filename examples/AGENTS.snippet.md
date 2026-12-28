## Shared Mac Build & Simulator Policy

- Run Xcode compiles and tests through `xcgate build` and `xcgate test` instead of bare `xcodebuild`.
- Wrap simulator installs, launches, and UI tests in `xcgate sim run -- <cmd>` (uses `$SIM_ID` and shuts down cleanly on exit).
- Run `xcgate doctor` before starting parallel builds on a 16-32 GB Mac.
