#!/bin/bash
set -euo pipefail

usage() {
  cat >&2 << EOF
Usage: $0 <ubuntu-image-date|current> <zebra-rs-version> <amd64|arm64>
          [--zebra-deb <zebra-rs.deb>] [--cradle-deb <cradle-rs.deb>]

  --zebra-deb   Install zebra-rs from a local .deb instead of the apt repository.
                Its version must be the same as <zebra-rs-version>.
  --cradle-deb  Also install cradle-rs, from a local .deb.
EOF
  exit 1
}

ZEBRA_DEB=""
CRADLE_DEB=""
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --zebra-deb)  [ $# -ge 2 ] || usage; ZEBRA_DEB=$(realpath -- "$2"); shift 2 ;;
    --cradle-deb) [ $# -ge 2 ] || usage; CRADLE_DEB=$(realpath -- "$2"); shift 2 ;;
    -*)           usage ;;
    *)            ARGS+=("$1"); shift ;;
  esac
done
[ ${#ARGS[@]} -eq 3 ] || usage
set -- "${ARGS[@]}"

cd "$(dirname "$0")"

DIR="file"
CODENAME="resolute"
DATE=$1
RESIZE="+1.5G"
SCRIPT="definitions/zebra-rs/script/zebra-rs.sh"
ZEBRA_VERSION=$2
ARCH=$3

BASE_URL="https://cloud-images.ubuntu.com/${CODENAME}/${DATE}"
IMG="${CODENAME}-server-cloudimg-${ARCH}.img"
BASE="${DIR}/${CODENAME}-server-cloudimg-${ARCH}.qcow2"
TMP="${DIR}/${CODENAME}-server-cloudimg-${ARCH}-tmp.qcow2"
OUT="${DIR}/zebra-rs-${ARCH}-${ZEBRA_VERSION}.qcow2"

LOCAL_DEBS="/root/local-debs"

# check_deb <file> <package> : validate a local .deb and print its version.
check_deb() {
  local deb=$1 pkg=$2 field
  if [ ! -f "${deb}" ]; then
    echo "ERROR: ${deb} does not exist" >&2
    exit 1
  fi
  field=$(dpkg-deb -f "${deb}" Package)
  if [ "${field}" != "${pkg}" ]; then
    echo "ERROR: ${deb} is package '${field}', expected '${pkg}'" >&2
    exit 1
  fi
  field=$(dpkg-deb -f "${deb}" Architecture)
  if [ "${field}" != "${ARCH}" ] && [ "${field}" != "all" ]; then
    echo "ERROR: ${deb} is built for '${field}', expected '${ARCH}'" >&2
    exit 1
  fi
  dpkg-deb -f "${deb}" Version
}

# Options that hand the local packages to the install script, and that verify
# afterwards that exactly those packages ended up in the image.
UPLOAD_OPTS=()
VERIFY_OPTS=()
if [ -n "${ZEBRA_DEB}" ]; then
  ZEBRA_DEB_VERSION=$(check_deb "${ZEBRA_DEB}" zebra-rs)
  if [ "${ZEBRA_DEB_VERSION}" != "${ZEBRA_VERSION}" ]; then
    echo "ERROR: ${ZEBRA_DEB} is version '${ZEBRA_DEB_VERSION}', but version '${ZEBRA_VERSION}' was requested" >&2
    exit 1
  fi
  UPLOAD_OPTS+=(--upload "${ZEBRA_DEB}:${LOCAL_DEBS}/zebra-rs.deb")
fi
if [ -n "${CRADLE_DEB}" ]; then
  CRADLE_DEB_VERSION=$(check_deb "${CRADLE_DEB}" cradle-rs)
  UPLOAD_OPTS+=(--upload "${CRADLE_DEB}:${LOCAL_DEBS}/cradle-rs.deb")
  VERIFY_OPTS+=(--run-command "test \"\$(dpkg-query -W -f='\${Version}' cradle-rs)\" = '${CRADLE_DEB_VERSION}'")
fi

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"; rm -f "${TMP}" "${OUT}.part"' EXIT

echo "############################################################"
echo "##### (1/4) Download the image and make a copy for work.."
echo "############################################################"

mkdir -p ${DIR}/
SHA256=$(curl -fsSL "${BASE_URL}/SHA256SUMS" | awk -v f="*${IMG}" '$2 == f {print $1}')
if [ -z "${SHA256}" ]; then
  echo "ERROR: ${IMG} is not listed in ${BASE_URL}/SHA256SUMS" >&2
  exit 1
fi
if [ -f "${BASE}" ] && echo "${SHA256}  ${BASE}" | sha256sum --check --status; then
  echo "${BASE} is up to date, skipping download."
else
  # axel refuses to overwrite an existing file, so remove any stale download first.
  rm -f "${BASE}" "${BASE}.st"
  axel "${BASE_URL}/${IMG}" -o "${BASE}"
  echo "${SHA256}  ${BASE}" | sha256sum --check
fi
cp "${BASE}" "${TMP}"
eza -hl ${DIR}/*.qcow2

echo "############################################################"
echo "##### (2/4) Resize the image."
echo "############################################################"

qemu-img resize "${TMP}" ${RESIZE}
qemu-img info "${TMP}"

echo "############################################################"
echo "##### (3/4) Customize the image."
echo "############################################################"

# libguestfs run as root starts passt, which drops privileges to "nobody" and
# then cannot write its PID file into the root-only libguestfs temporary
# directory ("PID file open: Permission denied"), so the appliance never
# launches. Wrap passt so that it keeps running as the invoking user.
if [ "$(id -u)" -eq 0 ] && PASST=$(command -v passt); then
  mkdir "${WORK}/bin"
  printf '#!/bin/sh\nexec %s --runas 0 "$@"\n' "${PASST}" > "${WORK}/bin/passt"
  chmod 755 "${WORK}/bin/passt"
  export PATH="${WORK}/bin:${PATH}"
fi

# virt-customize writes a machine ID into the image; empty it again at the end
# so that every node cloned from this image generates its own on first boot
# (otherwise all nodes share one DHCP client ID).
virt-customize -v -x -a "${TMP}" \
  --run-command 'growpart /dev/sda 1' \
  --run-command 'resize2fs /dev/sda1' \
  --upload "${SCRIPT}:/root/zebra-rs.sh" \
  --mkdir "${LOCAL_DEBS}" \
  "${UPLOAD_OPTS[@]}" \
  --run-command "bash /root/zebra-rs.sh ${ZEBRA_VERSION} ${ARCH} ${CODENAME}" \
  --delete /root/zebra-rs.sh \
  --delete "${LOCAL_DEBS}" \
  --run-command "test \"\$(dpkg-query -W -f='\${Version}' zebra-rs)\" = '${ZEBRA_VERSION}'" \
  --run-command 'test -x /usr/bin/vty && id zebra-rs' \
  --run-command 'systemctl is-enabled zebra-rs.service copy-zebra-config.service' \
  "${VERIFY_OPTS[@]}" \
  --truncate /etc/machine-id

echo "############################################################"
echo "##### (4/4) Compress images."
echo "############################################################"

virt-sparsify --compress "${TMP}" "${OUT}.part"
mv "${OUT}.part" "${OUT}"
eza -hl ${DIR}/*.qcow2
