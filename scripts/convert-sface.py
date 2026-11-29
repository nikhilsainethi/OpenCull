"""
Convert the Apache-2.0 OpenCV Zoo SFace network to the bundled local Core ML model.

Reproducibility tool, separate from the app build. Tested with Python 3.12,
coremltools 9.0 and onnx 1.19.1. Pass the original ONNX and destination .mlmodel
paths. The source URL and revision are in PersonRecognition/NOTICE.txt.
"""

import hashlib
from pathlib import Path
import sys

import coremltools as ct
import onnx
from coremltools.models import datatypes
from coremltools.models.neural_network import NeuralNetworkBuilder, quantization_utils
from onnx import helper, numpy_helper

source, destination = map(Path, sys.argv[1:])
expected = "0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79"
if hashlib.sha256(source.read_bytes()).hexdigest() != expected:
    raise SystemExit("The source does not match the verified OpenCV Zoo model.")
graph = onnx.load(source).graph
weights = {tensor.name: numpy_helper.to_array(tensor) for tensor in graph.initializer}
builder = NeuralNetworkBuilder(
    [("data", datatypes.Array(3, 112, 112))], [("fc1", datatypes.Array(128))]
)
aliases = {"_mulscalar0": "data"}
for node in graph.node:
    attrs = {a.name: helper.get_attribute_value(a) for a in node.attribute}
    names = node.input
    inp = aliases.get(names[0], names[0])
    name, out = node.name, node.output[0]
    if node.op_type in ("Sub", "Mul"):
        continue  # Normalization is applied by the image preprocessing layer.
    if node.op_type == "Conv":
        w = weights[names[1]]
        co, ci, kh, kw = w.shape
        sh, sw = attrs["strides"]
        top, left, bottom, right = attrs["pads"]
        builder.add_convolution(
            name,
            ci,
            co,
            kh,
            kw,
            sh,
            sw,
            "valid",
            attrs["group"],
            w.transpose(2, 3, 1, 0),
            None,
            False,
            input_name=inp,
            output_name=out,
            dilation_factors=attrs["dilations"],
            padding_top=top,
            padding_bottom=bottom,
            padding_left=left,
            padding_right=right,
        )
    elif node.op_type == "BatchNormalization":
        gamma, beta, mean, var = (weights[s] for s in names[1:])
        builder.add_batchnorm(
            name, gamma.size, gamma, beta, mean, var, inp, out, epsilon=attrs["epsilon"]
        )
    elif node.op_type == "PRelu":
        builder.add_activation(name, "PRELU", inp, out, weights[names[1]].flatten())
    elif node.op_type == "Dropout":
        aliases[out] = inp
    elif node.op_type == "Flatten":
        builder.add_flatten(name, 0, inp, out)
    elif node.op_type == "Gemm":
        w, b = (weights[s] for s in names[1:])
        builder.add_inner_product(name, w, b, w.shape[1], w.shape[0], True, inp, out)
    else:
        raise ValueError(f"Unsupported layer: {node.op_type}")
scale = float(weights["scalar_op2"].item())
bias = -float(weights["scalar_op1"].item()) * scale
builder.set_pre_processing_parameters(
    image_input_names=["data"],
    is_bgr=False,
    image_scale=scale,
    red_bias=bias,
    blue_bias=bias,
    green_bias=bias,
)
spec = quantization_utils._quantize_spec_weights(
    builder.spec, 16, ct.models._QUANTIZATION_MODE_LINEAR_QUANTIZATION
)
spec.description.metadata.author = "SFace by Yaoyao Zhong; ONNX conversion by Chengrui Wang; Core ML conversion by OpenCull"
spec.description.metadata.license = "Apache-2.0"
spec.description.metadata.shortDescription = (
    "Local 128-dimensional SFace descriptor for aligned RGB face crops"
)
ct.utils.save_spec(spec, str(destination))
