# AEmulator engine workspace

This directory is reserved for the AEmulator-only user-mode engine port.

The current iOS build still uses the legacy full-system UTM engine as a
temporary fallback. Nothing in this directory may link, fetch or call a UTM
binary. See `docs/UPSTREAM-ENGINE-MIGRATION.md`.
