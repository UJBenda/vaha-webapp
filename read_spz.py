import sys
import os
import re
import logging

# Potlačení zbytečných varování v terminálu
logging.getLogger().setLevel(logging.ERROR)
import warnings
warnings.filterwarnings("ignore")

os.environ['EASYOCR_MODULE_PATH'] = '/var/www/vaha/.easyocr_models'
import cv2
import easyocr

if len(sys.argv) < 2:
    print("CHYBA: Zadej cestu k fotce.")
    sys.exit(1)

image_path = sys.argv[1]
# Nepovinný výřez (poměrné souřadnice 0..1) - viz cameras.ocr_crop_* a
# runRecognitionScript() ve weighing_lib.php, který tyhle 4 argumenty
# předává jen když je u kamery nastavená konkrétní oblast pro SPZ.
crop = [float(a) for a in sys.argv[2:6]] if len(sys.argv) >= 6 else None

reader = easyocr.Reader(['cs', 'en'], gpu=False, verbose=False)

try:
    image_source = image_path
    if crop is not None:
        img = cv2.imread(image_path)
        if img is None:
            print(f"CHYBA: Nelze načíst obrázek {image_path}")
            sys.exit(0)
        h, w = img.shape[:2]
        cx, cy, cw, ch = crop
        x1, y1 = int(cx * w), int(cy * h)
        x2, y2 = min(w, int((cx + cw) * w)), min(h, int((cy + ch) * h))
        image_source = img[y1:y2, x1:x2]

    # paragraph=True nám zajistí, že to čte po řádcích/blocích
    results = reader.readtext(image_source, detail=0, paragraph=True)
    
    found_plate = ""
    
    for block in results:
        # Vše na velká písmena a oprava typické chyby (písmeno O na nulu)
        block = block.upper().replace('O', '0')
        
        # Hledáme vzor: 2-3 alfanumerické znaky, volitelná mezera, 4 znaky (čísla/písmena)
        match = re.search(r'([0-9A-Z]{2,3})[\s\-]*([0-9A-Z]{4})', block)
        
        if match:
            # Složíme to dohromady bez mezer
            found_plate = match.group(1) + match.group(2)
            break 

    if found_plate:
        print(found_plate)
    else:
        print("NENALEZENO_DLE_FILTRU")
        for t in results:
            print(f"- {t}")

except Exception as e:
    print(f"CHYBA: {e}")
