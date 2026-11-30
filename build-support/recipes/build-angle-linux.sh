#!/bin/bash
# Build ANGLE's libEGL.so and libGLESv2.so (Vulkan + OpenGL, GLES 1.1 + 2.0, Linux x86_64/arm64)
# at the commit build-support/dependencies.json pins.
# CHECKOUT is gclient's tree, fetched on first use and reused while the pin stays.
#
#     build-angle-linux.sh CHECKOUT OUT-DIR
set -euo pipefail
CHECKOUT="${1:?usage: build-angle-linux.sh checkout out-dir}"
OUT="${2:?usage: build-angle-linux.sh checkout out-dir}"
HERE="$(cd "$(dirname "$0")/../.." && pwd)"
DEPS="$HERE/build-support/dependencies.json"
NINJA="${NINJA:-$(command -v ninja)}"
[ -x "$NINJA" ] || { echo "missing build tool: ninja" >&2; exit 1; }

angle() {
    python3 -c "import json,sys; d=json.load(open(sys.argv[1])); p=[x for x in d['packages'] if x['name']=='ANGLE'][0]; print(p[sys.argv[2]])" "$DEPS" "$1"
}
COMMIT="$(angle version)"
TOOLS="$(angle depot_tools)"
LICENSE="$(angle license)"
URL="$(angle repository)"

fetch() {
    git init -q "$1"
    git -C "$1" fetch -q --depth 1 "$2" "$3"
    git -C "$1" checkout -q --detach FETCH_HEAD
}

mkdir -p "$CHECKOUT"
CHECKOUT="$(cd "$CHECKOUT" && pwd)"
if [ "$(git -C "$CHECKOUT/angle" rev-parse HEAD 2>/dev/null || true)" != "$COMMIT" ] || [ ! -f "$CHECKOUT/.synced" ]; then
    rm -rf "$CHECKOUT/angle" "$CHECKOUT/depot_tools" "$CHECKOUT/.synced"
    fetch "$CHECKOUT/angle" "$URL" "$COMMIT"
    fetch "$CHECKOUT/depot_tools" https://chromium.googlesource.com/chromium/tools/depot_tools.git "$TOOLS"
    cat > "$CHECKOUT/.gclient" <<EOF
solutions=[{"name":"angle","url":"$URL","managed":False,"custom_deps":{},"custom_vars":{"checkout_angle_cl_deps":False,"checkout_angle_dawn_deps":False,"checkout_angle_internal":False,"checkout_angle_restricted_traces":False,"checkout_angle_mesa":False,"download_remoteexec_cfg":False}}]
EOF
    (cd "$CHECKOUT" && PATH="$CHECKOUT/depot_tools:$PATH" DEPOT_TOOLS_UPDATE=0 gclient sync --shallow --no-history -j6)
    touch "$CHECKOUT/.synced"
fi

A="$CHECKOUT/angle"
ARCH="${LTM_ARCH:-$(uname -m)}"
case "$ARCH" in
    x86_64|amd64) cpu=x64 ;;
    aarch64|arm64) cpu=arm64 ;;
    *) echo "unsupported LTM_ARCH: $ARCH" >&2; exit 1 ;;
esac

ARGS='is_debug=false is_component_build=false angle_enable_vulkan=true angle_enable_gl=true'
ARGS="$ARGS angle_enable_null=false angle_build_tests=false angle_build_all=false angle_has_frame_capture=false"
ARGS="$ARGS angle_enable_perfetto=false angle_has_astc_encoder=false use_remoteexec=false use_siso=false"
ARGS="$ARGS angle_use_x11=false angle_use_wayland=false use_custom_libcxx=true"

rm -rf "$OUT"
mkdir -p "$OUT/licenses"
(cd "$A" && buildtools/linux64/gn gen "out/ltm-$ARCH" --args="$ARGS target_cpu=\"$cpu\"")
"$NINJA" -C "$A/out/ltm-$ARCH" -j"${LTM_JOBS:-$(nproc)}" libEGL libGLESv2 | tee "$OUT/ninja-$ARCH.log"

cp "$A/out/ltm-$ARCH/libEGL.so" "$OUT/libEGL.so"
cp "$A/out/ltm-$ARCH/libGLESv2.so" "$OUT/libGLESv2.so"
for extra in libvk_swiftshader.so vk_swiftshader_icd.json; do
    [ -f "$A/out/ltm-$ARCH/$extra" ] && cp "$A/out/ltm-$ARCH/$extra" "$OUT/$extra"
done
if [ -f "$OUT/vk_swiftshader_icd.json" ]; then
    sed -i "s|./libvk_swiftshader.so|$OUT/libvk_swiftshader.so|g" "$OUT/vk_swiftshader_icd.json"
fi
if [ -f /usr/lib/x86_64-linux-gnu/libvulkan.so.1 ]; then
    ln -sf /usr/lib/x86_64-linux-gnu/libvulkan.so.1 "$OUT/libvulkan.so.1"
fi
cp -R "$A/include" "$OUT/include"
cp "$A/LICENSE" "$OUT/licenses/LICENSE"
cp "$A/third_party/abseil-cpp/LICENSE" "$OUT/licenses/LICENSE.abseil-cpp"
cp "$A/third_party/zlib/LICENSE" "$OUT/licenses/LICENSE.zlib"
printf '%s\n' "ANGLE $COMMIT: $URL (depot_tools $TOOLS)" \
    "License: $LICENSE" \
    "Built by build-support/recipes/build-angle-linux.sh for $ARCH." > "$OUT/licenses/SOURCE.txt"
echo "Linux ANGLE built in $OUT"
