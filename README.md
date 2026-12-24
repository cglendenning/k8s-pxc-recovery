# Percona Operator for MySQL (PXC + HAProxy) — Diagnostic & Safe Recovery Tool

`pxc-recover.sh` diagnoses `CrashLoopBackOff` pods in a Kubernetes **Percona XtraDB Cluster (PXC)** managed by the **Percona Operator for MySQL** (with **HAProxy**) and walks through methodical, **zero-data-loss** recovery.

## Safety Guarantees
- **100% Read-Only by Default:** Running without `--remediate` performs zero cluster mutations and prints the exact diagnosis and recommended commands.
- **Explicit Interactive Gate (`--remediate`):** Prompts `[y/N]` (default `No`) before **every single** mutating `kubectl` command, showing the exact command and safety impact first.
- **Zero Destructive PVC/Data Operations:** Never deletes PersistentVolumeClaims (`pvc`), never drops tables, and never wipes InnoDB data directories.
- **Never Bootstraps Blindly:** Audits `/var/lib/mysql/grastate.dat` and logs across **all** PXC pods first (and uses Percona's `/var/lib/mysql/sleep-forever` + `mysqld --wsrep-recover` if `seqno: -1` across all pods) to select the node with the **highest `seqno`** before setting `safe_to_bootstrap: 1` (with an automatic backup of `grastate.dat`).
- **Hard-Stops on Non-Restartable Faults:** Refuses to blindly restart pods when `DISK_FULL`, `OOM_KILLED` (`exit 137`), or `CONFIG_OR_TLS_ERROR` is detected, giving exact remediation instructions instead.

## Prerequisites
- `kubectl` configured for your Kubernetes cluster
- `jq` (`brew install jq` on macOS, `sudo apt install jq` on Ubuntu/WSL2)
- Works on Bash 3.2+ (macOS, Linux, Windows WSL2)

## Download

```bash
git clone https://github.com/cglendenning/k8s-pxc-recovery.git
cd k8s-pxc-recovery
chmod +x pxc-recover.sh
```

## Usage

```bash
# 1. Read-only diagnosis (auto-detects cluster name if only one PXC CR exists in the namespace)
./pxc-recover.sh -n <namespace>

# 2. Read-only diagnosis for a specific cluster + save full evidence bundle for postmortem/tickets
./pxc-recover.sh -n <namespace> -c <cluster-name> --report-dir ./diag-$(date +%Y%m%d-%H%M%S)

# 3. Interactive, gated zero-data-loss recovery (asks [y/N] before each step)
./pxc-recover.sh -n <namespace> -c <cluster-name> --remediate
```

## Diagnostic Phases & Root Causes Handled

| Phase | What It Inspects |
| :---: | :--- |
| **1. Preflight & CR** | `PerconaXtraDBCluster` CR state, `spec.pause`, `spec.pxc.autoRecovery`, `spec.pxc.size`, HAProxy config, and Percona Operator pod error logs. |
| **2. Pod & Event Triage** | Every PXC and HAProxy pod's `Ready` state, restarts, waiting/terminated reasons (`CrashLoopBackOff`, `OOMKilled`), last exit code, and recent Kubernetes Warning events. |
| **3. Storage & Locks** | PVC bound status/capacity, `/var/lib/mysql` disk usage (`df -P`), and Percona state markers (`sleep-forever`, `sst_in_progress`, `bootstrap.lock`, `full-cluster-crash`, `gvwstate.dat`). |
| **4. Galera `seqno` Matrix** | Reads `grastate.dat` (via `pxc` or `logs` sidecar) and current/`--previous` logs across all pods to build a full `UUID:seqno:safe_to_bootstrap` table + live Galera status on healthy nodes. |
| **5. Classification** | Classifies `CLUSTER_PAUSED`, `DISK_FULL`, `OOM_KILLED`, `CONFIG_OR_TLS_ERROR`, `STALE_SLEEP_FOREVER`, `FULL_CLUSTER_CRASH`, `PARTIAL_NODE_CRASH_SST`, and `HAPROXY_DEGRADED`. |
| **6. Gated Self-Healing** | Executes sequential recovery with `[y/N]` confirmation on every mutation, live status/log streaming while waiting, **automatic fail-fast + deep post-failure diagnosis** if a pod stalls or crashes again, **smart SST auto-extension** (never interrupting an active XtraBackup transfer), and graduated L1/L2 joiner recovery only after live-verifying a healthy Primary node. |
