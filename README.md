# vMix Remote

Mobile/desktop web remote for vMix with live Preview/Program snapshots, resized per-input thumbnails (Grid & List views), Master Volume & Mute, Cut/Fade, Video scrub/play, PowerPoint slide controls, and locally managed vMix automation scripts (`scripts/*.ps1`).

## Setup on Any Windows PC

1. Download and unzip **Nginx for Windows** anywhere (e.g. `Downloads`, `Desktop`, `C:\nginx`, or beside this folder) — leave the Nginx folder untouched.
2. Clone this repo anywhere (e.g. `C:\Projects\vmix-remote`).
3. Optional: copy `.env.example` to `.env` and edit `NGINX_DIR`, `HTTP_PORT`, `ALLOWED_SUBNET`, etc. (`start-vmix-remote.bat` creates `.env` automatically on first run).
4. Make sure **vMix Web Controller** is enabled (default port `8088`, not Read-Only).
5. Run `start-vmix-remote.bat` and open `http://localhost:8080/` (or `http://<PC-IP>:8080/` on LAN).

## Scripts (`scripts/`)

Drop any `.ps1` automation script into `scripts/` (e.g. `scripts/GlobalVideoEndDetector.ps1`). Click the **`>_`** button in the top bar of vMix Remote to toggle scripts On/Off, run **All On** / **Stop All**, and inspect live script logs. Each script receives `-VmixApi "http://<VMIX_HOST>:<VMIX_PORT>/api/"` and optional `# Description: ...` on its top comment line.

Run `stop-vmix-remote.bat` to stop Nginx, the snapshot watcher, and all running local scripts, and remove the temporary `snaps/` folder.
