# Homelab Architecture

Single-server homelab design built around four components:

- **Tailscale** — private WireGuard mesh and the only ingress path.
- **1Panel** — host control plane: Docker lifecycle, local app store, proxy/TLS, backups.
- **Kasm Workspaces** — browser-streamed containerized desktops/apps deployed as a 1Panel local app.
- **RustDesk** — direct remote desktop control between devices, with an optional self-hosted `hbbs`/`hbbr` server managed by 1Panel.

The server has no intentionally public service. Remote devices join the tailnet, and administration, Kasm workspaces, and self-hosted RustDesk traffic go through `tailscale0`.

## Remote device

Remote devices are clients: they need the Tailscale client and a browser; admin and RustDesk participants also need SSH/SCP or the RustDesk client. No VPN concentrator, port forwarding, or public DNS record is required.

| Device role | Examples | Software | What it reaches |
|---|---|---|---|
| Admin workstation / laptop | `debian` laptop, admin desktop | Tailscale, browser, SSH/SCP client, RustDesk client | 1Panel UI, server SSH/SCP, Kasm UI, setup wizard via SSH tunnel, RustDesk targets |
| Workspace user desktop | Windows/macOS desktop | Tailscale, browser, RustDesk client or host (optional) | Kasm UI on HTTPS 8443; RustDesk sessions when permitted |
| Mobile device (optional) | Phone/tablet | Tailscale app, browser, RustDesk app (optional) | Kasm UI on HTTPS 8443; RustDesk sessions when permitted |

Tailnet example: the admin laptop `debian` uses Tailscale address `100.99.50.51`; a Windows client `desktop-1bikkbk` uses `100.124.103.64`. The remote server should join the same tailnet as `<server>` with MagicDNS name `<server>.<tailnet>.ts.net`.

The admin laptop already installs RustDesk as a Flatpak (`com.rustdesk.RustDesk`) from `packages.conf`. A RustDesk **target host** is a device whose desktop may be controlled; it can be another remote desktop or a GUI session on the server. For a headless server, prefer SSH/1Panel/Kasm and do not run RustDesk inside the Kasm container.

```mermaid
flowchart LR
    subgraph Devices["Remote devices"]
        direction TB
        Admin["Admin laptop or desktop<br/>Tailscale + browser + SSH + RustDesk"]
        User["User desktop or mobile<br/>Tailscale + browser"]
        Target["RustDesk target host<br/>desktop or server GUI"]
    end

    subgraph Tailnet["Tailscale tailnet - WireGuard mesh"]
        direction TB
        Mesh["MagicDNS + ACLs<br/>tailnet-only reachability"]
    end

    subgraph Server["Remote server - Debian or Ubuntu"]
        direction TB
        TS0["tailscale0<br/>100.x.y.z"]
        Firewall["Host firewall<br/>deny public, allow tailnet and loopback"]
        Panel["1Panel<br/>UI + local app store + Docker lifecycle"]
        Engine["Docker Engine"]
        Kasm["Kasm Workspaces container<br/>kasmweb/workspaces:1.19.0"]
        Sessions["Nested workspace containers<br/>Chrome, Firefox, Linux desktops"]
        RustDesk["RustDesk Server OSS - optional<br/>hbbs rendezvous + hbbr relay"]
        Data[("data/storage mounted at /opt")]
    end

    Registries["Docker Hub and image registries"]

    Admin -->|1Panel UI + SSH/SCP| Mesh
    User -->|Kasm HTTPS 8443| Mesh
    Target -.->|RustDesk registration via tailnet| Mesh
    Mesh -->|encrypted tunnel| TS0
    TS0 --> Firewall
    Firewall -->|1Panel port| Panel
    Firewall -->|HTTPS 8443| Kasm
    Firewall -->|loopback 3000 via SSH tunnel| Kasm
    Firewall -->|RustDesk hbbs/hbbr ports| RustDesk
    Panel -->|docker compose| Engine
    Engine -->|runs| Kasm
    Engine -->|optional RustDesk stack| RustDesk
    Kasm --> Sessions
    Data ---|bind mount to /opt| Kasm
    Kasm -->|pull session images| Registries
    Admin -.->|RustDesk ID lookup| RustDesk
    Admin -.->|RustDesk E2E session direct or relayed| Target
```

## Interact

### Tailscale

- All devices authenticate to the same tailnet and receive `100.x.y.z` addresses plus MagicDNS names.
- Traffic is encrypted end-to-end with WireGuard; connections between devices use NAT traversal where possible, with no router port forwarding.
- Suggested tags/ACLs: `tag:server` for the server, `tag:admin` for admin devices, `tag:user` for workspace users. Allow admin devices to reach server SSH and 1Panel; allow users only to reach Kasm HTTPS 8443 (and 1Panel only if they should manage the host).
- SSH/SCP between admin device and server uses the tailnet address or MagicDNS name. Tailscale SSH can replace host SSH key management if desired.
- Kasm itself does **not** need to join Tailscale; the host tailnet interface forwards traffic to the published Kasm port.
- Self-hosted RustDesk uses the same tailnet: clients resolve `<server>` through MagicDNS and reach `hbbs`/`hbbr` ports over `tailscale0`; ACLs can restrict those ports to `tag:admin` and designated target hosts. Public RustDesk mode needs only outbound internet from clients and targets.

### User workspace flow

```mermaid
sequenceDiagram
    autonumber
    actor User as Remote user
    participant TS as Tailscale client
    participant Host as Server tailscale0
    participant Kasm as Kasm container 8443
    participant WS as Workspace session

    User->>TS: Open https://server-tailnet-name:8443
    TS->>Host: WireGuard encrypted tunnel
    Host->>Kasm: Forward TCP 8443
    Kasm->>Kasm: Authenticate and select workspace image
    Kasm->>WS: Start or attach nested container
    WS-->>Kasm: Desktop or application frames
    Kasm-->>User: HTML5 stream over HTTPS
```

### Admin bootstrap and setup flow

```mermaid
sequenceDiagram
    autonumber
    actor Admin as Admin on remote device
    participant Panel as 1Panel
    participant Docker as Docker Engine
    participant Kasm as Kasm container
    participant Tunnel as SSH tunnel over Tailscale

    Admin->>Panel: Open 1Panel UI over tailnet
    Admin->>Panel: App Store > Local > Refresh > Install Kasm
    Panel->>Docker: Create 1panel-network and start compose service
    Docker->>Kasm: Start privileged kasmweb/workspaces:1.19.0
    Note over Kasm: Published ports 8443/tcp and 127.0.0.1:3000
    Admin->>Kasm: SSH over Tailscale, read setup token from logs
    Admin->>Tunnel: ssh -L 3000:127.0.0.1:3000 root@server
    Tunnel->>Kasm: https://127.0.0.1:3000 setup wizard
    Kasm-->>Admin: Accept EULA and create admin account
    Admin->>Kasm: Open https://server-tailnet-name:8443
    Kasm->>Kasm: Register or pull workspace images
```

## RustDesk

RustDesk adds direct desktop control on top of the tailnet and complements Kasm:

- **Kasm** serves isolated, browser-streamed workspaces hosted on the server.
- **RustDesk** attaches to an existing desktop session on a remote device (or a GUI session on the server), useful for Windows desktops, maintenance, and unattended access.
- RustDesk is a remote-desktop protocol, not a network path: traffic should run over `tailscale0` (self-hosted server mode) or through RustDesk's rendezvous/relay with E2E encryption (public mode).

### Deployment model

1. **Self-hosted RustDesk Server OSS (recommended)** — run `hbbs` (ID/rendezvous) and `hbbr` (relay) as a separate 1Panel-managed Docker Compose stack on the server, not inside the Kasm container. Clients use the custom server setting pointing at the server's tailnet hostname/IP. All server ports are restricted to the tailnet.
2. **Public RustDesk infrastructure** — no server stack to maintain; clients use RustDesk's default rendezvous/relay over outbound internet connections. Simpler, but relies on public infrastructure.

The admin laptop installs the RustDesk client as Flatpak `com.rustdesk.RustDesk` (from `packages.conf`). Install the client or host on any device that should control or be controlled. A headless server does not need a RustDesk host; use SSH/1Panel/Kasm instead.

```mermaid
flowchart LR
    subgraph Devices["Remote devices"]
        Admin["Admin device<br/>RustDesk client"]
        Target["Target host<br/>RustDesk host"]
    end

    subgraph Tailnet["Tailscale tailnet"]
        Mesh["WireGuard + ACL"]
    end

    subgraph Server["Homelab server"]
        TS0["tailscale0"]
        FW["Host firewall"]
        subgraph RD["RustDesk Server OSS - 1Panel stack"]
            HBBS["hbbs<br/>ID and rendezvous"]
            HBBR["hbbr<br/>relay"]
        end
    end

    Admin -->|ID lookup via custom server| Mesh
    Target -->|registration and heartbeat| Mesh
    Mesh --> TS0
    TS0 --> FW
    FW --> HBBS
    FW --> HBBR
    Admin -->|E2E session over tailnet or relay| Target
```

```mermaid
sequenceDiagram
    autonumber
    actor Admin as Admin RustDesk client
    participant HBBS as hbbs over Tailscale
    participant Target as Target RustDesk host
    participant HBBR as hbbr over Tailscale

    Admin->>HBBS: Request session by target ID
    HBBS->>Target: Notify and coordinate connection
    alt Direct P2P over tailnet
        Admin->>Target: Encrypted screen and input stream
    else Relay fallback
        Admin->>HBBR: Open relay channel
        HBBR->>Target: Forward encrypted stream
    end
    Target-->>Admin: Screen frames and input events
    Note over Admin,Target: End-to-end encryption, relay forwards ciphertext only
```

### RustDesk Server ports (self-hosted option)

| Port | Service | Purpose | Exposure |
|---|---|---|---|
| `21114/tcp` | `hbbs` | Optional HTTP API / web console | Tailnet only unless explicitly needed |
| `21115/tcp` | `hbbs` | NAT type test | Tailnet only |
| `21116/tcp+udp` | `hbbs` | ID registration, heartbeat, hole punching | Tailnet only |
| `21117/tcp` | `hbbr` | Relay service | Tailnet only |
| `21118-21119/tcp` | `hbbs`/`hbbr` | Optional RustDesk web client | Enable only if needed; tailnet only |

With public RustDesk mode, no inbound RustDesk ports are opened; clients only make outbound connections to public rendezvous/relay servers.

## Server

The server runs Debian/Ubuntu with Docker, the Tailscale daemon, the 1Panel service, the Kasm Workspaces container, and optionally the RustDesk Server stack. 1Panel owns the Docker side of the stack; Kasm runs its own nested Docker daemon to launch session containers.

### 1Panel

- Runs as the host management service and listens on its configured admin port, exposed only to the tailnet by the firewall.
- Manages the Docker Engine, creates/uses the external `1panel-network`, stores local apps under `/opt/1panel/resource/apps/local/`, and starts the `kasm` app via Docker Compose.
- Owns host-level concerns: app lifecycle, container logs, optional reverse proxy/TLS certificates, scheduled backups, and firewall/security management.
- Local Kasm app package: key `kasm`, version `1.19.0`, install form fields for HTTPS port (`8443`), wizard port (`3000`, bound to `127.0.0.1`), optional `KASM_DNS`, and optional Docker Hub credentials.

### Kasm Workspaces

- Single container image: `kasmweb/workspaces:1.19.0` (official Docker-in-Docker build from `kasmtech/kasm-workspaces-dind`).
- Runs with `privileged: true` and `restart: always`; privileged mode is required because its internal Docker daemon launches nested session containers.
- Public-facing entry: host port `8443` mapped to container `8443` (`KASM_PORT`), HTTPS with a self-signed certificate until replaced or fronted by a reverse proxy.
- First-run and upgrade wizard: host `127.0.0.1:3000` mapped to container `3000`; never published publicly, reached only through an SSH tunnel.
- Persistent volumes:
  - `./data/storage` → `/opt` (Kasm configuration, database, certificates, logs, nested Docker images, session state).
  - `./data/resolv.conf` → `/etc/resolv.conf` and `/run/systemd/resolve/resolv.conf` read-only; generated by `scripts/init.sh` from host resolvers so session containers get working DNS.

### RustDesk Server (optional)

- Deployed as a separate 1Panel Docker Compose stack using official `rustdesk/rustdesk-server` images: `hbbs` (ID/rendezvous) and `hbbr` (relay), attached to `1panel-network` or host networking as needed for TCP/UDP forwarding.
- Runs **outside** the privileged Kasm container; it is a small stateless-ish relay/rendezvous service, not part of the Kasm DinD boundary.
- Persist `hbbs` data (server keys `id_ed25519`, `id_ed25519.pub`, and its SQLite database) in a dedicated volume; losing the keys forces clients to be reconfigured.
- Ports (21114-21119) are published only to the tailnet by host firewall/cloud security group unless off-tailnet clients specifically require public relay; in that case expose only the minimal `hbbs`/`hbbr` ports and keep 1Panel/Kasm/wizard private.
- 1Panel handles container lifecycle, logs, restart policy, and backups of the RustDesk volume alongside the Kasm `data/storage` backup.

### Server internal view

```mermaid
flowchart TB
    subgraph Host["Server host"]
        direction TB
        TS0["tailscale0 interface"]
        FW["Firewall - tailnet only"]
        Panel["1Panel control plane<br/>UI, local app store, backups, proxy"]
        Init["scripts/init.sh<br/>create data dirs and resolv.conf"]
        Engine["Docker Engine"]
        Net[("1panel-network<br/>external bridge")]

        subgraph KasmC["Kasm container - privileged DinD"]
            direction TB
            Proxy["Kasm proxy<br/>HTTPS 8443"]
            Core["Kasm core services<br/>DB, API, manager, agent, Guacamole, RDP gateway"]
            DinD["Nested Docker daemon"]
            Vol["/opt"]
            Resolv["/etc/resolv.conf<br/>read-only bind"]
            subgraph Sessions["Workspace sessions"]
                direction LR
                WS1["Chrome"]
                WS2["Firefox"]
                WS3["Linux desktop"]
            end
            Proxy --> Core
            Core --> DinD
            DinD --> WS1
            DinD --> WS2
            DinD --> WS3
            Proxy --> WS1
        end

        subgraph RDC["RustDesk Server OSS - optional"]
            direction LR
            HBBS["hbbs<br/>ID and rendezvous"]
            HBBR["hbbr<br/>relay"]
        end

        RDData[("rustdesk data<br/>keys and SQLite DB")]
        Disk[("data/storage<br/>DB, certs, images, sessions")]
    end

    Admin["Admin via Tailscale"]
    Users["Users via Tailscale"]
    Internet["Docker Hub / registries"]

    Admin --> TS0
    Users --> TS0
    TS0 --> FW
    FW -->|1Panel UI| Panel
    FW -->|HTTPS 8443| Proxy
    FW -->|127.0.0.1:3000 via SSH tunnel| Proxy
    FW -->|RustDesk ports via tailnet| RDC
    Panel --> Init
    Init --> Disk
    Init --> Resolv
    Panel -->|manages containers| Engine
    Engine -->|starts| KasmC
    Engine -->|starts optional stack| RDC
    Engine --- Net
    KasmC --- Net
    RDC --- Net
    RDC -->|hbbs persists keys and DB| RDData
    Disk -->|bind mount to /opt| Vol
    Resolv -->|read-only bind| KasmC
    KasmC -->|pull workspace images| Internet
```

### Network and ports

| Port | Host binding | Purpose | Exposure |
|---|---|---|---|
| `8443/tcp` | `0.0.0.0:8443` by compose | Kasm web UI and HTML5 workspace streaming | Tailnet only via firewall; restrict to `tailscale0` |
| `3000/tcp` | `127.0.0.1:3000` | Kasm setup wizard and upgrade wizard | Loopback only, reached through SSH tunnel over Tailscale |
| `<1panel-port>/tcp` | 1Panel configured port | 1Panel admin UI/API | Tailnet only via firewall |
| `22/tcp` | host SSH | Admin SSH/SCP and port forwarding | Tailnet only; optionally Tailscale SSH |
| `21114/tcp` | `hbbs` (optional RustDesk Server OSS) | RustDesk HTTP API / web console | Tailnet only; optional |
| `21115/tcp` | `hbbs` (optional RustDesk Server OSS) | NAT type test | Tailnet only |
| `21116/tcp+udp` | `hbbs` (optional RustDesk Server OSS) | ID registration, heartbeat, hole punching | Tailnet only |
| `21117/tcp` | `hbbr` (optional RustDesk Server OSS) | Relay | Tailnet only |
| `21118-21119/tcp` | `hbbs`/`hbbr` (optional) | Web client | Enable only if needed; tailnet only |
| `443/80` | none by default | Not exposed publicly; optional host reverse proxy in front of Kasm/1Panel | Blocked from internet |

The Kasm compose publishes HTTPS on all host interfaces (`"${PANEL_APP_PORT_HTTPS}:${PANEL_APP_PORT_HTTPS}"`), so host firewall/cloud security group rules must drop public access to 8443 and 1Panel's port. If the server has a public IP, consider binding port mappings to the `tailscale0` address or fronting 1Panel/Kasm with a tailnet-restricted reverse proxy.

### Persistence and backup

- Primary persistent state is `./data/storage` (mounted at `/opt` in the Kasm container): Kasm database, configuration, certificates, logs, nested Docker images, and session data. Size planning: 50GB+ disk, 4GB+ RAM minimum (8GB+ recommended).
- `./data/resolv.conf` is regenerated by `init.sh` at install time; it can be regenerated if host DNS changes.
- Back up `data/storage` with 1Panel scheduled backups or host snapshots. For database consistency, stop the Kasm container (or use Kasm's built-in backup/DB dump) before a cold copy; exclude transient session directories if space is tight.
- Uninstalling the 1Panel app removes the container but keeps `./data`; remove it manually only after a verified backup.
- Upgrades: pin `kasmweb/workspaces:<version>` in the local app package (e.g. add a `1.20.0/` directory), then use the Kasm setup wizard to apply database/schema migrations.
- RustDesk Server (if self-hosted): back up the `hbbs` data volume containing `id_ed25519`, `id_ed25519.pub`, and its SQLite database; keep copies offline/encrypted so paired clients do not need reconfiguration after a host rebuild. `hbbr` is stateless and can be recreated from the compose file.

## Security boundaries

1. **Internet — untrusted**: no public inbound ports; all admin and user access arrives through Tailscale.
2. **Tailnet — private**: enforce least-privilege ACLs; tag the server and restrict users to 8443 only. Protect Tailscale accounts with MFA and device approval.
3. **Server host — trusted**: 1Panel runs with Docker control; its admin port and SSH must stay tailnet-only. Keep the host and 1Panel updated.
4. **RustDesk — optional remote control**: keep `hbbs`/`hbbr` ports tailnet-only in self-hosted mode; use unique strong passwords/approval for unattended access, keep the RustDesk server and clients updated, and protect the `hbbs` private key/backups. RustDesk sessions are E2E encrypted, but a compromised admin or target device still exposes control of that desktop. Do not run the RustDesk host inside the privileged Kasm container.
5. **Kasm container — highly privileged**: `privileged: true` plus nested Docker is effectively host root. Only install trusted Kasm images, avoid exposing the wizard port, and keep Docker Hub credentials scoped to read-only tokens or use anonymous pulls.
6. **TLS**: Kasm's default certificate is self-signed; use a trusted certificate (1Panel reverse proxy or Tailscale/Let's Encrypt) for smoother browser access. Tailscale still encrypts the transport at the network layer.
