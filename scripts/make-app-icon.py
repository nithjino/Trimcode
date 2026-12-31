"""Draws the app icon's layers for VideoConverter/Resources/AppIcon.icon (Icon Composer format).

Usage: python3 scripts/make-app-icon.py VideoConverter/Resources/AppIcon.icon/Assets [preview.svg]
Writes arrows.svg (back layer) and play.svg (front layer) on a 1024-point canvas. The background
fill, glass, and shadow live in AppIcon.icon/icon.json. The optional second argument writes a flat
SVG preview with an approximate background.
"""
import math, sys, os
out = sys.argv[1]
os.makedirs(out, exist_ok=True)
C = 512.0
R = 318.0      # arrow ring radius
W = 62.0       # ring stroke width
def pt(deg, r=R):
    a = math.radians(deg)
    return (C + r*math.cos(a), C + r*math.sin(a))
def arrow(start, end):
    # clockwise arc (SVG y-down) from start to end degrees, arrowhead at end
    head_len = 120.0
    # stop the stroke a little before the arrowhead tip
    stop = end - math.degrees(head_len*0.55 / R)
    x0, y0 = pt(start); x1, y1 = pt(stop)
    large = 1 if (stop - start) % 360 > 180 else 0
    arc = f'<path d="M {x0:.1f} {y0:.1f} A {R} {R} 0 {large} 1 {x1:.1f} {y1:.1f}" fill="none" stroke="#FFFFFF" stroke-width="{W}" stroke-linecap="round"/>'
    # arrowhead: tip ahead along the ring, base centred on the stroke end
    tip = pt(end)
    bx, by = pt(end - math.degrees(head_len / R))
    ux, uy = tip[0]-bx, tip[1]-by
    L = math.hypot(ux, uy); ux, uy = ux/L, uy/L
    nx, ny = -uy, ux                           # perpendicular to the head's axis
    half = 92.0
    p1 = (bx + nx*half, by + ny*half); p2 = (bx - nx*half, by - ny*half)
    head = (f'<path d="M {tip[0]:.1f} {tip[1]:.1f} L {p1[0]:.1f} {p1[1]:.1f} L {p2[0]:.1f} {p2[1]:.1f} Z" '
            f'fill="#FFFFFF" stroke="#FFFFFF" stroke-width="22" stroke-linejoin="round"/>')
    return arc + head
svg_head = '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">'
arrows = svg_head + arrow(200, 335) + arrow(20, 155) + '</svg>'
# play triangle, rounded, optically centred (shifted right of the centroid)
h = 250.0; w = h*0.88
cx = C + w*0.12
tri = [(cx - w/2, C - h/2), (cx - w/2, C + h/2), (cx + w/2, C)]
d = 'M ' + ' L '.join(f'{x:.1f} {y:.1f}' for x, y in tri) + ' Z'
play = svg_head + f'<path d="{d}" fill="#FFFFFF" stroke="#FFFFFF" stroke-width="56" stroke-linejoin="round"/></svg>'
open(os.path.join(out, 'arrows.svg'), 'w').write(arrows)
open(os.path.join(out, 'play.svg'), 'w').write(play)
# flat preview with background for quick viewing
bg = ('<defs><linearGradient id="g" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#7A5CFF"/>'
      '<stop offset="1" stop-color="#3B2DB8"/></linearGradient></defs><rect width="1024" height="1024" rx="230" fill="url(#g)"/>')
prev = svg_head + bg + arrows[len(svg_head):-6] + play[len(svg_head):-6] + '</svg>'
if len(sys.argv) > 2:
    open(sys.argv[2], 'w').write(prev)
