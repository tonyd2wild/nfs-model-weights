# Example — DeepSeek-V4-Flash across 2 nodes

156 GB fp8 MoE checkpoint, tensor-parallel across two DGX Spark (GB10) nodes, weights held on one.

## Topology

```
node1 "head"    192.168.192.1   holds /var/tmp/models   exports to the subnet   rank 0
node4 "worker"  192.168.192.4   mounts it read-only                             rank 1
fabric: 200 Gb/s RoCE on 192.168.192.0/24
```

The worker has **no copy** of the checkpoint and never will — it does not have the disk for one.

## Head node

```bash
sudo ./setup/head-node-setup.sh /var/tmp/models 192.168.192.0/24
```

Resulting `/etc/exports`:

```
/var/tmp/models 192.168.192.0/24(rw,sync,no_root_squash,no_subtree_check,insecure)
```

Download the model to the head only:

```bash
huggingface-cli download deepseek-ai/DeepSeek-V4-Flash-0731 \
    --local-dir /var/tmp/models/deepseek-v4-flash-0731
```

```
48 shards, 156 GB
```

## Worker

```bash
sudo ./setup/worker-mount.sh 192.168.192.1 /var/tmp/models --persist
```

Confirm the worker sees the model it does not own:

```bash
ls /var/tmp/models/deepseek-v4-flash-0731/*.safetensors | wc -l    # 48
stat -f -c %T /var/tmp/models                                      # nfs
df -h /var/tmp/models | tail -1                                    # head's disk, not its own
```

## Verify both nodes before launching

```bash
for n in 1 4; do
  ssh 192.168.192.$n './setup/verify.sh /var/tmp/models/deepseek-v4-flash-0731 --min-shards 48'
done
```

## Launch

Identical bind-mount and `--model` on both; only rank, headless, and port differ.

```bash
IMG=my-dspark-vllm-image
MODELS=/var/tmp/models
MODEL=/models/deepseek-v4-flash-0731

# --- head, rank 0 ---
docker run --gpus all -d --privileged --network host --ipc host --shm-size 10g \
  --ulimit memlock=-1 --device /dev/infiniband:/dev/infiniband \
  -v "$MODELS:/models" \
  -e VLLM_HOST_IP=192.168.192.1 \
  -e NCCL_IB_HCA=rocep1s0f0 -e NCCL_SOCKET_IFNAME=enp1s0f0np0 -e GLOO_SOCKET_IFNAME=enp1s0f0np0 \
  --name vllm_ds4 "$IMG" \
    --model "$MODEL" --served-model-name deepseek-v4-flash \
    --tensor-parallel-size 2 --max-model-len 1048576 \
    --kv-cache-dtype nvfp4_ds_mla --block-size 256 \
    --speculative-config '{"method":"dspark","num_speculative_tokens":5}' \
    --nnodes 2 --node-rank 0 --master-addr 192.168.192.1 --master-port 29500 \
    --port 8888

# --- worker, rank 1 (same -v, same --model) ---
docker run --gpus all -d --privileged --network host --ipc host --shm-size 10g \
  --ulimit memlock=-1 --device /dev/infiniband:/dev/infiniband \
  -v "$MODELS:/models" \
  -e VLLM_HOST_IP=192.168.192.4 \
  -e NCCL_IB_HCA=rocep1s0f0 -e NCCL_SOCKET_IFNAME=enp1s0f0np0 -e GLOO_SOCKET_IFNAME=enp1s0f0np0 \
  --name vllm_ds4 "$IMG" \
    --model "$MODEL" \
    --tensor-parallel-size 2 --max-model-len 1048576 \
    --kv-cache-dtype nvfp4_ds_mla --block-size 256 \
    --speculative-config '{"method":"dspark","num_speculative_tokens":5}' \
    --nnodes 2 --node-rank 1 --master-addr 192.168.192.1 --master-port 29500 \
    --headless
```

RoCE device names are **not** uniform across machines. Derive them per node rather than hardcoding:

```bash
MYIP=$(ip -o -4 addr show | grep -oE '192\.168\.192\.[0-9]+' | head -1)
IFACE=$(ip -o -4 addr show | awk -v ip="$MYIP/" '$4 ~ ip {print $2}' | head -1)
HCA=$(ibdev2netdev | awk -v i="$IFACE" '/\(Up\)/ && $5==i {print $1; exit}')
```

## Observed timings

| phase | time |
|---|---|
| weight load over NFS | ~8–10 min |
| engine init (profile, KV alloc, warmup) | 83 s |
| **total cold start** | **~10–12 min** |

Resulting KV pool at 1M context with `nvfp4_ds_mla`: **1,511,344 tokens**.

## Disk saved

| | local copies | NFS |
|---|---:|---:|
| 2 nodes | 312 GB | **156 GB** |
| 4 nodes | 624 GB | **156 GB** |

## Gotcha specific to this deployment

The head is also a GPU node running the model. During worker cold-load it serves 156 GB through its
page cache while holding weights in unified memory — available RAM dropped to 17 GB of 121 GB.
Reclaimable and harmless here (`si=0 so=0`), but stagger worker starts rather than cold-starting two
lanes at once. See [TUNING.md](../docs/TUNING.md#page-cache-on-the-head).
