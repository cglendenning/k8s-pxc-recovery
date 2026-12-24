# Percona Operator for MySQL (PXC + HAProxy) — Diagnostic & Safe Recovery Tool

`pxc-recover.sh` diagnoses `CrashLoopBackOff` pods in a Kubernetes **Percona XtraDB Cluster (PXC)** managed by the **Percona Operator for MySQL** (with **HAProxy**) and walks through methodical, **zero-data-loss** recovery.

## Modes & Safety Guarantees
- **Diagnose-Only (Default):** Running without flags is 100% read-only—diagnoses the exact root cause and prints the prescribed remediation plan without mutating the cluster.
- **Interactive Gated Mode (`--remediate`):** Diagnoses, prescribes, and prompts `[y/N]` before executing each fix.
- **Autonomous Self-Healing Mode (`--auto` / `-y`):** Diagnoses, prescribes, and **automatically executes** all safe zero-data-loss fixes end-to-end without prompting—including online PVC expansion (if StorageClass allows), OOM memory limit bump, liveness/startup probe relaxation, active SST wait auto-extension, highest-`seqno` full-cluster bootstrap, L1/L2 joiner SST resync, and HAProxy recovery.
- **Zero-Data-Loss Hard Walls (Enforced in ALL Modes):**
  - Never deletes PVCs (`kubectl delete pvc` does not exist in the script).
  - Never resets a joiner's datadir unless a **different** PXC pod is live-verified healthy Primary.
  - Never guesses a bootstrap node on a full crash if no valid `seqno` can be recovered.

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

# 4. Fully autonomous self-healing recovery (diagnoses, prescribes & executes safe fixes automatically)
./pxc-recover.sh -n <namespace> -c <cluster-name> --auto
```

## Diagnostic Phases & Root Causes Handled

| Phase | What It Inspects |
| :---: | :--- |
| **1. Preflight & CR** | `PerconaXtraDBCluster` CR state, `spec.pause`, `spec.pxc.autoRecovery`, `spec.pxc.size`, HAProxy config, and Percona Operator pod error logs. |
| **2. Pod & Event Triage** | Every PXC and HAProxy pod's `Ready` state, restarts, waiting/terminated reasons (`CrashLoopBackOff`, `OOMKilled`), last exit code, and recent Kubernetes Warning events. |
| **3. Storage & Locks** | PVC bound status/capacity, `/var/lib/mysql` disk usage (`df -P`), and Percona state markers (`sleep-forever`, `sst_in_progress`, `bootstrap.lock`, `full-cluster-crash`, `gvwstate.dat`). |
| **4. Galera `seqno` & TLS Audit** | Reads `grastate.dat` (via `pxc` or `logs` sidecar) and container + `/var/lib/mysql/mysqld-error.log` across all pods to build a full `UUID:seqno:safe_to_bootstrap` table, checks `cert-manager` `Certificate` objects and `openssl x509` expiration dates on `<cluster>-ssl-internal` / `<cluster>-ssl` / mounted TLS secrets, and compares mounted certs against `mysqld`'s live in-memory cert on the Primary. |
| **5. Classification** | Classifies `CLUSTER_PAUSED`, `TLS_CERT_EXPIRED`, `DISK_FULL`, `OOM_KILLED`, `CONFIG_ERROR`, `STALE_SLEEP_FOREVER`, `FULL_CLUSTER_CRASH`, `PARTIAL_NODE_CRASH_SST`, and `HAPROXY_DEGRADED`. |
| **6. Gated Self-Healing** | Executes sequential recovery (`--remediate` with `[y/N]` or `--auto` unattended): backs up & rotates expired TLS secrets via graceful `spec.pause=true` → delete expired secrets → `spec.pause=false` → verify fresh certs, auto-fixes OOM / PVC expansion / probe timeouts / invalid `my.cnf` options, tracks new Pod UIDs across restarts, auto-extends active SSTs, and runs L1/L2 joiner recovery only after live-verifying a healthy Primary. |
