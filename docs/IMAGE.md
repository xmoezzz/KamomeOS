# Kamome KDE image for QEMU

Extract the archive and open a terminal in the extracted directory. With
`qemu-system-aarch64` and a QEMU display backend installed, start Plasma with:

```sh
bash scripts/run_desktop.sh
```

Use **Shut Down** in the Plasma application menu to power off the guest. Run
`bash scripts/run.sh` for the serial console. To generate a fast startup
checkpoint for this machine, run
`bash scripts/run_desktop.sh --prepare-resume` after extraction.

Check the extracted files with `shasum -a 256 -c SHA256SUMS` on macOS or
`sha256sum -c SHA256SUMS` on Linux. See [Desktop operation](docs/DESKTOP.md) for
display settings and [third-party information](docs/THIRD_PARTY.md) for
dependency sources and licenses. The matching source package contains the
build scripts and pinned source inputs.
