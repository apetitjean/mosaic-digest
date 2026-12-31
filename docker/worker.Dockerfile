# Mosaic worker: PowerShell 7 runtime of the generator and the scheduler.
# Python 3 is only used by lib/Mosaic.Mail.ps1 for direct SMTP sending.
# The code and the data are NOT in the image: the Mosaic folder is mounted on /opt/mosaic.
# Stages: powershell (download and check), base (everything the worker needs), test (base + Pester),
# runtime (the default image, without Pester).

# PowerShell comes from its GitHub release, not from mcr.microsoft.com/powershell: those images are no longer
# updated (the 7.5 one is PowerShell 7.5.0 of January 2025, x64 only) and there is none for 7.6.
# To update it, change the version AND both checksums ("SHA256 Hashes" at the end of the release notes:
# https://github.com/PowerShell/PowerShell/releases). 7.6 is an LTS version, supported until 2028-11-14.
FROM ubuntu:24.04 AS powershell
ARG PS_VERSION=7.6.11
ARG PS_SHA256_X64=8c0150127a24e1d2058b725d205fde9c64217934f9ff7bb1b5e14ccc68a2d798
ARG PS_SHA256_ARM64=92e565d57588b625d3f086b94101bc5b1250cc22d07f50b02b1f7313fee7ebb0
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*
RUN set -eu; \
    case "$(dpkg --print-architecture)" in \
      amd64) arch=x64;   sha256="$PS_SHA256_X64" ;; \
      arm64) arch=arm64; sha256="$PS_SHA256_ARM64" ;; \
      *) echo "Unsupported architecture: $(dpkg --print-architecture) (x64 and arm64 only)" >&2; exit 1 ;; \
    esac; \
    curl -fsSL --retry 3 -o /tmp/powershell.tar.gz \
      "https://github.com/PowerShell/PowerShell/releases/download/v${PS_VERSION}/powershell-${PS_VERSION}-linux-${arch}.tar.gz"; \
    echo "${sha256}  /tmp/powershell.tar.gz" | sha256sum -c -; \
    mkdir -p /opt/microsoft/powershell/7; \
    tar -xzf /tmp/powershell.tar.gz -C /opt/microsoft/powershell/7 --no-same-owner; \
    chmod 755 /opt/microsoft/powershell/7/pwsh

FROM ubuntu:24.04 AS base

# lib*: libraries that .NET 10 and PowerShell need on Ubuntu 24.04
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 tzdata ca-certificates locales \
      libc6 libgcc-s1 libgssapi-krb5-2 libicu74 libssl3t64 libstdc++6 \
 && locale-gen en_US.UTF-8 \
 && rm -rf /var/lib/apt/lists/*

COPY --from=powershell /opt/microsoft/powershell/7 /opt/microsoft/powershell/7
RUN ln -s /opt/microsoft/powershell/7/pwsh /usr/bin/pwsh

ENV LANG=en_US.UTF-8 \
    LC_ALL=en_US.UTF-8 \
    MOSAIC_DIR=/opt/mosaic \
    MOSAIC_LOG_FILE=/var/log/mosaic/newsletter.log \
    PWSH=/usr/bin/pwsh \
    POWERSHELL_TELEMETRY_OPTOUT=1

WORKDIR /opt/mosaic
CMD ["pwsh", "-NoProfile", "-File", "/opt/mosaic/tools/Start-MosaicWorker.ps1"]

# Tests only (service worker-test of docker-compose.yml, profile "test"):
#   docker compose run --rm worker-test pwsh tests/Invoke-Tests.ps1 -Suite Unit
# Same Pester version as $PesterVersion in tests/Invoke-Tests.ps1 and PESTER_VERSION in the CI.
FROM base AS test
ARG PESTER_VERSION=6.3.0
RUN pwsh -NoProfile -Command "Install-PSResource -Name Pester -Version ${PESTER_VERSION} -Repository PSGallery -Scope AllUsers -TrustRepository -ErrorAction Stop"

# Default image (last stage), used by the worker service: no test tool in it.
FROM base AS runtime
