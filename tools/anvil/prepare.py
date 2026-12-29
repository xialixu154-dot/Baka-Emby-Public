"""Extract the MIT compute kernels only. No mpv types or playback scheduler."""
import os
import hashlib
import pathlib
import re
import subprocess
import sys

src, out = map(pathlib.Path, sys.argv[1:])
rev = '1efc82739f6f7034cd63e7ee8b3ec5431df27467'
out.mkdir(parents=True, exist_ok=True)


def read(name):
    return subprocess.check_output(['git', '-C', src, 'show', f'{rev}:anvil/filter/{name}'])


raw = read('vf_anvil.c')
if hashlib.sha256(raw).hexdigest() != '6ad06dc12bc5fe6ecfc28c755f64c26560df61bb11a6b6f86475a05cd53881f4':
    raise ValueError('unexpected upstream filter')
lines = raw.decode().splitlines(keepends=True)


def take(start, end):
    return f'#line {start} "anvil/filter/vf_anvil.c"\n' + ''.join(lines[start-1:end])


gpu = take(1, 42) + take(57, 1046)
for header in re.findall(r'"(\w+_spv.h)"', gpu):
    (out / header).write_bytes(read(header))

# Offline export must fail rather than consume stale GPU output after device loss.
gpu = gpu.replace(
    'vkGetPhysicalDeviceProperties(vk->physDev, &devProps);',
    '''vkGetPhysicalDeviceProperties(vk->physDev, &devProps);
#ifdef __ANDROID__
    if (devProps.deviceType != VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU &&
        devProps.deviceType != VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU) {
        MP_WARN(f, "Vulkan: no physical GPU, refusing software emulation");
        goto fail;
    }
#endif''')
gpu = gpu.replace('static void vk_dispatch', 'static int vk_dispatch')
gpu = re.sub(r'^    (vk(?:ResetCommandBuffer|BeginCommandBuffer|EndCommandBuffer|QueueSubmit|QueueWaitIdle)\(.*\));$',
             r'    CHECK_VK(\1);', gpu, flags=re.M)
gpu = gpu.replace('CHECK_VK(vkQueueWaitIdle(vk->queue));',
                  'CHECK_VK(vkQueueWaitIdle(vk->queue));\n    return 0;')
gpu = gpu.replace('if (!vk || !vk->device) return;', '''if (!vk->device) {
        if (vk->instance) vkDestroyInstance(vk->instance, NULL);
        return;
    }''')
gpu = gpu.replace('for (int y = y0; y < y1; y++) {',
                  'if (x1 <= x0 || y1 <= y0) continue;\n        for (int y = y0; y < y1; y++) {')
# Keep the SDK default power policy. No playback threads or global LD_LIBRARY_PATH.
htp = (take(51, 54) + take(1504, 1552) + take(1559, 1819) +
       take(1913, 1964) + take(1981, 2004))
htp = htp.replace('const char *dir = qnn_get_dir();', 'const char *dir = f->dir;')
htp = htp.replace('setenv("LD_LIBRARY_PATH", dir, 1);', '')
htp = htp.replace('setenv("ADSP_LIBRARY_PATH", dir, 1);',
                  'if (setenv("ADSP_LIBRARY_PATH", dir, 1)) return -1;')
# Select a provider compatible with the header API rather than assuming slot 0.
htp = htp.replace('q->qnn = providerList[0]->QNN_INTERFACE_VER_NAME;', """const QnnInterface_t *provider = NULL;
    for (uint32_t i = 0; providerList && i < numProviders; ++i) {
        if (providerList[i] &&
            providerList[i]->apiVersion.coreApiVersion.major == QNN_API_VERSION_MAJOR &&
            providerList[i]->apiVersion.coreApiVersion.minor >= QNN_API_VERSION_MINOR) {
            provider = providerList[i];
            break;
        }
    }
    if (!provider) { MP_WARN(f, "QNN: no compatible HTP provider"); return -1; }
    q->qnn = provider->QNN_INTERFACE_VER_NAME;""")
htp = htp.replace('q->sys = sysProviderList[0]->QNN_SYSTEM_INTERFACE_VER_NAME;', """const QnnSystemInterface_t *system = NULL;
    for (uint32_t i = 0; sysProviderList && i < numSysProviders; ++i) {
        if (sysProviderList[i] &&
            sysProviderList[i]->systemApiVersion.major == QNN_SYSTEM_API_VERSION_MAJOR &&
            sysProviderList[i]->systemApiVersion.minor >= QNN_SYSTEM_API_VERSION_MINOR) {
            system = sysProviderList[i];
            break;
        }
    }
    if (!system) { MP_WARN(f, "QNN: no compatible System provider"); return -1; }
    q->sys = system->QNN_SYSTEM_INTERFACE_VER_NAME;""")
htp = htp.replace('if (numGraphs == 0)', 'if (!graphs || numGraphs != 1)')
htp = htp.replace('if (binaryInfo->version == QNN_SYSTEM_CONTEXT_BINARY_INFO_VERSION_1)',
                  'if (!binaryInfo) { free(binary); return -1; }\n    if (binaryInfo->version == QNN_SYSTEM_CONTEXT_BINARY_INFO_VERSION_1)')
htp = htp.replace('if (q->qnn.backendCreate(NULL, NULL, &q->backend) != QNN_SUCCESS) {',
                  'Qnn_ErrorHandle_t backend_status = q->qnn.backendCreate(NULL, NULL, &q->backend);\n'
                  '    if (backend_status != QNN_SUCCESS) {\n'
                  '        MP_WARN(f, "backendCreate=0x%llx", (unsigned long long)backend_status);')
htp = htp.replace('if (!graph_name || q->n_in == 0 || q->n_out == 0)', '''if (!graph_name || q->n_in != 1 || q->n_out != 1 ||
        !meta_inputs || !meta_outputs ||
        !valid_tensor(&meta_inputs[0], 6) || !valid_tensor(&meta_outputs[0], 3))''')
# Synchronous offline inference only uses slot 0.
htp = htp.replace('for (int db = 0; db < 2; db++)', 'for (int db = 0; db < 1; db++)')
htp = htp.replace('// Set initial aliases', '''for (int i = 0; i < 1; ++i)
        if (!q->in_quant_buf_db[i] || !q->out_quant_buf_db[i]) { free(binary); return -1; }
    // Set initial aliases''')
htp = htp.replace('struct qnn_state {', '''static int valid_tensor(const Qnn_Tensor_t *t, int channels) {
    if (t->version != QNN_TENSOR_VERSION_1) return 0;
    const uint32_t *d = t->v1.dimensions;
    float scale = t->v1.quantizeParams.scaleOffsetEncoding.scale;
    return t->v1.rank == 4 && d && d[0] == 1 && d[1] == 1080 &&
           d[2] == 1920 && d[3] == channels &&
           t->v1.dataType == QNN_DATATYPE_UFIXED_POINT_8 &&
           t->v1.quantizeParams.quantizationEncoding == QNN_QUANTIZATION_ENCODING_SCALE_OFFSET &&
           isfinite(scale) && scale > 0 &&
           t->v1.quantizeParams.scaleOffsetEncoding.offset >= -255 &&
           t->v1.quantizeParams.scaleOffsetEncoding.offset <= 0;
}

struct qnn_state {''')
# Retain the backing bytes for any SDK metadata pointers and release preload refs.
htp = htp.replace('void *htp_lib;', 'void *binary; void *deps[3]; void *htp_lib;')
htp = htp.replace('void *h = dlopen(preload[i]', 'void *h = q->deps[i] = dlopen(preload[i]')
htp = htp.replace('free(binary);\n    q->ready = 1;', 'q->binary = binary;\n    q->ready = 1;')
htp = htp.replace('if (q->sys_lib) dlclose(q->sys_lib);', '''if (q->sys_lib) dlclose(q->sys_lib);
    for (int i = 2; i >= 0; --i) if (q->deps[i]) dlclose(q->deps[i]);
    free(q->binary);''')
if os.environ.get('BAKA_HTP') == '79':
    htp = htp.replace('libQnnHtpV75Stub.so', 'libQnnHtpV79Stub.so')
(out / 'kernels.h').write_text(gpu + '\n#ifdef BAKA_QNN\n' + htp + '\n#endif\n')
