# AGENTS.md — operating instructions for AI agents

Condensed, decision-oriented instructions for an agent setting up or debugging NFS-shared model
weights across nodes. Humans should read [`README.md`](README.md) first.

---

## What this pattern is

One node holds the model. Others mount that directory read-only over NFS and read the weights across
the network. The checkpoint exists once. Workers need no local disk for it.

Use it when: multi-node tensor parallelism, large checkpoints, uneven disks, or frequent model
swaps.
Skip it when: every node has ample local disk and the model rarely changes — local copies load
faster and have no shared failure point.

---

## Before you touch anything — establish ground truth

Do not assume the current state. Run this on every node and read the output:

```bash
for n in 1 2 3 4; do
  echo "--- node$n ---"
  ssh node$n 'hostname; mountpoint /var/tmp/models 2>/dev/null || echo "NOT MOUNTED";
              stat -f -c "fstype=%T" /var/tmp/models 2>/dev/null;
              ls /var/tmp/models 2>/dev/null | wc -l;
              grep -c nfs /etc/fstab 2>/dev/null || echo "fstab: 0"'
done
```

Interpretation:
- `fstype=nfs` → mounted over the network (worker).
- `fstype=ext4`/`xfs` → local disk. Either this is the head, **or the mount is missing and you are
  looking at an empty local directory**. Distinguish by checking whether the weights are there.
- `fstab: 0` on a worker → the mount will not survive a reboot. Flag it.

---

## Setup

**Head node** (holds the weights):

```bash
sudo ./setup/head-node-setup.sh /var/tmp/models 192.168.192.0/24
```

**Each worker:**

```bash
sudo ./setup/worker-mount.sh 192.168.192.1 /var/tmp/models --persist
```

Always pass `--persist` unless the user explicitly wants an ephemeral mount. Omitting it is the root
cause of the most common recurring outage in this pattern.

**Verify, on every node, before launching anything:**

```bash
./setup/verify.sh /var/tmp/models/<model-dir>
```

---

## Rules

1. **Never copy weights to a worker to "fix" a mount problem.** Diagnose the mount. Copying defeats
   the purpose and may not fit — on the reference fleet one node has 53 GB free and serves a 156 GB
   model.

2. **Always verify before launching, and fail closed.** Ten seconds of checking replaces a ~10 minute
   failure that presents as a distributed-init hang and looks like a NCCL bug.

3. **The model path must be identical on every node.** vLLM broadcasts one path string to all ranks.
   With containers, the bind-mount target is what must match, not the host path.

4. **Mount read-only on clients.** Costs nothing, prevents corrupting the shared checkpoint.

5. **Use `hard`, never `soft`.** `soft` turns a network blip into a truncated read, which surfaces as
   a corrupt-checkpoint error and sends you debugging the wrong thing entirely.

6. **Do not restart `nfs-server` while workers are loading.** It invalidates their file handles. Use
   `exportfs -ra` to apply export changes.

7. **Scope exports to the private subnet.** Never `*` or `0.0.0.0/0`. `no_root_squash` grants
   root-equivalent access to that directory from any host on the subnet — acceptable only on a
   trusted fabric.

8. **Report the trade-offs honestly** when recommending this. Cold starts pull the full checkpoint
   over the network every time, and the head becomes a single point of failure.

---

## Diagnosing a failed multi-node launch

Symptoms that look like distributed/NCCL problems but are usually NFS:

| what you see | actual cause | check |
|---|---|---|
| `HFValidationError: Repo id must be in the form...` on a worker | mount dropped; path no longer resolves as a directory so it is read as a Hub repo id | `mountpoint /var/tmp/models` |
| head hangs ~601s at `init_process_group` | a worker already died — look at the **worker's** log, not the head's | worker container logs |
| directory lists as empty, no error | empty local dir shadowing the mount | `stat -f -c %T` |
| `Stale file handle` / `Input/output error` | head restarted its export | `umount -l` then remount |
| load fails with corrupt/truncated shard | `soft` mount hit a blip, **or** a partial copy | remount `hard`; re-verify shard count |
| `ls` hangs forever | head unreachable; `hard` mount blocking by design | `ping <head>` |

**Read the worker's log first.** When a head hangs at distributed init, the informative error is
almost always on a worker that exited minutes earlier.

Full triage: [`docs/FAILURE-MODES.md`](docs/FAILURE-MODES.md).

---

## Fail-closed launcher snippet

Put this at the top of every launcher, on every node:

```bash
MODEL_DIR=/var/tmp/models/my-model
if [ ! -f "$MODEL_DIR/config.json" ]; then
  echo "FATAL: weights not visible at $MODEL_DIR on $(hostname)." >&2
  echo "       NFS mount from the head has likely dropped. Remount:" >&2
  echo "       sudo mount -t nfs -o ro,hard,proto=tcp 192.168.192.1:/var/tmp/models /var/tmp/models" >&2
  exit 1
fi
```

Better — presence in a listing does not prove readability, so use the checker that actually reads
bytes:

```bash
./setup/verify.sh "$MODEL_DIR" --min-shards 40 || exit 1
```

---

## Adding a new model

```bash
# 1. put it on the HEAD only
huggingface-cli download org/model --local-dir /var/tmp/models/new-model

# 2. every worker sees it immediately -- no copy, no rsync
ssh worker 'ls /var/tmp/models/new-model | wc -l'

# 3. verify everywhere, then launch
ssh worker './setup/verify.sh /var/tmp/models/new-model'
```

That is the payoff: adding a model is a single download, not N downloads.

---

## Things agents get wrong

- **Trusting a directory listing.** A listing can succeed against an empty local directory, or
  against a mount that lists but cannot serve data. Read actual bytes.
- **`ping` proving the mount is fine.** It proves the host is up. Nothing more.
- **Rewriting `/etc/exports` or `/etc/fstab` wholesale.** Both are shared state; other services may
  depend on entries you did not add. Append, never clobber, and back up first.
- **Copying weights to "rule out NFS".** That is a 156 GB experiment which may not even fit. Check
  `stat -f -c %T` instead — it takes a millisecond.
- **Assuming `showmount -e` returning empty means broken.** NFSv4 does not answer `showmount`. Use
  `exportfs -v` on the head.
- **Restarting the whole fleet to fix one node.** Almost always a single worker's mount. Fix that
  node.
