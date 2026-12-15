#!/usr/bin/env bash
# GPU VM: pre-flight checks -> strict per-library check -> install ONLY what is missing/broken -> verify.
# It does NOT run the notebook; you open and run LLM.ipynb yourself.
#
# Normal use after every login:   git pull && bash setup_gpu_vm.sh
#
#   bash setup_gpu_vm.sh               checks + install what is missing + verify + download PDFs/models
#   bash setup_gpu_vm.sh --check-only  checks and the library table only; installs and changes nothing
#   bash setup_gpu_vm.sh --skip-models do not pre-download the Hugging Face models
#
# Library policy: every package in requirements.txt (plus ipykernel) is checked one by one in the environment
# the notebook will use: version must satisfy the requirement AND the module must really import (torch must also
# see the GPU). Anything already present, e.g. in the pod's own Python, is reused. Only the missing or broken ones
# are installed. The venv (default ~/llmenv) is created with --system-site-packages so present libraries are reused
# instead of downloaded again, and it lives on the persistent home volume.
# The registered kernel "Python (llmenv)" sets LLM_USE_GPU=1, so choosing it switches the notebook to GPU mode
# without editing LLM.ipynb (no git conflicts on `git pull`).

set -u
CHECK_ONLY=0; SKIP_MODELS=0
for a in "$@"; do
  case "$a" in
    --check-only) CHECK_ONLY=1 ;;
    --skip-models) SKIP_MODELS=1 ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) echo "Unknown option: $a (try --help)"; exit 2 ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV_DIR="${VENV_DIR:-$HOME/llmenv}"
VPY="$VENV_DIR/bin/python"
KERNEL_NAME="llmenv"
TORCH_INDEX="https://download.pytorch.org/whl/cu128"     # CUDA 12.8 wheels (needed for Blackwell GPUs)
MODELS=("Qwen/Qwen2.5-1.5B" "Qwen/Qwen2.5-3B-Instruct")   # training model, question-rewriter model
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# The pod exports PYTHONPATH=/opt/conda/.../site-packages, which would leak conda packages into the venv.
unset PYTHONPATH

PASS=0; WARN=0; FAIL=0
ok()   { echo "  [ OK ] $*"; PASS=$((PASS+1)); }
warn() { echo "  [WARN] $*"; WARN=$((WARN+1)); }
bad()  { echo "  [FAIL] $*"; FAIL=$((FAIL+1)); }
hdr()  { echo; echo "== $* =="; }

PY="$(command -v python3 || command -v python || true)"

# ---------------------------------------------------------------------------------------------
# Strict library checker. Prints one line per package; writes the install specs of every missing
# or broken package to $2 (one per line). Always exits 0.
# ---------------------------------------------------------------------------------------------
cat > "$WORK/check_libs.py" <<'PYEOF'
import sys, importlib, importlib.metadata as md, warnings
warnings.filterwarnings("ignore")
try:
    from pip._vendor.packaging.requirements import Requirement
    from pip._vendor.packaging.specifiers import SpecifierSet
    from pip._vendor.packaging.version import Version
except Exception:
    from packaging.requirements import Requirement
    from packaging.specifiers import SpecifierSet
    from packaging.version import Version

req_path, out_path = sys.argv[1], sys.argv[2]
specs = [l.split("#")[0].strip() for l in open(req_path)]
specs = [s for s in specs if s] + ["ipykernel"]          # ipykernel lets Jupyter use this environment
MODULE = {"pymupdf": "pymupdf"}                           # distribution name -> import name

try:    np_major = int(md.version("numpy").split(".")[0])
except Exception: np_major = None

missing, out = [], []
for s in specs:
    r = Requirement(s)
    if r.marker and not r.marker.evaluate():
        out.append(f"  [SKIP] {r.name}: not needed on this platform"); continue
    spec, install = str(r.specifier), s.split(";")[0].strip()
    if r.name.lower() == "torch":
        spec, install = ">=2.7", "torch>=2.7"            # Blackwell GPUs need torch 2.7+ built for CUDA 12.8
    if r.name.lower() == "pyarrow" and not spec and np_major is not None and np_major < 2:
        spec, install = "<26", "pyarrow<26"              # pyarrow 26+ refuses to import with NumPy 1.x
    try:
        ver = md.version(r.name)
    except md.PackageNotFoundError:
        out.append(f"  [MISS] {r.name}: not installed"); missing.append(install); continue
    if spec and not SpecifierSet(spec).contains(Version(ver), prereleases=True):
        out.append(f"  [BAD ] {r.name}: found {ver}, need {spec}"); missing.append(install); continue
    try:                                                 # a matching version is not enough: it must import
        mod = importlib.import_module(MODULE.get(r.name.lower(), r.name.replace("-", "_")))
        if r.name.lower() == "torch" and not mod.cuda.is_available():
            raise RuntimeError("no CUDA support (CPU build or no GPU visible)")
    except Exception as e:
        out.append(f"  [BAD ] {r.name} {ver}: import failed ({type(e).__name__}: {str(e)[:90]})"); missing.append(install); continue
    out.append(f"  [ OK ] {r.name} {ver}")
print("\n".join(out))
open(out_path, "w").write("\n".join(missing) + ("\n" if missing else ""))
PYEOF

run_lib_check() {     # $1 = python to inspect, $2 = file receiving the missing specs
  "$1" "$WORK/check_libs.py" "$ROOT/requirements.txt" "$2" 2>&1
}

# Environment the notebook will use: the venv if it exists, otherwise what the venv would inherit (the pod's Python).
if [ -x "$VPY" ]; then CHK_PY="$VPY"; else CHK_PY="$PY"; fi
LIB_REPORT=""; : > "$WORK/missing.txt"
if [ -n "$CHK_PY" ] && [ -f "$ROOT/requirements.txt" ]; then
  LIB_REPORT="$(run_lib_check "$CHK_PY" "$WORK/missing.txt")"
fi
N_MISSING="$(grep -c . "$WORK/missing.txt" 2>/dev/null || echo 0)"
if [ -n "$LIB_REPORT" ] && [ "$N_MISSING" -eq 0 ]; then ENV_OK=1; else ENV_OK=0; fi
if [ "$ENV_OK" -eq 1 ]; then MIN_FREE_FAIL=8;  MIN_FREE_WARN=12; else MIN_FREE_FAIL=20; MIN_FREE_WARN=30; fi
MIN_MEM_FAIL=16; MIN_MEM_WARN=24

hdr "1. Project files"
for f in LLM.ipynb download.py requirements.txt; do
  [ -f "$ROOT/$f" ] && ok "$f present" || bad "$f missing in $ROOT (clone/pull the repo first)"
done

hdr "2. Python"
if [ -z "$PY" ]; then bad "no python3 found"; else
  VER="$($PY -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
  case "$VER" in 3.10|3.11|3.12|3.13) ok "python $VER ($PY)" ;; *) bad "python $VER not supported (need 3.10-3.13)" ;; esac
  $PY -c 'import venv, ensurepip' 2>/dev/null && ok "venv/ensurepip available" || bad "python venv module missing"
fi

hdr "3. GPU"
if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1; then
  ok "GPU: $(nvidia-smi --query-gpu=name,memory.total --format=csv,noheader | head -1)"
  GPU_MB="$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits | head -1 | tr -d ' ')"
  [ "${GPU_MB:-0}" -ge 15000 ] || warn "GPU memory ${GPU_MB} MiB is small; lower CPT_BATCH/SFT_BATCH in the notebook config"
else
  bad "nvidia-smi failed: no GPU visible in this pod"
fi

hdr "4. Disk space (home volume must be persistent AND big enough)"
FREE_GB="$(df -Pk "$HOME" | awk 'NR==2{printf "%d", $4/1024/1024}')"
if   [ "$FREE_GB" -lt "$MIN_FREE_FAIL" ]; then bad "only ${FREE_GB} GB free on \$HOME; need >= ${MIN_FREE_FAIL} GB. Recreate the notebook server with a bigger workspace volume."
elif [ "$FREE_GB" -lt "$MIN_FREE_WARN" ]; then warn "${FREE_GB} GB free on \$HOME; tight"
else ok "${FREE_GB} GB free on \$HOME"; fi
PFREE_GB="$(df -Pk "$ROOT" | awk 'NR==2{printf "%d", $4/1024/1024}')"
[ "$PFREE_GB" -ge 8 ] && ok "${PFREE_GB} GB free in the project folder" || bad "only ${PFREE_GB} GB free in the project folder; checkpoints and adapters need ~8 GB"

hdr "5. Memory (container limit, not host RAM)"
LIM=""
[ -r /sys/fs/cgroup/memory.max ] && LIM="$(cat /sys/fs/cgroup/memory.max)"
[ -z "$LIM" ] && [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ] && LIM="$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)"
if [ -z "$LIM" ] || [ "$LIM" = "max" ]; then ok "no container memory limit detected"
else
  MEM_GB=$((LIM/1024/1024/1024))
  if   [ "$MEM_GB" -gt 100000 ]; then ok "no effective memory limit"
  elif [ "$MEM_GB" -lt "$MIN_MEM_FAIL" ]; then bad "memory limit ${MEM_GB} GiB; the pod will be OOM-killed and restarted. Recreate the server with >= 32 GiB."
  elif [ "$MEM_GB" -lt "$MIN_MEM_WARN" ]; then warn "memory limit ${MEM_GB} GiB; may be tight (>= 32 GiB recommended)"
  else ok "memory limit ${MEM_GB} GiB"; fi
fi
CPUS="$(nproc 2>/dev/null || echo 2)"
[ "$CPUS" -ge 2 ] && ok "${CPUS} CPU cores visible" || warn "only ${CPUS} CPU core visible; extraction/tokenization will be slow"

hdr "6. Libraries present right now (checked in: ${CHK_PY:-none})"
if [ -z "$LIB_REPORT" ]; then bad "could not run the library check"; else echo "$LIB_REPORT"; fi
if [ "$N_MISSING" -eq 0 ] && [ -n "$LIB_REPORT" ]; then ok "every required library is present, correct and importable: nothing to install"
else warn "$N_MISSING librar$([ "$N_MISSING" -eq 1 ] && echo y || echo ies) missing or broken; only these will be installed: $(tr '\n' ' ' < "$WORK/missing.txt")"; fi

hdr "7. Network"
if [ "$N_MISSING" -gt 0 ]; then
  for u in https://pypi.org https://download.pytorch.org; do
    curl -s -o /dev/null -m 15 -I "$u" && ok "reach $u" || bad "cannot reach $u (installs will fail)"
  done
else
  ok "nothing to install; skipping PyPI/PyTorch reachability"
fi
curl -s -o /dev/null -m 15 -I https://huggingface.co && ok "reach huggingface.co" || bad "cannot reach huggingface.co (model downloads will fail)"
curl -s -o /dev/null -m 15 -I https://docs.aws.amazon.com && ok "reach docs.aws.amazon.com" || warn "cannot reach docs.aws.amazon.com; upload raw_pdfs/ by hand"

if [ "$FAIL" -gt 0 ]; then
  echo; echo "Pre-flight found $FAIL failure(s). Fix them first (nothing was installed)."; exit 1
fi
if [ "$CHECK_ONLY" -eq 1 ]; then
  echo; echo "Checks done: $PASS ok, $WARN warning(s), 0 failures; $N_MISSING librar$([ "$N_MISSING" -eq 1 ] && echo y || echo ies) would be installed. (--check-only: nothing changed)"; exit 0
fi

hdr "8. Install only what is missing"
if [ "$N_MISSING" -eq 0 ] && [ -x "$VPY" ]; then
  ok "nothing to install"
else
  if [ ! -x "$VPY" ]; then
    # --system-site-packages: libraries already present in the pod's Python are reused, not downloaded again
    $PY -m venv --system-site-packages "$VENV_DIR" && ok "created venv (reuses the pod's installed libraries)" \
      || { bad "could not create venv"; exit 1; }
    VPY="$VENV_DIR/bin/python"
    # re-evaluate from inside the venv, so the install list matches exactly what the notebook will see
    run_lib_check "$VPY" "$WORK/missing.txt" >/dev/null
  fi
  "$VPY" -m pip install -q --disable-pip-version-check -U pip 2>/dev/null || true
  grep -E '^torch' "$WORK/missing.txt" > "$WORK/torch_spec.txt"
  grep -vE '^torch' "$WORK/missing.txt" > "$WORK/other_specs.txt"
  if [ -s "$WORK/torch_spec.txt" ]; then
    echo "  installing torch (~8 GB, several minutes)..."
    "$VPY" -m pip install --no-cache-dir --upgrade "$(cat "$WORK/torch_spec.txt")" --index-url "$TORCH_INDEX" \
      && ok "torch installed" || { bad "torch install failed (rerun; connection errors are usually transient)"; exit 1; }
  fi
  if [ -s "$WORK/other_specs.txt" ]; then
    echo "  installing: $(tr '\n' ' ' < "$WORK/other_specs.txt")"
    # one pip call so the resolver sees all constraints together
    mapfile -t SPECS < "$WORK/other_specs.txt"
    "$VPY" -m pip install --no-cache-dir --upgrade "${SPECS[@]}" && ok "missing libraries installed" \
      || { bad "library install failed"; exit 1; }
  fi
fi
# The kernel carries LLM_USE_GPU=1 (GPU mode without editing the notebook) and blanks the pod's PYTHONPATH.
"$VPY" -m ipykernel install --user --name "$KERNEL_NAME" --display-name "Python (llmenv)" \
    --env PYTHONPATH "" --env LLM_USE_GPU 1 >/dev/null \
  && ok "Jupyter kernel 'Python (llmenv)' registered (GPU mode on)" || warn "kernel registration failed"

hdr "9. Strict re-check of every library in the final environment"
FINAL="$(run_lib_check "$VPY" "$WORK/missing_after.txt")"
echo "$FINAL"
if [ -s "$WORK/missing_after.txt" ]; then
  bad "still missing/broken after install: $(tr '\n' ' ' < "$WORK/missing_after.txt")"; exit 1
else ok "all libraries verified"; fi

hdr "10. GPU smoke tests"
"$VPY" - <<'PYEOF'
import sys, warnings
warnings.filterwarnings("ignore")
fails = []
def check(name, fn):
    try: print(f"  [ OK ] {name}: {fn()}")
    except Exception as e:
        print(f"  [FAIL] {name}: {type(e).__name__}: {e}"); fails.append(name)
import torch
check("torch + CUDA", lambda: f"{torch.__version__}, {torch.cuda.get_device_name(0)}")
def matmul(dtype):
    x = torch.randn(512, 512, device="cuda", dtype=dtype); return round((x @ x).float().sum().item(), 1)
check("bf16 GPU matmul", lambda: matmul(torch.bfloat16))
def parquet():
    import pandas as pd, io
    pd.DataFrame({"input_ids": [[1, 2, 3]]}).to_parquet(io.BytesIO()); return "write ok"
check("parquet write", parquet)
def bnb4():
    import bitsandbytes as bnb
    layer = bnb.nn.Linear4bit(64, 64, compute_dtype=torch.bfloat16, quant_type="nf4").cuda()
    return f"bitsandbytes {bnb.__version__}, 4-bit forward {tuple(layer(torch.randn(2, 64, device='cuda', dtype=torch.bfloat16)).shape)}"
check("4-bit (QLoRA) layer on GPU", bnb4)
def peft_trl():
    from peft import LoraConfig; from trl import SFTConfig
    LoraConfig(r=16, lora_alpha=32, target_modules=["q_proj", "v_proj"]); return "ok"
check("peft + trl", peft_trl)
sys.exit(1 if fails else 0)
PYEOF
[ $? -eq 0 ] && ok "GPU smoke tests passed" || bad "GPU smoke tests failed (see above)"

hdr "11. Source PDFs"
NPDF="$(ls "$ROOT"/raw_pdfs/*.pdf 2>/dev/null | wc -l | tr -d ' ')"
if [ "$NPDF" -gt 0 ]; then ok "raw_pdfs/ has $NPDF PDFs"
else
  echo "  downloading PDFs with download.py..."
  ( cd "$ROOT" && "$VPY" download.py ) | sed 's/^/    /'
  NPDF="$(ls "$ROOT"/raw_pdfs/*.pdf 2>/dev/null | wc -l | tr -d ' ')"
  [ "$NPDF" -ge 10 ] && ok "raw_pdfs/ now has $NPDF PDFs" || bad "only $NPDF PDFs downloaded"
fi

hdr "12. Model weights"
if [ "$SKIP_MODELS" -eq 1 ]; then warn "skipped (--skip-models); the notebook downloads them on first use"
else
  for m in "${MODELS[@]}"; do
    "$VPY" -c "
import sys; from huggingface_hub import snapshot_download
snapshot_download(sys.argv[1], allow_patterns=['*.json','*.safetensors','*.txt','*.model','*.jinja'])" "$m" >/dev/null 2>&1 \
      && ok "$m cached" || bad "could not download $m"
  done
fi

echo
echo "=================================================================="
echo " $PASS ok, $WARN warning(s), $FAIL failure(s)"
echo "=================================================================="
if [ "$FAIL" -gt 0 ]; then
  echo "Fix the failures above and re-run:  bash $(basename "$0")"; exit 1
fi
cat <<EOF
Ready. Now:
  1. Refresh JupyterLab and open LLM.ipynb.
  2. Kernel > Change Kernel > "Python (llmenv)"   (this kernel turns GPU mode on by itself).
  3. Run the first cell and confirm it prints "Mode: GPU (4-bit QLoRA)", then Run All.
  4. When done, export HTML: File > Save and Export Notebook As > HTML.
EOF
exit 0
