# DASH/HLS Video Uploader
This script allows you to convert a video file into fragmented MP4 segments, generate corresponding `.mpd` and `.m3u8` files, and upload them to a Cloudflare R2 bucket for the purpose of hosting your own streamable videos.

## Installation
This script deponds on `ffmpeg` and `rclone` being installed and available in PATH. (`brew install ffmpeg rclone` on macOS, or `apt install ffmpeg rclone` on Linux).

Create a `.env` in the project root by copying `.env.example`, then replace the placeholders with your own values:
```bash
cp .env.example .env
chmod 600 .env
```

Make the script executable:
```bash
chmod +x publish.sh
```

## Instructions
To run the script, simply run `./publish.sh PATH_TO_VIDEO`. 

Optional settings include:
- `--no-upload` which transcodes the video only, and does not upload it.
- `--name URL_SLUG` which lets you choose the URL slug yourself.
- `--force` which replaces a video that already exists in the bucket.

If you want to run it from any folder, symlink it onto your PATH with `ln -s "$PWD/publish.sh" /usr/local/bin/dash-video-upload` (you may need `sudo`, according to Claude, on newer Macs you may need to create the folder first with `sudo mkdir -p /usr/local/bin`).
