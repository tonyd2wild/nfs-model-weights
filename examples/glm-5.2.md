# Example — GLM-5.2 across 4 nodes (TP=4)

Same NFS pattern, four-way tensor parallelism. Demonstrates that the sharing layer is unchanged as
you scale ranks — only the vLLM topology flags move.

## Topology

```
node1  192.168.192.1   holds /var/tmp/models, exports to subnet   rank 0 (head)
node2  192.168.192.2   mounts read-only                           rank 1
node3  192.168.192.3   mounts read-only                           rank 2
node4  192.168.192.4   mounts read-only                           rank 3
fabric: 200 Gb/s RoCE on 192.168.192.0/24
```

**Three of four nodes carry no copy.** At TP=4 the disk saving is 4×, and it is what makes the
smallest node in the fleet usable at all.

## Setup

Head, once:

```bash
sudo ./setup/head-node-setup.sh /var/tmp/models 192.168.192.0/24
huggingface-cli download <org>/GLM-5.2-<variant> --local-dir /var/tmp/models/glm52
```

Every worker:

```bash
for n in 2 3 4; do
  ssh 192.168.192.$n 'sudo ./setup/worker-mount.sh 192.168.192.1 /var/tmp/models --persist'
done
```

Verify all four before launching — at TP=4 a single unmounted node stalls the whole job:

```bash
for n in 1 2 3 4; do
  echo "--- node$n ---"
  ssh 192.168.192.$n './setup/verify.sh /var/tmp/models/glm52' || echo "NODE $n FAILED"
done
```

## Launch

Only `--node-rank` changes across nodes (plus `--headless` on non-zero ranks):

```bash
#!/usr/bin/env bash
# glm-launch.sh <rank 0-3>
set -euo pipefail
RANK="${1:?usage: glm-launch.sh <0|1|2|3>}"

MODELS=/var/tmp/models
MODEL=/models/glm52
MASTER=192.168.192.1

./setup/verify.sh "$MODELS/glm52" || exit 1

MYIP=$(ip -o -4 addr show | grep -oE '192\.168\.192\.[0-9]+' | head -1)
IFACE=$(ip -o -4 addr show | awk -v ip="$MYIP/" '$4 ~ ip {print $2}' | head -1)
HCA=$(ibdev2netdev 2>/dev/null | awk -v i="$IFACE" '/\(Up\)/ && $5==i {print $1; exit}')
: "${HCA:?no Up RoCE device found on this node}"

HEADLESS=""; [ "$RANK" != "0" ] && HEADLESS="--headless"

docker run --gpus all -d --privileged --network host --ipc host --shm-size 10g \
  --ulimit memlock=-1 --device /dev/infiniband:/dev/infiniband \
  -v "$MODELS:/models" \
  -e VLLM_HOST_IP="$MYIP" \
  -e NCCL_IB_HCA="$HCA" -e NCCL_SOCKET_IFNAME="$IFACE" -e GLOO_SOCKET_IFNAME="$IFACE" \
  --name "vllm_glm_r$RANK" my-vllm-image \
    --model "$MODEL" --served-model-name glm-5.2 \
    --tensor-parallel-size 4 \
    --nnodes 4 --node-rank "$RANK" --master-addr "$MASTER" --master-port 29400 \
    --port 8210 $HEADLESS
```

Head first, then workers:

```bash
ssh 192.168.192.1 './glm-launch.sh 0'
for n in 2 3 4; do ssh 192.168.192.$n "./glm-launch.sh $((n-1))"; done
```

## What changes vs the 2-node case

Nothing in the NFS layer. Only:

| | TP=2 | TP=4 |
|---|---|---|
| `--tensor-parallel-size` | 2 | 4 |
| `--nnodes` | 2 | 4 |
| `--node-rank` | 0–1 | 0–3 |
| nodes to verify | 2 | 4 |
| disk saved | 2× | **4×** |

The export, the mount options, and the verification are identical.

## Scaling notes

- **Verification matters more as ranks grow.** At TP=4 any one unmounted node stalls the entire
  job, and the head's timeout is the only thing that eventually surfaces it. Check all four.
- **Cold-start load is concurrent.** Three workers pulling the checkpoint simultaneously is 3× the
  read load on the head. Stagger them if the head is memory-tight — see
  [TUNING.md](../docs/TUNING.md#page-cache-on-the-head).
- **Never trust the baked rank.** If you distribute one launcher, make rank an explicit argument.
  A copied script that leaves two nodes claiming the same rank hangs at distributed init with no
  useful error.

## Any node can be the head

The head role is per-directory, not per-fleet. On the reference fleet node1 exports
`/var/tmp/models` to everyone, while node2 separately exports a different directory to node3. There
is no central server — mount whatever you need from wherever it lives.
