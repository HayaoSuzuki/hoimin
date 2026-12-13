# Build on native x86_64 for acceptance measurements. No image publication.
ARG CREUSOT_BASE=ubuntu@sha256:0d5255be560e2d2ddcfbfda88549e9e815ef29e7cd7fc62183d5709e6e2963c6
FROM ${CREUSOT_BASE} AS prerequisites
ENV DEBIAN_FRONTEND=noninteractive CARGO_BUILD_JOBS=2 OPAMJOBS=2 OPAMREQUIRECHECKSUMS=true \
    OPAMROOT=/opt/creusot/opam-root OPAMSWITCH=/opt/creusot/opam-switch \
    CARGO_HOME=/opt/creusot/cargo CREUSOT_DATA_HOME=/opt/creusot/data \
    XDG_CONFIG_HOME=/opt/creusot/config XDG_CACHE_HOME=/opt/creusot/cache \
    PATH=/opt/creusot/rust/bin:/opt/creusot/opam-switch/bin:/opt/creusot/data/bin:${PATH} \
    LD_LIBRARY_PATH=/opt/creusot/rust/lib
ADD --chmod=0644 --checksum=sha256:f290e6acaf904a4121424ca3ebdd70652780707e28e8af999221786b86bb1975 https://curl.se/ca/cacert-2025-09-09.pem /etc/ssl/certs/ca-certificates.crt
COPY formal/creusot/install-packages.sh /tmp/install-packages.sh
# Resolve dependencies exclusively from signed snapshot indexes.
# Minimal Ubuntu images lack OpenSSL's default CA path before ca-certificates.
RUN printf 'Acquire::https::CaInfo "/etc/ssl/certs/ca-certificates.crt";\n' > /etc/apt/apt.conf.d/99hoimin-ca \
 && chmod 0755 /etc/ssl /etc/ssl/certs \
 && case "$(dpkg --print-architecture)" in \
      amd64|i386) apt_snapshot=20261129T000000Z ;; \
      *) apt_snapshot=20261117T000000Z ;; \
    esac \
 && sed -i -E \
      -e "s|http://ports.ubuntu.com/ubuntu-ports/|https://snapshot.ubuntu.com/ubuntu/$apt_snapshot/|g; s|http://archive.ubuntu.com/ubuntu/|https://snapshot.ubuntu.com/ubuntu/$apt_snapshot/|g; s|http://security.ubuntu.com/ubuntu/|https://snapshot.ubuntu.com/ubuntu/$apt_snapshot/|g" \
      -e 's/^Components:.*/Components: main universe/' \
      -e 's/(^Suites:.*) [a-z]+-backports/\1/' \
      /etc/apt/sources.list.d/ubuntu.sources \
 && /bin/bash /tmp/install-packages.sh \
      ca-certificates curl opam build-essential autoconf pkg-config \
      libgmp-dev zlib1g-dev libzip-dev libzmq3-dev git rsync unzip xz-utils time \
 && rm -f /tmp/install-packages.sh \
 && rm -rf /var/lib/apt/lists/*

COPY --from=ghcr.io/astral-sh/uv:0.13.12@sha256:9a080616fc96583cc7014041433121eec66b0e00d255a25b4d9ba81397716fbb /uv /usr/local/bin/uv
ENV UV_PYTHON_INSTALL_DIR=/opt/creusot/python UV_PYTHON_BIN_DIR=/usr/local/bin
RUN uv python install --default 3.14

FROM prerequisites AS inputs
ARG TOOLCHAIN_MANIFEST=toolchain.json
COPY formal/creusot/${TOOLCHAIN_MANIFEST} /manifest.json
# Only content needed to build tools crosses this boundary; config edits reuse tools.
RUN python3 -c 'import json,pathlib; m=json.loads(pathlib.Path("/manifest.json").read_text()); pathlib.Path("/install-inputs.json").write_text(json.dumps({"artifacts":m["artifacts"],"targets":m["targets"]},sort_keys=True))'

FROM prerequisites AS rust-components
COPY --from=inputs /install-inputs.json /recipe/formal/creusot/toolchain.json
COPY formal/creusot/install-components.sh /recipe/formal/creusot/install-components.sh
RUN /usr/bin/time -v /bin/bash /recipe/formal/creusot/install-components.sh

FROM rust-components AS ocaml
COPY formal/creusot/install-ocaml.sh /recipe/formal/creusot/install-ocaml.sh
RUN /usr/bin/time -v /bin/bash /recipe/formal/creusot/install-ocaml.sh

FROM ocaml AS why3
COPY formal/creusot/install-why3.sh /recipe/formal/creusot/install-why3.sh
RUN /usr/bin/time -v /bin/bash /recipe/formal/creusot/install-why3.sh

FROM why3 AS tools
COPY formal/creusot/install.sh /recipe/formal/creusot/install.sh
RUN /usr/bin/time -v /bin/bash /recipe/formal/creusot/install.sh

FROM tools AS verification
ENV PATH=/opt/creusot/rust/bin:/opt/creusot/opam-switch/_opam/bin:/opt/creusot/data/bin:${PATH}
ARG TOOLCHAIN_MANIFEST=toolchain.json
COPY formal/creusot /recipe/formal/creusot
COPY formal/creusot/${TOOLCHAIN_MANIFEST} /recipe/formal/creusot/toolchain.json
COPY tools/creusot_environment.py /recipe/tools/creusot_environment.py
RUN /usr/bin/time -v /bin/bash /recipe/formal/creusot/configure.sh
WORKDIR /workspace
CMD ["python3", "/recipe/tools/creusot_environment.py", "check-installation", "--manifest", "/recipe/formal/creusot/toolchain.json"]
