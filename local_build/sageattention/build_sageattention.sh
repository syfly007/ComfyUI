#!/usr/bin/env bash
# 为 ComfyUI 的 .venv 源码编译 SageAttention 2.2.0（PyPI 上只有 1.0.6，没有 Linux 预编译 wheel）。
# 不需要系统 CUDA toolkit、不需要 sudo、不修改 .venv：只用 .venv 里 torch 自带的 CUDA 编译组件，
# 缺的或版本不配套的组件下载到临时目录。产物放到 wheels/，安装命令见 README.local.md。
#
# 用法：bash /mnt/data/ComfyUI/local_build/sageattention/build_sageattention.sh
#
# 2026-09-15 在 torch 2.14.0+cu130 / nvidia-cuda-nvcc 13.0.88 / gcc 15.2 / glibc 2.43 / RTX 3090 Ti(sm86) 上验证。
# 处理了 4 个坑：
#   1) SageAttention setup.py 写死 -std=c++17，torch 2.14 头文件需要 C++20      → patches/sageattention-*-cxx20.patch
#   2) pip 版 CUDA 缺 CCCL 头文件（cuda_fp16.h 需要 <nv/target>）               → 下载 nvidia-cuda-cccl
#   3) venv 里 nvidia-nvvm / nvidia-cuda-crt 是 13.4，与 nvcc 13.0 不配套         → 下载与 nvcc 同版本的 nvvm、crt
#      （nvcc 按自身真实路径找 ../nvvm，所以 bin 必须复制成真实文件）
#   4) CUDA 13.0 的 crt/math_functions.h 与 glibc ≥ 2.42 的 rsqrt 声明冲突      → 移植 NVIDIA 13.4 的修复 patches/cuda13.0-crt-*.patch
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
VENV=/mnt/data/ComfyUI/.venv
PY=$VENV/bin/python
SAGE_REPO=https://github.com/thu-ml/SageAttention.git
SAGE_COMMIT=d1a57a54                      # 2026-01-17，setup.py version=2.2.0
ARCH_LIST="${TORCH_CUDA_ARCH_LIST:-8.6}"  # RTX 3090 Ti
JOBS="${MAX_JOBS:-4}"                     # 30G 内存，并行编译不宜太多

SITE=$("$PY" -c 'import site; print(site.getsitepackages()[0])')
CU=$SITE/nvidia/cu13
NVCC_VER=$("$PY" -c 'import importlib.metadata as m; print(m.version("nvidia-cuda-nvcc"))')
echo "== torch: $("$PY" -c 'import torch; print(torch.__version__)')  nvcc(pip): $NVCC_VER  arch: $ARCH_LIST"

WORK=$(mktemp -d /tmp/sagebuild.XXXXXX)
echo "== 工作目录：$WORK（编译完成后可删除）"

# 下载指定 pip 包的 manylinux x86_64 wheel 并解压（版本不存在时取同一 major.minor 的最新版）
fetch() {  # fetch <包名> <期望版本> <解压目录>
    local url
    url=$(curl -sf "https://pypi.org/pypi/$1/json" | python3 -c '
import sys, json
name, want = sys.argv[1], sys.argv[2]
d = json.load(sys.stdin); rel = d["releases"]
key = lambda v: [int(x) if x.isdigit() else 0 for x in v.split(".")]
ver = want if want in rel else sorted([v for v in rel if v.startswith(".".join(want.split(".")[:2]) + ".")], key=key)[-1]
print(next(u["url"] for u in rel[ver] if "x86_64" in u["filename"]))
' "$1" "$2")
    echo "   下载 $1：$(basename "${url%%\?*}")"
    curl -sfL -o "$WORK/$1.whl" "$url"
    python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$WORK/$1.whl" "$3"
}

echo "== 1/4 准备与 nvcc $NVCC_VER 配套的 CUDA 组件"
fetch nvidia-cuda-cccl "$NVCC_VER" "$WORK/cccl"
fetch nvidia-cuda-crt  "$NVCC_VER" "$WORK/crt"
fetch nvidia-nvvm      "$NVCC_VER" "$WORK/nvvm"
chmod +x "$WORK"/nvvm/nvidia/cu13/nvvm/bin/*          # zip 解压会丢失可执行权限

if ! patch --dry-run -s -d "$WORK/crt/nvidia/cu13/include" -p0 < "$HERE/patches/cuda13.0-crt-glibc2.42-rsqrt.patch" >/dev/null 2>&1; then
    echo "   crt rsqrt 补丁不适用（crt 版本可能已自带修复），跳过"
else
    patch -s -d "$WORK/crt/nvidia/cu13/include" -p0 < "$HERE/patches/cuda13.0-crt-glibc2.42-rsqrt.patch"
    echo "   已应用 crt rsqrt 补丁"
fi

echo "== 2/4 组装 CUDA_HOME"
CH=$WORK/cuda_home
mkdir -p "$CH/include" "$CH/lib64"
cp -a "$CU/bin" "$CH/bin"                               # 真实文件：nvcc 按自身路径找 ../nvvm
ln -s "$WORK/nvvm/nvidia/cu13/nvvm" "$CH/nvvm"
for e in "$CU"/include/*; do ln -s "$e" "$CH/include/"; done
rm "$CH/include/crt" && ln -s "$WORK/crt/nvidia/cu13/include/crt" "$CH/include/crt"
for e in "$WORK"/cccl/nvidia/cu13/include/*; do [ -e "$CH/include/$(basename "$e")" ] || ln -s "$e" "$CH/include/"; done
for f in "$CU"/lib/*; do ln -s "$f" "$CH/lib64/"; done
ln -sf "$WORK"/nvvm/nvidia/cu13/lib/libnvvm.so.4 "$CH/lib64/"
ln -sf libcudart.so.13 "$CH/lib64/libcudart.so"
printf '#include <cusparse.h>\nint main(){return 0;}\n' > "$WORK/t.cu"
"$CH/bin/nvcc" -I"$CH/include" -I"$CH/include/cccl" -c "$WORK/t.cu" -o "$WORK/t.o"
echo "   nvcc 自检通过"

echo "== 3/4 获取 SageAttention 源码并打补丁"
git clone -q "$SAGE_REPO" "$WORK/SageAttention"
git -C "$WORK/SageAttention" checkout -q "$SAGE_COMMIT"
git -C "$WORK/SageAttention" apply "$HERE/patches/sageattention-2.2.0-torch2.14-cxx20.patch"

echo "== 4/4 编译（约 3~5 分钟）"
(cd "$WORK/SageAttention" && env CUDA_HOME="$CH" PATH="$CH/bin:$PATH" TORCH_CUDA_ARCH_LIST="$ARCH_LIST" \
    MAX_JOBS="$JOBS" EXT_PARALLEL=2 NVCC_APPEND_FLAGS="-I$CH/include/cccl" \
    "$PY" setup.py -q bdist_wheel > "$WORK/build.log" 2>&1) || { echo "编译失败，日志：$WORK/build.log"; tail -20 "$WORK/build.log"; exit 1; }

mkdir -p "$HERE/wheels"
WHL=$(ls "$WORK"/SageAttention/dist/*.whl)
cp "$WHL" "$HERE/wheels/"
(cd "$HERE/wheels" && sha256sum *.whl > SHA256SUMS)
echo "== 完成：$HERE/wheels/$(basename "$WHL")"
echo "   安装：uv pip install --python $PY --no-deps --reinstall $HERE/wheels/$(basename "$WHL")"
echo "   清理：rm -rf $WORK"
