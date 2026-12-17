# OpenTina Mesa for Allwinner A733

This project builds six arm64 Mesa packages for Debian 13 (trixie) and Ubuntu 24.04 (noble). The packages contain Zink, the PowerVR Vulkan driver, the device selection layer and software renderers. The build excludes other hardware drivers and Mesa VA-API. Use these packages only in A733 images or a dedicated A733 repository component.

## Choose a source

| MESA_TRACK | Mesa | Patch queue | Purpose |
| --- | --- | --- | --- |
| stable (default) | 26.3.2 | patches/series | A733 release candidate |
| snapshot | 27.0.0-devel at 3ce7068 | patches/series.snapshot | Regression tests |

The stable queue contains driver changes from 48059511, 47d7b9df and 65f83a81. The first patch excludes upstream CI expectations. The tests cover the complete set. They do not establish the effect of each patch.

VERSION pins the source archives and their SHA-256 digests. The build uses wayland-protocols 1.49 on stable and 1.50 on snapshot. On stable trixie, Meson reads the XML files through the uninstalled pkg-config file. This avoids a scanner error when generating unrelated headers. Build each suite separately to use its native Wayland, LLVM and DRM libraries.

## Build and verify

On a Docker host with linux/arm64 support, run the following commands from this directory.

```sh
./scripts/build-suite.sh trixie --backend docker
./scripts/build-suite.sh noble --backend docker
MESA_TRACK=snapshot ./scripts/build-suite.sh trixie --backend docker
```

On a native arm64 host, use a clean root filesystem for each suite. The chroot backend needs noninteractive sudo access for mounts and package installation.

```sh
./scripts/build-suite.sh trixie --backend chroot --base-tar /path/to/debian-trixie-lite-arm64.tar.gz
./scripts/build-suite.sh noble --backend chroot --base-tar /path/to/ubuntu-base-24.04-arm64.tar.gz
```

The build checks the archive digests and applies the selected patch queue. It creates a second clean environment to check installation, package versions, dpkg state, library symbols and software Vulkan. It also simulates installation of mpv and libva2. These checks do not test the board, Chromium or the display output.

## Use the artifacts

Each dist/TRACK/SUITE directory contains six deb files, a tar.gz bundle of those files and SHA256SUMS. The six packages are mesa-libgallium, libgbm1, libegl-mesa0, libglx-mesa0, libgl1-mesa-dri and mesa-vulkan-drivers. Keep all six at the same version.

```sh
(cd dist/stable/trixie && sha256sum --strict -c SHA256SUMS)
(cd dist/stable/noble && sha256sum --strict -c SHA256SUMS)
```

On an existing system, simulate installation with apt-get --no-remove first. The distribution package mesa-va-drivers requires its exact mesa-libgallium version on both tested suites. If APT requests removal, stop the upgrade. Systems that require this driver must keep the distribution package set. Returning from snapshot to stable requires an explicit downgrade of all six packages. Restore any APT preferences when returning to the distribution packages.

The GitHub workflow builds the stable track. Branch and pull request builds produce artifacts. A v-prefixed tag triggers release publication.
