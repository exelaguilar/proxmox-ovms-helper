# Changelog

## 1.6.0

Looks and interaction now follow the Community Scripts style more closely. How OVMS is installed and checked is unchanged.

- ASCII-art banner, with the helper version, OS and GPU underneath.
- One line per step. A spinner runs while the step works, and a ✔️ line replaces it when it's done; failures show ✖️ in red and warnings 💡. Command output (apt, the OVMS download, `pct`, the health check) goes to `/tmp/ovms-helper-<time>.log`. When a step fails, the last 25 lines of that log are printed, along with the log's path. `VERBOSE=yes` shows everything live instead.
- The first dialog is an options menu (Default Install / Advanced Install / Exit Script) instead of a yes/no question.
- The chosen settings are listed with an icon per line before the "CONFIRM SETTINGS" dialog, whose buttons are now Create LXC and Cancel.
- The update and repair dialogs have Update/Repair and Cancel buttons. The repair dialog scrolls, so long model IDs aren't cut off. Cancelling prints "User exited script".
- The closing summary now leads with 🚀 and the API URL, then the model name, container, root password and the useful commands.
- `--check` uses the same ✔️/💡 lines, plus 🔹 for information.

## 1.5.1

Fixes from a review of 1.5.0.

- The service now reads `OVMS_MODEL_ID`/`OVMS_MODEL_NAME` from `ovms.env` at every start, instead of having them written into `ExecStart` by `--repair`. Before, editing the file and running `ovms-helper pull` downloaded the new model but restarted the old one, and `update` then failed its health check against the new name.
- The start check (`ovms-validate-device`) also validates the model values. It refuses extra OVMS arguments that the helper manages or that could load another model or graph behind `--target_device GPU` (`--model_path`, `--config_path`). `--repair` refuses them before taking its snapshot.
- The host side no longer runs the container's `ovms.env` as a shell script. `--check` and `--repair` read it as text. They accept only assignments that systemd and Bash (which the container's pull and health-check scripts use) read the same way:
  - optional indentation
  - `KEY=value` with no spaces around `=`
  - a plain, double-quoted or single-quoted value

  A line that names a model or argument key in any other form stops the repair before its snapshot. Examples: `export OVMS_MODEL_ID=...`, `OVMS_MODEL_NAME = x`, or a Windows line ending. A file in which any value spans several lines, or a line ends in a `\` continuation, also stops the repair, because text inside such a value could look like a model setting. Before, such a line read as "unset" and the repair fell back to the 4B. Scripts inside the container still source the file as container root, which only matters if someone untrusted can write to it.
- The start check refuses `OVMS_EXTRA_ARGS` that contain quotes, backslashes, tabs or line breaks. systemd removes quoting when it splits the value, so the start check only allows characters where the arguments it checks are exactly the ones OVMS receives. `--check` validates the container ID and confirms it is running before reading anything, and reports the configured model. If the file can't be read, `--repair` stops instead of falling back to the 4B defaults.
- `ovms-warmup` polls for the model every 0.5 s (was 5 s). It retries the text and image requests separately, so one failing no longer skips the other. One 30-minute budget now covers waiting for the model and every retry. A wall-clock alarm ends the warm-up when the budget runs out, even in the middle of a slow response, so it can't hold up startup longer than that.
- OVMS's port is open during the warm-up. A client that sends a request after the model loads but before the warm-up's first request can still get the bad first result. A slow or failing warm-up request makes that window longer. 1.5.0's changelog overstated the protection.
- `--repair` also backs up `/etc/ovms/render.gid` and `/etc/ovms/runtime-versions.txt`.
- The Proxmox `--dev` feature check no longer risks a false failure from SIGPIPE under `pipefail`.
- Docs: clients use the served model name from `ovms.env` (4B is only the default). Added how to free the previous model's disk space.

## 1.5.0

- OVMS 2026.5.0 (was 2026.4.0). From 2026.5, OVMS ships one Ubuntu 24.04 package (`ovms_ubuntu24.tar.gz`) instead of separate `python_on`/`python_off` archives. It still includes `lib/python`, so the service layout is unchanged. The archive's SHA256 is pinned as before.
- Why: on 2026.4.0, Gemma 4 vision models returned garbled text on an Intel Arc iGPU (Core Ultra 9 285H; E4B and 26B-A4B). On 2026.5.0, Gemma 4 E4B answers normally.
- New `ovms-warmup`, run by `ovms.service` right after start (`ExecStartPost`, never fails the unit). On 2026.5.0 with an Intel GPU, the first request after OVMS starts comes back wrong. Prefix caching then reuses that bad result for later requests that start with the same text, so a repeated prompt (a Frigate or Home Assistant prompt, or the health check's) could stay wrong until the cache moved on. The warm-up sends one text and one image request once the model is listed, so clients never get the first request. Before this, `--repair` failed its health check on 2026.5.0. With it, the check passes. Seen on Qwen3-VL-4B; Qwen3-VL-8B also gave a wrong first answer.
- The model is now a setting. `--repair` and `--check` use `OVMS_MODEL_ID`/`OVMS_MODEL_NAME` from the container's `/etc/ovms/ovms.env` instead of resetting to Qwen3-VL-4B. New installs still default to Qwen3-VL-4B. See "Changing the model" in INSTALL.md.
- Existing containers: download this release and run `--repair <CTID>`, which takes a snapshot first. The previous OVMS tree stays in `/opt/ovms.prev`.

## 1.4.1

- The Ubuntu 24.04 LXC template is now matched only by `_amd64.tar.(zst|gz|xz)`. The Proxmox catalog has started listing arm64 templates next to amd64 ones (seen for Debian 13), and `sort -V` could have picked an arm64 Ubuntu template once one appears, creating an arm64 container on an amd64 host. The error message now says the helper is looking for an amd64 template.

## 1.4.0

Fixes from a repository audit and a read-only check of a live v1.2.0 container.

### GPU-only enforcement
- The service runs `ovms-validate-device` before starting. It refuses anything other than `GPU` or `GPU.<n>`, so an empty, `CPU`, or `AUTO` value can no longer start OVMS on CPU.
- The health check fails if `clinfo` cannot see the Intel GPU as the `ovms` user. It also confirms that the running OVMS process was started with `--target_device GPU` and holds a `/dev/dri/renderD*` node.
- The model name is read from `/etc/ovms/ovms.env`, and `/v1/models` is parsed as JSON instead of matched with `grep`.

### Existing containers
- New `--check <CTID>`: a read-only report of the helper version, CPU-fallback leftovers, device, GPU mapping, service state, endpoint, disk, snapshots, and SSH.
- New `--update <CTID>`: takes a snapshot, then runs the in-container update. It refuses to run on containers that still have v1.2.x CPU-fallback scripts.
- `--repair` now takes a snapshot first and backs up each replaced file to `/var/backups/ovms-helper/<timestamp>/`. It detects extra OVMS arguments (such as `--allowed_media_domains`), including those in hand-edited `ExecStart` lines from older versions, and shows them in an editable prompt. The confirmed value is stored in `OVMS_EXTRA_ARGS`. The repair dialog also says that the Intel runtime is upgraded.
- `--repair` reuses the container's existing `devN` render mapping instead of always writing `dev0`. It restarts the container only when the mapping or features change.
- OVMS is extracted to a staging directory and swapped into `/opt/ovms`, so files from two versions never mix. The previous tree is kept as `/opt/ovms.prev`.
- Proxmox notes written by the helper are updated to the new version. Notes you wrote yourself are left alone.

### Fresh installs
- The model is downloaded by a separate `ovms --pull` step (`/usr/local/sbin/ovms-pull-model`, also available as `ovms-helper pull`) before the service first starts. The download is visible, retried, and resumable.
- Documents an open, intermittent OVMS 2026.4.0 startup abort (`free(): invalid next size`) seen on a fresh test container. The health check catches it, and setup stops without switching to CPU. See GPU-TROUBLESHOOTING.md.
- Detects the Intel render node by PCI vendor instead of assuming `renderD128`.
- Waits for container DNS/network before running `apt-get`.
- Advanced Setup adds a static IPv4 address and gateway, a VLAN tag, and allowed image-URL domains.
- The root password is set over stdin rather than on the `pct create` command line.
- Errors no longer claim a container was "left in place" when none was created. Failures inside the container now report the failing line and command.
- `numpy` is pinned. Intel runtime package versions are recorded in `/etc/ovms/runtime-versions.txt`.

### Service and update
- `--check` exits 1 when any item needs attention. Host commands run with `LC_ALL=C.UTF-8`, which avoids setlocale warnings inside the guest.
- `RestartSec=30` with a start limit (10 starts in 15 minutes) replaces an endless 5-second restart loop.
- `update` checks for 2 GiB free, keeps existing config files on package upgrades (`--force-confold`), stops OVMS only after `apt-get update` succeeds, and reminds you that OVMS itself is not updated.

### Documentation
- Covers the new modes and the migration path from v1.2.x, and corrects the SSH wording (the Ubuntu template runs `sshd`).
- Explains that `update` does not update OVMS, describes `OVMS_EXTRA_ARGS` and `--allowed_media_domains`, and recommends downloading the script from a release tag.
- The GPU is now described as "Intel Arrow Lake" rather than "Arrow Lake-P".

## 1.3.0
- Switched to the `VLM` pipeline on GPU and removed the CPU fallback.

## 1.2.0
- Added repair mode, an ownership marker, the in-container `update`, and a health-tested CPU fallback (removed in 1.3.0).
