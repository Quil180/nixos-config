#!/usr/bin/env python3
"""Download a Hugging Face GGUF or .strata pack, prepare Strata state, and write strata.json."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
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


def match_gguf_paths(candidates: list[str], selector: str) -> list[str]:
    ggufs = [
        p
        for p in candidates
        if p.lower().endswith(".gguf")
        and "mmproj" not in Path(p).name.lower()
        and "/mtp/" not in f"/{p.lower()}"
        and not Path(p).name.lower().startswith("mtp-")
    ]
    if not ggufs:
        return []
    if not selector:
        return sorted(ggufs, key=shard_sort_key)

    sel_low = selector.lower()
    dir_matches = [p for p in ggufs if any(part.lower() == sel_low for part in Path(p).parts[:-1])]
    if dir_matches:
        return sorted(dir_matches, key=shard_sort_key)

    exact = [p for p in ggufs if Path(p).name.lower() == sel_low or p.lower() == sel_low]
    if exact:
        return sorted(exact, key=shard_sort_key)

    substr = [p for p in ggufs if sel_low in p.lower()]
    return sorted(substr, key=shard_sort_key)


def find_in_llamacpp_cache(llamacpp_cache: Path, repo_id: str, selector: str) -> list[Path]:
    if not llamacpp_cache.is_dir():
        return []
    model_dir = llamacpp_cache / f"models--{repo_id.replace('/', '--')}"
    snapshots = model_dir / "snapshots"
    if not snapshots.is_dir():
        return []
    for snap in sorted(snapshots.iterdir(), key=lambda p: p.stat().st_mtime, reverse=True):
        if not snap.is_dir():
            continue
        rels = [str(p.relative_to(snap)) for p in snap.rglob("*.gguf") if p.is_file()]
        matched = match_gguf_paths(rels, selector)
        if matched:
            resolved = [snap / rel for rel in matched]
            if all(p.exists() for p in resolved):
                return resolved
    return []


def match_strata_files(files: list[str], selector: str) -> tuple[str, str | None, str | None, list[str]]:
    """Select (model.strata, ple.gguf, mtp.strata, tokenizer_files) from a .strata HF repo."""
    strata_models = [
        p
        for p in files
        if p.lower().endswith(".strata")
        and not p.lower().endswith("-mtp.strata")
        and not p.lower().endswith("-vision.strata")
    ]
    if not strata_models:
        raise SystemExit("strata-prepare: no model .strata files found in repository")

    sel_low = selector.lower()
    if sel_low:
        matched_models = [p for p in strata_models if sel_low in Path(p).name.lower()]
        if not matched_models:
            raise SystemExit(f"strata-prepare: no .strata model matching {selector!r} in {strata_models}")
        model_file = matched_models[0]
    else:
        compact = [p for p in strata_models if "compact" in p.lower()]
        model_file = compact[0] if compact else sorted(strata_models)[0]

    ple_files = [p for p in files if p.lower().endswith(".gguf") and "ple" in Path(p).name.lower()]
    ple_file: str | None = None
    if ple_files:
        if "q8" in sel_low:
            q8 = [p for p in ple_files if "q8" in Path(p).name.lower()]
            ple_file = q8[0] if q8 else sorted(ple_files)[0]
        else:
            q4 = [p for p in ple_files if "q4" in Path(p).name.lower()]
            ple_file = q4[0] if q4 else sorted(ple_files)[0]

    mtp_files = [p for p in files if p.lower().endswith("-mtp.strata")]
    mtp_file = mtp_files[0] if mtp_files else None

    tok_files = [
        p
        for p in files
        if p in (
            "tokenizer/tokenizer.json",
            "tokenizer/tokenizer_config.json",
            "tokenizer/chat_template.jinja",
            "tokenizer/generation_config.json",
        )
    ]
    return model_file, ple_file, mtp_file, tok_files


def inspect_shards(tools_dir: Path, shards: list[Path]) -> tuple[dict, Path | None, bool]:
    sys.path.insert(0, str(tools_dir))
    import strata_gguf

    r0 = strata_gguf.GGUFReader(str(shards[0]))
    meta = {k: f.contents() for k, f in r0.fields.items() if not k.startswith("GGUF.")}
    t0 = {t.name for t in r0.tensors}

    ple_shard: Path | None = shards[0] if "per_layer_token_embd.weight" in t0 else None
    if ple_shard is None:
        for s in shards[1:]:
            rs = strata_gguf.GGUFReader(str(s))
            if any(t.name == "per_layer_token_embd.weight" for t in rs.tensors):
                ple_shard = s
                break

    needs_qwen4_split = (
        meta.get("general.architecture") == "qwen4exp"
        and (
            int(meta.get("qwen4exp.nextn_predict_layers", 0) or 0) > 0
            or "blk.0.attn_qkv_gate.weight" in t0
        )
    )
    return meta, ple_shard, needs_qwen4_split


def run_cmd(cmd: list[str]) -> None:
    print("strata-prepare:", " ".join(cmd), flush=True)
    subprocess.run(cmd, check=True)


def write_cfg(state_dir: Path, cfg: dict) -> None:
    cfg_path = state_dir / "strata.json"
    tmp_cfg = state_dir / "strata.json.tmp"
    tmp_cfg.write_text(json.dumps(cfg, indent=2) + "\n")
    os.replace(tmp_cfg, cfg_path)
    print(f"strata-prepare: wrote {cfg_path}", flush=True)


def prepare_strata_pack(a: argparse.Namespace, repo_id: str, selector: str, files: list[str]) -> int:
    from huggingface_hub import hf_hub_download

    cache_dir = Path(a.cache_dir)
    state_dir = Path(a.state_dir)
    hf_cache_dir = cache_dir / "hf"
    hf_cache_dir.mkdir(parents=True, exist_ok=True)

    model_rel, ple_rel, mtp_rel, tok_rels = match_strata_files(files, selector)
    if "tokenizer/tokenizer.json" not in tok_rels:
        raise SystemExit(f"strata-prepare: {repo_id} is missing tokenizer/tokenizer.json")

    def fetch(rel: str) -> Path:
        print(f"strata-prepare: ensuring {repo_id}/{rel}", flush=True)
        return Path(hf_hub_download(repo_id=repo_id, filename=rel, cache_dir=str(hf_cache_dir)))

    model_path = fetch(model_rel)
    ple_path = fetch(ple_rel) if ple_rel else None
    mtp_path = fetch(mtp_rel) if mtp_rel else None
    tok_paths = [fetch(r) for r in tok_rels]
    tok_raw_dir = tok_paths[0].parent

    key = hashlib.sha256(
        json.dumps(
            {
                "hfRepo": a.hf_repo,
                "model": str(model_path.resolve()),
                "ple": str(ple_path.resolve()) if ple_path else None,
            },
            sort_keys=True,
        ).encode()
    ).hexdigest()[:16]

    prep_dir = cache_dir / "prepared" / key
    pack_dir = prep_dir / "pack"
    tok_dir = pack_dir / "tokenizer"
    stamp_file = prep_dir / ".stamp.json"
    stamp_expected = {"hfRepo": a.hf_repo, "model": str(model_path.resolve())}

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
        sys.path.insert(0, str(Path(a.tools_dir)))
        import strata_tokenizer

        strata_tokenizer.extract_hf(tok_raw_dir, pack_dir, pre="qwen35")
        stamp_file.write_text(json.dumps(stamp_expected, indent=2) + "\n")

    model_name = Path(model_rel).stem.lower()
    args = ["--model", str(model_path)]
    if ple_path is not None:
        args += ["--ple-gguf", str(ple_path)]
    args += [
        "--max-ctx",
        str(a.max_context),
        "--kv",
        a.kv,
        "--vram-reserve",
        str(a.vram_reserve_mib),
    ]
    args += a.extra_arg

    cfg: dict = {
        "exe": a.strata_q4_lite_bin,
        "arch": "qwen4exp_q4_lite",
        "backend": "hip",
        "model_name": model_name,
        "tokenizer": str(tok_dir),
        "cwd": str(state_dir),
        "log": str(state_dir / "strata-engine.log"),
        "args": args,
    }
    if mtp_path is not None and not a.no_mtp:
        cfg["qwen4_mtp"] = str(mtp_path)
        cfg["qwen4_mtp_mode"] = "auto"

    write_cfg(state_dir, cfg)
    return 0


def prepare_gguf(a: argparse.Namespace, shards: list[Path]) -> int:
    cache_dir = Path(a.cache_dir)
    state_dir = Path(a.state_dir)
    tools_dir = Path(a.tools_dir)

    key = hashlib.sha256(
        json.dumps(
            {
                "hfRepo": a.hf_repo,
                "shards": [str(s.resolve()) for s in shards],
                "mmapExperts": a.mmap_experts,
            },
            sort_keys=True,
        ).encode()
    ).hexdigest()[:16]

    prep_dir = cache_dir / "prepared" / key
    stamp_file = prep_dir / ".stamp.json"
    stamp_expected = {
        "hfRepo": a.hf_repo,
        "shards": [str(s.resolve()) for s in shards],
        "mmapExperts": a.mmap_experts,
    }

    meta, ple_shard, needs_qwen4_split = inspect_shards(tools_dir, shards)
    arch = str(meta.get("general.architecture") or "qwen35moe")
    block_count = int(meta[f"{arch}.block_count"])
    n_mtp = int(meta.get(f"{arch}.nextn_predict_layers", 0) or 0)
    trunk_layers = block_count - n_mtp if needs_qwen4_split else block_count
    expert_count = int(meta.get(f"{arch}.expert_count", 256))

    trunk_gguf = prep_dir / "trunk.gguf" if needs_qwen4_split else shards[0]
    pack_dir = prep_dir / "pack"
    default_profile_path = prep_dir / "expert-profile.bin"
    custom_profile = cache_dir / "profiles" / key / "expert-profile.bin"

    already_prepared = False
    if stamp_file.is_file():
        try:
            already_prepared = json.loads(stamp_file.read_text()) == stamp_expected and (pack_dir / "native_experts.txt").is_file()
        except Exception:
            already_prepared = False

    if not already_prepared:
        if prep_dir.exists():
            shutil.rmtree(prep_dir)
        prep_dir.mkdir(parents=True, exist_ok=True)

        if needs_qwen4_split:
            run_cmd(
                [
                    sys.executable,
                    str(tools_dir / "qwen4_split_gguf.py"),
                    "--gguf",
                    str(shards[0]),
                    "--out",
                    str(trunk_gguf),
                ]
            )

        iq_cmd = [
            sys.executable,
            str(tools_dir / "iq_pack.py"),
            "--gguf",
            str(trunk_gguf),
            "--out",
            str(pack_dir),
            "--compat-bf16",
        ]
        if a.mmap_experts:
            iq_cmd.append("--experts-bin")
        run_cmd(iq_cmd)

        run_cmd(
            [
                sys.executable,
                str(tools_dir / "make_profile.py"),
                "--no-base",
                "--n-layer",
                str(trunk_layers),
                "--n-expert",
                str(expert_count),
                "--out",
                str(default_profile_path),
            ]
        )

        stamp_file.write_text(json.dumps(stamp_expected, indent=2) + "\n")

    profile_path = custom_profile if custom_profile.is_file() else default_profile_path

    args = [
        "--pack",
        str(pack_dir),
        "--native",
        str(trunk_gguf),
        "--native-dense-gguf",
        str(trunk_gguf),
    ]
    if ple_shard is not None:
        args += ["--ple-gguf", str(ple_shard)]
    args += [
        "--expert-profile",
        str(profile_path),
        "--expert-cache",
        "auto",
        "--prefill",
        str(a.prefill),
        "--max-context",
        str(a.max_context),
        "--kv",
        a.kv,
        "--spec",
        str(a.spec),
        "--vram-reserve-mib",
        str(a.vram_reserve_mib),
    ]
    if a.mmap_experts:
        args.append("--mmap-experts")
    args += a.extra_arg

    cfg = {
        "exe": a.strata_bin,
        "tokenizer": str(pack_dir / "tokenizer"),
        "cwd": str(state_dir),
        "log": str(state_dir / "strata-engine.log"),
        "args": args,
    }
    write_cfg(state_dir, cfg)
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--hf-repo", required=True)
    ap.add_argument("--cache-dir", required=True)
    ap.add_argument("--state-dir", required=True)
    ap.add_argument("--strata-bin", required=True)
    ap.add_argument("--strata-q4-lite-bin", required=True)
    ap.add_argument("--tools-dir", required=True)
    ap.add_argument("--llamacpp-cache", default="/var/cache/llama-cpp")
    ap.add_argument("--prefill", type=int, default=2048)
    ap.add_argument("--max-context", type=int, default=32768)
    ap.add_argument("--kv", default="int8")
    ap.add_argument("--spec", type=int, default=2)
    ap.add_argument("--vram-reserve-mib", type=int, default=1024)
    ap.add_argument("--mmap-experts", action="store_true")
    ap.add_argument("--no-mtp", action="store_true")
    ap.add_argument("--extra-arg", action="append", default=[])
    a = ap.parse_args()

    cache_dir = Path(a.cache_dir)
    state_dir = Path(a.state_dir)
    state_dir.mkdir(parents=True, exist_ok=True)
    (state_dir / "tmp").mkdir(parents=True, exist_ok=True)

    local_path = Path(a.hf_repo)
    if local_path.is_file():
        return prepare_gguf(a, [local_path])

    repo_id, selector = parse_hf_spec(a.hf_repo)
    cached_ggufs = find_in_llamacpp_cache(Path(a.llamacpp_cache), repo_id, selector)
    if cached_ggufs:
        print(f"strata-prepare: reusing llama-cpp cached shards for {a.hf_repo}", flush=True)
        return prepare_gguf(a, cached_ggufs)

    from huggingface_hub import HfApi, hf_hub_download

    files = HfApi().list_repo_files(repo_id=repo_id)
    has_strata = any(f.lower().endswith(".strata") for f in files)
    if has_strata and not selector.lower().endswith(".gguf"):
        return prepare_strata_pack(a, repo_id, selector, files)

    matched = match_gguf_paths(files, selector)
    if not matched:
        raise SystemExit(f"strata-prepare: no matching model files in {repo_id!r} for selector {selector!r}")

    hf_cache_dir = cache_dir / "hf"
    hf_cache_dir.mkdir(parents=True, exist_ok=True)
    print(f"strata-prepare: downloading {len(matched)} shard(s) from {repo_id} ({selector or 'all'})", flush=True)
    shards = [Path(hf_hub_download(repo_id=repo_id, filename=rel, cache_dir=str(hf_cache_dir))) for rel in matched]
    return prepare_gguf(a, shards)


if __name__ == "__main__":
    sys.exit(main())
