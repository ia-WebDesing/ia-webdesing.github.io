#!/usr/bin/env bash
# Comprobación real de la web estática (sin red).
# Uso: bash scripts/comprobar.sh [todo|rapido]   (el argumento se ignora)
# CÓDIGO DE SALIDA: 0 = VERDE (todo correcto); 1 = ROJO (hay fallos, se listan arriba
# del resultado). Quien lo llame (candado de entrega, CI) debe tratar cualquier salida
# distinta de 0 como fallo. Falla también si faltan los ficheros imprescindibles de marca.

set -u
set -o pipefail

# Situarse siempre en la raíz del repo (carpeta padre de scripts/).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT" || exit 1

# Elegir Python 3: python3 o, si no existe, python.
if command -v python3 >/dev/null 2>&1; then
  PY=python3
elif command -v python >/dev/null 2>&1; then
  PY=python
else
  echo "ROJO: no se encontró Python 3 (ni python3 ni python)"
  echo "RESULTADO: ROJO (1 fallos)"
  exit 1
fi

# Lista de patrones prohibidos (ver el bloque Python de abajo).
# PATRONES PERSONALES (los rellena Claude, no tocar)
PATRONES_PERSONALES=('[K]amilo' '\b[C]ésar\b' '\b[C]esar\b' '[J]iménez' '[J]imenez')

ARGS=("$ROOT")
if [ "${#PATRONES_PERSONALES[@]}" -gt 0 ]; then
  ARGS+=("${PATRONES_PERSONALES[@]}")
fi

"$PY" - "${ARGS[@]}" <<'PY'
import os
import re
import sys
import xml.etree.ElementTree as ET
from html.parser import HTMLParser
from urllib.parse import unquote

ROOT = os.path.abspath(sys.argv[1])
PERSONALES = sys.argv[2:]

fallos = []


def rojo(msg):
    fallos.append(msg)
    print("ROJO: " + msg)


def relp(path):
    try:
        return os.path.relpath(path, ROOT).replace(os.sep, "/")
    except Exception:
        return path


class Analizador(HTMLParser):
    def __init__(self):
        HTMLParser.__init__(self, convert_charrefs=True)
        self.title_parts = []
        self._in_title = 0
        self._in_style = 0
        self._style_buf = []
        self.style_texts = []
        self.metas = []
        self.links = []
        self.anchors = []
        self.resources = []
        self.ids = set()
        self.inline_styles = []
        self.clases = []
        self.jsonld = []
        self._in_ld = False
        self._ld_buf = []

    def handle_starttag(self, tag, attrs):
        tag = tag.lower()
        d = {}
        for k, v in attrs:
            d[k.lower()] = "" if v is None else v
        line = self.getpos()[0]
        if d.get("id"):
            self.ids.add(d["id"])
        if d.get("name"):
            self.ids.add(d["name"])
        if d.get("style"):
            self.inline_styles.append(d["style"])
        if d.get("class"):
            self.clases.extend(d["class"].split())
        if tag == "script" and "ld+json" in (d.get("type") or "").lower():
            self._in_ld = True
            self._ld_buf = []
        if tag == "title":
            self._in_title += 1
        elif tag == "style":
            self._in_style += 1
            self._style_buf = []
        elif tag == "meta":
            self.metas.append((d, line))
        elif tag == "link":
            self.links.append((d, line))
        elif tag == "a":
            self.anchors.append((d, line))
        elif tag in ("img", "script", "source", "iframe", "video", "audio"):
            self.resources.append((tag, d, line))

    def handle_endtag(self, tag):
        tag = tag.lower()
        if tag == "title" and self._in_title > 0:
            self._in_title -= 1
        elif tag == "style" and self._in_style > 0:
            self._in_style -= 1
            self.style_texts.append("".join(self._style_buf))
        elif tag == "script" and self._in_ld:
            self._in_ld = False
            self.jsonld.append("".join(self._ld_buf))

    def handle_data(self, data):
        if self._in_title > 0:
            self.title_parts.append(data)
        if self._in_style > 0:
            self._style_buf.append(data)
        if self._in_ld:
            self._ld_buf.append(data)


# --- Ficheros a analizar -----------------------------------------------------
EXT_TEXTO = (".html", ".css", ".js", ".xml", ".txt", ".json", ".webmanifest", ".svg", ".md")
html_files = []
css_files = []
text_files = []

for dirpath, dirnames, filenames in os.walk(ROOT):
    dirnames[:] = sorted(d for d in dirnames if d not in (".git", "scripts"))
    for fn in sorted(filenames):
        full = os.path.join(dirpath, fn)
        low = fn.lower()
        if low.endswith(".html"):
            html_files.append(full)
        if low.endswith(".css"):
            css_files.append(full)
        if low.endswith(EXT_TEXTO):
            text_files.append(full)


def tiene_noindex(p):
    for d, _line in p.metas:
        if (d.get("name") or "").lower() == "robots":
            if "noindex" in (d.get("content") or "").lower():
                return True
    return False


def leer(path):
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        return f.read()


parsers = {}


def obtener_parser(path):
    ap = os.path.abspath(path)
    if ap in parsers:
        return parsers[ap], None
    try:
        texto = leer(ap)
    except UnicodeDecodeError:
        return None, "no se puede leer como UTF-8"
    except OSError as e:
        return None, str(e)
    p = Analizador()
    try:
        p.feed(texto)
        p.close()
    except Exception as e:
        return None, str(e)
    parsers[ap] = p
    return p, None


# --- 1. HTML analizable y metadatos -----------------------------------------
if not html_files:
    rojo("repositorio: no se encontró ningún fichero .html")

for path in html_files:
    ap = os.path.abspath(path)
    try:
        texto = leer(ap)
    except UnicodeDecodeError:
        rojo(relp(ap) + ": no se puede leer como UTF-8")
        continue
    except OSError as e:
        rojo(relp(ap) + ": no se puede leer (" + str(e) + ")")
        continue
    p = Analizador()
    try:
        p.feed(texto)
        p.close()
    except Exception as e:
        rojo(relp(ap) + ": HTML no analizable (" + str(e) + ")")
        continue
    parsers[ap] = p

    titulo = "".join(p.title_parts).strip()
    if not titulo:
        rojo(relp(ap) + ": falta <title> con texto")

    canon = None
    for d, _line in p.links:
        if "canonical" in (d.get("rel") or "").lower().split():
            canon = (d.get("href") or "").strip()
            break
    # 404.html se sirve en cualquier ruta inexistente: un canonical fijo sería engañoso.
    if relp(ap) == "404.html":
        if canon is not None:
            rojo("404.html: no debe llevar canonical (se sirve en cualquier ruta)")
        if not tiene_noindex(p):
            rojo("404.html: falta noindex en <meta name=\"robots\">")
    elif canon is None and not relp(ap).startswith("demosweb/"):  # DEMOS-CANONICAL-PENDIENTE
        rojo(relp(ap) + ': falta <link rel="canonical">')
    elif canon is not None and not re.match(r"^https://", canon, re.I):
        rojo(relp(ap) + ": canonical no es una URL absoluta https (" + canon + ")")

    desc = None
    for d, _line in p.metas:
        if (d.get("name") or "").lower() == "description":
            desc = d.get("content")
            break
    if not desc or not desc.strip():
        rojo(relp(ap) + ': falta <meta name="description"> con contenido')

# --- 1b. Ficheros imprescindibles de marca (si faltan, ROJO) -------------------
for imprescindible in ("logo-ia-webdesign.webp", "favicon.png", "og-imagen.jpg", "index.html"):
    if not os.path.isfile(os.path.join(ROOT, imprescindible)):
        rojo("falta el fichero imprescindible " + imprescindible)

# --- 2. Enlaces y recursos locales ------------------------------------------
LOCAL_HOSTS = (
    "https://www.ia-webdesing.es",
    "https://ia-webdesing.es",
    "http://www.ia-webdesing.es",
    "http://ia-webdesing.es",
)
IGNORAR_ESQUEMA = ("mailto:", "tel:", "javascript:", "data:")


def ruta_local_desde_absoluta(path):
    p = unquote(path).lstrip("/")
    destino = os.path.normpath(os.path.join(ROOT, p))
    raiz = os.path.normpath(ROOT)
    if destino != raiz and not destino.startswith(raiz + os.sep):
        return os.path.join(raiz, "__fuera_de_la_raiz__")
    if destino == raiz:
        return os.path.join(raiz, "index.html")
    return destino


def resolver(url, base_dir, fichero_actual):
    u = (url or "").strip()
    if not u:
        return None
    if u.lower().startswith(IGNORAR_ESQUEMA):
        return None
    frag = ""
    if "#" in u:
        u, frag = u.split("#", 1)
    if "?" in u:
        u = u.split("?", 1)[0]
    m = re.match(r"^([A-Za-z][A-Za-z0-9+.-]*):", u)
    if m:
        esquema = m.group(1).lower()
        if esquema in ("http", "https"):
            for host in LOCAL_HOSTS:
                if u.lower() == host.lower() or u.lower().startswith(host.lower() + "/"):
                    resto = u[len(host):]
                    if resto == "":
                        resto = "/"
                    return (ruta_local_desde_absoluta(resto), frag)
            return None
        return None
    if u.startswith("//"):
        return None
    if u.startswith("/"):
        return (ruta_local_desde_absoluta(u), frag)
    if u == "":
        return (os.path.abspath(fichero_actual), frag)
    return (os.path.normpath(os.path.join(base_dir, unquote(u))), frag)


def comprobar_destino(target, frag, origen, url_original, linea=None):
    extra = " (línea " + str(linea) + ")" if linea else ""
    if os.path.isdir(target):
        target = os.path.join(target, "index.html")
    if not os.path.exists(target):
        rojo(origen + ': enlace roto -> "' + url_original + '"' + extra)
        return
    if frag and frag not in ("", "top"):
        if target.lower().endswith(".html"):
            p, err = obtener_parser(target)
            if p is None:
                rojo(origen + ": no se pudo comprobar el fragmento #" + frag + ' de "' + url_original + '"' + extra)
            elif frag not in p.ids:
                rojo(origen + ": fragmento #" + frag + " no existe en " + relp(target) + extra)


URL_CSS_RE = re.compile(r'url\(\s*(?:"([^"]*)"|\'([^\']*)\'|([^)]*?))\s*\)', re.I)


def revisar_urls_css(texto, base_dir, fichero_actual, origen, linea_base):
    for m in URL_CSS_RE.finditer(texto):
        valor = m.group(1)
        if valor is None:
            valor = m.group(2)
        if valor is None:
            valor = m.group(3)
        valor = (valor or "").strip()
        if not valor:
            continue
        r = resolver(valor, base_dir, fichero_actual)
        if r is None:
            continue
        linea = None
        if linea_base is not None:
            linea = linea_base + texto.count("\n", 0, m.start())
        comprobar_destino(r[0], r[1], origen, valor, linea)


for path in html_files:
    ap = os.path.abspath(path)
    p = parsers.get(ap)
    if p is None:
        continue
    base_dir = os.path.dirname(ap)
    origen = relp(ap)

    for d, line in p.anchors:
        href = d.get("href")
        if href is None:
            continue
        r = resolver(href, base_dir, ap)
        if r is not None:
            comprobar_destino(r[0], r[1], origen, href, line)

    for d, line in p.links:
        href = d.get("href")
        if href is None:
            continue
        r = resolver(href, base_dir, ap)
        if r is not None:
            comprobar_destino(r[0], r[1], origen, href, line)

    for _tag, d, line in p.resources:
        src = d.get("src")
        if src is not None:
            r = resolver(src, base_dir, ap)
            if r is not None:
                comprobar_destino(r[0], r[1], origen, src, line)
        srcset = d.get("srcset")
        if srcset:
            for parte in srcset.split(","):
                parte = parte.strip()
                if not parte:
                    continue
                url_s = parte.split()[0]
                r = resolver(url_s, base_dir, ap)
                if r is not None:
                    comprobar_destino(r[0], r[1], origen, url_s, line)

    for d, line in p.metas:
        prop = (d.get("property") or "").lower()
        name = (d.get("name") or "").lower()
        if prop == "og:image" or prop == "twitter:image" or name == "twitter:image":
            content = d.get("content")
            if content:
                r = resolver(content, base_dir, ap)
                if r is not None:
                    comprobar_destino(r[0], r[1], origen, content, line)

    for bloque in p.style_texts:
        revisar_urls_css(bloque, base_dir, ap, origen, None)
    for estilo in p.inline_styles:
        revisar_urls_css(estilo, base_dir, ap, origen, None)

for path in css_files:
    ap = os.path.abspath(path)
    try:
        texto = leer(ap)
    except UnicodeDecodeError:
        rojo(relp(ap) + ": no se puede leer como UTF-8")
        continue
    except OSError as e:
        rojo(relp(ap) + ": no se puede leer (" + str(e) + ")")
        continue
    revisar_urls_css(texto, os.path.dirname(ap), ap, relp(ap), 1)

# --- 3. Textos prohibidos ----------------------------------------------------
# Cada patrón va con un carácter entre corchetes para no detectarse a sí mismo.
PROHIBIDOS = [
    r"\b[o]penai\b",
    r"\b[c]hatgpt\b",
    r"\b[a]nthropic\b",
    r"\b[c]laude\b",
    r"\b[g]emini\b",
    r"\b[g]roq\b",
    r"\b[n]vidia\b",
    r"\b[o]penrouter\b",
    r"\b[d]eepseek\b",
    r"\b[m]istral\b",
    r"\b[p]erplexity\b",
    r"\b[t]avily\b",
    r"\b[j]ina\b",
    r"\b[c]loudflare\b",
    r"\b[b]revo\b",
    r"\b[o]vh\b",
    r"\b[o]vhcloud\b",
    r"\b[e]n\s+espa[ñn]a",
    r"\b[t]oda\s+espa[ñn]a",
    r"\b[a]ut[oó]nom",
    r"[C]alle\s+18",
    r"1[0]3B",
    r"\b[XYZ][0-9]{7}[A-Z]\b",
]

patrones_compilados = []
for pat in PROHIBIDOS:
    try:
        patrones_compilados.append(re.compile(pat, re.I))
    except re.error as e:
        rojo("configuración: patrón prohibido no válido (" + pat + "): " + str(e))

personales_compilados = []
for pat in PERSONALES:
    try:
        personales_compilados.append(re.compile(pat, re.I))
    except re.error as e:
        rojo("configuración: patrón personal no válido (" + pat + "): " + str(e))

# --- Teléfono y WhatsApp propios de la web (orden de Kamilo, 21/12) ---------
def _tel_ok(rp, t):
    return ("tel:+34614087896" in t) and ("614 08 78 96" in t) and ("wa.me/34614087896" in t)

_prop = {}
for rp in ("index.html", "404.html", "aviso-legal.html", "privacidad.html", "llms.txt"):
    try:
        _prop[rp] = leer(os.path.join(ROOT, rp))
    except (OSError, UnicodeDecodeError) as e:
        rojo(rp + ": no se puede leer para comprobar el teléfono (" + str(e) + ")")
for rp, t in _prop.items():
    if rp == "llms.txt":
        if not ("614 08 78 96" in t and "wa.me/34614087896" in t):
            rojo(rp + ": falta el teléfono 614 08 78 96 o el enlace de WhatsApp")
    elif rp == "privacidad.html":
        if not ("tel:+34614087896" in t and "614 08 78 96" in t):
            rojo(rp + ": falta tel:+34614087896 o el texto 614 08 78 96")
    elif not _tel_ok(rp, t):
        rojo(rp + ": falta tel:+34614087896, el texto 614 08 78 96 o el enlace wa.me/34614087896")
if '"telephone": "+34614087896"' not in _prop.get("index.html", ""):
    rojo("index.html: falta telephone +34614087896 en el JSON-LD")
_viejo = "685" + " 75 83 21"
_viejo2 = "34" + "685758321"
for path in text_files:
    rp = relp(os.path.abspath(path))
    if rp.startswith("demosweb/"):
        continue
    try:
        tt = leer(path)
    except (OSError, UnicodeDecodeError) as e:
        rojo(rp + ": no se puede leer (" + str(e) + ")")
        continue
    if _viejo in tt or _viejo2 in tt:
        rojo(rp + ": aparece el teléfono antiguo; el de esta web es 614 08 78 96")

EMAIL_RE = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")
EMAIL_PERMITIDO = "info@apibusiness.app"
ARROBA_ANCHA = "＠"

for path in text_files:
    ap = os.path.abspath(path)
    try:
        texto = leer(ap)
    except UnicodeDecodeError:
        rojo(relp(ap) + ": no se puede leer como UTF-8")
        continue
    except OSError as e:
        rojo(relp(ap) + ": no se puede leer (" + str(e) + ")")
        continue
    for i, linea in enumerate(texto.splitlines(), 1):
        for cre in patrones_compilados:
            for m in cre.finditer(linea):
                rojo(relp(ap) + ":" + str(i) + ': texto prohibido "' + m.group(0) + '"')
        for cre in personales_compilados:
            for m in cre.finditer(linea):
                rojo(relp(ap) + ":" + str(i) + ': texto prohibido (patrón personal) "' + m.group(0) + '"')
        for m in EMAIL_RE.finditer(linea):
            email = m.group(0)
            if email.lower() != EMAIL_PERMITIDO:
                rojo(relp(ap) + ":" + str(i) + ': correo no permitido "' + email + '"')
        if ARROBA_ANCHA in linea:
            rojo(relp(ap) + ":" + str(i) + ": contiene arroba de ancho completo (＠)")

# --- 4. sitemap.xml ----------------------------------------------------------



def tiene_refresh(p):
    for d, _line in p.metas:
        if (d.get("http-equiv") or "").lower() == "refresh":
            return True
    return False


sitemap = os.path.join(ROOT, "sitemap.xml")
if not os.path.exists(sitemap):
    rojo("sitemap.xml: no existe en la raíz del repositorio")
else:
    try:
        arbol = ET.parse(sitemap)
        raiz = arbol.getroot()
    except Exception as e:
        rojo("sitemap.xml: no es XML válido (" + str(e) + ")")
        raiz = None
    if raiz is not None:
        nombre_raiz = raiz.tag.split("}")[-1]
        if nombre_raiz != "urlset":
            rojo("sitemap.xml: la raíz no es <urlset> (es <" + nombre_raiz + ">)")
        entradas = []
        for elem in raiz.iter():
            if elem.tag.split("}")[-1] == "url":
                loc = None
                lastmod = None
                for hijo in elem:
                    n = hijo.tag.split("}")[-1]
                    if n == "loc":
                        loc = (hijo.text or "").strip()
                    elif n == "lastmod":
                        lastmod = (hijo.text or "").strip()
                entradas.append((loc, lastmod))
        if not entradas:
            rojo("sitemap.xml: no contiene ningún <url>")
        vistos = set()
        for loc, lastmod in entradas:
            if not loc:
                rojo("sitemap.xml: hay un <url> sin <loc> o con <loc> vacío")
                continue
            if not loc.startswith("https://www.ia-webdesing.es/"):
                rojo("sitemap.xml: <loc> no empieza por https://www.ia-webdesing.es/ (" + loc + ")")
                continue
            if loc in vistos:
                rojo("sitemap.xml: <loc> duplicado (" + loc + ")")
            vistos.add(loc)
            destino = ruta_local_desde_absoluta(loc[len("https://www.ia-webdesing.es"):])
            if os.path.isdir(destino):
                destino = os.path.join(destino, "index.html")
            if not os.path.exists(destino):
                rojo("sitemap.xml: <loc> apunta a un fichero inexistente (" + loc + ")")
            else:
                p, err = obtener_parser(destino)
                if p is None:
                    rojo("sitemap.xml: no se pudo analizar " + relp(destino) + " (" + str(err) + ")")
                else:
                    if tiene_noindex(p):
                        rojo("sitemap.xml: " + loc + " apunta a una página con noindex")
                    if tiene_refresh(p):
                        rojo("sitemap.xml: " + loc + " apunta a una página redirigida (meta refresh)")
            if lastmod is not None:
                if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", lastmod) and not re.fullmatch(
                    r"\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2})?(\.\d+)?(Z|[+-]\d{2}:\d{2})?",
                    lastmod,
                ):
                    rojo("sitemap.xml: <lastmod> con formato no válido (" + lastmod + ")")

# --- 5. robots.txt -----------------------------------------------------------
robots = os.path.join(ROOT, "robots.txt")
if not os.path.exists(robots):
    rojo("robots.txt: no existe en la raíz del repositorio")
else:
    try:
        texto = leer(robots)
    except UnicodeDecodeError:
        rojo("robots.txt: no se puede leer como UTF-8")
    except OSError as e:
        rojo("robots.txt: no se puede leer (" + str(e) + ")")
    else:
        buscada = "sitemap: https://www.ia-webdesing.es/sitemap.xml"
        lineas = [l.strip().lower() for l in texto.splitlines()]
        if buscada not in lineas:
            rojo('robots.txt: falta la línea "Sitemap: https://www.ia-webdesing.es/sitemap.xml"')

# --- 6. Redirecciones por meta refresh --------------------------------------
for ap, p in parsers.items():
    refresh = None
    linea_refresh = None
    for d, line in p.metas:
        if (d.get("http-equiv") or "").lower() == "refresh":
            refresh = d.get("content") or ""
            linea_refresh = line
            break
    if refresh is None:
        continue
    m = re.search(r"url\s*=\s*(.+)$", refresh, re.I)
    destino = m.group(1).strip().strip("\"'") if m else ""
    canon = None
    for d, _line in p.links:
        if "canonical" in (d.get("rel") or "").lower().split():
            canon = (d.get("href") or "").strip()
            break
    if not destino:
        rojo(relp(ap) + ": meta refresh sin destino (línea " + str(linea_refresh) + ")")
    else:
        if canon is None:
            rojo(relp(ap) + ': redirección sin <link rel="canonical"> (línea ' + str(linea_refresh) + ")")
        elif canon.rstrip("/") != destino.rstrip("/"):
            rojo(
                relp(ap)
                + ": canonical ("
                + canon
                + ") no coincide con el destino del refresh ("
                + destino
                + ")"
            )
    if not tiene_noindex(p):
        rojo(relp(ap) + ': redirección sin noindex en <meta name="robots"> (línea ' + str(linea_refresh) + ")")


# --- Separación total de la otra marca, sin precios, rutas absolutas ----------
import hashlib
import json

MD5_LOGO_AJENO = "b1d676edc97471a84ac375d82f2a8504"
PROHIBIDO_AJENO = re.compile(r"[a]pibusiness|[a]sistente de whatsapp|[a]pi business", re.I)
EXT_TEXTO = (".html", ".css", ".js", ".txt", ".xml", ".json")
EXCLUIR_DIRS = {".git", "archivo", "scripts"}
STUBS = {"preguntas-frecuentes.html", "modo-de-prueba.html"}

for raiz, dirs, ficheros in os.walk(ROOT):
    dirs[:] = [d for d in dirs if d not in EXCLUIR_DIRS]
    for f in ficheros:
        ap = os.path.join(raiz, f)
        rp = relp(ap)
        low = f.lower()
        # (a) imagen o nombre de la otra marca
        if "[a]pibusiness".replace("[a]", "a") in low or "wordmark" in low:
            rojo(rp + ": fichero con nombre de la otra marca")
        if low.endswith((".webp", ".png", ".jpg", ".jpeg", ".svg", ".gif", ".ico")):
            try:
                with open(ap, "rb") as fimg:
                    datos_img = fimg.read()
                if hashlib.md5(datos_img).hexdigest() == MD5_LOGO_AJENO:
                    rojo(rp + ": es el logo de la otra marca")
            except OSError as e:
                rojo(rp + ": no se puede leer la imagen para comparar el logo (" + str(e) + ")")
        # (b) texto de la otra marca (se permite solo el correo de contacto)
        if low.endswith(EXT_TEXTO) and f not in STUBS:
            try:
                t = open(ap, encoding="utf-8", errors="replace").read()
            except OSError as e:
                rojo(rp + ": no se puede leer para comprobar la marca ajena (" + str(e) + ")")
                continue
            t2 = re.sub(re.escape("info@" + "apibusiness.app"), "", t, flags=re.I)
            m = PROHIBIDO_AJENO.search(t2)
            if m:
                rojo(rp + ": menciona la otra marca (" + m.group(0) + ")")
            # sin precios
            if low.endswith((".html", ".txt", ".json", ".xml")) and not rp.startswith("demosweb/"):
                if re.search(r"\d\s*€|€\s*\d|\bIVA\b|\b(EUR|USD|COP)\b|\"price\"|priceCurrency", t):
                    rojo(rp + ": contiene precios o cifras de dinero")

# (c) JSON-LD de la portada: Organization con logo y sin sameAs
_pix, _err_ix = obtener_parser(os.path.join(ROOT, "index.html"))
if _pix is None:
    rojo("index.html: no se puede analizar (" + str(_err_ix) + ")")
else:
    bloques = _pix.jsonld
    if not bloques:
        rojo("index.html: falta JSON-LD")
    for b in bloques:
        try:
            datos = json.loads(b)
        except Exception as e:
            rojo("index.html: JSON-LD inválido (" + str(e) + ")")
            continue
        nodos = datos.get("@graph", [datos]) if isinstance(datos, dict) else datos
        if any(isinstance(n, dict) and "sameAs" in n for n in nodos):
            rojo("index.html: JSON-LD con sameAs")
        orgs = [n for n in nodos if isinstance(n, dict) and (n.get("@type") == "Organization" or (isinstance(n.get("@type"), list) and "Organization" in n.get("@type")))]
        if not orgs:
            rojo("index.html: JSON-LD sin Organization")
        for o in orgs:
            if not o.get("logo"):
                rojo("index.html: Organization sin logo")
    # (d) og:image oficial y de 1200x630
    ogs = [d.get("content", "") for d, _l in _pix.metas if (d.get("property") or "").lower() == "og:image"]
    if not ogs or not ogs[0].endswith("/og-imagen.jpg"):
        rojo("index.html: og:image no es og-imagen.jpg")
    try:
        with open(os.path.join(ROOT, "og-imagen.jpg"), "rb") as fog:
            d = fog.read()
        i = 2
        w = h = None
        while i < len(d):
            if d[i] != 0xFF:
                i += 1
                continue
            mk = d[i + 1]
            if mk in (0xC0, 0xC1, 0xC2):
                h = d[i + 5] * 256 + d[i + 6]
                w = d[i + 7] * 256 + d[i + 8]
                break
            i += 2 + d[i + 2] * 256 + d[i + 3]
        if (w, h) != (1200, 630):
            rojo("og-imagen.jpg: tamaño " + str((w, h)) + ", debe ser 1200x630")
    except Exception as e:
        rojo("og-imagen.jpg ilegible (" + str(e) + ")")
    # (f) clases CSS de la portada con prefijo iw-
    for c in _pix.clases:
        if not c.startswith("iw-"):
            rojo("index.html: clase sin prefijo iw- (" + c + ")")
    # (g) sin scripts ni hojas externas
    for tag, d, _l in _pix.resources:
        if tag == "script" and d.get("src"):
            rojo("index.html: script externo " + d["src"])
    for d, _l in _pix.links:
        rel = (d.get("rel") or "").lower().split()
        if any(r in ("stylesheet", "preload", "preconnect") for r in rel) and re.match(r"https?:", d.get("href") or "", re.I):
            rojo("index.html: recurso externo " + d["href"])

# (e) llms.txt existe
if not os.path.isfile(os.path.join(ROOT, "llms.txt")):
    rojo("falta llms.txt")

# (h) en 404, páginas legales y portada: enlaces y recursos locales absolutos
for nombre in ("404.html", "aviso-legal.html", "privacidad.html", "cookies.html"):
    ap = os.path.join(ROOT, nombre)
    if not os.path.isfile(ap):
        continue
    try:
        t = open(ap, encoding="utf-8", errors="replace").read()
    except OSError as e:
        rojo(nombre + ": no se puede leer (" + str(e) + ")")
        continue
    for m in re.finditer(r'\b(?:href|src)="([^"]*)"', t):
        u = m.group(1)
        if u == "" or u.startswith(("/", "#", "mailto:", "tel:", "https://", "http://", "data:")):
            continue
        rojo(nombre + ": enlace relativo que se rompe en rutas profundas (" + u + ")")

# --- Resultado ---------------------------------------------------------------
if fallos:
    print("RESULTADO: ROJO (" + str(len(fallos)) + " fallos)")
    sys.exit(1)
print("RESULTADO: VERDE")
sys.exit(0)
PY
exit $?
