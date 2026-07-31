# Using NFS-shared weights with multi-node vLLM

vLLM does not know or care that the weights are on NFS. It opens a path. The integration work is
entirely about making that path resolve identically everywhere, and refusing to start when it does
not.

---

## The one invariant

**Every rank must see the model at the same path.** vLLM broadcasts one model-path string to all
ranks. There is no per-rank path override.

With containers, the *bind-mount target* is the contract. Host paths may differ:

```bash
# head: weights live locally at /var/tmp/models
-v /var/tmp/models:/models

# worker: same weights arrive over NFS, mounted at /var/tmp/models
-v /var/tmp/models:/models

# both:
--model /models/my-model
```

---

## Minimal two-node launch

```bash
IMG=my-vllm-image
MODEL=/models/my-model
MASTER=192.168.192.1

# --- head (rank 0) ---
docker run --gpus all -d --network host --ipc host --shm-size 10g \
  --ulimit memlock=-1 \
  -v /var/tmp/models:/models \
  --name vllm_head "$IMG" \
    --model "$MODEL" --served-model-name my-model \
    --tensor-parallel-size 2 \
    --nnodes 2 --node-rank 0 --master-addr "$MASTER" --master-port 29500 \
    --port 8000

# --- worker (rank 1) ---
docker run --gpus all -d --network host --ipc host --shm-size 10g \
  --ulimit memlock=-1 \
  -v /var/tmp/models:/models \
  --name vllm_worker "$IMG" \
    --model "$MODEL" \
    --tensor-parallel-size 2 \
    --nnodes 2 --node-rank 1 --master-addr "$MASTER" --master-port 29500 \
    --headless
```

Only three things differ between them: `--node-rank`, `--headless` on the worker, and the API port
on the head.

---

## Fail-closed launcher pattern

This is the most valuable thing in this repo. **Verify the mount before starting, and exit non-zero
if it is missing.**

Without it, a missing mount costs ~10 minutes: the worker dies inside the model loader with a
HuggingFace validation error while the head sits in `init_process_group` waiting for a rank that
already exited. With it, you get one clear line, immediately.

```bash
#!/usr/bin/env bash
set -euo pipefail
RANK="${1:?usage: launch.sh <0|1>}"

MODELS=/var/tmp/models
MODEL_DIR="$MODELS/my-model"
MASTER=192.168.192.1

# --- fail closed on the two things that silently break multi-node serving ---
if [ ! -f "$MODEL_DIR/config.json" ]; then
  echo "FATAL: weights not visible at $MODEL_DIR on $(hostname)." >&2
  echo "       If this is a worker, the NFS mount from $MASTER has dropped. Remount:" >&2
  echo "       sudo mount -t nfs -o ro,hard,proto=tcp $MASTER:$MODELS $MODELS" >&2
  exit 1
fi

SHARDS=$(find "$MODEL_DIR" -maxdepth 1 -name '*.safetensors' | wc -l)
if [ "$SHARDS" -lt 1 ]; then
  echo "FATAL: $MODEL_DIR has no safetensors shards (partial copy?)." >&2
  exit 1
fi

echo "preflight OK: $SHARDS shards visible at $MODEL_DIR on $(hostname)"

HEADLESS=""; [ "$RANK" != "0" ] && HEADLESS="--headless"
docker run --gpus all -d --network host --ipc host --shm-size 10g \
  --ulimit memlock=-1 -v "$MODELS:/models" \
  --name "vllm_r$RANK" my-vllm-image \
    --model /models/my-model --tensor-parallel-size 2 \
    --nnodes 2 --node-rank "$RANK" --master-addr "$MASTER" --master-port 29500 \
    $HEADLESS
```

Or call the bundled checker and let it do the work:

```bash
./setup/verify.sh /var/tmp/models/my-model --min-shards 40 || exit 1
```

---

## Launch order

Start the **head first**, then workers within its init timeout (~10 min by default). The head opens
the rendezvous; workers connect to it.

Starting a worker first is harmless — it retries — but a worker started long before the head just
burns its own timeout.

---

## Load time and what to expect

Workers read the full checkpoint over the network on every cold start. Nothing is cached on their
disks by design.

Measured on this fleet — 156 GB fp8 checkpoint, 200 Gb/s RoCE, two nodes:

| phase | time |
|---|---|
| weight load (NFS read + shard parse) | ~8–10 min |
| engine init (profile, KV alloc, warmup) | ~83 s |
| CUDA graph capture | included above |
| **total cold start** | **~10–12 min** |

The network is not the bottleneck at 200 Gb/s — shard parsing and GPU transfer dominate. On 10 GbE,
expect the network to become the limiting factor for a checkpoint this size.

**Subsequent restarts are faster** if the head's page cache still holds the checkpoint and it has
the RAM to keep it there.

---

## Running two independent lanes on one fleet

Useful pattern: a production lane your agents hit, and an experiment lane you can restart freely.
Both read the **same** NFS-shared weights — the whole point being that a second lane costs no extra
disk.

Give each lane its own container name, master port, and API port:

| | lane A (production) | lane B (experiment) |
|---|---|---|
| nodes | .1 head + .4 worker | .2 head + .3 worker |
| container | `vllm_lane_a` | `vllm_lane_b` |
| master port | 29500 | 29600 |
| API port | 8000 | 8001 |
| weights | `/var/tmp/models/my-model` | same |

Derive the lane-B launcher from the working lane-A one by changing only those four values — do not
hand-write a second script, since divergence between them is its own failure mode.

Note that both lanes reading from the same head simultaneously doubles the page-cache pressure
described in [FAILURE-MODES.md #5](FAILURE-MODES.md#5-head-node-memory-pressure-while-workers-load).
Stagger their cold starts.

---

## Sharing the HuggingFace cache too

If you pull models with `huggingface-cli` or let vLLM download, share the HF cache the same way so
downloads happen once:

```bash
# on the head, export it rw (workers may want to write metadata)
/home/user/.cache/huggingface 192.168.192.0/24(rw,sync,no_root_squash,no_subtree_check,insecure)

# in every container
-v /home/user/.cache/huggingface:/cache/huggingface
-e HF_HOME=/cache/huggingface
```

For serving, prefer an explicit directory of weights over the HF cache layout — the cache's
symlink-and-blob structure adds indirection that makes "is this actually readable here?" harder to
answer, and that question is the one you will be asking at 2am.
