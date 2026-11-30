#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

apt_options=(-o Acquire::Retries=1 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30)
archives=/var/cache/apt/archives
downloads=$(mktemp)
trap 'rm -f -- "$downloads"' EXIT

# Use APT's signed indexes and dependency resolution for the same install plan.
apt-get "${apt_options[@]}" -o Acquire::ForceHash=SHA256 --print-uris \
  --no-install-recommends install -y "$@" |
  awk -v quote="'" '
    substr($1, 1, 1) == quote {
      uri = substr($1, 2, length($1) - 2)
      if (NF != 4 || substr($1, length($1), 1) != quote ||
          uri !~ /^https?:\/\/snapshot\.ubuntu\.com\/ubuntu\/[A-Za-z0-9.%+_~:\/-]+$/ ||
          $2 !~ /^[A-Za-z0-9.+_%:~-]+\.deb$/ || seen[$2]++ ||
          $4 !~ /^SHA256:[[:xdigit:]]+$/ || length(substr($4, 8)) != 64) {
        print "Unexpected APT archive record: " $0 > "/dev/stderr"
        exit 1
      }
      print uri, $2, $4
    }
  ' > "$downloads"

# Limit the snapshot service to two downloads at a time. Move only verified
# archives out of APT's partial directory.
# shellcheck disable=SC2016 # xargs supplies the positional arguments to sh.
xargs -r -P 2 -n 3 /bin/sh -ec '
  /usr/lib/apt/apt-helper -o Acquire::Retries=1 -o Acquire::http::Timeout=30 \
    -o Acquire::https::Timeout=30 download-file "$2" "$1/partial/$3" "$4"
  mv -- "$1/partial/$3" "$1/$3"
' apt-download "$archives" < "$downloads"

apt-get "${apt_options[@]}" --no-download --no-install-recommends install -y "$@"
