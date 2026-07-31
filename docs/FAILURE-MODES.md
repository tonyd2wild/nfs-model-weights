# Failure modes

Every failure in this document was hit in production on a 4-node DGX Spark fleet serving
DeepSeek-V4-Flash and GLM-5.2. They are ordered by how often they occur and how much time they cost.

The common thread: **NFS failures do not announce themselves as NFS failures.** They surface as
model-loading errors, Hub validation errors, or distributed-init hangs. Learn the signatures.

---

## 1. The mount dropped — worker dies, head hangs ~10 minutes

**Frequency:** the most common failure by a wide margin. Hit twice in one day on this fleet.

**Signature.** On the worker:

```
huggingface_hub.errors.HFValidationError: Repo id must be in the form 'repo_name'
or 'namespace/repo_name': '/var/tmp/models/my-model'
```

On the head node, roughly simultaneously — and then nothing for ten minutes:

```
INFO ... init_process_group ...
(hangs ~601s, then a distributed-init timeout)
```

**Why it looks like something else.** When the directory is gone, the model path stops resolving as
a local directory. The loader falls back to treating the string as a HuggingFace repo id, fails
validation, and the worker exits. The head node has already entered `init_process_group` and waits
for a rank that is never going to arrive. Everything about this points at NCCL, the fabric, or the
distributed config. **None of those are the problem.**

**Diagnose:**

```bash
mountpoint /var/tmp/models && ls /var/tmp/models | head
```

**Fix:**

```bash
sudo mount -t nfs -o ro,hard,proto=tcp,rsize=1048576,wsize=1048576 \
    192.168.192.1:/var/tmp/models /var/tmp/models
```

**Prevent:** run `setup/verify.sh` on every node at the top of every launcher, and **fail closed**.
See [VLLM-INTEGRATION.md](VLLM-INTEGRATION.md#fail-closed-launcher-pattern).

---

## 2. Mount vanished after a reboot

**Cause.** `mount` is not persistent. Without an `/etc/fstab` entry the mount is gone on reboot, and
the next launch presents as failure #1.

This fleet ran for months with **zero fstab entries on any worker** — every mount was manual. That is
precisely why failure #1 kept recurring.

**Check every worker:**

```bash
grep nfs /etc/fstab || echo "NOT PERSISTENT"
```

**Fix:** `setup/worker-mount.sh <head-ip> <dir> --persist`, or by hand:

```
192.168.192.1:/var/tmp/models  /var/tmp/models  nfs  ro,hard,proto=tcp,rsize=1048576,wsize=1048576,_netdev,x-systemd.automount,x-systemd.mount-timeout=30  0  0
```

Use `_netdev` so the mount waits for networking, and `x-systemd.automount` so it mounts on first
access rather than at boot — otherwise a worker rebooting while the head is still down will hang
its own boot waiting for a server that is not there yet.

---

## 3. An empty local directory shadowing the mount — the deceptive one

**Signature.** `ls /var/tmp/models` succeeds and returns **nothing**, or returns a stale subset.
No error anywhere.

**Cause.** The mountpoint directory exists locally. If the mount is not active, reads hit the empty
local directory instead. Everything "works" — the path exists, permissions are fine — there is just
no data.

**Diagnose — check the filesystem type, not the listing:**

```bash
stat -f -c %T /var/tmp/models     # want: nfs   (ext4/xfs means NOT mounted)
findmnt --target /var/tmp/models
```

`verify.sh` checks exactly this, which is why it tests `config.json` readability and actually reads
a megabyte of a shard rather than trusting a directory listing.

---

## 4. Stale NFS file handle after the head restarted its export

**Signature:**

```
ls: cannot access '/var/tmp/models': Stale file handle
# or
Input/output error
```

**Cause.** `exportfs -ra` or an `nfs-server` restart on the head invalidated the client's handles.

**Fix — on the worker:**

```bash
sudo umount -l /var/tmp/models     # lazy: detaches even with the dir in use
sudo mount /var/tmp/models
```

**Prevent:** avoid restarting `nfs-server` while workers are loading. `exportfs -ra` to add a new
export is usually safe; a full service restart is not.

---

## 5. Head-node memory pressure while workers load

**Signature.** The head's available memory collapses while workers cold-start. Measured on this
fleet: a head node serving its own model dropped to **17 GB available of 121 GB** while two workers
pulled a 156 GB checkpoint.

**Cause.** Serving files over NFS pulls them through the head's page cache. When the head is *also*
holding model weights in unified memory, they compete.

**Reality check.** Page cache is reclaimable, and this did not cause a failure — `si=0 so=0`, no swap
thrash. But on unified-memory hardware where GPU and host share one pool, it is worth respecting.

**Mitigate:**
- Stagger worker starts; let one finish loading before starting the next.
- Prefer starting workers *before* the head loads its own weights, when the launch order allows it.
- Watch `free -g` — the **available** column, not `free`. A near-zero `free` with healthy
  `available` is normal and fine.

```bash
free -g | awk 'NR==2{print "available: "$7"G of "$2}'
vmstat 1 3 | tail -1 | awk '{print "si="$7" so="$8}'   # both 0 = not paging
```

---

## 6. Worker has no room for a local copy — the case NFS exists for

**Signature.** `rsync` fails with `No space left on device` partway through, leaving a partial
checkpoint that looks valid to a directory listing but fails at load with a truncated-file or
missing-shard error.

**Real example from this fleet:** one node has **53 GB free** and serves a **156 GB** model. There is
no amount of cleanup that makes a local copy fit.

**Fix.** Do not copy. Mount. That is the entire point.

If you find a half-finished copy, remove it before mounting — a stale local directory at the
mountpoint causes failure #3.

---

## 7. Path mismatch between nodes

**Signature.** Head loads fine; worker throws `HFValidationError` — identical to failure #1, but
remounting does not help.

**Cause.** The model path must resolve **identically on every node**. vLLM passes one path string to
all ranks. If the head mounts at `/var/tmp/models` and a worker at `/mnt/models`, the worker cannot
resolve it.

Inside containers the *bind-mount target* is what matters:

```bash
-v /var/tmp/models:/models     # identical on every node
--model /models/my-model       # identical on every node
```

The host path may differ per node as long as every container sees the same path.

---

## 8. `showmount -e` returns nothing on an NFSv4 head

**Not a failure.** NFSv4 does not use the MOUNT protocol, so `showmount` can return empty even
though exports are healthy.

**Verify from the head instead:**

```bash
sudo exportfs -v
```

Or just try mounting. If a firewall is active, NFS needs **111** and **2049** open to the client
subnet.

---

## Quick triage

Run on the failing node, in order:

```bash
mountpoint /var/tmp/models                  # 1. is it mounted?
stat -f -c %T /var/tmp/models               # 2. nfs, or a local dir shadowing it?
timeout 10 ls /var/tmp/models >/dev/null    # 3. alive, or hung?
ls /var/tmp/models/<model>/config.json      # 4. the actual model present?
grep nfs /etc/fstab                         # 5. will it survive a reboot?
```

Or just run the script that does all of it:

```bash
./setup/verify.sh /var/tmp/models/<model>
```
