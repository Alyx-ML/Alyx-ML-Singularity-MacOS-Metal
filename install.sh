#!/bin/bash
# Builds "Singularity.app" from your own copy of the game (GOG release) and installs it. Adapted from install.sh of
# the Call of Cthulhu: Dark Corners of the Earth Mac port.
#
#   bash install.sh                         asks for the game folder
#   bash install.sh "/path/to/game folder"  uses that folder
#   bash install.sh --dest DIR ...          installs the app in DIR (default: /Applications)
#
# The game folder is the folder that contains Binaries and RvGame. The app reads the game data from this folder.
# If you move the folder after the install, select the new folder in the launcher window with "Choose Folder...".
set -euo pipefail

# The files of the GOG release that the port reads (also in runtime/main.m and tools/translate.py)
GAME_FILES=(
    "Binaries/Singularity.exe 8d438b6c0bd51ab8f24a6a2b6ac569ded6def84b20dc407357c4f78e97c0be1e"
    "Binaries/binkw32.dll 2ea39b01c3240f771f41750cf9e0f20ed2c4d1a68012f5f4edf9f51f5fa1376b"
    "Binaries/ogg.dll 9d7cde353868e768e2630d6c01a51864283c406bafec6668a775dcac5743a586"
    "Binaries/vorbis.dll 9946930fd3f2b080cd2fc11f03af02cafc4c1746abac78cd8bde8f187093fc67"
    "Binaries/vorbisfile.dll 2d0c4a54b5e269375ad8797cff557536d1f778481ab2ffcc3d398d3cf01568b1"
    "Binaries/PhysXExtensions.dll f501412f6185338c3faf572f52b6aaf6fce15ffb3495ed9609129649bf2b249f"
    "Binaries/NxCooking.dll f207386e2b3fee396775b5d3055f0e72ba5506e63c7ccd2153ec8a3e0d22ea32"
    "RvGame/CookedPC/UI_SinglePlayer_SF.xxx c8cdb2e193b53781d7634eee88f2dc90fd168b5dcc639098441a2b489386984f"
)
# The game uses the NVIDIA PhysX 2.8.3 system software. Its DLLs are not part of the GOG release.
PHYSX_URL="https://us.download.nvidia.com/Windows/9.13.0604/PhysX-9.13.0604-SystemSoftware.msi"
PHYSX_SHA256="e5fa75fd3324463197246966acf7cf09f4f4c31c8710ba820174ab38aa755676"
# <name for the runtime> <name in the cabinet of the installer> <SHA-256>
PHYSX_FILES=(
    "PhysXLoader.dll FILE_COMMON_PhysXLoader_dll 690f548b2340d79e72c2a0c1503697d03eb24c65870a730088da4db6abda69d5"
    "PhysXCore.dll FILE_CMP_GPU_DLLS_283_PhysXCore_dll 361ab4c9d2609a6720e2b7193f4328495f74a552fc55474c94911d0f2c4d83ae"
    "PhysXCooking.dll FILE_CMP_GPU_DLLS_283_PhysXCooking_dll 9940194a8491006f0a29ebce252eb2d2ae2e8cfcaa1840fd3c44b6afad101961"
    "PhysXDevice.dll FILE_COMMON_PhysXDevice_dll d87f3312358e8c6c053cc367535aae187eedf185ef58ecaf010412815533943f"
)
# the art of the app, any version: the app icon and the logo of the launcher window (also GAME_ICON and GAME_SPLASH in the
# Makefile)
GAME_ART=(
    "goggame-1207659239.ico"
    "RvGame/Splash/PC/Splash.bmp"
)
PY_PACKAGES=(capstone==5.0.9)
APP_FILE="Singularity.app"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DATA="$HOME/Library/Application Support/SingularityMac"

fail() { printf '\nError: %s\n' "$*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

DEST="/Applications"
GAME=""
while [ $# -gt 0 ]; do
    case "$1" in
        --dest) [ $# -ge 2 ] || fail "--dest needs a folder"; DEST="$2"; shift 2 ;;
        -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) fail "unknown option: $1" ;;
        *) [ -z "$GAME" ] || fail "give one game folder only"; GAME="$1"; shift ;;
    esac
done

# before the long steps: a wrong folder must not cost a complete build. DEST becomes a full path, because the script
# changes its folder later.
[ -d "$DEST" ] || fail "the folder '$DEST' does not exist."
[ -w "$DEST" ] || fail "you cannot write to '$DEST'. Use --dest with a different folder, for example --dest ~/Applications."
DEST="$(cd "$DEST" && pwd)"

step "Checking this Mac"
[ "$(uname -m)" = "arm64" ] || fail "this port needs a Mac with Apple silicon (arm64). This Mac is $(uname -m)."
MACOS="$(sw_vers -productVersion)"
[ "${MACOS%%.*}" -ge 27 ] || fail "this port needs macOS 27 or later (it renders with Metal 4.1). This Mac has macOS $MACOS."
if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find clang >/dev/null 2>&1; then
    xcode-select --install >/dev/null 2>&1 || true
    fail "the Xcode Command Line Tools are not installed. Complete the installer window that opened, then run this script again."
fi
SDK="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)"
[ "${SDK%%.*}" -ge 27 ] 2>/dev/null || fail "the build needs the macOS 27 SDK (Metal 4.1), and the Command Line Tools have the SDK ${SDK:-(none)}. Update them in System Settings > General > Software Update, then run this script again."
for tool in clang make python3 shasum curl codesign; do
    command -v "$tool" >/dev/null 2>&1 || fail "the command '$tool' was not found. Install the Xcode Command Line Tools (xcode-select --install)."
done
echo "macOS $MACOS on Apple silicon; Command Line Tools at $(xcode-select -p)"

step "Finding the game"
if [ -z "$GAME" ]; then
    [ -t 0 ] || fail "give the game folder as an argument: bash install.sh \"/path/to/game folder\""
    echo "Drag the game folder (the folder that contains Binaries and RvGame) into this window, then press Return:"
    IFS= read -r GAME
    # Terminal writes a dragged path with a backslash before each space and special character
    GAME="$(printf '%s' "$GAME" | sed -e 's/[[:space:]]*$//' -e 's/^[[:space:]]*//' -e "s/^'\(.*\)'\$/\1/" -e 's/^"\(.*\)"$/\1/' -e 's/\\\(.\)/\1/g')"
fi
[ -d "$GAME" ] || fail "the folder '$GAME' does not exist."
GAME="$(cd "$GAME" && pwd)"
case "$GAME" in
    *[\"\'\\\$\`]*) fail "the game folder path has a quote, backslash, dollar or backquote character. Rename the folder or move it to a path without these characters." ;;
esac
if [ ! -d "$GAME/Binaries" ] && [ -f "$GAME/Singularity.exe" ]; then
    fail "'$GAME' is the Binaries folder. Give the folder above it: $(dirname "$GAME")"
fi
for entry in "${GAME_FILES[@]}"; do
    file="${entry% *}"
    want="${entry##* }"
    [ -f "$GAME/$file" ] || fail "'$GAME' is not the game folder: it has no $file."
    SUM="$(shasum -a 256 "$GAME/$file" | cut -d' ' -f1)"
    [ "$SUM" = "$want" ] || fail "$file is not the supported version.
  Found SHA-256:    $SUM
  Expected SHA-256: $want (GOG release)
  Only the GOG release is supported."
done
for file in "${GAME_ART[@]}"; do
    [ -f "$GAME/$file" ] || fail "the game folder '$GAME' has no $file. Install the GOG release again to get this file back."
done
echo "Game folder: $GAME"
echo "The game files are the supported GOG version."

step "Preparing the Python tools (capstone)"
VENV="$ROOT/build/venv"
if [ ! -x "$VENV/bin/python" ]; then
    mkdir -p "$ROOT/build"
    python3 -m venv "$VENV" || fail "python3 could not make a virtual environment in $VENV."
fi
"$VENV/bin/python" -m pip install --quiet --disable-pip-version-check "${PY_PACKAGES[@]}" \
    || fail "pip could not install ${PY_PACKAGES[*]}."
"$VENV/bin/python" -c "import capstone" || fail "the Python tools do not load in $VENV."

step "Getting NVIDIA PhysX 2.8.3"
PHYSX_WORK="$ROOT/build/physx-download"
PHYSX_DIR="$ROOT/build/physx"
mkdir -p "$PHYSX_WORK" "$PHYSX_DIR"
MSI="$PHYSX_WORK/PhysX-9.13.0604-SystemSoftware.msi"
if [ ! -f "$MSI" ] || [ "$(shasum -a 256 "$MSI" | cut -d' ' -f1)" != "$PHYSX_SHA256" ]; then
    rm -f "$MSI"
    curl --fail --location --silent --show-error -o "$MSI.part" "$PHYSX_URL" || fail "curl could not download $PHYSX_URL."
    mv "$MSI.part" "$MSI"
fi
SUM="$(shasum -a 256 "$MSI" | cut -d' ' -f1)"
[ "$SUM" = "$PHYSX_SHA256" ] || fail "the PhysX installer from $PHYSX_URL has the SHA-256 $SUM, not $PHYSX_SHA256."
rm -rf "$PHYSX_WORK/cab" "$PHYSX_WORK/files"
mkdir -p "$PHYSX_WORK/cab" "$PHYSX_WORK/files"
"$VENV/bin/python" "$ROOT/tools/cfb.py" "$MSI" "$PHYSX_WORK/cab" >/dev/null || fail "the PhysX installer could not be read."
for cab in "$PHYSX_WORK"/cab/*.cab; do
    [ -f "$cab" ] || fail "the PhysX installer holds no cabinet."
    "$VENV/bin/python" "$ROOT/tools/cab.py" "$cab" "$PHYSX_WORK/files" >/dev/null || fail "the PhysX cabinet could not be extracted."
done
mkdir -p "$DATA/PhysX"
for entry in "${PHYSX_FILES[@]}"; do
    read -r name stored want <<< "$entry"
    [ -f "$PHYSX_WORK/files/$stored" ] || fail "the PhysX installer has no $stored."
    SUM="$(shasum -a 256 "$PHYSX_WORK/files/$stored" | cut -d' ' -f1)"
    [ "$SUM" = "$want" ] || fail "$name from the PhysX installer has the SHA-256 $SUM, not $want."
    cp "$PHYSX_WORK/files/$stored" "$PHYSX_DIR/$name"
    # the runtime maps the PhysX DLLs from this folder (runtime/loader.c)
    cp "$PHYSX_WORK/files/$stored" "$DATA/PhysX/$name"
done
echo "PhysX: $DATA/PhysX"

step "Translating the game code (this takes some minutes)"
cd "$ROOT"
JOBS="$(sysctl -n hw.ncpu)"
MAKEVARS=(PYTHON="$VENV/bin/python" GAME="$GAME" PHYSX="$PHYSX_DIR")
make "${MAKEVARS[@]}" gen

step "Building the app (this takes some minutes)"
rm -f build/obj/rt/main.o   # it holds the game folder
make -j"$JOBS" "${MAKEVARS[@]}" app
[ -d "build/$APP_FILE" ] || fail "the build did not make build/$APP_FILE."

step "Installing the app in $DEST"
rm -rf "${DEST:?}/$APP_FILE"
ditto "build/$APP_FILE" "$DEST/$APP_FILE"

printf '\nDone. Open "%s" in %s to play.\n' "${APP_FILE%.app}" "$DEST"
echo "Saved games and settings are in ~/Library/Application Support/SingularityMac."
echo "The app reads the game data from: $GAME"
