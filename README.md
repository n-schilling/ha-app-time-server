# Time Server app for Home Assistant

[![License: Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)
![Home Assistant app](https://img.shields.io/badge/Home%20Assistant-app-41BDF5?logo=homeassistant&logoColor=white)
![Supports aarch64](https://img.shields.io/badge/aarch64-yes-green.svg)
![Supports amd64](https://img.shields.io/badge/amd64-yes-green.svg)

A Home Assistant app that runs [chrony](https://chrony-project.org/) as a local time server for your network, over NTP and, for devices that set their clock from a web server, over HTTP. Its page in Home Assistant shows the current time to the millisecond, the sync status, the upstream sources and every client with the protocol it asks over, the time of its last request, a name and a note. Two problem sensors through MQTT discovery tell Home Assistant when the server loses its upstream source or no client asks any more.

Requires Home Assistant 2026.12 or later.

## Screenshots

The page looks like Home Assistant's own settings, follows the theme in use and speaks the language of Home Assistant's interface (German or English). The data on these pictures is made up.

<img src="docs/screenshots/overview.png" alt="Overview: sync state and client summary, each leading to its view, and the request totals" width="700">

<img src="docs/screenshots/upstream.png" alt="Upstream view: upstream sources and accuracy" width="700">

<img src="docs/screenshots/clients.png" alt="Client list filtered to active clients, with requests, interval and last request" width="700">

<img src="docs/screenshots/edit.png" alt="Dialog to name a client, add a note, forget or block it" width="700">

<img src="docs/screenshots/mobile-dark.png" alt="The overview on a phone in dark mode, in German, with the menu button and the tabs as a bar at the bottom" width="260">

## Overview

```mermaid
flowchart LR
    devices["Devices in your network"] -- "NTP, port 123/udp" --> chronyd
    devices -- "HTTP, port 8080/tcp" --> http
    upstream["Upstream NTP servers"] -- NTP --> chronyd
    subgraph app["Time Server"]
        chronyd["chronyd"]
        http["HTTP time service"]
        chronyd -- "chronyc tracking every 2 s" --> http
        http -- "client log" --> web
        web["Web page<br/>(ingress)"]
        kpi["Sensor publisher"]
        store[("/data<br/>clients, totals, drift")]
        chronyd -- "chronyc every 15 s" --> web
        web <--> store
        web -- "status file" --> kpi
        chronyd -- "chronyc tracking" --> kpi
    end
    chronyd -. "optional: sets the host clock" .-> host["Host clock"]
    kpi -- "MQTT discovery + states" --> broker["MQTT broker"]
    broker --> ha["Home Assistant<br/>Sync problem<br/>Requests missing"]
    ha --> automations["Your automations"]
    web -- "Open web UI" --> ha
```

The [documentation](time_server/DOCS.md) covers the options, the page, the sensors, example automations and troubleshooting. Changes are listed in the [changelog](time_server/CHANGELOG.md).

## Installation

1. Add the repository to your Home Assistant instance:

   [![Add the repository to My Home Assistant](https://my.home-assistant.io/badges/supervisor_add_addon_repository.svg)](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2Fn-schilling%2Fha-app-time-server)

   Or add it manually: **Settings → Apps → Install app → ⋮ → Repositories**, then paste:

   ```text
   https://github.com/n-schilling/ha-app-time-server
   ```

2. Install **Time Server**, review the options and start it. The Supervisor pulls the image from the GitHub Container Registry.

## Development

The web page is a single Python module on the standard library, [`chrony_web.py`](time_server/rootfs/usr/local/lib/chrony_web.py), and so is the HTTP time service, [`time_http.py`](time_server/rootfs/usr/local/lib/time_http.py); the sensor publisher and the setup of chrony are s6 services in [`time_server/rootfs/etc/s6-overlay/s6-rc.d`](time_server/rootfs/etc/s6-overlay/s6-rc.d). The page's look comes from the stylesheet shared by these apps, [`ha.css`](time_server/rootfs/usr/local/share/ha-app/ha.css), its language from the script shared by them, [`ha-lang.js`](time_server/rootfs/usr/local/share/ha-app/ha-lang.js), and its place in Home Assistant's frame (narrow, a phone's notch, the menu button) from [`ha-frame.js`](time_server/rootfs/usr/local/share/ha-app/ha-frame.js); all three stay identical in every app. The image installs only Alpine packages, chrony among them, no Python packages; their versions come with the base image.

[`scripts/query_time_server.py`](scripts/query_time_server.py) asks a running server from outside, over NTP and HTTP.

```bash
scripts/check.sh
```

`scripts/check.sh` runs what CI runs: the changelog check, the links of the README and the documents, shellcheck, ruff, mypy (`mypy.ini`: strict, over the app's own Python code, not over tests and scripts), the coverage of the Python code (the tests of the page and the HTTP time service outside the image; its threshold is only ever raised), the image build, the tests inside the built image, the Page check, and the tests against a Mosquitto broker in Docker (`--no-broker` skips them). It needs Docker and [uv](https://docs.astral.sh/uv/); shellcheck comes from `PATH`, else from Docker; ruff from `PATH` in the version of `requirements_test.txt`, else from uv. The page check is not part of CI: run `scripts/check.sh` before a release that changes the page. CI alone runs the app configuration linter and `tests/apparmor.sh`, which needs a Linux kernel with AppArmor: it starts the image through its own init under its AppArmor profile, with `set_system_clock` off, checks that every service runs in the profile as its user and answers, and that the kernel denies nothing but `fsetid` to the setup's `install` (asked only to keep a setgid bit, which none of its folders has); a copy of the profile without `capability setuid` must make the start fail with a denial.

The Page check, `scripts/screenshots.py`, starts the built image with made-up data next to a stand-in for Home Assistant's ingress proxy (at its address 172.30.32.2, path prefix `/api/hassio_ingress/<token>/`, the page in a frame) and opens it in headless Google Chrome, else Playwright's Chromium, light, dark and at phone width, in English and German. It checks the header every app page shares, as Home Assistant's own pages draw it (the menu button, shown on a phone; the name exactly as in `config.yaml`, hidden beside the tabs; the tabs `?tab=<view>` centred in the header on a wide screen and as a bar at the bottom on a phone; stamp "As of HH:MM:SS", refresh, which moves the stamp, and the settings gear, which opens the app's configuration outside the frame), Home Assistant's part of the frame (the stand-in plays it: no kiosk mode on a wide screen; on a phone with a notch and a home bar kiosk mode, no bar of Home Assistant above the app, the header from the top and 56 px plus the notch, the bottom bar clear of the home bar, the menu button opening the sidebar), the version line, that the page takes Home Assistant's language over the browser's (a stand-in for its frontend in German, English and French around the frame, reloading once), and that there are no console errors or Content Security Policy violations. Without `--check` it also takes the screenshots in `docs/screenshots`:

```bash
uv run --with playwright==1.66.1 python scripts/screenshots.py --build
```

Releases: work on `dev`, raise `version` in `time_server/config.yaml` and add its section to the changelog. CI runs on `dev` (amd64 and aarch64 each on a runner of its own kind); once it is green, push that commit to `main`. CI does not run again there: the release workflow checks that CI passed for the commit, builds the images for both architectures and pushes them to the GitHub Container Registry, then tags the version and publishes the release with that section.

## Support

Questions, bugs and ideas: [open an issue](https://github.com/n-schilling/ha-app-time-server/issues/new/choose) in this repository. Security problems: see [SECURITY.md](SECURITY.md).

## License

[Apache License 2.0](LICENSE). Based on the [Chrony app](https://github.com/hassio-addons/app-chrony) of the Home Assistant Community Apps, MIT License; see [NOTICE](NOTICE).
