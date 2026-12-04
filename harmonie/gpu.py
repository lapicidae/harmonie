"""CUDA device detection.

The TensorFlow 2.5 runtime bundled in ``essentia-tensorflow`` dynamically loads
CUDA 11 and cuDNN 8 libraries alongside the host driver ``libcuda.so.1``. This
helper checks whether the host driver exposes at least one CUDA device;
``workers._gpu_usable()`` verifies that TensorFlow can actually execute
inference on it before enabling GPU workers.

This asks the driver directly rather than looking for ``/dev/nvidia*``, which
exists in cases where the runtime still cannot use it.
"""

from __future__ import annotations

import logging

logger = logging.getLogger("harmonie.gpu")

CUDA_SUCCESS = 0


def cuda_device_count() -> int:
    """Number of CUDA devices this process can use. 0 when there is no driver."""
    import ctypes

    try:
        driver = ctypes.CDLL("libcuda.so.1")
    except OSError:
        return 0
    try:
        if driver.cuInit(0) != CUDA_SUCCESS:
            return 0
        count = ctypes.c_int(0)
        if driver.cuDeviceGetCount(ctypes.byref(count)) != CUDA_SUCCESS:
            return 0
    except (AttributeError, OSError):
        return 0
    return max(0, count.value)
