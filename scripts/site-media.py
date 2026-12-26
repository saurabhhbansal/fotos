"""Stock photos (Unsplash, through picsum.photos) with times and places of their own, for the promo film. Usage: site-media.py folder [first ids …]"""
import datetime, io, sys, subprocess, urllib.request, concurrent.futures as cf
import piexif
from PIL import Image, ImageDraw, ImageFont
out, first = sys.argv[1], sys.argv[2:]
NY, NO, CH, GR, IS = (40.73, -73.99), (60.86, 7.11), (46.02, 7.75), (36.46, 25.37), (64.05, -16.18)
now = "1015 237 1022 164 1069 1050 1018 360 1080 1041 133 1039 249 206 1062 49 1067 102 1043 431 128 191 58 327 178".split()
now = first + [p for p in now if p not in first]
older = [("2026-05-03T15:20", "1025 169 152 306 106 76 364 328", NY), ("2025-12-28T15:20", "167 301 309 1044 28 200 218 29", NO),
         ("2024-12-28T15:20", "1036 296 351 250 312 145", CH), ("2024-07-20T15:20", ("" if "124" in first else "124 ") + "1070 108 162 184 110 1053 1019", GR), ("2023-08-12T15:20", "57 155 90 353 1074", IS)]
jobs, t = [], datetime.datetime(2026, 12, 23, 16, 40)
for i, p in enumerate(now):
    jobs.append((p, t, NY, None, "")); t -= datetime.timedelta(days=(i % 3 == 2) * 3, hours=2, minutes=17)
for day, ids, gps in older:
    t = datetime.datetime.fromisoformat(day)
    for i, p in enumerate(ids.split()):
        jobs.append((p, t, gps, None, "")); t -= datetime.timedelta(hours=19, minutes=7)
# one person in several pictures (parts of one portrait), and the same photo twice
for i, box in enumerate([(0, 0, 1, 1), (0.04, 0.02, 0.98, 0.72), (0.1, 0.0, 0.9, 0.62), (0, 0.05, 0.95, 0.9)]):
    jobs.append(("1027", datetime.datetime(2026, 9, 12 - i, 11, 5 + i), NY, box, f"p{i}"))
jobs.append(("57", datetime.datetime(2023, 8, 12, 15, 21), IS, None, "b"))
def dms(v):
    v = abs(v); d = int(v); m = int((v - d) * 60); return ((d, 1), (m, 1), (int(((v - d) * 60 - m) * 6000), 100))
def exif(t, gps):
    s = t.strftime("%Y:%m:%d %H:%M:%S").encode()
    return piexif.dump({"0th": {piexif.ImageIFD.Make: b"Apple", piexif.ImageIFD.Model: b"iPhone 18 Pro", piexif.ImageIFD.DateTime: s},
        "Exif": {piexif.ExifIFD.DateTimeOriginal: s, piexif.ExifIFD.DateTimeDigitized: s, piexif.ExifIFD.FNumber: (178, 100), piexif.ExifIFD.ISOSpeedRatings: 80,
                 piexif.ExifIFD.ExposureTime: (1, 250), piexif.ExifIFD.FocalLength: (686, 100), piexif.ExifIFD.FocalLengthIn35mmFilm: 24},
        "GPS": {piexif.GPSIFD.GPSLatitudeRef: b"N" if gps[0] > 0 else b"S", piexif.GPSIFD.GPSLatitude: dms(gps[0]), piexif.GPSIFD.GPSLongitudeRef: b"E" if gps[1] > 0 else b"W", piexif.GPSIFD.GPSLongitude: dms(gps[1])}})
def one(j):
    p, t, gps, box, extra = j
    for k in range(4):
        try:
            w, h = (4032, 3024) if int(p) % 3 and p != "1027" or p in ("124", "1062") else (3024, 4032)
            r = urllib.request.Request(f"https://picsum.photos/id/{p}/{w}/{h}", headers={"User-Agent": "Mozilla/5.0"})
            im = Image.open(io.BytesIO(urllib.request.urlopen(r, timeout=90).read())).convert("RGB"); break
        except Exception as e:
            if k == 3: return f"{p}: {e}"
    if box: im = im.crop(tuple(int(b * s) for b, s in zip(box, im.size * 2)))
    t = t.replace(hour=9 + (t.hour * 7 + t.minute) % 10)
    n = int(p); name = 2000 + n % 1000 if n >= 1000 else 2000 + n
    im.save(f"{out}/IMG_{name}{extra}.JPG", quality=96 if not extra == "b" else 88, exif=exif(t, gps))
with cf.ThreadPoolExecutor(8) as x: print([r for r in x.map(one, jobs) if r], len(jobs))
# a receipt to find by its words
im = Image.new("RGB", (1512, 2016), (122, 92, 66)); d = ImageDraw.Draw(im)
for y in range(0, 2016, 9): d.line([(0, y), (1512, y + 5)], fill=(116 + y % 13, 87 + y % 11, 62 + y % 7), width=5)
d.rectangle([326, 176, 1206, 1856], fill=(70, 52, 38)); d.rectangle([306, 156, 1186, 1836], fill=(250, 249, 245))
def f(n):
    for q in ("/System/Library/Fonts/Supplemental/Courier New Bold.ttf", "/System/Library/Fonts/Courier.ttc", "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"):
        try: return ImageFont.truetype(q, n)
        except OSError: pass
y = 230
for s, n in [("HARBOR COFFEE", 74), ("12 Pier Street", 40), ("Dec 14, 2026  10:24", 40), ("", 30), ("2 Flat White    9.00", 50), ("1 Croissant     3.80", 50), ("1 Banana Bread  4.20", 50), ("", 30), ("TOTAL         $17.00", 58), ("", 30), ("Card  ****  4417", 42), ("Thank you!", 50)]:
    w = d.textlength(s, font=f(n)); d.text((746 - w / 2, y), s, fill=(30, 30, 32), font=f(n)); y += int(n * 1.9)
im.save(f"{out}/IMG_2900.JPG", quality=94, exif=exif(datetime.datetime(2026, 12, 14, 10, 26), NY))
# a clip: a slow walk towards the waterfall
try:
    import imageio_ffmpeg
    subprocess.run([imageio_ffmpeg.get_ffmpeg_exe(), "-v", "error", "-y", "-loop", "1", "-i", f"{out}/IMG_2039.JPG", "-f", "lavfi", "-i", "anoisesrc=c=pink:a=0.05", "-t", "9", "-vf",
        "scale=2160:-2,zoompan=z='1+0.0011*on':x='iw/2-(iw/zoom/2)+on*0.4':y='ih/2-(ih/zoom/2)':d=1:s=1080x1440:fps=30,format=yuv420p", "-c:v", "libx264", "-crf", "19", "-c:a", "aac",
        "-metadata", "creation_time=2026-12-04T15:12:00Z", "-movflags", "+faststart", f"{out}/IMG_2950.MOV"], check=True)
except Exception as e: print("no clip:", e)
