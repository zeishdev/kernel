#!/bin/bash
set -e

# usage: VERSION=vX.Y build.sh

: "${VERSION:=v5.4}"
: "${WORKDIR:=/tmp/linux}"

cd "$(dirname "$0")"
KERNEL_CONFIG_PATH="$PWD/microvm-kernel-x86_64.config"

mkdir -p "$WORKDIR" && cd "$WORKDIR"
echo "Working directory: $PWD"
if ! [[ -e .git ]]; then
  git clone --depth 1 --branch "$VERSION" git://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git .
fi
git fetch origin "$VERSION" --depth=1 && git checkout "$VERSION"
cp "$KERNEL_CONFIG_PATH" .config
make olddefconfig
make -j 16 vmlinux

SHA256=$(sha256sum "$PWD/vmlinux" | awk '{print $1}')
NAME="vmlinux-${VERSION}-${SHA256}"
mv vmlinux "$NAME"

echo "---"
echo "Successfully built $PWD/$NAME"
echo "Uploading to s3://spinupdev/kernel/$NAME ..."

(
  set -x
  aws s3 sync "$PWD/$NAME" "s3://spinupdev/kernel/$NAME"
) || {
  echo "Upload failed; please upload manually."
}

echo "Uploaded to s3://spinupdev/kernel/$NAME ..."
echo "With Hash ${SHA256}"
