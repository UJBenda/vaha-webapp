import sys
import re
import cv2
import pytesseract

# Rozpoznání SPZ přes Tesseract (ne EasyOCR/torch - ten potřebuje CPU s
# AVX2, což tenhle server nemá, viz incident listopad 2026: EasyOCR
# spadlo buď hned se SIGILL, nebo první stažení modelu z internetu viselo
# hodiny. Tesseract je čistě skalární C/C++ bez SIMD nároků a natrénovaná
# data (traineddata) jsou součástí balíčku tesseract-ocr - žádné stahování
# za běhu.

if len(sys.argv) < 2:
    print("CHYBA: Zadej cestu k fotce.")
    sys.exit(1)

image_path = sys.argv[1]
# Nepovinný výřez (poměrné souřadnice 0..1) - viz cameras.ocr_crop_* a
# runRecognitionScript() ve weighing_lib.php, který tyhle 4 argumenty
# předává jen když je u kamery nastavená konkrétní oblast pro SPZ.
crop = [float(a) for a in sys.argv[2:6]] if len(sys.argv) >= 6 else None

# Jen velká písmena, čísla a pomlčka - SPZ nic jiného neobsahuje, a
# omezení abecedy Tesseractu dost pomáhá přesnosti.
#
# --psm (page segmentation mode) musí sedět na to, co je na vstupu:
# 7 = "jeden řádek textu" - platí jen pro výřez těsně kolem SPZ. Na
# celé, neořezané fotce (karoserie, pozadí...) je tenhle předpoklad
# špatně a Tesseract nenajde vůbec nic (ověřeno na testovacím snímku
# s "rozházeným" pozadím) - tam použijeme 11 ("sparse text", hledá
# kousky textu kdekoliv v obraze), i když to je u Tesseractu (na
# rozdíl od EasyOCR) pořád výrazně méně spolehlivé než mít nastavený
# výřez - viz Administrace > Kamery > "Vybrat oblast".
TESSERACT_PSM = 7 if crop is not None else 11
TESSERACT_CONFIG = f'--psm {TESSERACT_PSM} -c tessedit_char_whitelist=0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ-'

try:
    img = cv2.imread(image_path)
    if img is None:
        print(f"CHYBA: Nelze načíst obrázek {image_path}")
        sys.exit(0)

    if crop is not None:
        h, w = img.shape[:2]
        cx, cy, cw, ch = crop
        x1, y1 = int(cx * w), int(cy * h)
        x2, y2 = min(w, int((cx + cw) * w)), min(h, int((cy + ch) * h))
        img = img[y1:y2, x1:x2]

    # Předzpracování - Tesseract (na rozdíl od EasyOCR) potřebuje vysoký
    # kontrast a ostré hrany, syrová barevná fotka z kamery mu nestačí.
    gray = cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)
    # Zvětšení malého textu (SPZ bývá na snímku jen malá část obrazu).
    gray = cv2.resize(gray, None, fx=2, fy=2, interpolation=cv2.INTER_CUBIC)
    gray = cv2.bilateralFilter(gray, 11, 17, 17)
    _, thresh = cv2.threshold(gray, 0, 255, cv2.THRESH_BINARY + cv2.THRESH_OTSU)

    raw_text = pytesseract.image_to_string(thresh, config=TESSERACT_CONFIG)
    lines = [l.strip() for l in raw_text.splitlines() if l.strip()]

    found_plate = ""
    for line in lines:
        # Vše na velká písmena a oprava typické chyby (písmeno O na nulu)
        block = line.upper().replace('O', '0')

        # Hledáme vzor: 2-3 alfanumerické znaky, volitelná mezera/pomlčka, 4 znaky (čísla/písmena)
        match = re.search(r'([0-9A-Z]{2,3})[\s\-]*([0-9A-Z]{4})', block)

        if match:
            candidate = match.group(1) + match.group(2)
            # České SPZ vždy obsahují aspoň jedno písmeno (viz formát
            # "1AB2345") - bez tyhle podmínky si bez výřezu (viz
            # "Vybrat oblast" v administraci) OCR klidně splete časové
            # razítko vypálené kamerou do obrazu (např. "12 2026" ->
            # "122026") za SPZ, protože je to taky jen shluk číslic,
            # co padne do stejného vzoru.
            if re.search(r'[A-Z]', candidate):
                found_plate = candidate
                break

    if found_plate:
        print(found_plate)
    else:
        print("NENALEZENO_DLE_FILTRU")
        for t in lines:
            print(f"- {t}")

except Exception as e:
    print(f"CHYBA: {e}")
