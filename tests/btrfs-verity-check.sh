#!/usr/bin/bash
# Runs as root in an installed composefs VM; composefs-vm-test.sh passes it
# in base64 and only reports its result (issue #94). Kernels before mainline
# 254e15591ee4 (7.4-rc2) can fail partial reads of compressed, fs-verity
# enabled btrfs extents. This reports whether the installed root has such
# files, then reads parts of each, and of a compressed verity file it makes
# under /var, from disk and looks for fs-verity errors in the kernel log.
# As chattr +c alone may leave a file uncompressed, it also writes one on a
# scratch loop-mounted btrfs with compress-force=zstd, counts its compressed
# extents and reads it the same way.
# Exits 1 if a read fails, differs or the kernel logs an fs-verity error.

set -euo pipefail

readonly OBJECTS=/sysroot/composefs/objects
# Installed objects read, at most; the largest are the likeliest to compress.
readonly MAX_OBJECTS=20
# Partial reads per file, each after a page cache drop.
readonly MAX_READS=32
readonly WORK=/var/tmp/atomic-linux-verity-check
# Sparse image for the compress-force filesystem, and its mount point.
readonly FORCED=/var/tmp/atomic-linux-verity-forced
# mkfs.btrfs mixes data and metadata below 1 GiB; stay above it.
readonly FORCED_SIZE=2G
# struct fsverity_enable_arg: version 1, SHA-256, 4 KiB blocks, no salt.
readonly ENABLE_VERITY='import fcntl, os, struct, sys
fd = os.open(sys.argv[1], os.O_RDONLY)
fcntl.ioctl(fd, 0x40806685, struct.pack("=IIIIQIIQ88x", 1, 1, 4096, 0, 0, 0, 0, 0))'

since=$(date +%s)
failed=0

# True if any of $1's extents is "encoded" (compressed) per filefrag.
compressed() {
	[[ "$(filefrag -v "$1")" == *encoded* ]]
}

verity() {
	[[ "$(lsattr -d "$1" 2>/dev/null | cut -d' ' -f1)" == *V* ]]
}

# Reads 5000 bytes of $1 at up to MAX_READS unaligned offsets, each inside a
# different 128 KiB (btrfs's largest compressed extent), after dropping the
# page cache, and compares them with the same bytes of $2. A cold cache
# keeps readahead small, so each read covers only part of an extent.
partial_reads() {
	local file=$1 ref=$2 size off step
	size=$(stat -c %s "${file}")
	step=$((size / MAX_READS / 131072 * 131072))
	((step >= 131072)) || step=131072
	for ((off = 12305; off < size; off += step)); do
		echo 3 >/proc/sys/vm/drop_caches
		if ! cmp -s <(dd if="${file}" iflag=skip_bytes,count_bytes skip="${off}" count=5000 status=none) \
			<(dd if="${ref}" iflag=skip_bytes,count_bytes skip="${off}" count=5000 status=none); then
			echo "FAIL: partial read of ${file} at ${off} failed or differs"
			return 1
		fi
	done
}

echo "kernel: $(uname -r)"
echo "/sysroot: $(findmnt -no FSTYPE,OPTIONS /sysroot)"

# The installed objects: the reference is a full read (cat, as cp may
# reflink), taken before the page cache is dropped for each partial read.
objects=0
while IFS= read -r object; do
	if ! verity "${object}" || ! compressed "${object}"; then continue; fi
	objects=$((objects + 1))
	cat "${object}" >"${WORK}.ref" || { echo "FAIL: full read of ${object}"; failed=1; continue; }
	partial_reads "${object}" "${WORK}.ref" || failed=1
	((objects < MAX_OBJECTS)) || break
done < <(find "${OBJECTS}" -type f -size +256k -printf '%s %p\n' 2>/dev/null | sort -rn | cut -d' ' -f2-)
rm -f "${WORK}.ref"
echo "installed: ${objects} compressed fs-verity objects read under ${OBJECTS}"

# A file made to have both, to see whether this kernel misreports them.
if [[ "$(findmnt -no FSTYPE --target /var)" != btrfs ]]; then
	echo "synthetic: skipped, /var is not btrfs"
else
	rm -rf "${WORK}"
	if ! { mkdir -p "${WORK}" && seq 1 2000000 >"${WORK}/ref" && : >"${WORK}/test" &&
		chattr +c "${WORK}/test" && cat "${WORK}/ref" >"${WORK}/test" && sync; }; then
		echo "synthetic: skipped, could not write ${WORK}/test"
	elif ! compressed "${WORK}/test"; then
		echo "synthetic: skipped, btrfs did not compress ${WORK}/test"
	elif ! python3 -c "${ENABLE_VERITY}" "${WORK}/test"; then
		echo "synthetic: skipped, could not enable fs-verity on ${WORK}/test"
	else
		partial_reads "${WORK}/test" "${WORK}/ref" || failed=1
		echo 3 >/proc/sys/vm/drop_caches
		cmp -s "${WORK}/test" "${WORK}/ref" || { echo "FAIL: full read of ${WORK}/test failed or differs"; failed=1; }
		echo "synthetic: read a compressed fs-verity file"
	fi
	rm -rf "${WORK}"
fi

# compress-force skips btrfs's compressibility heuristic, so extents are
# compressed wherever that saves space; filefrag counts them before the reads.
trap 'umount -q "${FORCED}/mnt" 2>/dev/null; rm -rf "${FORCED}"' EXIT
rm -rf "${FORCED}"
if ! { mkdir -p "${FORCED}/mnt" && truncate -s "${FORCED_SIZE}" "${FORCED}/img" && mkfs.btrfs -q "${FORCED}/img" &&
	mount -o loop,compress-force=zstd "${FORCED}/img" "${FORCED}/mnt" &&
	seq 1 2000000 >"${FORCED}/ref" && cat "${FORCED}/ref" >"${FORCED}/mnt/test" && sync; }; then
	echo "forced: skipped, could not write a file on a compress-force btrfs"
else
	layout=$(filefrag -v "${FORCED}/mnt/test" || true)
	extents=$(grep -cE '^ *[0-9]+:' <<<"${layout}" || true)
	encoded=$(grep -c encoded <<<"${layout}" || true)
	echo "forced: ${encoded} of ${extents} extents compressed"
	if ((encoded == 0)); then
		echo "forced: skipped, btrfs did not compress ${FORCED}/mnt/test"
	elif ! python3 -c "${ENABLE_VERITY}" "${FORCED}/mnt/test" || ! sync; then
		echo "forced: skipped, could not enable fs-verity on ${FORCED}/mnt/test"
	else
		partial_reads "${FORCED}/mnt/test" "${FORCED}/ref" || failed=1
		echo 3 >/proc/sys/vm/drop_caches
		cmp -s "${FORCED}/mnt/test" "${FORCED}/ref" || { echo "FAIL: full read of ${FORCED}/mnt/test failed or differs"; failed=1; }
		echo "forced: read a compressed fs-verity file"
	fi
fi

# The first verity file on the fresh forced filesystem makes btrfs log
# "setting compat-ro feature flag for VERITY", which is not an error.
errors=$(journalctl -k --no-pager -o cat --since "@${since}" | grep -i verity |
	grep -v 'compat-ro feature flag for VERITY' || true)
if [[ -n "${errors}" ]]; then
	printf 'FAIL: fs-verity messages in the kernel log:\n%s\n' "${errors}"
	failed=1
fi
if ((failed)); then
	echo "result: the btrfs fs-verity read bug fires on $(uname -r)"
	exit 1
fi
echo "result: no fs-verity read errors on $(uname -r)"
