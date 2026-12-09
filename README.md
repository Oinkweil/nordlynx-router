# NordLynx Router for Debian 13

Turn a Debian 13 system into a whole-network NordVPN router: every device that uses it as its gateway goes through NordVPN, using the official NordVPN Linux app and its NordLynx (WireGuard) protocol. It can also install AdGuard Home to block ads and trackers for the whole network. It runs in a Proxmox LXC container, in a VM, or on bare metal.

## Thanks

This is a fork of [theOtherLuke/nordlynx-router](https://github.com/theOtherLuke/nordlynx-router). The idea, the original scripts, the NordVPN login and settings flow, the monitor service and the web UI are all theOtherLuke's work, and this fork wouldn't exist without it. Thank you for building it and sharing it under the MIT licence, which this fork keeps. If you find this useful, please star the original repository too.

## How this fork differs

The original Debian 13 script was written for, and tested in, a Proxmox LXC container. This fork extends it to VMs and bare metal, and adds an in-place upgrade from Debian 12. The setup now detects where it's running. In a container it leaves the network settings to Proxmox. Elsewhere it writes the LAN address properly with ifupdown or netplan, and leaves any existing settings commented out rather than deleted. The firewall is generated as a single nftables table of its own, so reloading it no longer wipes the rules NordVPN adds itself. Traffic can arrive on either interface, for example from a main router that uses the WAN-side address as its gateway, but it only ever leaves through the tunnel, so nothing leaks if the VPN drops. Forwarding settings live in `/etc/sysctl.d`, because Debian 13 no longer reads `/etc/sysctl.conf`. The setup can install AdGuard Home, with its DNS lookups going through the tunnel. The DHCP server, monitor service and web UI are now optional, SSH can be allowed from the WAN side, the missing packages are installed, and the scripts work when downloaded and run locally. The new `upgrade-12-to-13.sh` converts an existing Debian 12 install from iptables to nftables with automatic rollback, then upgrades it, keeping anything else running on the system, such as AdGuard Home.

> [!NOTE]
> The upgrade and the Debian 13 setup have been used on real Proxmox LXC containers. VM and bare-metal support has been tested against generated configs and simulated networks, but not yet on a real VM, so please report anything that doesn't work.

## Requirements

- **Debian 13** (trixie), minimal install. No desktop is needed.
- **Two network interfaces:**
  - **WAN:** the side with internet access, which gets its address by DHCP.
  - **LAN:** the side your devices, or your main router, send traffic into. It needs a static address.
- **A NordVPN account.**
- **Resources:** 1 CPU core and 4–8 GB of disk. A container needs at least 128 MB of RAM. A VM needs about 512 MB to install Debian comfortably.

## New setup

### 1. Prepare the system

**Proxmox LXC container:**

- Create the container from the Debian 13 template. Unprivileged is fine.
- Give it two network devices: one with DHCP (WAN) and one with a static IPv4 address (LAN), for example `10.15.1.1/24`.
- Proxmox manages the container's network settings, so set the LAN address there. Enter the same address when the script asks for it.

**VM or bare metal:**

- Install Debian 13 with the "SSH server" and "standard system utilities" options, and no desktop environment.
- The installer configures one interface. Use that one as the WAN.
- The script configures the LAN interface for you, using ifupdown (the installer's default) or netplan (common in cloud images).
- If NetworkManager is in charge, the script won't change the network config. Give the LAN interface its static address yourself.

### 2. Run the setup

The script asks questions as it goes, so download it and run it locally rather than piping it into bash:

```bash
wget https://raw.githubusercontent.com/Oinkweil/nordlynx-router/refs/heads/main/debian13/setup-13.sh
chmod +x setup-13.sh
./setup-13.sh
```

It asks for:

- **The mode:** a NordVPN router or a basic router.
- **Interfaces:** which interface is WAN and which is LAN, and the LAN's static address.
- **AdGuard Home:** whether to install it, and whether devices on the WAN side may use it as well as those on the LAN. Say yes to the WAN side if your main router reaches this system through its WAN-side address.
- **DHCP:** whether to run a DHCP server on the LAN side. Skip it if your main router, such as OPNsense, just uses this system as a gateway. With AdGuard Home, the DHCP server hands out AdGuard as the DNS server and doesn't answer DNS itself.
- **SSH:** whether to allow SSH from the WAN side as well as the LAN. If you're connected over SSH through the WAN interface, it defaults to yes, so you don't lock yourself out.
- **NordVPN:** your settings, then the login. The login shows a link: open it in your browser, log in, and paste back the "Continue" link.
- **Optional extras:** the monitor service and the web UI. The web UI uses ports 1776 and 8080, so it doesn't clash with AdGuard Home.

The system reboots at the end.

### 3. After setup

- **If you chose AdGuard Home, finish its setup.** After the reboot, open `http://<LAN address>:3000` and follow the setup steps.
  - Keep the defaults: web interface on port 80 and DNS on port 53, both on all interfaces. The firewall is already open for those ports.
  - Under **Settings → DNS settings**, its upstream servers are reached through the tunnel. Encrypted upstreams (DNS-over-HTTPS or DNS-over-TLS, which AdGuard uses by default) are a good choice.
  - Point your devices or your main router's DNS at this system's address.
  - Port 3000 is only used for that first setup. You can remove it from `/etc/nftables.conf` afterwards.
- **Allowlist your LAN-side subnets in NordVPN,** so its firewall lets your devices in:
  ```bash
  nordvpn allowlist add subnet 192.168.1.0/24
  ```
  Allowlist subnets, not ports. An allowlisted port lets matching traffic bypass the tunnel.
- **Point your main router at it.** In OPNsense or pfSense, add a gateway with this system's address, and send the traffic you want protected through that gateway. For gateway monitoring, set the **Monitor IP** to an outside address such as `1.0.0.2`. That way the gateway shows as down when the tunnel is down, not only when the router itself is.
- **Adding other services later:** add their ports to the `tcp dport` / `udp dport` lines in `/etc/nftables.conf`, then run:
  ```bash
  systemctl restart nftables
  ```
- **The system's own DNS:** with AdGuard Home installed, consider using it for the system's own lookups too, so they also go through the tunnel. In a container, set the DNS server to `127.0.0.1` in Proxmox. Then check that NordVPN still reconnects by itself (`nordvpn disconnect`, `nordvpn connect`, and a reboot). If it doesn't, point the system at a resolver on an allowlisted subnet instead.

## Upgrading from Debian 12

`upgrade-12-to-13.sh` upgrades an existing install made with the original Debian 12 scripts. It works in place and keeps everything else on the system.

1. **Take a snapshot or backup.** For a container, also make sure the Proxmox host is fully updated. Older versions refuse to start containers that report Debian 13.
2. **Open a console** so a dropped SSH session can't interrupt the upgrade: `pct enter <id>` for a container, or the VM console. tmux works too.
3. **Download the script and check what it detects:**
   ```bash
   wget https://raw.githubusercontent.com/Oinkweil/nordlynx-router/refs/heads/main/debian13/upgrade-12-to-13.sh
   chmod +x upgrade-12-to-13.sh
   ./upgrade-12-to-13.sh check
   ```
   `check` changes nothing. It shows the interfaces it found and every service it will allow through the new firewall. Make sure everything you run is in that list (for example `tcp/80 AdGuardHome`). If a service is missing, start it, or add it with `EXTRA_TCP="8443" EXTRA_UDP="853"`.
4. **Run the upgrade:**
   ```bash
   ./upgrade-12-to-13.sh
   ```
   - **Firewall:** it switches the firewall to nftables first, while still on Debian 12. You then have two minutes to confirm everything still works (the gateway is online in your router, devices can browse, and your shell still responds) by typing `yes`. If you don't, it rolls back to your old rules automatically.
   - **Upgrade:** it then moves the package sources to Debian 13, upgrades, moves the forwarding settings into `/etc/sysctl.d`, removes iptables-persistent and offers to reboot.
   - **If it stops partway** (for example a download fails while NordVPN reconnects), run `./upgrade-12-to-13.sh upgrade` again and it carries on.
5. **After the reboot,** check that everything is working:
   ```bash
   ./upgrade-12-to-13.sh verify
   ```
   This checks the Debian version, forwarding, the firewall, the NordVPN connection, internet access, DNS and any optional services that are switched on.

Backups of the old rules and package sources are kept in `/root/nord-upgrade-backup`.

## How the firewall works

Both scripts write `/etc/nftables.conf` with one table, `inet nord_router`:

- **Forwarding:** traffic from the LAN or WAN side may only leave through `nordlynx`. If the tunnel is down, nothing is forwarded, so there's no leak.
- **NAT:** traffic leaving through the tunnel is masqueraded.
- **Incoming:**
  - Only the services listed are allowed in, plus ping, so gateway monitoring works.
  - SSH is always allowed from the LAN.
  - DHCP and DNS are allowed from the LAN when you choose them.
  - AdGuard Home's ports (53, 80 and 3000) are allowed from the LAN, and from the WAN side too if you choose that.
  - Nothing is accepted from the tunnel itself.
- **NordVPN's own rules:** they live in separate tables, so restarting nftables never removes them.

## Troubleshooting

- **The gateway shows as down in your router:**
  - Check the router's gateway address matches an address on this system (`ip -br a`).
  - Check its monitor pings an outside address.
  - Check `nordvpn status` shows Connected.
- **The system can't resolve names after you remove an allowlisted port:** its DNS server may now be blocked by NordVPN's firewall. Point it at a local resolver that goes through the tunnel (see "After setup") or at an address on an allowlisted subnet.
- **A community-scripts login banner still shows "Version: 12":** the banner is fixed text written when the container was created. Edit the file it comes from, usually `/etc/profile.d/00_lxc-details.sh`.

## Other versions

The original Debian 12 scripts and the write-ups for other distributions are still in this repository, unchanged (`scripts/`, `debian/`, `ubuntu/`, `fedora/`). For those, see the [original repository](https://github.com/theOtherLuke/nordlynx-router).

## Disclaimer

As in the original: these scripts are shared as-is, without warranty. Read them before you run them, and use them at your own risk. Suggestions and corrections are welcome.
