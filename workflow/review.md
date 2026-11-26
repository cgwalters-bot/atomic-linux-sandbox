## Merge policy

When `AGENT_REAL_REVIEWS` is enabled, an approving verdict is submitted as a
GitHub approval and can satisfy this repository's review requirement. Review
every change, including workflows, bounds and the review's own files, without
counting on a second reviewer. The required `ci` check still has to pass.

## Repository-specific checks

This repository publishes a Fedora Atomic (bootc) base image. Check how the
change affects what derived systems boot and trust: packages and their sources,
repository and signing configuration, users, services, kernel arguments, and
the image's build and publish workflows. Check the image invariants in the
base checkout's `AGENTS.md`.
