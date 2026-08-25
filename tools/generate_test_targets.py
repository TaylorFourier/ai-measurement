from __future__ import annotations

from io import BytesIO
from math import sqrt
from pathlib import Path

import cv2
from reportlab.lib.colors import Color, HexColor, black, white
from reportlab.lib.pagesizes import A4
from reportlab.lib.units import mm
from reportlab.lib.utils import ImageReader
from reportlab.pdfgen import canvas


ROOT = Path(__file__).resolve().parents[1]
OUTPUT_DIR = ROOT / "output" / "pdf"
OUTPUT_DIR.mkdir(parents=True, exist_ok=True)

PAGE_W_MM = 210.0
PAGE_H_MM = 297.0


def x_mm(value: float) -> float:
    return value * mm


def y_from_top(value: float) -> float:
    return (PAGE_H_MM - value) * mm


def draw_cross(c: canvas.Canvas, x: float, y_top: float, label: str) -> None:
    y = y_from_top(y_top)
    c.setStrokeColor(black)
    c.setLineWidth(0.35 * mm)
    c.line(x_mm(x - 2.5), y, x_mm(x + 2.5), y)
    c.line(x_mm(x), y - x_mm(2.5), x_mm(x), y + x_mm(2.5))
    c.setFillColor(white)
    c.circle(x_mm(x), y, 1.1 * mm, fill=1, stroke=1)
    c.setFillColor(black)
    c.setFont("Helvetica-Bold", 7)
    c.drawString(x_mm(x + 3.2), y + x_mm(1.2), label)


def draw_dimension(
    c: canvas.Canvas,
    p1: tuple[float, float],
    p2: tuple[float, float],
    label: str,
    label_t: float = 0.5,
    label_offset_mm: float = 2.4,
) -> None:
    x1, y1 = p1
    x2, y2 = p2
    y1p = y_from_top(y1)
    y2p = y_from_top(y2)
    c.setStrokeColor(HexColor("#1D4ED8"))
    c.setLineWidth(0.4 * mm)
    c.line(x_mm(x1), y1p, x_mm(x2), y2p)
    dx = x2 - x1
    dy = y2 - y1
    length = max(sqrt(dx * dx + dy * dy), 0.001)
    ux, uy = dx / length, dy / length
    px, py = -uy, ux
    arrow = 3.0
    for x, y, sign in ((x1, y1, 1), (x2, y2, -1)):
        base_x = x + sign * ux * arrow
        base_y = y + sign * uy * arrow
        c.line(x_mm(x), y_from_top(y), x_mm(base_x + px * 1.2), y_from_top(base_y + py * 1.2))
        c.line(x_mm(x), y_from_top(y), x_mm(base_x - px * 1.2), y_from_top(base_y - py * 1.2))
    mx = x1 + dx * label_t
    my = y1 + dy * label_t
    c.setFillColor(HexColor("#1D4ED8"))
    c.setFont("Helvetica-Bold", 8)
    c.drawCentredString(x_mm(mx), y_from_top(my) + x_mm(label_offset_mm), label)


def draw_page_frame(c: canvas.Canvas, title: str, subtitle: str) -> None:
    c.setTitle(title)
    c.setAuthor("AI Measure Demo")
    c.setSubject("A4 camera measurement validation target")
    c.setFillColor(white)
    c.rect(0, 0, *A4, fill=1, stroke=0)
    c.setStrokeColor(HexColor("#111827"))
    c.setLineWidth(0.35 * mm)
    c.rect(x_mm(8), x_mm(8), x_mm(PAGE_W_MM - 16), x_mm(PAGE_H_MM - 16), fill=0, stroke=1)
    c.setFont("Helvetica-Bold", 13)
    c.setFillColor(HexColor("#111827"))
    c.drawString(x_mm(12), y_from_top(15), title)
    c.setFont("Helvetica", 7.5)
    c.setFillColor(HexColor("#4B5563"))
    c.drawString(x_mm(12), y_from_top(20), subtitle)
    c.setFont("Helvetica-Bold", 7.5)
    c.setFillColor(HexColor("#B91C1C"))
    c.drawRightString(x_mm(198), y_from_top(15), "PRINT AT 100% - DISABLE FIT TO PAGE")


def draw_ruler(c: canvas.Canvas, y_top: float = 276.0) -> None:
    x0, x1 = 20.0, 190.0
    y = y_from_top(y_top)
    c.setStrokeColor(HexColor("#374151"))
    c.setFillColor(HexColor("#374151"))
    c.setLineWidth(0.25 * mm)
    c.line(x_mm(x0), y, x_mm(x1), y)
    for i in range(int(x1 - x0) + 1):
        x = x0 + i
        height = 4.0 if i % 10 == 0 else 2.5 if i % 5 == 0 else 1.4
        c.line(x_mm(x), y, x_mm(x), y - x_mm(height))
        if i % 10 == 0:
            c.setFont("Helvetica", 6)
            c.drawCentredString(x_mm(x), y - x_mm(6.3), str(i))
    c.setFont("Helvetica", 6.5)
    c.drawString(x_mm(20), y + x_mm(2.0), "170 mm print-scale verification ruler")


def draw_known_geometry(c: canvas.Canvas, compact: bool = False) -> None:
    if compact:
        points = {
            "A": (55.0, 72.0),
            "B": (155.0, 72.0),
            "C": (55.0, 122.0),
            "D": (155.0, 122.0),
            "E": (50.0, 145.0),
            "F": (170.0, 235.0),
        }
    else:
        points = {
            "A": (30.0, 62.0),
            "B": (180.0, 62.0),
            "C": (45.0, 112.0),
            "D": (145.0, 112.0),
            "E": (50.0, 166.0),
            "F": (170.0, 256.0),
        }

    for name, point in points.items():
        draw_cross(c, *point, name)

    draw_dimension(c, points["A"], points["B"], "AB = 150.0 mm" if not compact else "AB = 100.0 mm")
    draw_dimension(c, points["C"], points["D"], "CD = 100.0 mm")
    draw_dimension(c, points["E"], points["F"], "EF = 150.0 mm", label_t=0.25, label_offset_mm=5.0)

    cx, cy, radius = (105.0, 202.0, 25.0) if not compact else (105.0, 210.0, 20.0)
    c.setStrokeColor(HexColor("#111827"))
    c.setLineWidth(0.35 * mm)
    c.circle(x_mm(cx), y_from_top(cy), x_mm(radius), fill=0, stroke=1)
    c.line(x_mm(cx - radius), y_from_top(cy), x_mm(cx + radius), y_from_top(cy))
    c.line(x_mm(cx), y_from_top(cy - radius), x_mm(cx), y_from_top(cy + radius))
    draw_cross(c, cx, cy, "O")
    c.setFont("Helvetica", 7)
    c.setFillColor(HexColor("#111827"))
    c.drawCentredString(x_mm(cx), y_from_top(cy + radius + 5), f"Circle diameter = {radius * 2:.1f} mm")

    c.setStrokeColor(Color(0.45, 0.45, 0.45, alpha=1))
    c.setLineWidth(0.2 * mm)
    c.setDash(1.5 * mm, 1.5 * mm)
    c.rect(x_mm(75), y_from_top(252), x_mm(60), x_mm(28), fill=0, stroke=1)
    c.setDash()
    c.setFont("Helvetica", 6.5)
    c.drawCentredString(x_mm(105), y_from_top(239), "Dashed rectangle: 60 x 28 mm")


def marker_reader(dictionary, marker_id: int, pixels: int = 720) -> ImageReader:
    marker = cv2.aruco.generateImageMarker(dictionary, marker_id, pixels, borderBits=1)
    ok, encoded = cv2.imencode(".png", marker)
    if not ok:
        raise RuntimeError(f"Failed to encode marker {marker_id}")
    return ImageReader(BytesIO(encoded.tobytes()))


def create_plain_target() -> Path:
    path = OUTPUT_DIR / "A4_measurement_target.pdf"
    c = canvas.Canvas(str(path), pagesize=A4, pageCompression=1)
    draw_page_frame(
        c,
        "AI Measure Demo - A4 Geometry Target",
        "Known paper coordinates for camera, perspective and point-selection validation.",
    )
    draw_known_geometry(c, compact=False)
    draw_ruler(c)
    c.setFont("Helvetica", 6.5)
    c.setFillColor(HexColor("#4B5563"))
    c.drawString(x_mm(12), x_mm(11), "Page physical size: 210 x 297 mm. Distances are paper-space truth values.")
    c.showPage()
    c.save()
    return path


def create_aruco_target() -> Path:
    path = OUTPUT_DIR / "A4_aruco_target.pdf"
    c = canvas.Canvas(str(path), pagesize=A4, pageCompression=1)
    draw_page_frame(
        c,
        "AI Measure Demo - ArUco 4x4_50 Board",
        "Marker IDs 0, 1, 2, 3. Black marker size: 24.0 mm. Dictionary: DICT_4X4_50.",
    )
    dictionary = cv2.aruco.getPredefinedDictionary(cv2.aruco.DICT_4X4_50)
    marker_size = 24.0
    placements = {
        0: (12.0, 28.0),
        1: (174.0, 28.0),
        2: (174.0, 248.0),
        3: (12.0, 248.0),
    }
    for marker_id, (x, y_top) in placements.items():
        c.setFillColor(white)
        c.rect(x_mm(x - 3), y_from_top(y_top + marker_size + 3), x_mm(marker_size + 6), x_mm(marker_size + 6), fill=1, stroke=0)
        c.drawImage(
            marker_reader(dictionary, marker_id),
            x_mm(x),
            y_from_top(y_top + marker_size),
            width=x_mm(marker_size),
            height=x_mm(marker_size),
            preserveAspectRatio=True,
            mask="auto",
        )
        c.setFillColor(HexColor("#111827"))
        c.setFont("Helvetica-Bold", 7)
        c.drawCentredString(x_mm(x + marker_size / 2), y_from_top(y_top + marker_size + 5), f"ID {marker_id}")

    draw_known_geometry(c, compact=True)
    c.setFont("Helvetica", 6.5)
    c.setFillColor(HexColor("#4B5563"))
    c.drawString(x_mm(12), x_mm(11), "Keep all four markers fully visible and flat. Do not crop or scale individual markers.")
    c.showPage()
    c.save()
    return path


if __name__ == "__main__":
    for output in (create_plain_target(), create_aruco_target()):
        print(output)
