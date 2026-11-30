#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

apt_options=(-o Acquire::Retries=1 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30)
archives=/var/cache/apt/archives
downloads=$(mktemp)
trap 'rm -f -- "$downloads"' EXIT

refresh_snapshot_indexes() {
  local delay
  for delay in 0 4 12; do
    sleep "$delay"
    if apt-get "${apt_options[@]}" -o APT::Update::Error-Mode=any update; then
      return 0
    fi
  done
  return 1
}

# Use APT's signed indexes and dependency resolution for the same install plan.
refresh_snapshot_indexes
apt-get "${apt_options[@]}" -o Acquire::ForceHash=SHA256 --print-uris \
  --no-install-recommends install -y "$@" |
  awk -v quote="'" '
    substr($1, 1, 1) == quote {
      uri = substr($1, 2, length($1) - 2)
      pool_path = uri
      if (NF != 4 || substr($1, length($1), 1) != quote ||
          sub(/^https?:\/\/snapshot\.ubuntu\.com\/ubuntu\/[0-9]+T[0-9]+Z\/pool\//, "", pool_path) != 1 ||
          pool_path !~ /^[a-z]+\/[a-z0-9]+\/[a-z0-9][a-z0-9+.-]*\/[A-Za-z0-9][A-Za-z0-9.%+_~:-]*\.deb$/ ||
          $2 !~ /^[A-Za-z0-9.+_%:~-]+\.deb$/ || seen[$2]++ ||
          $4 !~ /^SHA256:[[:xdigit:]]+$/ || length(substr($4, 8)) != 64) {
        print "Unexpected APT archive record: " $0 > "/dev/stderr"
        exit 1
      }
      print uri, pool_path, $2, $4
    }
  ' > "$downloads"

case "$(dpkg --print-architecture)" in
  amd64|i386)
    archive_pool=https://archive.ubuntu.com/ubuntu/pool
    HOIMIN_APT_ALTERNATE_SNAPSHOT=20261130T000000Z ;;
  *)
    archive_pool=https://ports.ubuntu.com/ubuntu-ports/pool
    HOIMIN_APT_ALTERNATE_SNAPSHOT=20261118T000000Z ;;
esac
export HOIMIN_APT_ALTERNATE_SNAPSHOT

# Use the archive for transport when it still has the snapshot's exact bytes.
# Keep every route under the same two-worker limit and use the signed digest.
# Separate partial files keep failed transfers out of the other routes.
# shellcheck disable=SC2016 # xargs supplies the positional arguments to sh.
xargs -r -P 2 -n 4 /bin/sh -ec '
  partial="$1/partial/$5"
  digest=$6
  if /usr/lib/apt/apt-helper -o Acquire::Retries=0 -o Acquire::https::Timeout=8 \
      download-file "$2/$4" "$partial.archive" "$digest"; then
    mv -- "$partial.archive" "$1/$5"
  else
    rm -f -- "$partial.archive"
    snapshot_uri="https://${3#*://}"
    for delay in 0 2 4; do
      sleep "$delay"
      if /usr/lib/apt/apt-helper -o Acquire::Retries=0 -o Acquire::https::Timeout=30 \
          download-file "$snapshot_uri" "$partial.snapshot" "$digest"; then
        mv -- "$partial.snapshot" "$1/$5"
        exit 0
      fi
    done
    # Try the same pool file once through an adjacent snapshot timestamp.
    alternate="https://snapshot.ubuntu.com/ubuntu/$HOIMIN_APT_ALTERNATE_SNAPSHOT/pool/$4"
    /usr/lib/apt/apt-helper -o Acquire::Retries=0 -o Acquire::https::Timeout=30 \
      download-file "$alternate" "$partial.alternate" "$digest"
    mv -- "$partial.alternate" "$1/$5"
  fi
' apt-download "$archives" "$archive_pool" < "$downloads"

apt-get "${apt_options[@]}" --no-download --no-install-recommends install -y "$@"
