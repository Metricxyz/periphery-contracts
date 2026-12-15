# Verifying audit-6f4a587

The tag `audit-6f4a587` publishes the contracts at commit `6f4a587117f273ed11052f3b3b799b0bb3225bcc` of our private repository `metric-periphery`. That commit is the version named in:

- **Sherlock collaborative audit, November 2026** (`2026.12.10 - Final - Metric Collaborative Audit Report`, p. 2: "FinalCommit: 6f4a587117…")

The public tag is a new commit without the private history, so its own hash is not `6f4a587`. The `contracts/`
folder is unchanged, though, and git hashes let you prove that without access to the private repo.

## What the two files are

Both are in the `verify/` folder of this tag, next to `verify.py`.

- `commit.raw`: the audited commit object, byte for byte. Its git hash is `6f4a587…`. It names the commit's root
  tree, its parents, author, signature and message.
- `tree.raw`: the root tree object of that commit, byte for byte. It lists the top-level files and folders with
  their hashes, including `contracts`. It contains names and hashes only, no file contents.

## The check

1. `sha1("commit <size>\0" + commit.raw)` must equal `6f4a587117f273ed11052f3b3b799b0bb3225bcc`, the hash in the reports.
2. `commit.raw` names root tree `8d66c0914cc02fbd8b0f2aff7a8b1fdb1d0a9838`, and `sha1("tree <size>\0" + tree.raw)` must equal it.
3. In `tree.raw`, the `contracts` entry is `5784efc45ad0c994d55fd55a317f1086b3f51e11`.
4. In the public tag, `contracts/` must hash to the same `5784efc45ad0c994d55fd55a317f1086b3f51e11`.

Because each hash covers the full content beneath it, a match at step 4 means every file in `contracts/` is
identical to the audited code.

## Run it

```bash
git clone --branch audit-6f4a587 https://github.com/Metricxyz/periphery-contracts.git
cd periphery-contracts
python verify/verify.py .
```

Expected output ends with:

```
OK: contracts/ at this tag is identical to contracts/ in audited commit 6f4a587117f273ed11052f3b3b799b0bb3225bcc
```

Or by hand with git only:

```bash
git hash-object -t commit verify/commit.raw   # 6f4a587117f273ed11052f3b3b799b0bb3225bcc
git hash-object -t tree verify/tree.raw       # 8d66c0914cc02fbd8b0f2aff7a8b1fdb1d0a9838
git hash-object -w -t tree verify/tree.raw    # stores the tree object locally
git ls-tree 8d66c0914cc02fbd8b0f2aff7a8b1fdb1d0a9838 contracts   # ... tree 5784efc45ad0c994d55fd55a317f1086b3f51e11  contracts
git rev-parse HEAD:contracts              # 5784efc45ad0c994d55fd55a317f1086b3f51e11
```

## What is not published

CI workflows, git hooks and internal scripts (`.github/`, `.githooks/`, `scripts/`, `justfile`) are left out. Everything else is as in the audited commit, plus this `VERIFY.md` and its `verify/` folder. Only
`contracts/` is claimed identical to the audited commit.

`lib/metric-core` is a submodule pinned to `d4d0e2a3a7d690fdfed9829239e5ec3d8c4c9575` in the private repository, so `git submodule update` can't fetch it. That commit is published, with its own proof, as tag [`audit-d4d0e2a`](https://github.com/Metricxyz/pool-contracts/tree/audit-d4d0e2a) of `pool-contracts`.

Note: the reports link to `github.com/Metricxyz/metric-periphery`, the private repository. It is not public.
