"""End-to-end tests. Run ./build.sh first, then: python3 Tests/test_strip.py
Needs Pillow, numpy and ffmpeg. HEIC fixtures come from macOS's own sips tool.
"""
import struct, subprocess, tempfile, time, unittest
from pathlib import Path

import numpy as np
from PIL import Image, ImageCms, ImageOps, ImageSequence
from PIL.PngImagePlugin import PngInfo

APP = Path(__file__).resolve().parent.parent / "build/Strip MetaData.app"
EXE = APP / "Contents/MacOS/StripMetaData"
# Planted in every metadata field. None may survive anywhere in an output file.
SECRETS = [b"SECRETCAM", b"SECRETXMP", b"SECRETNOTE", b"SECRETTAIL", b"2019:03:04", b"2019-03-04", b"+42.3500"]
XMP = b'<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/" dc:source="SECRETXMP"/></rdf:RDF></x:xmpmeta>'
ICC = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()


def picture(shift=0, size=(160, 96)):
    y, x = np.mgrid[0:size[1], 0:size[0]]
    a = np.stack([(x + shift) % 256, y * 2, (x + y) // 2], -1).astype("uint8")
    a[:30, :50] = (250, 20, 20)  # marks the top left corner
    return Image.fromarray(a)


def exif(orientation=1):
    e = Image.Exif()
    e[0x010F] = "SECRETCAM"
    e[0x0112] = orientation
    e.get_ifd(0x8769)[0x9003] = "2019:03:04 05:06:07"
    e.get_ifd(0x8825).update({1: "N", 2: (42.0, 21.0, 0.0), 3: "W", 4: (71.0, 3.0, 0.0)})
    return e


def make(folder, name, orientation=1):
    path = Path(folder) / name
    path.parent.mkdir(parents=True, exist_ok=True)
    im, ex = picture(), exif(orientation)
    kind = path.suffix.lower()
    if kind == ".jpg":
        im.save(path, quality=92, exif=ex, xmp=XMP, comment=b"SECRETNOTE", icc_profile=ICC, progressive=True)
        path.write_bytes(path.read_bytes() + b"SECRETTAIL")
    elif kind == ".png":
        info = PngInfo()
        info.add_text("Author", "SECRETNOTE")
        info.add_itxt("XML:com.adobe.xmp", XMP.decode())
        im.save(path, exif=ex, pnginfo=info, icc_profile=ICC, dpi=(144, 144))
        path.write_bytes(path.read_bytes() + b"SECRETTAIL")
    elif kind == ".webp":
        im.save(path, lossless=True, exif=ex, xmp=XMP, icc_profile=ICC)
    elif kind == ".avif":
        im.save(path, quality=90, exif=ex, xmp=XMP, icc_profile=ICC)
    elif kind == ".gif":
        im.save(path, save_all=True, append_images=[picture(60), picture(120)], duration=80, loop=0, comment=b"SECRETNOTE")
    elif kind == ".tif":
        im.save(path, exif=ex, tiffinfo={270: "SECRETNOTE", 271: "SECRETCAM", 700: XMP, 274: orientation})
    elif kind in (".mov", ".mp4"):
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc=s=160x96:d=1", "-f", "lavfi", "-i", "sine=d=1",
                        "-c:v", "h264_videotoolbox", "-c:a", "aac", "-timecode", "01:02:03:04", "-metadata", "creation_time=2019-03-04T05:06:07Z",
                        "-metadata", "location=+42.3500-071.0500/", "-metadata", "comment=SECRETNOTE", "-metadata", "title=SECRETCAM",
                        "-metadata:s:v", "handler_name=SECRETNOTE", "-shortest", path], check=True)
        path.write_bytes(path.read_bytes() + struct.pack(">I", 34) + b"uuid" + bytes(16) + b"SECRETTAIL")
        subprocess.run(["xattr", "-w", "com.example.secret", "SECRETNOTE", path], check=True)
    elif kind == ".heic":
        jpg = path.with_suffix(".tmp.jpg")
        im.save(jpg, quality=95, exif=ex, xmp=XMP)
        subprocess.run(["sips", "-s", "format", "heic", jpg, "--out", path], check=True, capture_output=True)
        jpg.unlink()
    return path


def run(*paths):
    return subprocess.run([EXE, "--cli", *map(str, paths)], capture_output=True, text=True)


def pixels(path):
    if Path(path).suffix.lower() != ".heic":
        return np.asarray(ImageOps.exif_transpose(Image.open(path)).convert("RGB")).astype(int)
    with tempfile.TemporaryDirectory() as d:
        subprocess.run(["sips", "-s", "format", "png", path, "--out", f"{d}/x.png"], check=True, capture_output=True)
        im = ImageOps.exif_transpose(Image.open(f"{d}/x.png"))
        return np.asarray(im.convert("RGB")).astype(int)


def stream_hash(path):
    """Hash of the compressed picture and sound."""
    return subprocess.run(["ffmpeg", "-v", "error", "-i", path, "-map", "0:v", "-map", "0:a", "-c", "copy", "-f", "md5", "-"],
                          check=True, capture_output=True).stdout


class StripTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.dir = Path(temp.name).resolve()

    def assertClean(self, path):
        data = path.read_bytes()
        for secret in SECRETS:
            self.assertNotIn(secret, data, path.name)
        if path.suffix.lower() in (".mov", ".mp4"):
            self.assertNotIn(b"SECRET", data)
            info = subprocess.run(["ffprobe", "-v", "error", "-show_format", "-show_streams", path], capture_output=True, text=True).stdout
            self.assertNotIn("creation_time", info)
            self.assertNotIn("codec_type=data", info)
            return
        if path.suffix.lower() == ".heic":
            info = subprocess.run(["sips", "-g", "all", path], capture_output=True, text=True).stdout
            self.assertNotIn("make:", info)
            self.assertNotIn("creation:", info)
            return
        im = Image.open(path)
        self.assertFalse(im.getexif().get_ifd(0x8825), path.name)
        self.assertFalse(im.getexif().get_ifd(0x8769), path.name)
        if path.suffix.lower() != ".tif":  # TIFF stores its size and layout as tags
            self.assertLessEqual(set(im.getexif()), {0x0112}, path.name)  # rotation may stay

    def strip_one(self, name, orientation=1):
        source = make(self.dir, name, orientation)
        original = source.read_bytes()
        result = run(source)
        self.assertEqual(result.returncode, 0, result.stderr)
        output = source.with_name("stripped_" + name)
        self.assertEqual(result.stdout.strip(), str(output))
        self.assertEqual(source.read_bytes(), original, "original changed")
        self.assertClean(output)
        return source, output

    def test_lossless_formats(self):
        for name in ["a.jpg", "a.png", "a.webp", "a.tif", "a.avif"]:
            with self.subTest(name):
                source, output = self.strip_one(name)
                np.testing.assert_array_equal(pixels(source), pixels(output))
                if name != "a.tif":
                    self.assertEqual(Image.open(output).info.get("icc_profile"), ICC)

    def test_heic(self):
        source, output = self.strip_one("a.heic")
        self.assertIn(b"SECRETCAM", source.read_bytes(), "fixture lacks metadata")
        np.testing.assert_array_equal(pixels(source), pixels(output))

    def test_animated_gif(self):
        source, output = self.strip_one("a.gif")
        a, b = Image.open(source), Image.open(output)
        self.assertEqual((b.n_frames, b.info["loop"], b.info["duration"]), (3, 0, 80))
        for x, y in zip(ImageSequence.Iterator(a), ImageSequence.Iterator(b)):
            np.testing.assert_array_equal(np.asarray(x.convert("RGB")), np.asarray(y.convert("RGB")))

    def test_animated_webp_and_png(self):
        for name in ["m.webp", "m.png"]:
            with self.subTest(name):
                path = self.dir / name
                picture().save(path, save_all=True, append_images=[picture(90)], duration=70, lossless=True, exif=exif())
                self.assertEqual(run(path).returncode, 0)
                output = path.with_name("stripped_" + name)
                self.assertClean(output)
                self.assertEqual(Image.open(output).n_frames, 2)

    def test_rotated_photos_stay_upright(self):
        for name in ["r.jpg", "r.png", "r.tif", "r.heic", "r.webp"]:
            for orientation in (3, 6, 8):
                with self.subTest(name, orientation=orientation):
                    for old in self.dir.iterdir():
                        old.unlink()
                    source, output = self.strip_one(name, orientation)
                    upright = picture()
                    upright.getexif()[0x0112] = orientation
                    want = np.asarray(ImageOps.exif_transpose(upright)).astype(int)
                    got = pixels(output)
                    self.assertEqual(got.shape, want.shape)
                    self.assertLess(abs(got - want).mean(), 5)
                    if name != "r.tif":
                        np.testing.assert_array_equal(got, pixels(source))

    def test_video(self):
        for name in ["v.mov", "v.mp4"]:
            with self.subTest(name):
                source, output = self.strip_one(name)
                self.assertIn(b"SECRETNOTE", source.read_bytes(), "fixture lacks metadata")
                self.assertEqual(stream_hash(source), stream_hash(output))
                attributes = subprocess.run(["xattr", output], capture_output=True, text=True).stdout
                self.assertNotIn("secret", attributes)
                self.assertFalse(list(self.dir.glob(".stripping*")))

    def test_hdr_jpeg_keeps_gain_map(self):
        """Builds an Ultra HDR file by hand: a photo, an index, then a gain map JPEG."""
        import io
        def segment(marker, payload):
            return bytes([0xFF, marker]) + struct.pack(">H", len(payload) + 2) + payload
        def jpeg(im, **options):
            buffer = io.BytesIO()
            im.save(buffer, "JPEG", quality=90, **options)
            return buffer.getvalue()
        xmp = XMP.replace(b'dc:source', b'xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" hdrgm:Version="1.0" hdrgm:GainMapMax="2.5" dc:source')
        gain = jpeg(picture().convert("L").resize((40, 24)), exif=exif())
        gain = gain[:2] + segment(0xE1, b"http://ns.adobe.com/xap/1.0/\0" + xmp) + gain[2:]
        photo = jpeg(picture(), exif=exif(6), comment=b"SECRETNOTE")
        size = len(photo) + 90
        index = (b"MM\0*" + struct.pack(">IH", 8, 3) + struct.pack(">HHI", 0xB000, 7, 4) + b"0100" + struct.pack(">HHII", 0xB001, 4, 1, 2)
                 + struct.pack(">HHII", 0xB002, 7, 32, 50) + bytes(4) + struct.pack(">IIIHH", 0x030000, size, 0, 0, 0)
                 + struct.pack(">IIIHH", 0, len(gain), size - 10, 0, 0))
        path = self.dir / "hdr.jpg"
        path.write_bytes(photo[:2] + segment(0xE2, b"MPF\0" + index) + photo[2:] + gain)
        self.assertEqual(run(path).returncode, 0)
        output = self.dir / "stripped_hdr.jpg"
        data = output.read_bytes()
        for secret in SECRETS:
            self.assertNotIn(secret, data)
        self.assertIn(b'hdrgm:GainMapMax="2.5"', data)
        im = Image.open(output)
        self.assertEqual(dict(im.getexif()), {0x0112: 6})
        np.testing.assert_array_equal(np.asarray(im), np.asarray(Image.open(io.BytesIO(photo))))
        # The index must point exactly at the second image.
        start = data.index(b"MPF\0") + 4
        length, offset = struct.unpack_from(">II", data, start + 50 + 16 + 4)
        self.assertEqual(start + offset + length, len(data))
        second = Image.open(io.BytesIO(data[start + offset:]))
        np.testing.assert_array_equal(np.asarray(second), np.asarray(Image.open(io.BytesIO(gain))))

    def test_svg(self):
        import base64
        photo = base64.b64encode(make(self.dir, "in.jpg").read_bytes()).decode()
        path = self.dir / "a.svg"
        path.write_text(f'''<?xml version="1.0"?><!-- SECRETNOTE --><svg xmlns="http://www.w3.org/2000/svg"
            xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape" xmlns:xlink="http://www.w3.org/1999/xlink"
            inkscape:export-filename="SECRETNOTE" width="9" height="9"><title>SECRETNOTE</title><metadata>SECRETXMP</metadata>
            <g><!-- SECRETNOTE --><path d="M0 0h9"/><image xlink:href="data:image/jpeg;base64,{photo}"/></g></svg>''')
        self.assertEqual(run(path).returncode, 0)
        text = (self.dir / "stripped_a.svg").read_text()
        self.assertNotIn("SECRET", text)
        self.assertIn('d="M0 0h9"', text)
        embedded = base64.b64decode(text.split("base64,")[1].split('"')[0])
        self.assertTrue(embedded.startswith(b"\xff\xd8"))
        for secret in SECRETS:
            self.assertNotIn(secret, embedded)

    def test_other_formats(self):
        for name in ["a.bmp", "a.tga", "a.jp2", "a.ico", "a.ppm", "a.icns"]:
            with self.subTest(name):
                path = self.dir / name
                picture(size=(128, 128)).save(path)
                result = run(path)
                self.assertEqual(result.returncode, 0, result.stderr)
                output = Path(result.stdout.strip())
                if name in ("a.ico", "a.icns"):
                    self.assertEqual(output.name, f"stripped_{name}.png")
                self.assertClean(output)

    def test_existing_output_is_kept(self):
        source, first = self.strip_one("a.jpg")
        first.write_bytes(b"mine")
        self.assertEqual(run(source).returncode, 0)
        self.assertEqual(first.read_bytes(), b"mine")
        self.assertClean(self.dir / "stripped_a 2.jpg")

    def test_bad_input_makes_nothing(self):
        (self.dir / "notes.txt").write_text("hello")
        whole = make(self.dir, "a.jpg").read_bytes()
        (self.dir / "cut.jpg").write_bytes(whole[: len(whole) // 2])
        self.assertEqual(run(self.dir / "notes.txt", self.dir / "cut.jpg", self.dir / "gone.jpg").returncode, 1)
        self.assertFalse(list(self.dir.glob("stripped_*")))

    def make_folder(self):
        folder = self.dir / "My photos.2024"
        names = ["one.jpg", "two.png", "three.heic", "UPPER.JPG", "sub dir/four.webp", "sub dir/deep/five.tif", "sub dir/six.gif", "sub dir/seven.mov"]
        for name in names:
            make(folder, name, 6 if name == "one.jpg" else 1)
        for n in range(12):
            make(folder, f"many/{n}.jpg")
        (folder / "notes.txt").write_text("SECRETNOTE")
        (folder / ".DS_Store").write_bytes(b"x")
        return folder, sorted(names + [f"many/{n}.jpg" for n in range(12)])

    def check_folder(self, output, names):
        self.assertEqual(sorted(str(p.relative_to(output)) for p in output.rglob("*") if p.is_file()), names)
        for name in names:
            self.assertClean(output / name)

    def test_folder(self):
        folder, names = self.make_folder()
        result = run(folder)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("notes.txt", result.stderr)
        self.check_folder(self.dir / "stripped_My photos.2024", names)

    def test_drop_on_app_icon(self):
        """Finder sends the same open event when files are dropped on the icon."""
        folder, names = self.make_folder()
        single = make(self.dir, "single.jpg")
        subprocess.run(["open", "-n", "-g", "-a", APP, folder, single], check=True)
        self.addCleanup(subprocess.run, ["pkill", "-n", "-f", f"{EXE}$"], capture_output=True)
        output, last = self.dir / "stripped_My photos.2024", self.dir / "stripped_single.jpg"
        deadline = time.time() + 20
        def finished():
            return last.exists() and len([p for p in output.rglob("*") if p.is_file()]) == len(names)
        while not finished() and time.time() < deadline:
            time.sleep(0.1)
        time.sleep(0.3)
        self.check_folder(output, names)
        self.assertClean(last)
        # notes.txt was left out, so the app stays open to say so.
        time.sleep(1.5)
        self.assertTrue(self.app_is_running())

    def app_is_running(self):
        return subprocess.run(["pgrep", "-f", f"{EXE}$"], capture_output=True).returncode == 0

    def test_drop_quacks_and_quits(self):
        folder = self.dir / "clean"
        for name in ["a.jpg", "b.heic", "c.mov"]:
            make(folder, name)
        single = make(self.dir, "single.png")
        self.addCleanup(subprocess.run, ["pkill", "-n", "-f", f"{EXE}$"], capture_output=True)
        # -W waits for the app to quit by itself.
        subprocess.run(["open", "-n", "-g", "-W", "-a", APP, folder, single], check=True, timeout=20)
        self.check_folder(self.dir / "stripped_clean", ["a.jpg", "b.heic", "c.mov"])
        self.assertClean(self.dir / "stripped_single.png")

    def test_normal_launch_stays_open(self):
        subprocess.run(["open", "-n", "-g", "-a", APP], check=True)
        self.addCleanup(subprocess.run, ["pkill", "-n", "-f", f"{EXE}$"], capture_output=True)
        time.sleep(2)
        self.assertTrue(self.app_is_running())


if __name__ == "__main__":
    unittest.main()
