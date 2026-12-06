# SeaBIOS ROM images

`bios.bin` and `vgabios.bin` are the Debian SeaBIOS 1.16.3-2 ROM images used by
the iOS QEMU bundle. The UTM SE IPA ships a `vgabios.bin` that does not
initialize the std VGA scanout in this QEMU build: the guest boots on the serial
console, but VNC/QMP only see QEMU's "Display output is not active." placeholder.

Provenance:

- Package: `seabios` 1.16.3-2 (Debian)
- Source: https://www.seabios.org/
- Debian source: https://salsa.debian.org/qemu-team/seabios
- License: LGPL-3.0-or-later; see `copyright`.

The binaries are ROM images, not modified source. Corresponding source is
available from the Debian source package and the SeaBIOS project.
