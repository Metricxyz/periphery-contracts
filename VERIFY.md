# Verifying audit-1ac5555

The tag `audit-1ac5555` publishes the contracts at commit `1ac5555677e6a7e48c0da331949aea1d45eda23d` of our private repository `metric-periphery`. That commit is the version named in:

- **Sherlock collaborative audit, November 2026** (`2026.12.10 - Final - Metric Collaborative Audit Report`, p. 2: "AuditedCommit: 1ac5555677…")

The public tag is a new commit without the private history, so its own hash is not `1ac5555`. The `contracts/`
folder is unchanged, though, and git hashes let you prove that without access to the private repo.

## What the two files are

Both are in the `verify/` folder of this tag, next to `verify.py`.

- `commit.raw`: the audited commit object, byte for byte. Its git hash is `1ac5555…`. It names the commit's root
  tree, its parents, author, signature and message.
- `tree.raw`: the root tree object of that commit, byte for byte. It lists the top-level files and folders with
  their hashes, including `contracts`. It contains names and hashes only, no file contents.

## The check

1. `sha1("commit <size>\0" + commit.raw)` must equal `1ac5555677e6a7e48c0da331949aea1d45eda23d`, the hash in the reports.
2. `commit.raw` names root tree `57021d4ab949b2ce409adcc678df7db0808a3a22`, and `sha1("tree <size>\0" + tree.raw)` must equal it.
3. In `tree.raw`, the `contracts` entry is `f3f118bc007bd9a0d3f164a36ef31b58cd712c8d`.
4. In the public tag, `contracts/` must hash to the same `f3f118bc007bd9a0d3f164a36ef31b58cd712c8d`.

Because each hash covers the full content beneath it, a match at step 4 means every file in `contracts/` is
identical to the audited code.

## Run it

```bash
git clone --branch audit-1ac5555 https://github.com/Metricxyz/periphery-contracts.git
cd periphery-contracts
python verify/verify.py .
```

Expected output ends with:

```
OK: contracts/ at this tag is identical to contracts/ in audited commit 1ac5555677e6a7e48c0da331949aea1d45eda23d
```

Or by hand with git only:

```bash
git hash-object -t commit verify/commit.raw   # 1ac5555677e6a7e48c0da331949aea1d45eda23d
git hash-object -t tree verify/tree.raw       # 57021d4ab949b2ce409adcc678df7db0808a3a22
git hash-object -w -t tree verify/tree.raw    # stores the tree object locally
git ls-tree 57021d4ab949b2ce409adcc678df7db0808a3a22 contracts   # ... tree f3f118bc007bd9a0d3f164a36ef31b58cd712c8d  contracts
git rev-parse HEAD:contracts              # f3f118bc007bd9a0d3f164a36ef31b58cd712c8d
```

## What is not published

CI workflows, git hooks and internal scripts (`.github/`, `.githooks/`, `scripts/`, `justfile`) are left out. Everything else is as in the audited commit, plus this `VERIFY.md` and its `verify/` folder. Only
`contracts/` is claimed identical to the audited commit.

`lib/metric-core` is a submodule pinned to `d4d0e2a3a7d690fdfed9829239e5ec3d8c4c9575` in the private repository, so `git submodule update` can't fetch it. That commit is published, with its own proof, as tag [`audit-d4d0e2a`](https://github.com/Metricxyz/pool-contracts/tree/audit-d4d0e2a) of `pool-contracts`.

Note: the reports link to `github.com/Metricxyz/metric-periphery`, the private repository. It is not public.
