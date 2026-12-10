#!/usr/bin/env python3
"""Download a Hugging Face GGUF, extract its PolyStrata tokenizer, and write strata.json."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import sys
from pathlib import Path


def parse_hf_spec(spec: str) -> tuple[str, str]:
    repo, _, selector = spec.partition(":")
    return repo.strip(), selector.strip()


def shard_sort_key(path: Path | str) -> tuple[int, str]:
    name = str(path)
    m = re.search(r"-(\d+)-of-(\d+)\.gguf$", name, re.IGNORECASE)
    if m:
        return (int(m.group(1)), name)
    return (0, name)


def _is_auxiliary_gguf(path: str) -> bool:
    low = path.lower()
    name = Path(path).name.lower()
    return "mmproj" in name or "/mtp/" in f"/{low}" or name.startswith("mtp-") or "/ngram/" in f"/{low}"


def _shard_base_stem(path: str) -> str:
    stem = Path(path).stem
    return re.sub(r"-\d+-of-\d+$", "", stem, flags=re.IGNORECASE)


def _select_canonical_group(paths: list[str], selector: str) -> list[str]:
    """Pick a single model variant/directory group so duplicate subfolders or sibling quants are never mixed."""
    groups: dict[tuple[str, str], list[str]] = {}
    for p in paths:
        key = (str(Path(p).parent), _shard_base_stem(p).lower())
        groups.setdefault(key, []).append(p)

    sel_low = selector.lower()

    def group_rank(item: tuple[tuple[str, str], list[str]]) -> tuple[int, int, int, str, str]:
        (parent, stem), files = item
        exact_suffix = (
            0
            if not sel_low or stem == sel_low or stem.endswith(f"-{sel_low}") or stem.endswith(f"_{sel_low}")
            else 1
        )
        depth = 0 if parent in ("", ".") else len(Path(parent).parts)
        return (exact_suffix, depth, -len(files), parent, stem)

    _, chosen = min(groups.items(), key=group_rank)
    return sorted(chosen, key=shard_sort_key)


def match_gguf_paths(candidates: list[str], selector: str) -> list[str]:
    ggufs = [p for p in candidates if p.lower().endswith(".gguf") and not _is_auxiliary_gguf(p)]
    if not ggufs:
        return []
    if not selector:
        return _select_canonical_group(ggufs, "")

    sel_low = selector.lower()
    dir_matches = [p for p in ggufs if any(part.lower() == sel_low for part in Path(p).parts[:-1])]
    if dir_matches:
        return _select_canonical_group(dir_matches, selector)

    exact = [p for p in ggufs if Path(p).name.lower() == sel_low or p.lower() == sel_low]
    if exact:
        return sorted(exact, key=shard_sort_key)

    substr = [p for p in ggufs if sel_low in p.lower()]
    if not substr:
        return []
    return _select_canonical_group(substr, selector)


def match_sidecar_mtp(candidates: list[str], selector: str) -> str | None:
    """Find a standalone mtp-*.gguf sidecar when the main GGUF lacks an embedded MTP block."""
    mtps = [p for p in candidates if p.lower().endswith(".gguf") and Path(p).name.lower().startswith("mtp-")]
    if not mtps:
        return None
    if selector:
        sel_low = selector.lower()
        for p in mtps:
            if sel_low in p.lower():
                return p
    q8 = [p for p in mtps if "q8_0" in Path(p).name.lower()]
    return q8[0] if q8 else sorted(mtps)[0]


def match_ngram_shard(candidates: list[str]) -> str | None:
    """Match an external n-gram PLE table (e.g. ISTA-DASLab GSQ-RCO ngram/Qwen4-*-ngram-Q8_0.gguf)."""
    ngrams = [p for p in candidates if p.lower().endswith(".gguf") and "/ngram/" in f"/{p.lower()}"]
    if not ngrams:
        return None
    q8 = [p for p in ngrams if "q8_0" in Path(p).name.lower()]
    return q8[0] if q8 else sorted(ngrams)[0]


def find_in_llamacpp_cache(llamacpp_cache: Path, repo_id: str, selector: str) -> tuple[list[Path], Path | None]:
    if not llamacpp_cache.is_dir():
        return [], None
    model_dir = llamacpp_cache / f"models--{repo_id.replace('/', '--')}"
    snapshots = model_dir / "snapshots"
    if not snapshots.is_dir():
        return [], None
    for snap in sorted(snapshots.iterdir(), key=lambda p: p.stat().st_mtime, reverse=True):
        if not snap.is_dir():
            continue
        rels = [str(p.relative_to(snap)) for p in snap.rglob("*.gguf") if p.is_file()]
        matched = match_gguf_paths(rels, selector)
        if matched:
            resolved = [snap / rel for rel in matched]
            if all(p.exists() for p in resolved):
                mtp_rel = match_sidecar_mtp(rels, selector)
                mtp_path = (snap / mtp_rel) if mtp_rel and (snap / mtp_rel).exists() else None
                return resolved, mtp_path
    return [], None


def inspect_gguf(tools_dir: Path, shard0: Path) -> tuple[str, bool, int]:
    """Return (general.architecture, has_embedded_mtp, split_count)."""
    sys.path.insert(0, str(tools_dir))
    import strata_gguf

    r0 = strata_gguf.GGUFReader(str(shard0))
    meta = {k: f.contents() for k, f in r0.fields.items() if not k.startswith("GGUF.")}
    arch = str(meta.get("general.architecture") or "qwen4exp")
    n_mtp = int(meta.get(f"{arch}.nextn_predict_layers", 0) or 0)
    split_count = int(meta.get("split.count", 1) or 1)
    return arch, n_mtp > 0, split_count


def write_cfg(state_dir: Path, cfg: dict) -> None:
    cfg_path = state_dir / "strata.json"
    tmp_cfg = state_dir / "strata.json.tmp"
    tmp_cfg.write_text(json.dumps(cfg, indent=2) + "\n")
    os.replace(tmp_cfg, cfg_path)
    print(f"strata-prepare: wrote {cfg_path}", flush=True)


def resolve_dflash2(spec: str | None, hf_cache_dir: Path) -> Path | None:
    """Resolve a local DFlash2 path or Hugging Face repo containing config.json + model.safetensors."""
    if not spec:
        return None
    local = Path(spec)
    if local.exists():
        return local

    from huggingface_hub import hf_hub_download

    hf_cache_dir.mkdir(parents=True, exist_ok=True)
    snap_dir: Path | None = None
    for local_only in (True, False):
        try:
            for fname in ("config.json", "model.safetensors"):
                p = Path(
                    hf_hub_download(
                        repo_id=spec,
                        filename=fname,
                        cache_dir=str(hf_cache_dir),
                        local_files_only=local_only,
                    )
                )
                snap_dir = p.parent
            return snap_dir
        except Exception:
            if not local_only:
                raise
            print(f"strata-prepare: downloading DFlash2 drafter from {spec}", flush=True)
    return snap_dir


def prepare_poly(
    a: argparse.Namespace,
    shards: list[Path],
    mtp_sidecar: Path | None,
    dflash2_dir: Path | None = None,
) -> int:
    cache_dir = Path(a.cache_dir)
    state_dir = Path(a.state_dir)
    tools_dir = Path(a.tools_dir)

    arch, has_embedded_mtp, _ = inspect_gguf(tools_dir, shards[0])

    key = hashlib.sha256(
        json.dumps(
            {
                "hfRepo": a.hf_repo,
                "shards": [str(s.resolve()) for s in shards],
            },
            sort_keys=True,
        ).encode()
    ).hexdigest()[:16]

    prep_dir = cache_dir / "prepared" / key
    tok_dir = prep_dir / "tokenizer"
    stamp_file = prep_dir / ".stamp.json"
    stamp_expected = {
        "hfRepo": a.hf_repo,
        "shards": [str(s.resolve()) for s in shards],
    }

    already_prepared = False
    if stamp_file.is_file():
        try:
            already_prepared = json.loads(stamp_file.read_text()) == stamp_expected and (tok_dir / "vocab.json").is_file()
        except Exception:
            already_prepared = False

    if not already_prepared:
        if prep_dir.exists():
            shutil.rmtree(prep_dir)
        prep_dir.mkdir(parents=True, exist_ok=True)
        sys.path.insert(0, str(tools_dir))
        import strata_tokenizer

        strata_tokenizer.extract(str(shards[0]), str(prep_dir))
        stamp_file.write_text(json.dumps(stamp_expected, indent=2) + "\n")

    profile_dir = state_dir / "profiles" / key
    profile_dir.mkdir(parents=True, exist_ok=True)
    profile_path = profile_dir / "expert-profile.txt"

    args = [
        "--model",
        str(shards[0]),
    ]
    for extra_shard in shards[1:]:
        args += ["--shard", str(extra_shard)]
    args += [
        "--max-context",
        str(a.max_context),
        "--expert-profile",
        str(profile_path),
        "--vram-reserve-mib",
        str(a.vram_reserve_mib),
    ]

    if a.threads is not None:
        args += ["--threads", str(a.threads)]
    if a.basinkv:
        args.append("--basinkv")
    elif a.kv and a.kv != "fp16":
        args += ["--kv", a.kv]

    if a.vram_pool:
        args.append("--vram-pool")
    elif not a.basinkv and "--kv-whole" not in a.extra_arg:
        # On ROCm, hipMemUnmap/hipMemRelease can strand freed VRAM unless pooled or pre-allocated.
        args.append("--kv-whole")

    if a.cold_lut:
        args.append("--cold-lut")
    if a.cold_q2_lut:
        args.append("--cold-q2-lut")
    if a.ram_experts_mib is not None:
        args += ["--ram-experts-mib", str(a.ram_experts_mib)]
    if a.conversation_cache_mib is not None:
        args += ["--conversation-cache-mib", str(a.conversation_cache_mib)]

    if dflash2_dir is not None:
        args += ["--draft-model", str(dflash2_dir)]
    elif a.no_mtp:
        args.append("--no-draft")
    elif not has_embedded_mtp and mtp_sidecar is not None:
        args += ["--draft-model", str(mtp_sidecar)]

    args += a.extra_arg

    model_name = shards[0].stem.lower()
    model_name = re.sub(r"-00001-of-\d+$", "", model_name)

    cfg: dict = {
        "exe": a.strata_poly_bin,
        "arch": arch,
        "backend": "hip",
        "model_name": model_name,
        "tokenizer": str(tok_dir),
        "cwd": str(state_dir),
        "log": str(state_dir / "strata-engine.log"),
        "args": args,
    }
    if dflash2_dir is not None:
        cfg["drafting"] = "dflash2"
    elif a.no_mtp:
        cfg["mtp"] = False

    write_cfg(state_dir, cfg)
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--hf-repo", required=True)
    ap.add_argument("--cache-dir", required=True)
    ap.add_argument("--state-dir", required=True)
    ap.add_argument("--strata-poly-bin", required=True)
    ap.add_argument("--tools-dir", required=True)
    ap.add_argument("--llamacpp-cache", default="/var/cache/llama-cpp")
    ap.add_argument("--max-context", type=int, default=32768)
    ap.add_argument("--kv", default="q8_0")
    ap.add_argument("--threads", type=int, default=None)
    ap.add_argument("--vram-reserve-mib", type=int, default=1024)
    ap.add_argument("--basinkv", action="store_true")
    ap.add_argument("--vram-pool", action="store_true")
    ap.add_argument("--cold-lut", action="store_true")
    ap.add_argument("--cold-q2-lut", action="store_true")
    ap.add_argument("--ram-experts-mib", type=int, default=None)
    ap.add_argument("--conversation-cache-mib", default=None)
    ap.add_argument("--no-mtp", action="store_true")
    ap.add_argument("--dflash2-repo", default=None)
    ap.add_argument("--extra-arg", action="append", default=[])
    a = ap.parse_args()

    cache_dir = Path(a.cache_dir)
    state_dir = Path(a.state_dir)
    state_dir.mkdir(parents=True, exist_ok=True)
    (state_dir / "tmp").mkdir(parents=True, exist_ok=True)

    dflash2_dir = resolve_dflash2(a.dflash2_repo, cache_dir / "hf")

    local_path = Path(a.hf_repo)
    if local_path.is_file():
        sibling_mtps = sorted(local_path.parent.glob("mtp-*.gguf"))
        return prepare_poly(a, [local_path], sibling_mtps[0] if sibling_mtps else None, dflash2_dir)

    repo_id, selector = parse_hf_spec(a.hf_repo)
    cached_ggufs, cached_mtp = find_in_llamacpp_cache(Path(a.llamacpp_cache), repo_id, selector)
    if cached_ggufs:
        print(f"strata-prepare: reusing llama-cpp cached shards for {a.hf_repo}", flush=True)
        return prepare_poly(a, cached_ggufs, cached_mtp, dflash2_dir)

    from huggingface_hub import HfApi, hf_hub_download

    files = HfApi().list_repo_files(repo_id=repo_id)
    matched = match_gguf_paths(files, selector)
    if not matched:
        raise SystemExit(f"strata-prepare: no matching GGUF files in {repo_id!r} for selector {selector!r}")

    hf_cache_dir = cache_dir / "hf"
    hf_cache_dir.mkdir(parents=True, exist_ok=True)
    print(f"strata-prepare: downloading {len(matched)} shard(s) from {repo_id} ({selector or 'all'})", flush=True)
    shards = [Path(hf_hub_download(repo_id=repo_id, filename=rel, cache_dir=str(hf_cache_dir))) for rel in matched]

    _, has_embedded_mtp, split_count = inspect_gguf(Path(a.tools_dir), shards[0])
    if len(shards) < split_count:
        ngram_rel = match_ngram_shard(files)
        if ngram_rel:
            print(f"strata-prepare: downloading external n-gram shard {ngram_rel}", flush=True)
            shards.append(Path(hf_hub_download(repo_id=repo_id, filename=ngram_rel, cache_dir=str(hf_cache_dir))))

    mtp_sidecar: Path | None = None
    if not a.dflash2_repo and not a.no_mtp and not has_embedded_mtp:
        mtp_rel = match_sidecar_mtp(files, selector)
        if mtp_rel:
            print(f"strata-prepare: downloading sidecar MTP {mtp_rel}", flush=True)
            mtp_sidecar = Path(hf_hub_download(repo_id=repo_id, filename=mtp_rel, cache_dir=str(hf_cache_dir)))

    return prepare_poly(a, shards, mtp_sidecar, dflash2_dir)


if __name__ == "__main__":
    sys.exit(main())
