# RUNBOOK & OPERATIONAL GUIDE: Latency-Aware Edge Game Server Placement

This document provides complete, step-by-step instructions for deploying, operating, and testing the edge-cloud game server research testbed on Linux and Windows (via WSL2).

---

## 1. System Overview & Architecture

The testbed uses **Containerlab**, **Linux network emulation (`netem`)**, and **cgroups v2** to conduct a head-to-head performance study comparing game server hosting on a constrained local **Edge Node** versus a powerful remote **Cloud Datacenter**.

### Node Topology
```
                          netem 2.5 ms each way          cpu.max = 0.5 core
   ┌────────┐  eth1   ┌───────────────────────┐  eth1   ┌──────────────┐
   │        ├─────────┤   10.0.1.0/30 link    ├─────────┤  edge  .1.2  │
   │ client │         └───────────────────────┘         └──────────────┘
   │        │
   │  bots  │  eth2   ┌───────────────────────┐  eth1   ┌──────────────┐
   │ probes ├─────────┤   10.0.2.0/30 link    ├─────────┤ cloud  .2.2  │
   └────────┘         └───────────────────────┘         └──────────────┘
                          netem 20 ms each way            cpu.max = 4.0 cores
```

| Container Node | Role | CPU Allocation | Network Routing Delay |
|---|---|---|---|
| `clab-edgegame-client` | Synthetic load generator (runs up to 40 `mineflayer` bots & ICMP latency probes). | Uncapped (Pinned to isolated CPU cores) | Reference source |
| `clab-edgegame-edge` | Simulated micro-datacenter or 5G cell tower edge server running Minecraft (Paper 1.21.4). | Capped at **0.5 CPU cores** (`cpu.max`) | **5 ms RTT** (`eth1`, via 2.5ms egress `netem`) |
| `clab-edgegame-cloud` | Simulated centralized cloud datacenter server running Minecraft (Paper 1.21.4). | Capped at **4.0 CPU cores** (`cpu.max`) | **40 ms RTT** (`eth2`, via 20.0ms egress `netem`) |

> **Note on Network Adapters:**
> - `eth0`: Administrative Docker management network (`172.20.20.x`) used for health checks and RCON execution without adding noise to experimental traffic.
> - `eth1`: The Edge gameplay network link (`10.0.1.0/30`).
> - `eth2`: The Cloud gameplay network link (`10.0.2.0/30`).

---

## 2. Environment Prerequisites (WSL2 / Linux)

If running on Windows, you **must** execute this project inside a **WSL2 Linux distribution** (such as Ubuntu, Debian, or Kali Linux) with kernel 5.15+ to support Linux cgroups v2 and network namespaces.

### Step 1: Install System Dependencies
Open your Linux / WSL2 terminal and install the toolchain:

```bash
# Update packages and install Docker, Node.js, npm, curl, and git
sudo apt update && sudo apt install -y docker.io curl git npm nodejs

# Start the Docker daemon service
sudo service docker start

# Install Containerlab via official installation script
bash -c "$(curl -sL https://get.containerlab.dev)"
```

### Step 2: Configure Non-Root Docker & Containerlab Access
All testbed orchestration scripts (`up.sh`, `prepare.sh`, `collect.sh`) invoke `docker` directly without `sudo`. You must configure user permissions:

```bash
# Add your user to the Docker and Containerlab admin groups
sudo usermod -aG docker $USER
sudo usermod -aG clab_admins $USER

# Fix Docker daemon UNIX socket permissions
sudo chmod 666 /var/run/docker.sock

# Activate permissions in your active terminal session
newgrp docker
newgrp clab_admins
```

### Step 3: Install Bot Library Dependencies
Navigate to the `bots/` folder and install the required `mineflayer` Node.js library:
```bash
cd ~/edge-game-placement/bots
npm ci
cd ..
```

---

## 3. Pre-Flight Configuration Tweaks

### 1. Adjust CPU Core Pinning (If machine has < 24 logical cores)
The default topology assumes a CPU with at least 24 logical cores (`0` through `23`). Check your system's core count:
```bash
nproc
```
* **If `nproc` prints 24 or higher:** No edits are required.
* **If `nproc` is lower than 24 (e.g., `22` cores, indexing `0-21`):** You must modify `topology/edge-cloud.clab.yml` so that container CPU assignments fit within your hardware limits without sharing cores across nodes.
  
  Example fix for a **22-core** machine (changes client pinning from `8-23` to `8-21`):
  ```bash
  sed -i 's/"8-23"/"8-21"/' topology/edge-cloud.clab.yml
  ```

---

## 4. Building the "Golden Seed" Server Volume

Because Minecraft generates ~500MB of initial world data on startup, booting fresh world files during active experiments causes heavy CPU starvation on the weak `0.5-core` edge server. We must pre-build a baseline world volume from scratch.

> **Why download via CDN?** Relying on Docker image auto-downloading (`TYPE=PAPER`) often triggers Java Netty SSL connection resets (`error -104`) or HTTP 410 errors because legacy PaperMC v2 endpoints have retired. Downloading directly via Paper v3 CDN resolves this cleanly.

Execute these commands step-by-step from your project root directory (`~/edge-game-placement`):

### Step 1: Download Paper 1.21.4 (Build 232)
```bash
curl -o paper-1.21.4-232.jar -L "https://fill-data.papermc.io/v1/objects/5ee4f542f628a14c644410b08c94ea42e772ef4d29fe92973636b6813d4eaffc/paper-1.21.4-232.jar"
```
*(Verify download success with `ls -lh paper-1.21.4-232.jar` — file size must be **~49 MB / 51 MB**, NOT a tiny text error response).*

### Step 2: Create Volume & Inject JAR Archive
```bash
docker volume create mcseed_vol
docker run --rm -v mcseed_vol:/data -v "$PWD":/src alpine cp /src/paper-1.21.4-232.jar /data/
```

### Step 3: Boot Temporary Seed Server in CUSTOM Mode
```bash
docker run -d --name mcseed -p 25565:25565 -v mcseed_vol:/data \
  -e EULA=TRUE -e TYPE=CUSTOM -e CUSTOM_SERVER=/data/paper-1.21.4-232.jar -e ONLINE_MODE=FALSE \
  itzg/minecraft-server
```

### Step 4: Wait for World Generation to Finish (~1-2 minutes)
Check server loading status by running:
```bash
docker exec mcseed mc-monitor status --host 127.0.0.1
```
*(Repeat every 20 seconds until it prints your Minecraft version and reports `status OK / success`. During initial world creation, `connection refused` is expected).*

### Step 5: Apply Experiment Settings & Reboot
Once status succeeds, configure max player limits and disable anti-throttling limits:
```bash
docker exec mcseed sh -c "sed -i 's/^max-players=.*/max-players=100/' /data/server.properties"
docker exec mcseed sh -c "sed -i 's/connection-throttle:.*/connection-throttle: -1/' /data/bukkit.yml"
docker restart mcseed
```
*(Wait **15 seconds** after restart before proceeding).*

### Step 6: Grant Admin Privileges to Synthetic Bots
Grant operator (`op`) permissions to `bot0` through `bot39` so Minecraft's anti-spam firewall does not disconnect bots when broadcasting latency measurement packets:
```bash
for i in $(seq 0 39); do docker exec mcseed rcon-cli op bot$i >/dev/null 2>&1; done
```

### Step 7: Export Topology Node Files & Clean Up
Let `prepare.sh` extract the golden baseline into `topology/nodes/edge` and `topology/nodes/cloud`:
```bash
cd topology
./prepare.sh mcseed_vol
cd ..
docker rm -f mcseed
```
*(You will see `prepare.sh` complete with `==> done` showing two folders around ~247MB each).*

---

## 5. Deploying the Testbed

With dependencies and server world files prepared, deploy the Containerlab edge-cloud topology:

```bash
cd ~/edge-game-placement/topology
./up.sh
```

### What `./up.sh` does automatically:
1. Compiles the custom Docker client image (`edgegame-client:1`). *Note: The first build pulls a ~1GB Node.js base image; subsequent executions utilize Docker cache and take zero seconds.*
2. Spawns the Containerlab topology (`clab-edgegame-client`, `edge`, and `cloud`).
3. Waits (~40–60s) for both Minecraft servers to pass readiness probes.
4. Executes `netem.sh` to apply network routing delays (`2.5 ms` on `eth1` edge link, `20.0 ms` on `eth2` cloud link).
5. Runs `verify.sh` to confirm cgroups v2 CPU quotas and latency parameters.

**Do not interrupt `./up.sh`. Proceed only after terminal displays:**
```
ALL CHECKS PASSED
```

### Post-Deployment Security Fix: Re-op Bots on Live Servers
To ensure that RCON permissions are active on freshly deployed instances before running tests, run:
```bash
for i in $(seq 0 39); do 
  docker exec clab-edgegame-edge rcon-cli op bot$i >/dev/null 2>&1
  docker exec clab-edgegame-cloud rcon-cli op bot$i >/dev/null 2>&1
done
```

---

## 6. Running Prototype Experiments & Analysis

All experiment workflows are managed by `controller/collect.sh`. The controller instructs synthetic Node.js Minecraft bots (`bot.js` / `probe.js`) to log in, walk around to generate realistic physics computation, and emit timestamp chat frames every 1,000 milliseconds to isolate application-layer RTT from ICMP network ping and server tick lag (MSPT & TPS).

### 1. Prototype Smoke Test (60 Seconds)
Run a rapid 60-second verification test using 5 active players connected directly to the Edge server (`10.0.1.2`):
```bash
cd ~/edge-game-placement/controller
./collect.sh --targets edge --loads 5 --duration 60 --idle 20 --tag prototype_run
```

### 2. Inspecting Experiment Output
As experiments finish, raw measurement streams are formatted into CSV documents stored under `results/raw/`:
```bash
# List all data files generated during the smoke test
ls -lh ../results/raw/prototype_run/edge-5bots/

# Inspect real-time Application RTT latency measurements recorded by simulated bots
head -n 15 ../results/raw/prototype_run/edge-5bots/bot.csv

# View server CPU load, Ticks Per Second (TPS), and Milliseconds Per Tick (MSPT)
head -n 15 ../results/raw/prototype_run/edge-5bots/server.csv

# View experiment summary and parameter metadata
cat ../results/raw/prototype_run/edge-5bots/meta.json
```

### 3. Executing the Full Scientific Evaluation Grid
To reproduce the core discovery of this project—proving how heavy player density saturates a weak Edge CPU (`0.5 cores`) and creates server processing queues that degrade game latency far beyond the network latency of a remote Cloud datacenter—run the full evaluation sweep (~40 minutes):
```bash
./collect.sh --tag edge_vs_cloud_study
```
This automatically evaluates all grid combinations of targets (`edge`, `cloud`) across player densities of `1, 5, 10, 20, 30, and 40 bots`.

---

## 7. Tearing Down & Maintenance

When you are finished conducting experiments, cleanly dismantle the virtual networking bridges and running containers:

```bash
cd ~/edge-game-placement/topology
./down.sh
```

* **Standard Teardown (`./down.sh`):** Shuts down containers and network namespaces while preserving your generated server world data inside `nodes/edge/` and `nodes/cloud/` for immediate reuse on next start.
* **Deep Clean (`./down.sh --clean`):** Shuts down lab and deletes the ~500MB `nodes/` directories (you will need to re-run `./prepare.sh mcseed_vol` before deploying again).
