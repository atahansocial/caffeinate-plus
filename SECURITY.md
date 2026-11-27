# Security and Safety Policy

`Caffeinate+` manages `IOKit` power assertions, `pmset -a disablesleep`, and scheduled `System Events` shutdown/restart actions. Because stuck sleep-disable states can cause thermal or battery drain when a MacBook is carried in a bag, safety regressions are treated as high-priority issues.

If you discover:
- A condition where `disablesleep 1` is not properly restored to `0` on quit or rule change,
- A privilege escalation or helper configuration flaw, or
- A timer/sleep assertion leak on a specific macOS release,

please open a GitHub issue with your `sw_vers`, Mac model (`sysctl -n hw.model`), `pmset -g` output, and steps to reproduce.
