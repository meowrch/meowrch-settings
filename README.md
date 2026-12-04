# meowrch-settings
This repository contains a set of system configurations.
Some of them are inspired by CachyOS.

These settings are designed to improve system performance, speed, and resource management.

# More about optimizations

## Udev Rules: Device Event Automation
Udev rules automatically apply system configurations upon device detection or state changes.
* **Audio Power Management**: `/usr/lib/udev/meowrch-audio-pm-ctl` disables `snd-hda-intel` power saving while the machine runs on AC power to mitigate audio crackling, and restores the previous value on battery. It reacts to AC adapter events only (`POWER_SUPPLY_TYPE=Mains`), so a USB-C power source or battery event no longer turns power saving back on while on AC.
* **ZRAM Swap Optimization**: Configures ZRAM to prefer anonymous page compression (`vm.swappiness=150`) and disables Zswap for efficient RAM-based swap.
* **Device Permissions**: Sets `rtc0` and `hpet` device group to "audio" for proper application access.
* **SATA Performance**: Configures SATA host link power management to `max_performance`.
* **I/O Scheduler Assignment**: Dynamically assigns optimal I/O schedulers: `bfq` for HDDs, `mq-deadline` for SATA SSDs, and `kyber` for NVMe SSDs. The boot script leaves these alone, so they also apply to disks plugged in later.
* **Writeback Limits for Slow Disks**: Caps the dirty page cache per device (256 MB for removable disks, HDDs and SD/eMMC, 16 MB for USB) so a copy to slow media does not stall `sync`, unmount or suspend.
* **HDD Performance Tuning**: Applies `hdparm` settings (`-B 254 -S 0`) to internal rotational SATA disks. USB-bridged drives are skipped, because `hdparm` can block for tens of seconds on them.
* **NVIDIA Runtime Power Management**: Enables/disables NVIDIA GPU runtime power management on driver bind/unbind events.
* **CPU DMA Latency Access**: Sets permissions for the `cpu_dma_latency` device.
* **Wireless Regulatory Domain**: Sets the Wi-Fi regulatory domain whenever a Wi-Fi device appears, derived from the timezone (or from `COUNTRY=` in `/etc/iw-regdomain`).

## Sysctl: Kernel Runtime Configuration
Sysctl parameters modify kernel behavior at runtime for system-wide performance and stability.
They live in `/etc/sysctl.d/70-meowrch-settings.conf`, so anything in `/etc/sysctl.d/99-*.conf` overrides them.
* **Memory & I/O Management**: Adjusts `vm.swappiness`, `vm.vfs_cache_pressure`, `vm.dirty_ratio` and `vm.dirty_background_ratio` for balanced memory usage and efficient disk I/O. Sets `vm.page-cluster` to 0, which is optimal for ZRAM.
* **System Stability & Security**: Disables `kernel.nmi_watchdog`, enables `kernel.unprivileged_userns_clone`, restricts `kernel.kptr_restrict`, and enables the full SysRq key (`kernel.sysrq=1`) so a hung system can be synced and rebooted safely with REISUB.
* **Logging & Network**: Configures `kernel.printk` to hide messages from console, increases `net.core.netdev_max_backlog`, and sets `fs.file-max`.

## Modprobe: Kernel Module Parameters
Modprobe configurations control module loading and behavior for hardware-specific optimizations.
* **AMD GPU Driver Enforcement**: Forces `amdgpu` driver for GCN 1.0+ and 2.x GPUs, blacklisting `radeon`.
* **Watchdog Module Blacklist**: Prevents loading of Intel TCO, AMD SP5100 and ACPI WDAT watchdog timers.
* **NVIDIA Driver Optimizations**: 
  * `NVreg_InitializeSystemMemoryAllocations=0` (disables memory clearing for GPU)
  * `NVreg_DynamicPowerManagement` is deliberately not set: forcing it on every system caused GPU lockups on desktop Turing cards, and the driver enables runtime power management on its own on Ampere and newer notebooks. On a Turing notebook it can be brought back by adding `options nvidia NVreg_DynamicPowerManagement=0x02` to a file in `/etc/modprobe.d/`.

## Systemd: Service & System Management
Systemd unit and configuration files for streamlined boot, resource management, and service control.
* **Journal Log Limits**: Sets `journald` size limit to 50MB.
* **Service Timeouts**: Sets `DefaultTimeoutStopSec` (10s) for system and user services, so a stuck user service no longer holds up logout or shutdown for the default 90s. The start timeout is left at the systemd default.
* **File Descriptor Limits**: Increases `DefaultLimitNOFILE` for both system (2048:2097152) and user (1024:1048576) services.
* **Time Synchronization**: Configures `systemd-timesyncd` with Cloudflare and Google NTP servers.
* **ZRAM Generator**: Configures ZRAM with `zstd` compression, `ram` size, and `swap-priority=100`.
* **PCI Latency Service**: Enables a systemd service to apply `pci-latency` script at boot.
* **User Service Resource Delegation**: Delegates CPU, cpuset, IO, memory, and pids to user services.

## Tmpfiles: Temporary File & THP Management
Configurations for temporary file cleanup and Transparent Huge Page (THP) behavior.
* **Coredump Retention**: Clears coredumps older than 3 days.
* **THP Defragmentation**: Sets `transparent_hugepage/defrag` to `defer+madvise` for tcmalloc-using applications.

## Security Limits: Realtime Audio
`/etc/security/limits.d/20-meowrch-audio.conf` grants the `audio` group `rtprio 99` and `nice -11`, so a sound server gets realtime priority without going through rtkit. Users have to be members of the `audio` group for this to take effect.

## Runtime Optimization Scripts
Boot-time scripts in `/usr/bin/` that apply dynamic optimizations requiring hardware detection or runtime adjustments.

### `meowrch-apply-optimizations`
**Purpose**: Applies runtime optimizations that cannot be configured via static files.  
**Systemd Service**: `meowrch-optimizations.service` (enabled at boot)

**Optimizations Applied**:
* **CPU Governor Management**: Automatically sets `performance` governor for all CPU cores when available, ensuring maximum clock speeds and minimal frequency scaling latency. Skipped while `power-profiles-daemon` is running: it owns the governor and EPP hints, and would revert anything set here on its next profile change.
* **Transparent Huge Pages (THP) Tuning**:
  - Sets THP to `madvise` mode (enabled only for applications explicitly requesting it)
  - The defrag policy is left to `tmpfiles.d/thp.conf` (`defer+madvise`)
* **Network Packet Steering**: 
  - Enables RPS (Receive Packet Steering) on physical network interfaces with a cpumask covering every CPU
  - Virtual interfaces (loopback, bridges, `veth`) are skipped: they take no interrupts, and steering them only adds cross-CPU wakeups
* **GPU Performance Modes**:
  - **NVIDIA**: Activates persistence mode (`nvidia-smi -pm 1`) and locks maximum GPU/memory clocks on cards that support application clocks (GeForce cards since Pascal do not, so they are skipped instead of producing a warning on every boot)
  - **AMD**: Sets the `manual` power profile on every AMD GPU that exposes `power_dpm_force_performance_level`, unless `power-profiles-daemon` is running

I/O schedulers are intentionally not set by this script: the udev rules above own them.

### `pci-latency`
**Purpose**: Optimizes PCI device latency timers to reduce audio crackling and improve peripheral responsiveness.  
**Systemd Service**: `pci-latency.service` (enabled at boot)

**Configuration Applied**:
* **Default PCI Devices**: Sets latency timer to `20` cycles (balances throughput and latency)
* **Root Complex (0:0)**: Resets latency timer to `0` (immediate data transfer)
* **Audio Controllers (PCI class 04xx)**: Sets latency timer to `80` cycles (prevents audio buffer underruns and glitches)

Uses `setpci` to directly modify PCI configuration space at boot.

### Systemd Service Integration
**Auto-start Units**:
* `meowrch-optimizations.service` - Executes `/usr/bin/meowrch-apply-optimizations` once `multi-user.target` is reached
* `pci-latency.service` - Executes `/usr/bin/pci-latency` as part of `multi-user.target`

Both services run once at boot with `Type=oneshot`.

## earlyoom: Early Out-Of-Memory Daemon
**Purpose**: Prevents complete system freezes by proactively killing memory-hungry processes before OOM killer activation.  
**Configuration**: `/etc/default/earlyoom-meowrch`

**Protection Strategy**:
* **Memory Threshold**: Triggers at **5% free RAM** (`-m 5`)
* **Swap Threshold**: Triggers at **10% free swap** (`-s 10`)
* **Protected Processes**: System-critical daemons (`init`, `systemd`, `Xorg`, `ssh`, `NetworkManager`, `pipewire`, `wireplumber`)
* **Kill Candidates**: Memory-intensive applications prioritized (`firefox`, `chromium`, `electron`, `code`, `discord`, `telegram`, `steam`)

Automatically enabled via `earlyoom.service` at boot, ensuring system remains responsive during memory pressure scenarios.

## ananicy-cpp: Automatic Nice Daemon
**Purpose**: Dynamically adjusts process priorities (nice levels, I/O class, OOM scores) based on predefined rules for optimal responsiveness.  
**Rules**: `cachyos-ananicy-rules` - CachyOS-curated ruleset for gaming, desktop, and server workloads

**Key Features**:
* **Game Boost**: Automatically prioritizes game processes with high CPU/IO priority
* **Background Tasks**: De-prioritizes compilers, package managers, and system maintenance
* **Desktop Responsiveness**: Keeps GUI applications responsive under heavy background load
* **OOM Score Adjustment**: Protects important processes from being killed first

## NVIDIA Hyprland VRAM Fix
`/etc/nvidia/nvidia-application-profiles-rc.d/50-limit-free-buffer-pool.json`

Saves 2-4GB VRAM on Wayland by disabling excessive buffer pool
GLVidHeapReuseRatio=0 - NOT fixed in drivers 575+ (Jan 2026)

### Refs
- github.com/hyprwm/Hyprland/issues/7704
- reddit.com/r/hyprland/comments/1m71ukt

## Verification

`tests/verify.sh` checks the shell syntax, runs `udevadm verify` and `systemd-analyze verify`, and executes the boot-time scripts inside bwrap against a fake `/sys`, with `systemctl` and `nvidia-smi` replaced by stubs. It needs `python3`; the dry runs are skipped when `bwrap` is not installed.

## License

GPL-3.0-only. This repository is a derivative of [CachyOS-Settings](https://github.com/CachyOS/CachyOS-Settings), which is licensed under GPL-3.0 without an "or later" grant, so the same terms apply here. `iw-set-regdomain` keeps its original ISC license (see the header of the file).

# 🙏 Acknowledgements

Optimizations are based on projects:
- [CachyOS](https://cachyos.org/) - for proven performance settings
- [ARU](https://ventureo.codeberg.page/) - Arch Linux optimization guide
- Arch Linux community - for best practices in system configuration

The udev rules, sysctl and tmpfiles settings are kept in sync with [CachyOS-Settings](https://github.com/CachyOS/CachyOS-Settings); the last sync was from upstream commit `a0b6dc1` (2026-12-04).