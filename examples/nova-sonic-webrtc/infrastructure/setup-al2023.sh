#!/usr/bin/env bash
# One-time setup on an Amazon Linux 2023 EC2 instance (arm64 or x86_64).
# Checks the IVS Linux broadcast SDK's runtime requirements, installs Go 1.24,
# a C compiler and pkg-config for cgo, downloads and verifies the SDK's native
# library, then builds the bridge, the end-to-end probe, and nova-check. The
# SDK's Go module is source only; the native library (libaws-ivs-realtime.so.1)
# ships separately as a tarball per architecture.
#
# Run from examples/nova-sonic-webrtc/:  ./infrastructure/setup-al2023.sh
set -euo pipefail

GO_VERSION=1.24.5
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BRIDGE="$ROOT/src/bridge"

# The native library must match the Go module's version, so read it from go.mod.
SDK_VERSION=$(awk '$1 == "github.com/aws/amazon-ivs-client-go/realtime" { sub(/^v/, "", $2); print $2 }' "$BRIDGE/go.mod")
if [ -z "$SDK_VERSION" ]; then
  echo "could not read the IVS SDK version from $BRIDGE/go.mod" >&2
  exit 1
fi
# The SDK is extracted outside the repository. Override with IVS_SDK_DIR.
SDK_DIR="${IVS_SDK_DIR:-$HOME/ivs-sdk}/$SDK_VERSION"

# glibc must be >= 2.34 for libaws-ivs-realtime.so (AL2023 ships 2.34).
# getconf exits cleanly, unlike `ldd --version | head`, which can trip pipefail.
getconf GNU_LIBC_VERSION

# The SDK also needs libcurl 7.68 or later (libcurl.so.4) and a CA certificate
# bundle. AL2023 preinstalls both: libcurl-minimal and ca-certificates.
# Installing the full libcurl package conflicts with libcurl-minimal.
# grep without -q reads all of ldconfig's output, so pipefail never sees SIGPIPE.
if ! /sbin/ldconfig -p | grep 'libcurl\.so\.4 ' >/dev/null; then
  echo "libcurl.so.4 not found; install libcurl-minimal (dnf install -y libcurl-minimal)" >&2
  exit 1
fi
if [ ! -s /etc/pki/tls/certs/ca-bundle.crt ]; then
  echo "CA certificate bundle not found; install ca-certificates (dnf install -y ca-certificates)" >&2
  exit 1
fi

sudo dnf install -y gcc pkgconf-pkg-config

case "$(uname -m)" in
  aarch64) GOARCH=arm64 ;;
  x86_64)  GOARCH=amd64 ;;
  *) echo "unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac
if ! /usr/local/go/bin/go version 2>/dev/null | grep -q "go${GO_VERSION}"; then
  curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-${GOARCH}.tar.gz" -o /tmp/go.tgz
  sudo rm -rf /usr/local/go
  sudo tar -C /usr/local -xzf /tmp/go.tgz
  rm /tmp/go.tgz
fi
export PATH=/usr/local/go/bin:$PATH
# The SDK's Go package calls the native library through cgo; it does not build
# with CGO_ENABLED=0.
export CGO_ENABLED=1

# Download the native library for this architecture and verify it against the
# published checksums before extracting it.
if [ ! -f "$SDK_DIR/lib/pkgconfig/aws-ivs-realtime-$SDK_VERSION.pc" ]; then
  SDK_TGZ="aws-ivs-realtime-$SDK_VERSION-linux-$GOARCH.tar.gz"
  DL=$(mktemp -d)
  (
    cd "$DL"
    curl -fsSLO "https://broadcast.live-video.net/$SDK_VERSION/$SDK_TGZ"
    curl -fsSL "https://broadcast.live-video.net/$SDK_VERSION/SHA256SUMS" -o SHA256SUMS
    # --ignore-missing skips the other architecture's line; it still fails if
    # the tarball has no line, or its checksum does not match.
    sha256sum --check --ignore-missing SHA256SUMS
  )
  mkdir -p "$SDK_DIR"
  tar -xzf "$DL/$SDK_TGZ" -C "$SDK_DIR"
  rm -rf "$DL"
fi
export PKG_CONFIG_PATH="$SDK_DIR/lib/pkgconfig"

(cd "$BRIDGE" && go build -o bin/bridge . && go build -o bin/e2e-probe ./cmd/e2e-probe && go build -o bin/nova-check ./cmd/nova-check)

# The binaries look for the library in their own directory first. In the SDK the
# .so.1 is a symlink, so copy with plain cp (not cp -a) to get the real file.
cp "$SDK_DIR/lib/libaws-ivs-realtime.so.1" "$BRIDGE/bin/"

echo "Setup complete. Next: create the bot token, then BOT_TOKEN_FILE=<file> ./infrastructure/run.sh (see README)"
