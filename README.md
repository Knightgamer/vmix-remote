# vMix Remote

Mobile/desktop web remote for vMix with live Preview/Program snapshots, Master Volume & Mute, Cut/Fade, Video scrub/play, and PowerPoint slide controls.

## Setup on Any Windows PC

1. Download and unzip **Nginx for Windows** anywhere (e.g. `C:\nginx` or beside this folder) — leave the Nginx folder untouched.
2. Clone this repo anywhere (e.g. `C:\Projects\vmix-remote`).
3. Optional: copy `.env.example` to `.env` and edit `NGINX_DIR`, `HTTP_PORT`, `ALLOWED_SUBNET`, etc. (`start-vmix-remote.bat` creates `.env` automatically on first run).
4. Make sure **vMix Web Controller** is enabled (default port `8088`, not Read-Only).
5. Run `start-vmix-remote.bat` and open `http://localhost:8080/` (or `http://<PC-IP>:8080/` on LAN).

Run `stop-vmix-remote.bat` to stop Nginx and the snapshot watcher and remove the temporary `snaps/` folder.
