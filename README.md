# Jackfruit — Supervised Linux Container Runtime & Kernel Memory Monitor

A lightweight, high-performance Linux container runtime and kernel memory monitoring subsystem written in C. Jackfruit provides namespace-based process and filesystem isolation, a multi-threaded supervised daemon with bounded-buffer logging, UNIX domain socket IPC, and a dedicated Linux Kernel Module (LKM) for real-time Resident Set Size (RSS) memory limit enforcement.

---

## Architecture Overview

```
                          +-----------------------------------+
                          |            CLI Client             |
                          | (engine start/run/ps/logs/stop)   |
                          +-----------------+-----------------+
                                            |
                                 UNIX Socket Control IPC
                                (/tmp/mini_runtime.sock)
                                            |
                                            v
+-----------------------------------------------------------------------------------+
| Supervisor Daemon (engine supervisor)                                             |
|                                                                                   |
|  +---------------------+   +---------------------+   +--------------------------+ |
|  | Container Manager   |   | Signal Handler      |   | Bounded Buffer Logger    | |
|  |  - clone() + NS     |   |  - SIGCHLD Reaper   |   |  - Mutex + Condvars      | |
|  |  - chroot isolation |   |  - Graceful SIGTERM |   |  - Per-container files   | |
|  +----------+----------+   +---------------------+   +------------^-------------+ |
|             |                                                     |               |
|             | fork/clone                                          | stdout/stderr |
|             v                                                     | (Pipes)       |
|  +----------------------------------------------------------------+-------------+ |
|  | Container Processes (Isolated via CLONE_NEWPID, CLONE_NEWUTS, CLONE_NEWNS)   | |
|  |  - Container Alpha (PID 1 inside, Alpine Rootfs)                             | |
|  |  - Container Beta  (PID 1 inside, Alpine Rootfs)                             | |
|  +------------------------------------------------------------------------------+ |
+------------------------------------------+----------------------------------------+
                                           |
                                ioctl registration
                               (/dev/container_monitor)
                                           |
                                           v
+-----------------------------------------------------------------------------------+
| Kernel Module Monitor (monitor.ko)                                                |
|                                                                                   |
|  - Character Device Driver (`/dev/container_monitor`)                             |
|  - 1 Hz Timer Callback inspecting `task_struct->mm->rss_stat`                      |
|  - Soft Limit: Non-intrusive warning emitted to `dmesg`                           |
|  - Hard Limit: Immediate `SIGKILL` delivery from kernel space                      |
+-----------------------------------------------------------------------------------+
```

### Core Components

1. **User-Space Runtime & Supervisor Daemon (`src/engine.c`)**
   - **Isolation:** Spawns containers using `clone()` with `CLONE_NEWPID` (private PID namespace), `CLONE_NEWUTS` (private hostname), and `CLONE_NEWNS` (private mount namespace), coupled with `chroot` root filesystem sandboxing.
   - **Process Lifecycle Management:** The long-running supervisor reaps terminated containers via asynchronous `SIGCHLD` (`waitpid` with `WNOHANG`), preventing zombie process accumulation.
   - **Concurrent Logging Pipeline:** Redirects container `stdout`/`stderr` through pipes into a thread-safe ring buffer (`16` slots) guarded by `pthread_mutex_t` and dual condition variables (`not_full`, `not_empty`), draining asynchronously to disk.
   - **Daemon IPC:** Exposes a non-blocking UNIX domain stream socket (`/tmp/mini_runtime.sock`) handling interactive CLI commands (`start`, `run`, `ps`, `logs`, `stop`).

2. **Kernel-Space Memory Monitor (`src/monitor.c`)**
   - Implemented as a Linux Kernel Module (LKM) exposing `/dev/container_monitor`.
   - Reads exact physical page allocations (`get_mm_rss`) directly from `mm_struct` in kernel context.
   - Periodic 1-second timer inspection eliminates user-space polling race conditions.
   - Enforces a two-tier policy: **Soft Limit** logs an operator warning to `dmesg`; **Hard Limit** terminates offending containers via kernel-level `SIGKILL`.

3. **Workload & Benchmark Suite (`tests/`)**
   - `cpu_hog.c`: CPU-intensive arithmetic workload designed for CFS scheduler evaluation.
   - `memory_hog.c`: Stepwise memory allocator stressing RSS thresholds.
   - `io_pulse.c`: I/O burst generator evaluating scheduler voluntary preemption and responsiveness.

---

## Directory Structure

```
os-jackfruit/
├── src/
│   ├── engine.c                 # Supervisor daemon, container runtime, & CLI client
│   └── monitor.c                # Kernel module for timer-based RSS limit enforcement
├── include/
│   └── monitor_ioctl.h          # Shared ioctl definitions & container registration structs
├── tests/
│   ├── cpu_hog.c                # CPU workload for CFS priority benchmarking
│   ├── memory_hog.c             # Memory pressure workload for soft/hard limit verification
│   └── io_pulse.c               # Burst I/O workload for scheduler responsiveness testing
├── screenshots/                 # Visual proof & experimental evaluation captures
├── .github/
│   └── workflows/
│       └── submission-smoke.yml # Continuous Integration build and CLI smoke check
├── Makefile                     # Multi-target build configuration (Kbuild + user binaries)
├── README.md                    # Systems architecture, design, and benchmarking manual
└── .gitignore                   # Ignores build artifacts, rootfs images, sockets, and logs
```

---

## Getting Started

### Prerequisites

- **OS:** Linux (Ubuntu 22.04 / 24.04 LTS recommended; Secure Boot disabled for kernel module loading)
- **Tools:** `gcc`, `make`, `build-essential`, `linux-headers-$(uname -r)`

```bash
sudo apt update
sudo apt install -y build-essential linux-headers-$(uname -r)
```

### Download Alpine Rootfs

```bash
mkdir -p rootfs
wget https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/x86_64/alpine-minirootfs-3.20.3-x86_64.tar.gz
tar -xzf alpine-minirootfs-3.20.3-x86_64.tar.gz -C rootfs
```

### Build

```bash
# Build runtime, workload binaries, and kernel module
make

# Build user-space targets only (CI / test mode)
make ci
```

---

## Usage Guide

### 1. Start Supervisor Daemon (Terminal 1)

```bash
sudo ./engine supervisor ./rootfs
```

### 2. Manage Containers (Terminal 2)

```bash
# Launch a background container
sudo ./engine start alpha ./rootfs /bin/sh

# Launch a foreground task and await completion
sudo ./engine run test1 ./rootfs /bin/hostname

# List active and historical containers
sudo ./engine ps

# Stream container logs
sudo ./engine logs alpha

# Terminate a container
sudo ./engine stop alpha
```

### 3. Load & Test Kernel Memory Enforcement

```bash
# Insert the kernel module
sudo insmod monitor.ko

# Copy test workload into container rootfs
sudo cp memory_hog ./rootfs/

# Launch container with 5 MiB soft limit and 10 MiB hard limit
sudo ./engine start memtest ./rootfs /memory_hog --soft-mib 5 --hard-mib 10

# Inspect kernel logs for soft warning and hard SIGKILL
dmesg | grep container_monitor
```

### 4. Teardown

```bash
# Stop supervisor via Ctrl+C, then unload module:
sudo rmmod monitor
dmesg | grep container_monitor | tail -5
```

---

## Engineering Analysis & Design Decisions

### 1. Process & Filesystem Isolation
- **Namespaces:** Process isolation is achieved through `CLONE_NEWPID`, giving each container an isolated PID hierarchy where its entry process runs as PID 1. `CLONE_NEWUTS` isolates system hostnames, and `CLONE_NEWNS` provides a private mount table.
- **Root Sandboxing:** `chroot` confines container access strictly within the rootfs hierarchy.
- **Kernel Boundary:** All containers execute on the host kernel. Security is maintained at the syscall interface; network isolation is intentionally shared in this version to eliminate virtual bridge complexity while focusing on core scheduling and memory primitives.

### 2. Concurrency & IPC Model
- **Log Streaming:** Container `stdout` and `stderr` are multiplexed into non-blocking UNIX pipes. Worker threads feed a 16-slot ring buffer synchronized with condition variables (`pthread_cond_t`), decoupling container execution speed from disk I/O latency.
- **Control Channel:** CLI commands communicate with the supervisor via a dedicated UNIX domain stream socket (`/tmp/mini_runtime.sock`), preventing control-plane serialization from interfering with data-plane log streaming.
- **State Integrity:** Access to container metadata nodes is synchronized using `pthread_mutex_t metadata_lock`, preventing race conditions between concurrent CLI requests and asynchronous `SIGCHLD` signal handlers.

### 3. Kernel Memory Limit Enforcement
- **RSS Precision:** Memory limits track Resident Set Size (`get_mm_rss`), measuring actual physical RAM frames mapped to the process address space.
- **Kernel-Space Enforcement:** User-space polling is susceptible to time-of-check to time-of-use (TOCTOU) races where a rogue process allocates gigabytes before user-space can deliver `SIGKILL`. Inspecting RSS within kernel timer callbacks ensures guaranteed, low-latency enforcement.

---

## Scheduler Experiments & Empirical Results

Evaluated on the Linux Completely Fair Scheduler (CFS) using the workloads in `tests/`:

### Experiment 1: CFS Priority Scaling (`nice 0` vs `nice 19`)
Two CPU-bound tasks (`/cpu_hog`) were executed concurrently for 10 seconds under different priority weights:

| Container | Nice Value | CFS Relative Weight | Final Work Completed (Accumulator) |
|:----------|:-----------|:--------------------|:-----------------------------------|
| `cpu_hi2` | `0`        | 1024                | **12,661,912,905,114,267,237**     |
| `cpu_lo2` | `19`       | 15                  | **4,008,391,960,072,671,380**      |

**Observation:** `cpu_hi2` completed **~3.16x more work** than `cpu_lo2`, demonstrating priority-weighted CPU allocation by CFS under contention.

### Experiment 2: CPU-Bound vs I/O-Bound Workload Behavior
A CPU-intensive task (`/cpu_hog`) and an I/O-burst task (`/io_pulse`) were executed concurrently:

| Container | Workload Type | Execution Behavior | CFS Interaction |
|:----------|:--------------|:-------------------|:----------------|
| `cpu_w`   | CPU-Bound     | 100% CPU utilization across 10s | Continuous execution, monotonic vruntime advance |
| `io_w`    | I/O-Bound     | 20 iterations with 200ms sleep | Voluntarily yields CPU; retains responsiveness upon wakeup |

**Observation:** The I/O-bound workload completed in ~4 seconds without starvation. CFS deschedules sleeping tasks, allowing CPU hogs full utilization while immediately prioritizing woken I/O tasks due to their lower virtual runtime (`vruntime`).

---

## Visual Gallery

| Multi-Container Supervision | Container Metadata (`engine ps`) |
|:---:|:---:|
| ![Supervisor Demo](screenshots/ss1.png) | ![ps Output](screenshots/ss2.png) |
| *Supervising concurrent container instances* | *Tracking PIDs, states, uptime, and limits* |

| Concurrent Logging Pipeline | CLI Socket Control Channel |
|:---:|:---:|
| ![Logging Pipeline](screenshots/ss3.png) | ![CLI Control](screenshots/ss4.png) |
| *Bounded buffer log streaming from stdout/stderr* | *UNIX domain socket command routing* |

| Kernel Soft Limit Warning | Kernel Hard Limit SIGKILL |
|:---:|:---:|
| ![Soft Limit dmesg](screenshots/ss5.png) | ![Hard Limit SIGKILL](screenshots/ss6.png) |
| *dmesg warning on soft threshold breach* | *Kernel-enforced SIGKILL on hard threshold breach* |

| CFS Scheduler Evaluation | Graceful Teardown & Reclamation |
|:---:|:---:|
| ![Scheduler Analysis](screenshots/ss7.png) | ![Clean Shutdown](screenshots/ss8.png) |
| *Empirical CFS nice weight comparison* | *Graceful SIGTERM reaping with zero zombies* |

---

## Contributors

- **P Manas Siddhardha**
- **Rohith Karning**
