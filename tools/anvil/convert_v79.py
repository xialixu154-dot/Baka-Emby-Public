"""Local conversion recipe adapted from NihilDigit/anvil bench_htp_latency.py.
Requires a licensed QAIRT 2.42 SDK, its Python environment and representative
prealigned NCHW float32 pairs. Does not fetch or redistribute SDK binaries.
"""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def convert(model, calibration, out):
    if sha(model) != '65e871aed25b331e3a3747cf9019942121a94af71997476f5804a24b768cd0d8':
        raise ValueError('unexpected ANVIL-S ONNX')
    root = Path(os.environ.get('QAIRT_SDK_ROOT', '/missing'))
    arch = 'x86_64-linux-clang'
    tools = root / 'bin' / arch
    if root.name != '2.42.0.251225' or not (tools / 'qnn-onnx-converter').is_file():
        raise FileNotFoundError('QAIRT 2.42.0.251225 qnn-onnx-converter unavailable')
    files = [calibration.parent / line.strip() for line in calibration.read_text().splitlines() if line.strip()]
    if not files or any(f.stat().st_size != 6*1080*1920*4 for f in files):
        raise ValueError('expected 1x6x1080x1920 float32 calibration files')
    out.mkdir(parents=True, exist_ok=False)
    (out / 'inputs.txt').write_text(''.join(f'{f}\n' for f in files))
    stem = 'D_unet_v3bs_nomv_1080p'
    target = {
        'graphs': [{'graph_names': [stem], 'vtcm_mb': 0, 'O': 3}],
        'devices': [{'dsp_arch': 'v79', 'soc_id': 69, 'pd_session': 'unsigned', 'device_id': 0}],
    }
    (out / 'htp.json').write_text(json.dumps(target, indent=2))
    (out / 'config.json').write_text(json.dumps({'backend_extensions': {
        'shared_library_path': 'libQnnHtpNetRunExtensions.so',
        'config_file_path': str(out / 'htp.json'),
    }}))
    for key, prefix in [('PATH', tools), ('LD_LIBRARY_PATH', root/'lib'/arch),
                        ('PYTHONPATH', root/'lib'/'python')]:
        os.environ[key] = os.pathsep.join(filter(None, [str(prefix), os.getenv(key)]))

    def run(*args):
        subprocess.run(args, cwd=out, check=True)

    run('qnn-onnx-converter', '--input_network', model, '--output_path', stem+'.cpp',
        '--input_list', 'inputs.txt', '--input_layout', 'input', 'NCHW',
        '--act_bitwidth', '8', '--weights_bitwidth', '8', '--bias_bitwidth', '32',
        '--act_quantizer_calibration', 'percentile', '--percentile_calibration_value', '99.99',
        '--act_quantizer_schema', 'asymmetric', '--param_quantizer_schema', 'symmetric',
        '--use_per_channel_quantization')
    run('qnn-model-lib-generator', '-c', stem+'.cpp', '-b', stem+'.bin', '-o', out, '-t', arch)
    run('qnn-context-binary-generator', '--model', out/arch/f'lib{stem}.so',
        '--backend', root/'lib'/arch/'libQnnHtp.so', '--binary_file', 'context.serialized',
        '--output_dir', out, '--config_file', 'config.json')
    ctx = out / 'context.serialized.bin'
    if not ctx.stat().st_size:
        raise ValueError('empty context')
    (out/'sm8750.sha256').write_text(f'{sha(ctx)}  {ctx.name}\n{sha(out/"htp.json")}  htp.json\n')


if __name__ == '__main__':
    convert(*(Path(arg).resolve() for arg in sys.argv[1:]))
