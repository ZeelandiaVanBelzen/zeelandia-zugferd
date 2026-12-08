"""POST /zugferd  (multipart: pdf, xml) -> ZUGFeRD PDF (PDF/A-3b, profile EN 16931)."""
import hmac
import io
import os
import re
import subprocess
import tempfile

from facturx import generate_from_binary
from flask import Flask, Response, jsonify, request
from lxml import etree
from pypdf import PdfReader, PdfWriter
from pypdf.generic import DecodedStreamObject, NameObject

TOKEN = os.environ["API_TOKEN"]
if len(TOKEN) < 20:
    raise SystemExit("API_TOKEN is missing or too short")

ICC = "/usr/share/color/icc/ghostscript/srgb.icc"
EN16931 = "urn:cen.eu:en16931:2017"
NS = {
    "rsm": "urn:un:unece:uncefact:data:standard:CrossIndustryInvoice:100",
    "ram": "urn:un:unece:uncefact:data:standard:ReusableAggregateBusinessInformationEntity:100",
}
PDFA_DEF = f"""%!
[/_objdef {{icc}} /type /stream /OBJ pdfmark
[{{icc}} << /N 3 >> /PUT pdfmark
[{{icc}} ({ICC}) (r) file /PUT pdfmark
[/_objdef {{oi}} /type /dict /OBJ pdfmark
[{{oi}} << /Type /OutputIntent /S /GTS_PDFA1 /DestOutputProfile {{icc}}
  /OutputConditionIdentifier (sRGB) >> /PUT pdfmark
[{{Catalog}} << /OutputIntents [ {{oi}} ] >> /PUT pdfmark
"""

app = Flask(__name__)
app.config["MAX_CONTENT_LENGTH"] = 25 * 1024 * 1024


def prepare_xml(data):
    """Return (xml for ZUGFeRD, invoice number). Only the profile ID is changed."""
    parser = etree.XMLParser(resolve_entities=False, no_network=True)
    root = etree.fromstring(data, parser)
    if root.tag != "{%s}CrossIndustryInvoice" % NS["rsm"]:
        raise ValueError("XML is not CII (UBL cannot be used for ZUGFeRD)")
    profile = root.find(
        "rsm:ExchangedDocumentContext/ram:GuidelineSpecifiedDocumentContextParameter/ram:ID", NS)
    number = root.findtext("rsm:ExchangedDocument/ram:ID", namespaces=NS)
    if profile is None or not (number or "").strip():
        raise ValueError("Profile ID or invoice number is missing in the XML")
    if "xrechnung" in (profile.text or ""):
        profile.text = EN16931
    if (profile.text or "").strip() != EN16931:
        raise ValueError(f"Unsupported profile: {profile.text}")
    return etree.tostring(root, encoding="UTF-8", xml_declaration=True), number.strip()


def check_same_invoice(pdf, number):
    """Stop if the PDF and the XML belong to different invoices."""
    text = "".join(p.extract_text() or "" for p in PdfReader(io.BytesIO(pdf)).pages)
    if re.sub(r"\s", "", number) not in re.sub(r"\s", "", text):
        raise ValueError(f"Invoice number {number} from the XML was not found in the PDF")


def to_pdfa3(pdf):
    with tempfile.TemporaryDirectory() as d:
        src, dst, ps = (os.path.join(d, n) for n in ("in.pdf", "out.pdf", "def.ps"))
        with open(src, "wb") as f:
            f.write(pdf)
        with open(ps, "w") as f:
            f.write(PDFA_DEF)
        run = subprocess.run(
            ["gs", "-q", "-dBATCH", "-dNOPAUSE", "-dSAFER", f"--permit-file-read={ICC}",
             "-sDEVICE=pdfwrite", "-dPDFA=3", "-dPDFACompatibilityPolicy=1",
             "-sColorConversionStrategy=RGB", f"-sOutputFile={dst}", ps, src],
            capture_output=True, text=True, timeout=60)
        if run.returncode or not os.path.exists(dst):
            raise ValueError("PDF/A conversion failed: " + (run.stderr or run.stdout)[-400:])
        with open(dst, "rb") as f:
            return f.read()


def plain_metadata(pdf):
    """Store the Factur-X metadata uncompressed, so simple validators can read it too."""
    writer = PdfWriter(clone_from=io.BytesIO(pdf))
    writer.pdf_header = "%PDF-1.7"
    ref = writer.root_object.raw_get("/Metadata")
    plain = DecodedStreamObject()
    plain.set_data(ref.get_object().get_data())
    plain[NameObject("/Type")] = NameObject("/Metadata")
    plain[NameObject("/Subtype")] = NameObject("/XML")
    writer._replace_object(ref, plain)
    out = io.BytesIO()
    writer.write(out)
    return out.getvalue()


@app.post("/zugferd")
def zugferd():
    sent = request.headers.get("Authorization", "").encode()
    if not hmac.compare_digest(sent, f"Bearer {TOKEN}".encode()):
        return jsonify(error="Unauthorized"), 401
    if "pdf" not in request.files or "xml" not in request.files:
        return jsonify(error="Send two files in the form fields 'pdf' and 'xml'"), 400
    pdf = request.files["pdf"].read()
    try:
        xml, number = prepare_xml(request.files["xml"].read())
        check_same_invoice(pdf, number)
        result = generate_from_binary(
            to_pdfa3(pdf), xml, flavor="factur-x", level="en16931",
            check_xsd=True, lang="de-DE", afrelationship="alternative")
        result = plain_metadata(result)
    except Exception as exc:
        app.logger.exception("ZUGFeRD creation failed")
        return jsonify(error=str(exc)), 422
    name = re.sub(r"[^A-Za-z0-9._-]", "_", number)
    return Response(result, mimetype="application/pdf",
                    headers={"Content-Disposition": f'attachment; filename="{name}.pdf"'})
