# Mosaic worker: PowerShell 7 runtime of the generator and the scheduler.
# Python 3 is only used by Mail-Transport.ps1 for direct SMTP sending.
# The code and the data are NOT in the image: the Mosaic folder is mounted on /opt/mosaic.
FROM mcr.microsoft.com/powershell:7.5-ubuntu-24.04

RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 tzdata ca-certificates \
 && rm -rf /var/lib/apt/lists/*

ENV MOSAIC_DIR=/opt/mosaic \
    MOSAIC_LOG_FILE=/var/log/mosaic/newsletter.log \
    PWSH=/usr/bin/pwsh \
    POWERSHELL_TELEMETRY_OPTOUT=1

WORKDIR /opt/mosaic
CMD ["pwsh", "-NoProfile", "-File", "/opt/mosaic/tools/Start-MosaicWorker.ps1"]
