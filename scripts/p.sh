#!/bin/sh
set -eu
URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-pfm-loader-v1/bixi-pfm-probe
SHA=2c360069bbee444c56d1953a9a775d35c032d36076cf67d0406bec5829d13aca
curl -fSL "$URL" -o /tmp/bixi-pfm-probe
echo "$SHA  /tmp/bixi-pfm-probe" | sha256sum -c -
chmod +x /tmp/bixi-pfm-probe
/tmp/bixi-pfm-probe
