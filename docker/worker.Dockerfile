# Mosaic worker: PowerShell 7 runtime of the generator and the scheduler.
# Python 3 is only used by lib/Mosaic.Mail.ps1 for direct SMTP sending.
# The code and the data are NOT in the image: the Mosaic folder is mounted on /opt/mosaic.
# Stages: base (everything the worker needs), test (base + Pester), runtime (the default image, without Pester).
FROM mcr.microsoft.com/powershell:7.5-ubuntu-24.04 AS base

RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 tzdata ca-certificates \
 && rm -rf /var/lib/apt/lists/*

ENV MOSAIC_DIR=/opt/mosaic \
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
