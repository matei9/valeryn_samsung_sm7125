#!/bin/sh

set -eu

usage() {
    echo "Usage: $0 <a52q|a72q> [--menuconfig] [--config-only]"
    echo "       $0 --regen"
}

case "${1:-}" in
    a52q|a72q) DEVICE_NAME="$1" ;;
    --regen)
        [ "$#" -eq 1 ] || { usage >&2; exit 1; }
        DEVICE_NAME=
        ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 1 ;;
esac
shift

# Local configuration and AK3 packaging adapted from notfleshka's build.sh on baka/17.0.
DO_MENUCONFIG=0
CONFIG_ONLY=0
for arg do
    case "$arg" in
        --menuconfig) DO_MENUCONFIG=1 ;;
        --config-only) CONFIG_ONLY=1 ;;
        *) usage >&2; exit 1 ;;
    esac
done

ROOT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
cd "$ROOT_DIR"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/out}"
case "$OUT_DIR" in
    /*) ;;
    *) OUT_DIR="$ROOT_DIR/$OUT_DIR" ;;
esac

readonly DEFCONFIG="vendor/atoll-sec-perf_defconfig"
readonly LLVM_BIN="${LLVM_BIN:-$ROOT_DIR/llvm-aosp/bin}"
readonly AK3_URL="https://github.com/notfleshka/AnyKernel3-A52-A72"
readonly AK3_REV="3904ab7280991aff8b9df34de8ec469b4a8396dd"

kmake() {
    make ARCH=arm64 O="$OUT_DIR" LLVM=1 "$@"
}

configure_kernel() {
    if [ -z "$DEVICE_NAME" ]; then
        kmake "$DEFCONFIG"
        kmake savedefconfig
        if ! cmp -s "$OUT_DIR/defconfig" "arch/arm64/configs/$DEFCONFIG"; then
            cp "$OUT_DIR/defconfig" "arch/arm64/configs/$DEFCONFIG"
        fi
        return
    fi

    kmake "$DEFCONFIG" "vendor/samsung/${DEVICE_NAME}.config"
    if [ "$DO_MENUCONFIG" -eq 1 ]; then
        kmake menuconfig
    fi
    kmake olddefconfig

    # Verify that the BakaSU + SUSFS inline hook mode survived the config merge.
    if ! grep -q "^CONFIG_KSU_SUSFS=y" "$OUT_DIR/.config"; then
        echo "SUSFS inline hook mode is not enabled; check the defconfig and BakaSU Kconfig." >&2
        exit 1
    fi
    grep -E "^CONFIG_KSU(_SUSFS.*)?=" "$OUT_DIR/.config" || true
}

build_dtbo() (
    output="$1"
    cd "$OUT_DIR/arch/arm64/boot/dts/samsung"
    set -- atoll-sec-"${DEVICE_NAME}"-eur-overlay-*.dtbo
    [ -f "$1" ] || {
        echo "No DTBO files found for $DEVICE_NAME." >&2
        exit 1
    }
    "$ROOT_DIR/tools/mkdtimg" create "$output" --page_size=4096 "$@"
)

package_ak3() (
    boot_dir="$OUT_DIR/arch/arm64/boot"
    kernel_release=$(cat "$OUT_DIR/include/config/kernel.release")
    zip_name="ValerynKernel-${DEVICE_NAME}-${kernel_release}-$(date -u +%Y%m%d-%H%M%S).zip"
    stage=$(mktemp -d "$OUT_DIR/anykernel.XXXXXX")
    trap 'rm -r -- "$stage"' EXIT
    trap 'exit 1' HUP INT TERM

    git init -q "$stage"
    git -C "$stage" fetch -q --depth=1 "$AK3_URL" "$AK3_REV"
    git -C "$stage" checkout -q --detach FETCH_HEAD

    # The template accepts both phones, but each ZIP has one phone's DTBO.
    sed -i "/^device\.name2=/d; s/^device\.name1=.*/device.name1=$DEVICE_NAME/" "$stage/anykernel.sh"
    cp "$boot_dir/Image.gz" "$stage/Image.gz"
    cp "$boot_dir/dts/qcom/atoll-ab-idp.dtb" "$stage/dtb.img"
    build_dtbo "$stage/dtbo.img"
    (
        cd "$stage"
        zip -qr "$zip_name" anykernel.sh banner LICENSE META-INF tools \
            Image.gz dtb.img dtbo.img
    )
    [ ! -e "$ROOT_DIR/$zip_name" ] || { echo "ZIP already exists: $zip_name" >&2; exit 1; }
    mv "$stage/$zip_name" "$ROOT_DIR/$zip_name"
    echo "AnyKernel3 ZIP: $ROOT_DIR/$zip_name"
)

export PATH="$LLVM_BIN:$PATH"
if [ ! -f drivers/kernelsu/Kconfig ]; then
    echo "Kernel sources are missing; run git submodule update --init first." >&2
    exit 1
fi
mkdir -p "$OUT_DIR"
configure_kernel
if [ -z "$DEVICE_NAME" ] || [ "$CONFIG_ONLY" -eq 1 ]; then
    exit 0
fi

echo "Building kernel and device trees for $DEVICE_NAME..."
kmake -j"$(nproc)" Image.gz dtbs
package_ak3
