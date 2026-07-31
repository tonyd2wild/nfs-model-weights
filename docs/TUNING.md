# Tuning

Defaults that matter, and why. Settings below are what the reference fleet actually runs — 4× DGX
Spark on a 200 Gb/s RoCE fabric, checkpoints 100–200 GB.

---

## Mount options

The recommended client line:

```
ro,hard,proto=tcp,rsize=1048576,wsize=1048576,timeo=600,retrans=2
```

### `ro` — read-only on clients

Workers never write weights. Mounting read-only costs nothing and removes any possibility of a
worker corrupting the shared checkpoint. Export `rw` from the head if something else needs to write
(a shared HF cache); still mount `ro` on nodes that only read.

The reference fleet exports `rw` and mounts `ro` on every worker.

### `hard` vs `soft` — use `hard`

This is the one people get wrong.

- **`hard`**: on a server hiccup, the client blocks and retries indefinitely.
- **`soft`**: returns an I/O error after `timeo` × `retrans`.

`soft` sounds safer and is actively dangerous here. A transient blip mid-load surfaces as a
truncated read, which the loader reports as a corrupt shard or a shape mismatch — sending you
hunting for a bad checkpoint that is perfectly fine. `hard` turns the same blip into a pause that
resolves itself.

A hung mount is easy to identify (`timeout 10 ls` fails). Silent data corruption is not.

### `rsize` / `wsize` — 1 MB

Model loading is large sequential reads. Defaults are often much smaller and add real time to a
150 GB+ load. 1048576 is the practical maximum most servers negotiate.

Confirm what was actually negotiated (the server can hand back less than you asked for):

```bash
nfsstat -m | grep -E 'rsize|wsize'
```

### `timeo=600` / `retrans=2`

`timeo` is in deciseconds — 600 = 60 seconds. Combined with `hard`, the client waits patiently
through a slow or briefly-unavailable head instead of storming it with retries.

### `_netdev`, `x-systemd.automount` — for fstab only

`_netdev` waits for networking before mounting. `x-systemd.automount` defers the mount until first
access, so a worker rebooting while the head is still down does not block its own boot on a server
that is not up yet. Pair with `x-systemd.mount-timeout=30` to bound the wait.

---

## NFS v3 vs v4.2

**Both work. Do not spend time on this.**

The reference fleet runs a genuine mix against the *same export* — one worker on v3, another on
v4.2, with no measured difference in load time:

```
node2 → vers=3    ro  from 192.168.192.1
node4 → vers=4.2  ro  from 192.168.192.1
```

Practical differences:

| | v3 | v4.2 |
|---|---|---|
| `showmount -e` works | yes | no (no MOUNT protocol) |
| ports needed | 111 + 2049 (+ rpc.mountd) | 2049 only |
| firewall friendliness | worse | better |
| stateless | yes | no (server tracks clients) |

Pick **v4.2** for a new setup — one port is easier to firewall. Pin explicitly if you need
determinism:

```bash
sudo mount -t nfs -o ro,hard,vers=4.2,proto=tcp,rsize=1048576,wsize=1048576 \
    192.168.192.1:/var/tmp/models /var/tmp/models
```

If you omit `vers`, the client negotiates the highest version both sides support — which is why one
fleet can end up with a mix without anyone choosing it.

---

## Export options

```
/var/tmp/models 192.168.192.0/24(rw,sync,no_root_squash,no_subtree_check,insecure)
```

- **`192.168.192.0/24`** — always scope to your private fabric subnet. Never `*`, never `0.0.0.0/0`.
- **`no_root_squash`** — lets a client's root read as root. Convenient for containers running as
  root; it also means **a root user on any client subnet host has root-equivalent access to this
  directory**. Only acceptable on a trusted private fabric. If your subnet is not fully trusted, drop
  it and fix file ownership instead.
- **`no_subtree_check`** — recommended default; avoids problems when files are renamed while open.
- **`insecure`** — permits client source ports above 1024. Needed by containerized clients that do
  not bind privileged ports. Not a meaningful weakening on a trusted subnet.
- **`sync`** — safe default. `async` is faster for writes and irrelevant for a read-mostly weight
  share; not worth the risk.

Apply changes without a restart:

```bash
sudo exportfs -ra
```

Restarting `nfs-server` while workers are mounted invalidates their handles — see
[FAILURE-MODES.md #4](FAILURE-MODES.md#4-stale-nfs-file-handle-after-the-head-restarted-its-export).

---

## Network

Put NFS on your fastest fabric. If nodes have both a management NIC and a high-speed interconnect,
address the head by its **fabric** IP so traffic does not take the slow path:

```bash
# fabric, 200 Gb/s
sudo mount -t nfs ... 192.168.192.1:/var/tmp/models /var/tmp/models
# NOT the management address
```

Sanity-check the path you are actually using:

```bash
ip route get 192.168.192.1
```

**RDMA (`proto=rdma`) is not required.** On a 200 Gb/s RoCE fabric, TCP-over-RoCE already moves a
156 GB checkpoint faster than the loader can parse it. NFS over RDMA adds configuration surface for
no measurable gain at this scale.

---

## Page cache on the head

Serving files pulls them through the head's page cache. On unified-memory hardware where host and
GPU share one pool, that competes with the model you are serving.

Watch **available**, not **free** — a near-zero `free` with healthy `available` is normal:

```bash
free -g | awk 'NR==2{print "available: "$7"G of "$2}'
vmstat 1 3 | tail -1 | awk '{print "si="$7" so="$8}'   # both 0 = not paging
```

Measured on this fleet: a head serving its own model dropped to 17 GB available of 121 GB while two
workers cold-loaded 156 GB. Reclaimable, no swap activity, no failures — but stagger worker starts
on memory-tight hardware rather than starting three at once.

Do **not** reach for `drop_caches` as routine practice; you are throwing away the cache that makes
the *next* worker's load fast.

---

## Measuring throughput

Read a shard straight through, bypassing cache:

```bash
sudo sysctl -w vm.drop_caches=1 >/dev/null     # on the CLIENT only
dd if=/var/tmp/models/my-model/model-00001-of-00048.safetensors \
   of=/dev/null bs=1M count=4096 status=progress
```

Expect roughly:

| fabric | practical read |
|---|---|
| 1 GbE | ~110 MB/s |
| 10 GbE | ~1.1 GB/s |
| 100 GbE+ | 2–5 GB/s (server storage becomes the limit) |

If you are far below the line for your fabric, check `rsize` negotiation first, then whether you are
accidentally routing over the management NIC.
