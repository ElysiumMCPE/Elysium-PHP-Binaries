#!/usr/bin/env bash
# Packages bin/ into a .tar.gz and a matching .zip, guaranteeing that no shared
# library is lost or left empty when extracted with any tool (FileZilla, Windows
# Explorer, cPanel, etc.).
#
# Usage: ./package.sh <output.tar.gz> [directory=bin]
#   e.g. ./package.sh PHP-8.5-Linux-x86_64-PM5.tar.gz
#
# PROBLEM:
#   Shared libraries are installed as chains of symlinks:
#       libssl.so -> libssl.so.3 -> libssl.so.3.0.x   (only the last one is a real file)
#   The tarball preserves the symlinks, but tools that do not support them
#   (FileZilla, Windows Explorer, cPanel, zip without -y, ...) turn every symlink
#   into a zero-byte file, which leads to:
#       - "File too short" when the dynamic linker opens an empty .so, or
#       - "libXXX.so.NN: cannot open shared object file: No such file or directory"
#
# SOLUTION:
#   1) Inside the tarball, symlink chains are replaced with hardlinks to the real
#      file. A hardlink shares the same data, so every name is extracted as a
#      regular file with the full library contents. The dynamic linker resolves
#      libssl.so.3 the same way whether it is a hardlink or a symlink.
#   2) A matching .zip with the same contents is generated. Common zip extractors
#      do not handle symlinks or hardlinks, but since every name is now a regular
#      file with real data, the archive is complete and usable. The .zip is the
#      recommended download for FileZilla, Windows and cPanel users.
#
# Safety checks:
#  - before packaging, fail if any symlink is broken
#  - after packaging, extract into a temporary directory and verify that every
#    .so/.dylib has the same size and sha256 as the original, so no file can be
#    empty or truncated
set -euo pipefail

OUT_TAR="${1:?Usage: $0 <output.tar.gz> [directory]}"
SRC="${2:-bin}"
OUT_ZIP="${OUT_TAR%.tar.gz}.zip"

if [ ! -d "$SRC" ]; then
	echo "[package] ERROR: directory '$SRC' does not exist" >&2
	exit 1
fi

echo "[package] Preparing $SRC (symlinks -> hardlinks) ..."

# 1) A broken symlink means a missing library. Abort.
BROKEN="$(find "$SRC" -xtype l 2>/dev/null || true)"
if [ -n "$BROKEN" ]; then
	echo "[package] ERROR: broken symlinks detected (target does not exist):" >&2
	echo "$BROKEN" >&2
	exit 1
fi

NUM_LINKS="$(find "$SRC" -type l | wc -l)"
NUM_SO="$(find "$SRC" \( -name '*.so' -o -name '*.so.*' -o -name '*.dylib' -o -name '*.dylib.*' \) ! -type l | wc -l)"
echo "[package] symlinks: $NUM_LINKS | real .so/.dylib files: $NUM_SO"

# 2) Replace every symlink with a hardlink to its real target.
#    A hardlink is extracted as a regular file with full contents on any system,
#    which avoids zero-byte .so files.
#    Note: find -type l does not follow symlinks, so the real files are never touched.
LINKS_LIST="$(mktemp)"
find "$SRC" -type l -print0 | sort -z > "$LINKS_LIST"
while IFS= read -r -d '' link; do
	target="$(readlink "$link")"
	case "$target" in
		/*) echo "[package] ERROR: absolute symlinks are not supported: $link -> $target" >&2; exit 1 ;;
	esac
	dir="$(dirname "$link")"
	resolved="$(cd "$dir" && readlink -m "$target")"
	if [ ! -f "$resolved" ]; then
		echo "[package] ERROR: symlink target is not a regular file: $link -> $target" >&2
		exit 1
	fi
	rm "$link"
	ln "$resolved" "$link"   # hardlink
done < "$LINKS_LIST"
rm -f "$LINKS_LIST"
echo "[package] $(find "$SRC" -type l | wc -l) symlinks remaining; $(find "$SRC" -type l -links 1 -o -type f -links +1 | wc -l) hardlinked files"

# 3) Create the .tar.gz. Never use -h / --dereference here: the hardlinks already
#    share an inode and tar stores them as multiple links to the same data.
#    --numeric-owner avoids depending on local users of the build runner.
tar --numeric-owner -czf "$OUT_TAR" "$SRC"

# 4) Create the matching .zip (recommended for FileZilla / Windows / cPanel).
#    Every .so is a regular file, so the zip cannot contain empty libraries.
if command -v zip >/dev/null 2>&1; then
	rm -f "$OUT_ZIP"
	zip -q -r "$OUT_ZIP" "$SRC"
	echo "[package] matching zip: $OUT_ZIP ($(du -h "$OUT_ZIP" | cut -f1))"
else
	echo "[package] WARNING: 'zip' is not available; skipping the matching .zip" >&2
fi

# 5) Verify the result: extract into a temporary directory and compare the
#    contents (size + sha256) of every .so/.dylib against the original.
#    This catches empty or truncated files.
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/tar" "$TMP/zip"
tar -xzf "$OUT_TAR" -C "$TMP/tar"

EXPECTED="$(cd "$SRC" && find . \( -name '*.so' -o -name '*.so.*' -o -name '*.dylib' -o -name '*.dylib.*' \) -type f -print0 | sort -z | xargs -0 sha256sum)"
GOT_TAR="$(cd "$TMP/tar/$SRC" && find . \( -name '*.so' -o -name '*.so.*' -o -name '*.dylib' -o -name '*.dylib.*' \) -type f -print0 | sort -z | xargs -0 sha256sum)"

if [ "$EXPECTED" != "$GOT_TAR" ]; then
	echo "[package] ERROR: library contents in the tarball do not match the original" >&2
	diff <(echo "$EXPECTED") <(echo "$GOT_TAR") >&2 || true
	exit 1
fi
echo "[package] tar OK: $NUM_SO libraries verified by sha256 (no empty or truncated files)"

if [ -f "$OUT_ZIP" ]; then
	(unzip -q -o "$OUT_ZIP" -d "$TMP/zip") || { echo "[package] ERROR: the .zip cannot be extracted" >&2; exit 1; }
	GOT_ZIP="$(cd "$TMP/zip/$SRC" && find . \( -name '*.so' -o -name '*.so.*' -o -name '*.dylib' -o -name '*.dylib.*' \) -type f -print0 | sort -z | xargs -0 sha256sum)"
	if [ "$EXPECTED" != "$GOT_ZIP" ]; then
		echo "[package] ERROR: library contents in the .zip do not match the original" >&2
		diff <(echo "$EXPECTED") <(echo "$GOT_ZIP") >&2 || true
		exit 1
	fi
	echo "[package] zip OK: $NUM_SO libraries verified by sha256"
fi

# 6) In the tarball the former symlink chains are now hardlinks (same data,
#    several names). Verify that no link is broken after extraction.
BROKEN_AFTER="$(find "$TMP/tar/$SRC" -xtype l 2>/dev/null || true)"
if [ -n "$BROKEN_AFTER" ]; then
	echo "[package] ERROR: broken symlinks after extraction:" >&2
	echo "$BROKEN_AFTER" >&2
	exit 1
fi

echo "[package] OK -> $OUT_TAR ($(du -h "$OUT_TAR" | cut -f1)) - $NUM_SO libraries verified, symlinks converted to hardlinks"
