#!/usr/bin/env python3
import glob
import os
import shutil

import sglang


def main() -> None:
    root = os.path.dirname(sglang.__file__)
    gemm_dir = os.path.join(root, "kernels/ops/gemm/configs")
    moe_dir = os.path.join(
        root,
        "srt/layers/moe/moe_runner/triton_utils/configs/triton_3_8_0",
    )
    installed = []
    for src in sorted(glob.glob("/tmp/h20-3e-configs/*.json")):
        name = os.path.basename(src)
        if name.startswith("E="):
            dest_dir = moe_dir
        elif name.startswith("N="):
            dest_dir = gemm_dir
        else:
            continue
        os.makedirs(dest_dir, exist_ok=True)
        shutil.copy2(src, os.path.join(dest_dir, name))
        installed.append(os.path.join(dest_dir, name))
    print("H20-3e config overlay:", installed or "none (using alias only)")


if __name__ == "__main__":
    main()
