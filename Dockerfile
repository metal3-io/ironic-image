ARG BASE_IMAGE=quay.io/centos/centos:stream9-minimal
# Optional override; python-config.sh derives the default from the selected base.
ARG PYTHON_VERSION
ARG IPXE_BINARIES_IMAGE=quay.io/metal3-io/ipxe-binaries@sha256:83462d6bbe52d95aa5c353ff0035b35e26f376f8fd104264660835794082cfa7 # iPXE commit d0ea2b1bb8f78b219f74424d435b92ff8aa0ea8d
# iPXE binary source: "prebuilt" (default, uses the pinned IPXE_BINARIES_IMAGE)
# or "source" (builds iPXE in-image using build-ipxe.sh with the options below).
ARG IPXE_SOURCE=prebuilt
# Only used when IPXE_SOURCE=source:
ARG IPXE_COMMIT_HASH=d0ea2b1bb8f78b219f74424d435b92ff8aa0ea8d
ARG IPXE_ENABLE_TLS=false
ARG IPXE_CERT_FILE=/certs/ipxe/tls.crt
ARG IPXE_KEY_FILE=/certs/ipxe/tls.key

# Python tooling versions - update these regularly
ARG PIP_VERSION=26.3.1
ARG SETUPTOOLS_VERSION=84.2.1

ARG OPENSTACK_REQUIREMENTS_SOURCE=b3fc34903af6a6dfe0d5d0c977a1d15df9316d41 # master

FROM $BASE_IMAGE AS ironic-builder

WORKDIR /tmp

COPY prepare-efi.sh /bin/

RUN --mount=type=cache,target=/var/cache/dnf,sharing=locked <<EORUN
set -euxo pipefail

# The minimal base image only has microdnf, install dnf first
microdnf install -y dnf
printf "[main]\ngpgcheck=1\ninstall_weak_deps=0\ntsflags=nodocs\nkeepcache=1\n" > /etc/dnf/dnf.conf

prepare-efi.sh centos
EORUN

FROM $IPXE_BINARIES_IMAGE AS ipxe-prebuilt

FROM $BASE_IMAGE AS ipxe-source
WORKDIR /tmp
ARG TARGETARCH
ARG IPXE_COMMIT_HASH
ARG IPXE_ENABLE_TLS
ARG IPXE_CERT_FILE
ARG IPXE_KEY_FILE
ENV TARGETARCH=${TARGETARCH} \
    IPXE_COMMIT_HASH=${IPXE_COMMIT_HASH} \
    IPXE_ENABLE_TLS=${IPXE_ENABLE_TLS} \
    IPXE_CERT_FILE=${IPXE_CERT_FILE} \
    IPXE_KEY_FILE=${IPXE_KEY_FILE}
COPY prepare-ipxe.sh build-ipxe.sh /bin/
RUN --mount=type=secret,id=ipxe_cert,target=${IPXE_CERT_FILE} \
    --mount=type=secret,id=ipxe_key,target=${IPXE_KEY_FILE} \
    prepare-ipxe.sh && build-ipxe.sh && \
    mkdir -p /ipxe && \
    cp /tmp/ipxe/out/undionly.kpxe \
        /tmp/ipxe/out/snponly-x86_64.efi \
        /tmp/ipxe/out/snponly-arm64.efi /ipxe/

FROM ipxe-${IPXE_SOURCE} AS ipxe-binaries

## Shared Python build toolchain for wheel builders
FROM $BASE_IMAGE AS python-build-base
ARG PYTHON_VERSION
COPY scripts/python-config.sh /bin/

RUN --mount=type=cache,sharing=locked,target=/var/cache/dnf <<EORUN
set -euxo pipefail
. /bin/python-config.sh
rm -f /etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-SIG-Extras /etc/pki/rpm-gpg/RPM-GPG-KEY-centosofficial-PQC
# Find keys; if the list is empty, fail the build immediately
KEYS=$(find /etc/pki/rpm-gpg/ -name "RPM-GPG-KEY-cento*")
if [ -z "$KEYS" ]; then echo "ERROR: No CentOS GPG keys found in /etc/pki/rpm-gpg/"; exit 1; fi
echo "$KEYS" | xargs rpm --import
printf "[main]\ngpgcheck=1\ninstall_weak_deps=0\ntsflags=nodocs\nkeepcache=1\n" > /etc/dnf/dnf.conf
if [[ "${PYTHON_VERSION}" == "3.14" ]]; then
    # The Python 3.14 setuptools RPM is provided by CRB on CentOS Stream 10.
    microdnf install -y dnf dnf-plugins-core
    dnf config-manager --set-enabled crb
fi
microdnf install -y \
    gcc \
    "python${PYTHON_VERSION}-devel" \
    "python${PYTHON_VERSION}-pip" \
    "python${PYTHON_VERSION}-setuptools"
EORUN

## Build Python wheels for dependencies
FROM python-build-base AS deps-wheel-builder

# Re-declare the override so build-wheels.sh uses the same interpreter as the
# base stage.
ARG PYTHON_VERSION
ARG UPPER_CONSTRAINTS_FILE=upper-constraints.txt
ARG OPENSTACK_REQUIREMENTS_SOURCE
ARG PIP_VERSION
ARG SETUPTOOLS_VERSION

ENV UPPER_CONSTRAINTS_FILE=${UPPER_CONSTRAINTS_FILE} \
    OPENSTACK_REQUIREMENTS_SOURCE=${OPENSTACK_REQUIREMENTS_SOURCE} \
    PIP_VERSION=${PIP_VERSION} \
    SETUPTOOLS_VERSION=${SETUPTOOLS_VERSION}

COPY ${UPPER_CONSTRAINTS_FILE} ironic-deps-list /tmp/
COPY build-wheels.sh /bin/

RUN IRONIC_PKG_LIST=/tmp/ironic-deps-list /bin/build-wheels.sh

## Build Ironic and Sushy wheels
FROM python-build-base AS ironic-wheel-builder

# Re-declare the override so build-wheels.sh uses the same interpreter as the
# base stage.
ARG PYTHON_VERSION
ARG UPPER_CONSTRAINTS_FILE=upper-constraints.txt
ARG IRONIC_SOURCE=c4454da88b3d214912701fa3886c624223221dcd # master
ARG OPENSTACK_REQUIREMENTS_SOURCE
ARG SUSHY_SOURCE
ARG NGS_SOURCE=8518a0e5cb4026e175339298df8ecb1ef1d99b72 # master
ARG INSTALL_NGS=true
ARG PIP_VERSION
ARG SETUPTOOLS_VERSION

ENV IRONIC_SOURCE=${IRONIC_SOURCE} \
    SUSHY_SOURCE=${SUSHY_SOURCE} \
    NGS_SOURCE=${NGS_SOURCE} \
    INSTALL_NGS=${INSTALL_NGS} \
    UPPER_CONSTRAINTS_FILE=${UPPER_CONSTRAINTS_FILE} \
    OPENSTACK_REQUIREMENTS_SOURCE=${OPENSTACK_REQUIREMENTS_SOURCE} \
    PIP_VERSION=${PIP_VERSION} \
    SETUPTOOLS_VERSION=${SETUPTOOLS_VERSION}

RUN --mount=type=cache,sharing=locked,target=/var/cache/dnf \
    microdnf install -y git-core

COPY sources /sources/
COPY ${UPPER_CONSTRAINTS_FILE} ironic-packages-list /tmp/
COPY build-wheels.sh /bin/

RUN /bin/build-wheels.sh

# build actual image
FROM $BASE_IMAGE

# Re-declare ARGs for this stage
ARG IRONIC_VERSION_LABEL=unknown
ARG NGS_VERSION_LABEL=unknown
ARG PYTHON_VERSION
ARG PIP_VERSION
ARG SETUPTOOLS_VERSION
ENV PIP_VERSION=${PIP_VERSION} \
    SETUPTOOLS_VERSION=${SETUPTOOLS_VERSION}

# image.version and image.revision will be set by automation during build
LABEL org.opencontainers.image.authors="metal3-dev@googlegroups.com"
LABEL org.opencontainers.image.description="Container image to run OpenStack Ironic as part of Metal³"
LABEL org.opencontainers.image.documentation="https://book.metal3.io/ironic/introduction"
LABEL org.opencontainers.image.licenses="Apache License 2.0"
LABEL org.opencontainers.image.title="Metal3 Ironic Container"
LABEL org.opencontainers.image.url="https://github.com/metal3-io/ironic-image"
LABEL org.opencontainers.image.vendor="Metal3-io"
# Version of key components installed into the image
LABEL io.metal3.ironic.version="${IRONIC_VERSION_LABEL}"
LABEL io.metal3.networking-generic-switch.version="${NGS_VERSION_LABEL}"

ARG TARGETARCH

ARG PKGS_LIST=main-packages-list.txt
ARG ARCH_PKGS_LIST=main-packages-list-${TARGETARCH}.txt
ARG EXTRA_PKGS_LIST
ARG PATCH_LIST
ARG DNSMASQ_DATA_DIR=/data/dnsmasq

COPY ${PKGS_LIST} ${ARCH_PKGS_LIST} ${EXTRA_PKGS_LIST:-$PKGS_LIST} ${PATCH_LIST:-$PKGS_LIST} /tmp/
COPY ironic-config/ /tmp/ironic-config/
COPY prepare-image.sh patch-image.sh configure-nonroot.sh scripts/ /bin/

# Install Python packages from pre-built wheels (mounted from both wheel-builder stages)
RUN --mount=type=cache,target=/var/cache/dnf,sharing=locked \
    --mount=from=deps-wheel-builder,source=/wheels,target=/deps-wheels \
    --mount=from=ironic-wheel-builder,source=/wheels,target=/ironic-wheels \
    prepare-image.sh && \
     rm -f /bin/prepare-image.sh

# IRONIC #
COPY --from=ipxe-binaries /ipxe/undionly.kpxe /ipxe/snponly-x86_64.efi /ipxe/snponly-arm64.efi /tftpboot/
COPY --from=ironic-builder /tmp/uefi_esp*.img /templates/

# Database, ironic-config distribution, and non-root user configuration
# Config files are placed here (after prepare-image.sh) because it removes
# /etc/httpd/conf.modules.d/*.conf during package setup.
RUN <<EORUN
set -euxo pipefail
cp /tmp/ironic-config/inspector.ipxe.j2 /tmp/ironic-config/httpd-ironic-api.conf.j2 \
   /tmp/ironic-config/ipxe_config.template /tmp/ironic-config/dnsmasq.conf.j2 \
   /templates/
mkdir -p /etc/ironic
cp /tmp/ironic-config/ironic.conf.j2 /etc/ironic/
cp /tmp/ironic-config/ironic-networking.conf.j2 /etc/ironic/
cp /tmp/ironic-config/httpd.conf.j2 /etc/httpd/conf/
cp /tmp/ironic-config/httpd-modules.conf /etc/httpd/conf.modules.d/
cp /tmp/ironic-config/apache2-vmedia.conf.j2 /templates/httpd-vmedia.conf.j2
cp /tmp/ironic-config/apache2-ipxe.conf.j2 /templates/httpd-ipxe.conf.j2
rm -rf /tmp/ironic-config
mkdir -p /var/lib/ironic
sqlite3 /var/lib/ironic/ironic.sqlite "pragma journal_mode=wal"
microdnf remove -y sqlite
microdnf clean all
rm -rf /var/cache/{yum,dnf}/*
configure-nonroot.sh
rm -f /bin/configure-nonroot.sh
EORUN
