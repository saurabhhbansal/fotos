"""Clean Up on the iPhone: LaMa ("Resolution-robust Large Mask Inpainting with Fourier Convolutions", Samsung, Apache-2.0),
the published big-lama weights, as a Core ML model for 512 x 512 pixels, 51 MB.

The Fourier step is written as plain matrix products (the size is fixed), so that the GPU runs all of it. The network gives the
same picture as the original. Weights are stored in 8 bits, except in the first and last layers: there it would change the colours.
Usage: python3 scripts/inpaint-model.py <dest dir>"""
import collections, hashlib, math, os, shutil, sys, tempfile, urllib.request, zipfile
import numpy as np
import torch, torch.nn as nn, torch.nn.functional as F

URL = "https://huggingface.co/smartywu/big-lama/resolve/05cb2be7f8dbe6ca7c6e78f4fc827a4b2baaa4a9/big-lama.zip"
SHA256 = "f1b358ca24093b93a106183b98a3dea6e8ed09f3b43ea7251eb2c81e7b4575f6"
SIZE = 512

class Fourier(nn.Module):
    """Spectral block at a fixed size: rfft2 -> 1x1 conv -> irfft2 ("ortho")."""
    def __init__(s, cin, cout, n):
        super().__init__()
        s.conv_layer = nn.Conv2d(cin * 2, cout * 2, 1, bias=False); s.bn = nn.BatchNorm2d(cout * 2); s.c = cin, cout; s.set(n)
    def set(s, n):
        m = n // 2 + 1; a = 2 * math.pi / n; i = torch.arange(n, dtype=torch.float64); k = torch.arange(m, dtype=torch.float64); q = 1 / math.sqrt(n)
        s.n = n; reg = lambda name, t: s.register_buffer(name, t.float(), persistent=False)
        reg('wc', torch.cos(a * i[:, None] * k[None]) * q); reg('ws', -torch.sin(a * i[:, None] * k[None]) * q)       # n x m
        reg('hc', torch.cos(a * i[:, None] * i[None]) * q); reg('hs', -torch.sin(a * i[:, None] * i[None]) * q)       # n x n
        w = torch.full((m,), 2.0, dtype=torch.float64); w[0] = 1; w[-1] = 1                                            # n even
        reg('ic', (torch.cos(a * k[:, None] * i[None]) * w[:, None] * q)); reg('is_', (-torch.sin(a * k[:, None] * i[None]) * w[:, None] * q))  # m x n
    def forward(s, x):
        re, im = x @ s.wc, x @ s.ws
        re, im = s.hc @ re - s.hs @ im, s.hc @ im + s.hs @ re
        (c, d), h, w = s.c, s.n, s.n // 2 + 1
        z = torch.stack((re, im), 2).reshape(1, c * 2, h, w)          # r0 i0 r1 i1 ...
        z = F.relu(s.bn(s.conv_layer(z)))
        z = z.reshape(1, d, 2, h, w); re, im = z[:, :, 0], z[:, :, 1]
        re, im = s.hc @ re + s.hs @ im, s.hc @ im - s.hs @ re
        return re @ s.ic + im @ s.is_
class Spectral(nn.Module):
    def __init__(s, cin, cout, n):
        super().__init__()
        s.conv1 = nn.Sequential(nn.Conv2d(cin, cout // 2, 1, bias=False), nn.BatchNorm2d(cout // 2), nn.ReLU())
        s.fu = Fourier(cout // 2, cout // 2, n); s.conv2 = nn.Conv2d(cout // 2, cout, 1, bias=False)
    def forward(s, x): x = s.conv1(x); return s.conv2(x + s.fu(x))
def conv(a, b, k, st, p): return nn.Conv2d(a, b, k, st, p, bias=False, padding_mode='reflect')
class FFC(nn.Module):
    def __init__(s, cin, cout, k, st, p, gi, go, n):
        super().__init__(); ig = int(cin * gi); il = cin - ig; og = int(cout * go); ol = cout - og; s.gi, s.go = ig, og
        s.convl2l = conv(il, ol, k, st, p)
        if og: s.convl2g = conv(il, og, k, st, p)
        if ig and ol: s.convg2l = conv(ig, ol, k, st, p)
        if ig and og: s.convg2g = Spectral(ig, og, n)
    def forward(s, l, g):
        a = s.convl2l(l)
        if s.gi: a = a + s.convg2l(g)
        b = None
        if s.go: b = s.convl2g(l); b = b + s.convg2g(g) if s.gi else b
        return a, b
class Act(nn.Module):
    def __init__(s, cin, cout, k, st, p, gi, go, n):
        super().__init__(); s.ffc = FFC(cin, cout, k, st, p, gi, go, n); og = int(cout * go)
        s.bn_l = nn.BatchNorm2d(cout - og)
        if og: s.bn_g = nn.BatchNorm2d(og)
    def forward(s, l, g=None):
        l, g = s.ffc(l, g); return F.relu(s.bn_l(l)), F.relu(s.bn_g(g)) if g is not None else None
class Block(nn.Module):
    def __init__(s, d, n): super().__init__(); s.conv1 = Act(d, d, 3, 1, 1, .75, .75, n); s.conv2 = Act(d, d, 3, 1, 1, .75, .75, n)
    def forward(s, l, g): a, b = s.conv1(l, g); a, b = s.conv2(a, b); return l + a, g + b
class LaMa(nn.Module):
    def __init__(s, size):
        super().__init__(); n = size // 8
        m = [nn.Identity(), Act(4, 64, 7, 1, 0, 0, 0, n)]
        for i in range(3): m.append(Act(64 << i, 128 << i, 3, 2, 1, 0, .75 if i == 2 else 0, n))
        m += [Block(512, n) for _ in range(18)] + [nn.Identity()]
        for i in range(3): c = 512 >> i; m += [nn.ConvTranspose2d(c, c // 2, 3, 2, 1, 1), nn.BatchNorm2d(c // 2), nn.ReLU()]
        m += [nn.Identity(), nn.Conv2d(64, 3, 7)]
        s.model = nn.ModuleList(m)
    def forward(s, image, mask):
        """image 0...1, mask 1 = make up"""
        x = torch.cat((image * (1 - mask), mask), 1); m = s.model
        l, g = m[1](F.pad(x, (3, 3, 3, 3), 'reflect'))
        for i in range(2, 5): l, g = m[i](l, g)
        for i in range(5, 23): l, g = m[i](l, g)
        x = torch.cat((l, g), 1)
        for i in range(24, 33): x = m[i](x)
        return torch.sigmoid(m[34](F.pad(x, (3, 3, 3, 3), 'reflect')))
def load(size, ckpt):
    # Only tensors are read; the training tool's own classes become empty shells, no code from the file runs.
    class Shell(dict): pass
    torch.serialization.add_safe_globals([(Shell, n) for n in (
        'pytorch_lightning.callbacks.model_checkpoint.ModelCheckpoint', 'omegaconf.dictconfig.DictConfig', 'omegaconf.listconfig.ListConfig',
        'omegaconf.nodes.AnyNode', 'omegaconf.base.Metadata', 'omegaconf.base.ContainerMetadata', 'typing.Any')] + [
        collections.defaultdict, dict, list, int, (int, '__builtin__.long'), (dict, '__builtin__.dict'), (list, '__builtin__.list')])
    sd = torch.load(ckpt, map_location='cpu', weights_only=True)['state_dict']
    net = LaMa(size); net.load_state_dict({k[len('generator.'):]: v for k, v in sd.items() if k.startswith('generator.')}, strict=True); return net.eval()


class ForApp(nn.Module):
    """Pictures in, picture out (0...255). What was not marked is the photo itself."""
    def __init__(s, net): super().__init__(); s.net = net
    def forward(s, image, mask):
        m = (mask > 0.5).float()
        return (s.net(image, m) * m + image * (1 - m)) * 255


def fetch():
    keep = os.environ.get("LAMA_ZIP")
    path = keep or os.path.join(tempfile.mkdtemp(), "big-lama.zip")
    if not keep: urllib.request.urlretrieve(URL, path)
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""): h.update(b)
    if h.hexdigest() != SHA256: sys.exit("big-lama.zip is not the expected file")
    out = tempfile.mkdtemp()
    with zipfile.ZipFile(path) as z:
        with z.open("big-lama/models/best.ckpt") as a, open(os.path.join(out, "best.ckpt"), "wb") as b: shutil.copyfileobj(a, b)
    return os.path.join(out, "best.ckpt")


def main():
    import coremltools as ct
    import coremltools.optimize.coreml as cto
    dest = sys.argv[1] if len(sys.argv) > 1 else "App/Models"
    net = ForApp(load(SIZE, fetch())).eval()
    x, m = torch.rand(1, 3, SIZE, SIZE), torch.zeros(1, 1, SIZE, SIZE); m[..., 200:300, 200:300] = 1
    with torch.no_grad(): traced = torch.jit.trace(net, (x, m), check_trace=False)
    model = ct.convert(traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS18, compute_precision=ct.precision.FLOAT16,
                       inputs=[ct.ImageType("image", x.shape, scale=1 / 255, color_layout=ct.colorlayout.RGB),
                               ct.ImageType("mask", m.shape, scale=1 / 255, color_layout=ct.colorlayout.GRAYSCALE)],
                       outputs=[ct.ImageType("result", color_layout=ct.colorlayout.RGB)])
    # first and last layers: the only ones that work on 64 and 128 channels at 7 x 7 and 3 x 3 next to the picture
    ends = {}
    for op in model._mil_program.functions["main"].find_ops(op_type="conv"):
        w = op.weight.shape
        if w[1] in (4, 64) and w[2] > 1 or w[0] == 3: ends[op.weight.op.name if op.weight.op else op.weight.name] = None
    print("kept in 16 bits:", len(ends))
    config = cto.OptimizationConfig(global_config=cto.OpLinearQuantizerConfig(mode="linear_symmetric", weight_threshold=2048), op_name_configs=ends)
    model = cto.linear_quantize_weights(model, config)
    model.short_description = "Fills a marked part of a photo with its surroundings (LaMa, Apache-2.0)"
    model.license = "Apache-2.0"
    out = os.path.join(dest, "CleanUp.mlpackage")
    os.makedirs(dest, exist_ok=True); shutil.rmtree(out, ignore_errors=True)
    model.save(out)
    size = sum(os.path.getsize(os.path.join(r, f)) for r, _, fs in os.walk(out) for f in fs)
    print(f"CleanUp.mlpackage: {size / 1e6:.1f} MB")
    if sys.platform == "darwin": check(ct, out, net)


def check(ct, path, net):
    """The finished model gives the picture of the original network, on the processor and on the graphics chip."""
    from PIL import Image
    y, x = np.mgrid[0:SIZE, 0:SIZE] / SIZE
    a = np.stack([90 + 120 * y, 110 + 60 * np.sin(x * 40), 200 - 90 * x], 2).clip(0, 255).astype(np.uint8)
    m = np.zeros((SIZE, SIZE), np.uint8); m[180:330, 200:320] = 255
    with torch.no_grad():
        want = net(torch.from_numpy(a).permute(2, 0, 1)[None].float() / 255, torch.from_numpy(m)[None, None].float() / 255)[0].permute(1, 2, 0).numpy()
    for units in (ct.ComputeUnit.CPU_ONLY, ct.ComputeUnit.CPU_AND_GPU):
        got = np.asarray(ct.models.MLModel(path, compute_units=units).predict({"image": Image.fromarray(a), "mask": Image.fromarray(m)})["result"].convert("RGB")).astype(float)
        off, rest = np.abs(got - want)[m > 0].mean(), np.abs(got - a)[m == 0].max()
        print(f"{units.name}: {off:.2f} of 255 from the original where it was filled, {rest:.0f} elsewhere")
        if off > 4 or rest > 1.5: sys.exit("the converted model does not match")


if __name__ == "__main__": main()
