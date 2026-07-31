# Share model weights across nodes with NFS — one copy, every node

**Problem.** You want to serve a large model across N machines with tensor parallelism. Every node
needs to read the weights. The obvious approach — copy the checkpoint to every node — costs
`size × N` of disk and a long rsync before every new model, and it simply fails when a node's disk
is smaller than the model.

**Solution.** Export the model directory from one node over NFS and mount it read-only on the
others. The weights exist **once**. Workers read them over the network at load time, page them into
RAM, and never touch their own disk.

Real numbers from the fleet this was built on — 4× DGX Spark (GB10, 121 GB unified memory each) on a
200 Gb/s RoCE fabric:

| | local copies | NFS share |
|---|---:|---:|
| DeepSeek-V4-Flash-0731 (156 GB) on 4 nodes | 624 GB | **156 GB** |
| whole model library | 6.8 TB | **1.7 TB** |
| adding a new model | rsync to N nodes | drop it in one directory |

One node in that fleet has **53 GB free**. It serves a 156 GB model. Without NFS that is not a
tuning problem, it is impossible.

**Verified with:** vLLM multi-node TP (`--nnodes` / `--node-rank` / `--headless`), DeepSeek-V4-Flash
(DSpark), and GLM-5.2. Nothing here is model-specific — it is a filesystem underneath an unmodified
serving stack.

---

## The one thing that will bite you

> **An NFS mount is not persistent unless you make it persistent, and when it drops, nothing tells
> you.** The worker fails deep inside the model loader with a confusing error while the head node
> hangs for ~10 minutes at distributed init. It looks like a networking or NCCL problem. It is not.

**Every launcher must verify the mount before starting, and fail closed if it is missing.** That
single check is worth more than everything else in this repo. See
[`docs/FAILURE-MODES.md`](docs/FAILURE-MODES.md).

---

## Quickstart

Terms: **head** = the node holding the weights (also usually rank 0). **worker** = any node that
reads them.

### 1. On the head — export the directory

```bash
sudo ./setup/head-node-setup.sh /var/tmp/models 192.168.192.0/24
```

Or by hand:

```bash
sudo apt-get install -y nfs-kernel-server
echo '/var/tmp/models 192.168.192.0/24(rw,sync,no_root_squash,no_subtree_check,insecure)' | sudo tee -a /etc/exports
sudo exportfs -ra
sudo systemctl enable --now nfs-server rpcbind
```

### 2. On each worker — mount it read-only

```bash
sudo ./setup/worker-mount.sh 192.168.192.1 /var/tmp/models
```

Or by hand:

```bash
sudo apt-get install -y nfs-common
sudo mkdir -p /var/tmp/models
sudo mount -t nfs -o ro,hard,proto=tcp,rsize=1048576,wsize=1048576 \
    192.168.192.1:/var/tmp/models /var/tmp/models
```

### 3. Make it survive a reboot

The default state is that it does **not**. Add to `/etc/fstab` on each worker:

```
192.168.192.1:/var/tmp/models  /var/tmp/models  nfs  ro,hard,proto=tcp,rsize=1048576,wsize=1048576,_netdev,x-systemd.automount,x-systemd.mount-timeout=30  0  0
```

`_netdev` waits for the network. `x-systemd.automount` mounts on first access instead of at boot,
so a head node that is still coming up does not block the worker's boot.

### 4. Verify before every launch

```bash
./setup/verify.sh /var/tmp/models/my-model-dir
```

Exits non-zero if the weights are not readable. Wire this into your launcher — do not make it
optional.

---

## Using it with vLLM multi-node

Point every node at the **same path**. The head reads locally, workers read over NFS, and vLLM
neither knows nor cares:

```bash
# head (rank 0)
docker run --gpus all --network host \
  -v /var/tmp/models:/models \
  vllm-image --model /models/my-model --tensor-parallel-size 2 \
             --nnodes 2 --node-rank 0 --master-addr 192.168.192.1

# worker (rank 1) — identical -v, identical --model
docker run --gpus all --network host \
  -v /var/tmp/models:/models \
  vllm-image --model /models/my-model --tensor-parallel-size 2 \
             --nnodes 2 --node-rank 1 --master-addr 192.168.192.1 --headless
```

The bind-mount path inside the container must match on every node, because vLLM passes the model
path to every rank as a string. A worker that mounts elsewhere will fail to resolve it and — because
the string looks like a HuggingFace repo id — will try to reach the Hub and produce a validation
error rather than a file-not-found. See [`docs/VLLM-INTEGRATION.md`](docs/VLLM-INTEGRATION.md).

---

## What this costs you

Be honest about the trade-offs before adopting it:

- **Load time.** Workers pull the full checkpoint over the network on every cold start. At 200 Gb/s
  this is not the bottleneck; on 10 GbE a 156 GB model takes ~2 minutes minimum, realistically more.
- **Head-node page-cache pressure.** Serving N workers pulls the checkpoint through the head's page
  cache. On a box that is *also* running a model in unified memory, this competes for RAM. We have
  measured a head node dropping to 17 GB available while two workers loaded. It is reclaimable and
  did not cause failures, but stagger your worker starts on memory-tight hardware.
- **A single point of failure.** If the head goes down, workers lose the weights. With `hard` mounts
  they block rather than error, which is usually what you want, but it does mean the head is now
  infrastructure.
- **Not for training.** This is a read-mostly pattern for serving. Concurrent writes across nodes
  need real coordination.

If you have plentiful local disk on every node and rarely change models, plain local copies are
simpler and faster to load. NFS wins when disks are uneven, models are large, or you swap models
often.

---

## Repo contents

| path | what |
|---|---|
| [`setup/head-node-setup.sh`](setup/head-node-setup.sh) | Install + configure the NFS server, export a directory |
| [`setup/worker-mount.sh`](setup/worker-mount.sh) | Mount on a worker, optionally persist to fstab |
| [`setup/verify.sh`](setup/verify.sh) | Preflight check — call this from your launcher |
| [`docs/FAILURE-MODES.md`](docs/FAILURE-MODES.md) | Every failure we actually hit, with its signature and fix |
| [`docs/TUNING.md`](docs/TUNING.md) | NFS v3 vs v4.2, rsize/wsize, hard vs soft, page cache |
| [`docs/VLLM-INTEGRATION.md`](docs/VLLM-INTEGRATION.md) | Multi-node vLLM specifics and the fail-closed launcher pattern |
| [`examples/deepseek-v4-flash.md`](examples/deepseek-v4-flash.md) | 156 GB MoE, TP=2 across two nodes |
| [`examples/glm-5.2.md`](examples/glm-5.2.md) | TP=4 across four nodes |
| [`AGENTS.md`](AGENTS.md) | Condensed operating instructions for AI agents |

---

## Topology notes

Any node can be a head; it is just a directory export. In the reference fleet, node 1 exports to
nodes 2/3/4 **and** node 2 separately exports a different directory to node 3. There is no central
server role — it is peer-to-peer, per-directory.

Export read-write only if something genuinely needs to write (a shared HF cache, for example).
Mount **read-only on clients** regardless — it costs nothing and prevents a worker from corrupting
the shared checkpoint. The reference fleet exports `rw` and mounts `ro` everywhere.

## License

MIT.
