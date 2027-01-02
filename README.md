# VT-STREET-M2 OpenWrt 25.x port

**Сборка с [5G Modem 4.3.4](docs/vertell-5gmodem.md)** в этой ветке не включает VT Modem. Ниже описана базовая ветка проекта.

Experimental board-support tree and GitHub Actions build for the Vertell VT-STREET-M2 router.

Hardware baseline:
- MediaTek MT7621
- 128 MiB NAND, 128 MiB RAM
- MT7530 switch, one exposed Ethernet port (`lan1`)
- M.2 modem over USB
- modem variants: Fibocom L860-GL-16 and Dell/Foxconn T99W175

Current bring-up scope:
- board DTS
- exact NAND partition layout from the running vendor firmware
- Factory MAC at offset `0x28`
- reset GPIO4
- system LED GPIO13
- WAN/internet LED GPIO14
- USB power GPIO5
- SIM select GPIO16
- SIM variant GPIO3 as input
- USB drivers for CDC-ACM/CDC-NCM and QMI/option
- LuCI and basic diagnostic tools

The `vtmodem` package supplies the modem backend and LuCI interface without
ModemExpert. The current integration candidate includes:

- T99 USB detection, startup handoff, QMI networking and the LuCI protocol editor.
- Status telemetry: signal, temperature, carrier aggregation, cells, SIM identity,
  session address and DNS; Russian labels and automatic refresh.
- Multipart SMS display, send and delete controls.
- T99 mode, LTE bands, search priority and cell-lock controls with explicit
  confirmation and readback.
- Release 19 source changes: transactional QMI lifecycle, bounded AT/SMS,
  asynchronous SMS jobs, shared cached telemetry, persistent traffic totals in
  decimal GB, current rates and antenna-alignment graphs/comparisons.

## VT Modem release 27

[Руководство по переходу со сборки №66](docs/vtmodem-r27.md) covers archive
preservation **before** upgrading, serving cell lookup, CA indicators, Telegram
consent and retention, eSIM detection and CPU measurements.

The VT Modem menu now replaces the second modem UI. The release keeps
t99w175qmi and the full libqmi/LPAC stack. The T99 collector distinguishes
QMI-reported SCell activation from the AT carrier list. Only an explicit
opt-in starts the independent Telegram service. Earlier hardware reports
refer to older images. A passing build alone cannot verify radio performance
or message delivery on a physical T99W175.

See [build validation](docs/build-validation.md) for the image checks,
[the integration record](docs/web-integration-20260913.md) for historical
device results and [retired historical hotfixes](docs/historical-hotfixes.md)
for compatibility limits.
