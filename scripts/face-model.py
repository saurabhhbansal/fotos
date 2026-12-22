"""Builds the Core ML face models for People. Both take an aligned 112x112 RGB face (0-255) as image "face" and give
"embedding"; vectors of the two are never compared (App/Intelligence/DetectedFace.swift, FaceModel).

ghostface  FaceIdentity.mlpackage   GhostFaceNetV1 1.3-1, ArcFace, MS1MV3 (github.com/HamadYA/GhostFaceNets, MIT):
           512 numbers, 4.1 M weights. The Keras file is read directly (h5py) and rebuilt in PyTorch, no TensorFlow.
           The vector is the sum for the face and its mirror image; its length tells how clear the face is.
sface      FaceEmbedding.mlpackage  OpenCV Zoo's SFace (Apache-2.0): 128 numbers. Used when the first is missing.

python3 scripts/face-model.py <out dir> ghostface|sface     (the prediction check needs macOS)
"""
import hashlib, json, os, sys, urllib.request
import numpy as np
import torch
import coremltools as ct
from PIL import Image

GHOST = ("https://github.com/HamadYA/GhostFaceNets/releases/download/v1.2/GhostFaceNet_W1.3_S1_ArcFace.h5",
         "e4182ca2470dac3eb79974f4d5d54f2abdf66d7e231c6f3df4059a90bded1271")
SFACE = ("https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/face_recognition_sface/face_recognition_sface_2021dec.onnx",
         "0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79")


def fetch(source, path):
    url, sha = source
    if not os.path.exists(path):
        urllib.request.urlretrieve(url, path)
    digest = hashlib.sha256(open(path, "rb").read()).hexdigest()
    assert digest == sha, f"unexpected model file {digest}"
    return path


class KerasNet(torch.nn.Module):
    """A functional Keras 2 model of plain layers, run in PyTorch (NCHW)."""

    def __init__(self, path):
        super().__init__()
        import h5py
        f = h5py.File(path, "r")
        self.layers = json.loads(f.attrs["model_config"])["config"]["layers"]
        for l in self.layers:
            group = f["model_weights"][l["name"]]
            for w in group.attrs["weight_names"]:
                w = w.decode() if isinstance(w, bytes) else w
                v = torch.tensor(np.array(group[w], dtype=np.float32))
                kind = w.split("/")[-1].split(":")[0]
                if kind == "kernel": v = v.permute(3, 2, 0, 1)                   # HWIO → OIHW
                elif kind == "depthwise_kernel": v = v.permute(2, 3, 0, 1)       # HWC1 → C1HW
                elif kind == "alpha": v = v.reshape(-1)
                self.register_buffer(self.key(l["name"], kind), v.contiguous())

    @staticmethod
    def key(layer, kind): return f"{layer}__{kind}"
    def weight(self, layer, kind): return getattr(self, self.key(layer, kind), None)

    @staticmethod
    def pad(x, kernel, stride):
        """Keras "same": the odd pixel goes to the end."""
        p = []
        for size, k, s in ((x.shape[3], kernel[1], stride[1]), (x.shape[2], kernel[0], stride[0])):
            size = int(size)
            total = max((-(-size // s) - 1) * s + k - size, 0)
            p += [total // 2, total - total // 2]
        return torch.nn.functional.pad(x, p) if any(p) else x

    def forward(self, x):
        F, out = torch.nn.functional, {}
        for l in self.layers:
            kind, name, c = l["class_name"], l["name"], l["config"]
            args = [out[i[0]] for i in l["inbound_nodes"][0]] if l["inbound_nodes"] else [x]
            a = args[0]
            if kind == "InputLayer": y = a
            elif kind in ("Conv2D", "DepthwiseConv2D"):
                w = self.weight(name, "kernel" if kind == "Conv2D" else "depthwise_kernel")
                if c["padding"] == "same": a = self.pad(a, w.shape[2:], c["strides"])
                y = F.conv2d(a, w, self.weight(name, "bias"), stride=tuple(c["strides"]),
                             groups=1 if kind == "Conv2D" else w.shape[0])
            elif kind == "BatchNormalization":
                y = F.batch_norm(a, self.weight(name, "moving_mean"), self.weight(name, "moving_variance"),
                                 self.weight(name, "gamma"), self.weight(name, "beta"), training=False, eps=c["epsilon"])
            elif kind == "PReLU": y = F.prelu(a, self.weight(name, "alpha"))
            elif kind == "Concatenate": y = torch.cat(args, 1)
            elif kind == "Add": y = args[0] + args[1]
            elif kind == "Multiply": y = args[0] * args[1]
            elif kind == "GlobalAveragePooling2D": y = a.mean((2, 3), keepdim=True)
            elif kind == "Reshape": y = a                                        # (C) → (1, 1, C): kept as (C, 1, 1)
            elif kind == "Flatten": y = a.flatten(1)
            elif kind == "Activation" and c["activation"] == "hard_sigmoid": y = torch.clamp(a * 0.2 + 0.5, 0, 1)
            elif kind == "Activation" and c["activation"] == "linear": y = a
            else: raise ValueError(f"layer {kind} {c.get('activation')}")
            out[name] = y
        return y


class Mirrored(torch.nn.Module):
    """0-255 RGB in; the face and its mirror image together."""
    def __init__(self, net): super().__init__(); self.net = net
    def forward(self, x):
        x = (x - 127.5) * 0.0078125
        return self.net(x) + self.net(torch.flip(x, [3]))


def load(kind, out):
    if kind == "ghostface":
        net = Mirrored(KerasNet(fetch(GHOST, os.path.join(out, "ghostface.h5"))))
        return net.eval(), "FaceIdentity", "GhostFaceNetV1 1.3-1 (HamadYA/GhostFaceNets), MIT", "MIT"
    import onnx, onnx2torch
    net = onnx2torch.convert(onnx.load(fetch(SFACE, os.path.join(out, "sface.onnx"))))
    return net.eval(), "FaceEmbedding", "SFace (OpenCV Zoo), Apache-2.0", "Apache-2.0"


def main():
    out, kind = sys.argv[1], sys.argv[2]
    os.makedirs(out, exist_ok=True)
    net, name, about, licence = load(kind, out)
    with torch.no_grad():
        traced = torch.jit.trace(net, torch.rand(1, 3, 112, 112) * 255)
    ml = ct.convert(
        traced,
        inputs=[ct.ImageType(name="face", shape=(1, 3, 112, 112), scale=1.0, bias=[0, 0, 0], color_layout=ct.colorlayout.RGB)],
        outputs=[ct.TensorType(name="embedding")],
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
    )
    ml.short_description = f"Face embedding, {about}: aligned 112x112 RGB face to a vector"
    ml.license = licence
    pkg = os.path.join(out, name + ".mlpackage")
    ml.save(pkg)
    size = sum(os.path.getsize(os.path.join(d, f)) for d, _, fs in os.walk(pkg) for f in fs)
    print(f"{name}: {size / 1e6:.1f} MB")

    # Same answer as the original model?
    if sys.platform != "darwin":
        print("prediction check skipped (needs macOS)"); return
    rng, worst = np.random.default_rng(7), 1.0
    for _ in range(4):
        pixels = rng.integers(0, 256, size=(112, 112, 3), dtype=np.uint8)
        with torch.no_grad():
            ref = net(torch.tensor(pixels.transpose(2, 0, 1)[None].astype(np.float32))).numpy().reshape(-1)
        got = np.array(ml.predict({"face": Image.fromarray(pixels)})["embedding"]).reshape(-1)
        worst = min(worst, float(np.dot(ref, got) / (np.linalg.norm(ref) * np.linalg.norm(got))))
    print(f"Core ML vs original cosine (worst of 4): {worst:.5f}")
    assert worst > 0.995, "conversion changed the model"


if __name__ == "__main__":
    main()
