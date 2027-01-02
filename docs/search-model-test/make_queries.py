"""Makes queries.json: short searches as people type them into a photo app, with photos from Open Images V7 (validation)
whose labels people have checked by hand. Run once; the result is in the folder, so every model gets the same photos.
Usage: make_queries.py <oidv7-val-annotations-human-imagelabels.csv> <oidv7-class-descriptions.csv>"""
import collections, csv, hashlib, json, sys
WORDS = """dog;cat;horse;bird;fish;monkey;lizard;snake;butterfly;spider;bee;duck;goose;goat;sheep;deer;dolphin;parrot;eagle;puppy;kitten;crab;
baby;toddler;child;boy;girl;man;woman;people;soldier;musician;football player;priest;audience;beard;sunglasses;glasses;hat;helmet;mask;tie;suit;dress;jeans;
swimwear;jacket;shoe;boot;high heels;necklace;handbag;glove;flag;balloon;candle;birthday cake;cake;cookie;ice cream;pizza;sandwich;french fries;salad;pasta;steak;
bread;cheese;egg;strawberry;apple;tomato;mushroom;wine;beer;cocktail;coffee cup;tea;juice;wine glass;beach;sea;lake;river;mountain;snow;ice;forest=Woodland;
desert=Badlands;garden;field;palm tree;cactus;flower;rose;lily;sand;wave=Wind wave;cliff;pond;coral reef;underwater;city;bridge=Bridge (structure);tower;skyscraper;
house;stairs;swimming pool;stadium;restaurant;market;temple;ruins;monument;statue;highway;road;car;truck;van;bus;train;motorcycle;bicycle;boat;ship;sailboat;
helicopter;airplane=Airliner;tractor;tent;canoe;parachute;guitar;piano;drum;microphone;camera;laptop;mobile phone;computer keyboard;book;handwriting;poster;
screenshot;document;money;drawing;painting;cartoon;toy;doll;bed;couch;chair;desk;bookcase;lamp;vase;pillow;curtain;sink;dance;running;walking;swimming;skating;
fishing;cycling;tennis;soccer;martial arts;grilling;smile;long hair;blond;portrait;black-and-white;reflection;fire;cloud;vehicle registration plate;sign""".replace("\n", "")
N = 60                                        # at most so many right and so many wrong photos for each search
names = {}
for k, v in list(csv.reader(open(sys.argv[2])))[1:]:
    names.setdefault(v.lower(), k)
want = {}
for w in WORDS.split(";"):
    w = w.strip(); q, _, n = w.partition("=")
    k = names.get((n or q).lower())
    if k: want[k] = q
    else: print("no such class:", w)
order = lambda i: hashlib.sha1(("fotos" + i).encode()).hexdigest()
lab = {k: ({}, {}) for k in want}
for r in csv.DictReader(open(sys.argv[1])):
    if r["LabelName"] in want: lab[r["LabelName"]][0 if float(r["Confidence"]) else 1][r["ImageID"]] = 1
out, images = [], set()
for k, q in want.items():
    p, n = (sorted(x, key=order) for x in lab[k])
    n = [i for i in n if i not in lab[k][0]]
    if len(p) < 20 or len(n) < 20: print("too few checked photos:", q, len(p), len(n)); continue
    out.append({"q": "car number plate" if q == "vehicle registration plate" else q, "label": k}); images |= set(p[:N]) | set(n[:N])
images = sorted(images)
pos = {i: n for n, i in enumerate(images)}
for o in out:                                 # all checked labels of the chosen photos count
    p, n = lab[o["label"]]
    o["yes"] = sorted(pos[i] for i in p if i in pos); o["no"] = sorted(pos[i] for i in n if i in pos and i not in p)
json.dump({"images": images, "queries": out}, open("queries.json", "w"), separators=(",", ":"))
print(len(out), "searches,", len(images), "photos")
