"""Check the author's pinned ANVIL-S ONNX graph, without executing Python checkpoints."""
import hashlib
import pathlib
import sys
import time

import numpy as np
import onnx
import onnxruntime as ort

model = pathlib.Path(sys.argv[1])
expected = '65e871aed25b331e3a3747cf9019942121a94af71997476f5804a24b768cd0d8'
if hashlib.sha256(model.read_bytes()).hexdigest() != expected:
    raise ValueError('expected NihilDigit/anvil fa97e30 ANVIL-S 1080p')
onnx.checker.check_model(str(model))
options = ort.SessionOptions()
options.intra_op_num_threads = 1
session = ort.InferenceSession(str(model), options, providers=['CPUExecutionProvider'])
tensor, = session.get_inputs()
if tensor.name != 'input' or tensor.shape != [1, 6, 1080, 1920] or tensor.type != 'tensor(float)':
    raise ValueError('unexpected input layout')
# Synthetic smoke input only. It is not a quantization calibration set.
data = np.random.default_rng(79).random(tensor.shape, dtype=np.float32)
start = time.monotonic()
out, = session.run(None, {tensor.name: data})
if out.shape != (1, 3, 1080, 1920) or not np.isfinite(out).all() or np.ptp(out) == 0:
    raise ValueError('unexpected residual tensor')
print(f'ONNX Runtime CPU {ort.__version__} {tensor.shape} -> {out.shape}, finite, elapsed={time.monotonic()-start:.3f}s')
