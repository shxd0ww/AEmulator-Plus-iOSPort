# ROM catalog snapshot

The upstream app does not bundle ROMs or a ROM list. It fetches a catalog at
runtime from the address in `CatalogUrls.DEFAULT`
(`app/src/main/java/app/aemu/catalog/RomCatalog.kt`):

```
https://rom-submissions.and-rew-mc7291.workers.dev/api/roms
```

The iOS port bundles a snapshot so the gallery has categories and ROMs offline:

- File: `ios/AEmulatorApp/Resources/rom-catalog.json`
- Fetched: 2026-12-05
- Size: 181,130 bytes
- Contents: 399 entries across 14 variants (categories), with version
  sub-categories inside each variant

The snapshot stores metadata only: name, device, ROM version, version category,
size, notes, and the third-party download link. No ROM file is included. Links
are third-party and may be unavailable or may point at a web page instead of a
file; the app refuses to import a web page as a ROM.

## Refreshing

```sh
curl -sS https://rom-submissions.and-rew-mc7291.workers.dev/api/roms \
  -o ios/AEmulatorApp/Resources/rom-catalog.json
```

Then run `swift test --package-path ios/AEmulatorCore` and rebuild.

## XDA supplement

The XDA index thread
`https://xdaforums.com/t/aemulator-roms-index-index-of-firmwares-known-booting-on-aemulator.4803873/`
lists community-confirmed firmwares. Those entries are bundled under the
`XDA index (known booting)` variant. Many of its links point at firmware pages
(samfw, MediaFire, Google Drive) rather than direct files; the gallery exposes
an open-in-browser action for those in addition to download.
