[中文](/README.md) | [English](/README_en_US.md)

# Caesar's Mihomo Installation & Management Toolkit (Install-Mihomo-Inbounds)

Uses Mihomo (Meta Kernel) as the proxy server core to eliminate Xray's TCP connection leak issue with low overhead and high concurrency stability. Focused on **Mihomo inbounds + IPv6/DNS + routing/restore** alongside standalone **Realm** and **DNAT** port forwarders for **Debian / Ubuntu (systemd)** and **Alpine Linux (OpenRC)**.

## 🚀 Quick Start

### Option 1: Global Toolbox Menu (`mihomo_manager.sh`)

```bash
curl -fsSL https://raw.githubusercontent.com/jasonlee155/Install-Mihomo-Inbounds/main/mihomo_manager.sh -o mihomo_manager.sh && chmod +x mihomo_manager.sh && sudo ./mihomo_manager.sh
```

Once installed, run `mihomo-manager` anytime.

### Option 2: Unified Mihomo Inbound Script (`install_mihomo.sh`)

```bash
curl -fsSL https://raw.githubusercontent.com/jasonlee155/Install-Mihomo-Inbounds/main/install_mihomo.sh -o install_mihomo.sh && chmod +x install_mihomo.sh && sudo ./install_mihomo.sh
```

Management subcommands:

```bash
sudo ./install_mihomo.sh <proto> --help      # Protocol-specific CLI options
sudo ./install_mihomo.sh list                # List all installed Mihomo inbound nodes
sudo ./install_mihomo.sh info [port] [-q]    # Show share link / client YAML
sudo ./install_mihomo.sh delete <port> [-y]  # Delete a node by port
sudo ./install_mihomo.sh address my.ddns.net # Set NAT/DDNS connection address ('auto' resets)
sudo ./install_mihomo.sh update              # Update Mihomo binary & Geo databases
sudo ./install_mihomo.sh uninstall [-y]      # Backup config/state and uninstall Mihomo
```

### Option 3: Mihomo IPv6 & DNS Settings (`mihomo_network.sh`)

```bash
sudo mihomo-network status                     # Show current IPv6 & DNS status
sudo mihomo-network ipv6 off                   # Disable IPv6 (syncs dns.ipv6: false)
sudo mihomo-network ipv6 on                    # Enable IPv6
sudo mihomo-network dns preset cf-google-doh   # Presets: cf-google-doh, cf-google, quad9-doh, cn-doh
sudo mihomo-network dns set "1.1.1.1,8.8.8.8"  # Custom DNS servers (IP/DoH/DoT/DoQ)
sudo mihomo-network dns off                    # Revert to system default DNS
```

## 📦 Companion & Standalone Scripts

| Script | Command | Purpose |
|---|---|---|
| `mihomo_network.sh` | `mihomo-network` | Mihomo IPv6 toggle & server-side DNS resolver configuration |
| `mihomo_routing.sh` | `mihomo-routing` | Outbound proxy & routing rule management (`IN-NAME`, GeoIP, GeoSite) |
| `mihomo_restore.sh` | `mihomo-restore` | Restore & validate config from URL, editor, or `.tar.gz` backup archive |
| `update_geo.sh` | —— | Atomic GeoIP/GeoSite updater |
| `uninstall_mihomo.sh` | —— | Full Mihomo uninstaller with automatic archive backup |
| `install_realm.sh` | —— | Standalone `realm` TCP/UDP port forwarder |
| `install_dnat.sh` | `mihomo-dnat` | Kernel `iptables`/`nftables` dual-stack DNAT port forwarder |
