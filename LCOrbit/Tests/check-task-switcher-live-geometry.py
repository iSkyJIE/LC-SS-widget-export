#!/usr/bin/env python3
"""Guard live Gnoix preview geometry against card-gesture zoom regressions."""
from pathlib import Path

root = Path(__file__).resolve().parents[2]
source = (root / "LCOrbit/Core/LCOrbitTaskSwitcher.m").read_text()
start = source.index("- (void)updateLiveGeometry {")
end = source.index("\n- (void)updateDeck", start)
method = source[start:end]

assert "CGRect frame=TaskConvertRectBetweenViews(card.preview,card.preview.bounds,placement.parent);" in method, \
    "Live scene must continue following the card's translated position"
assert "CGSize previewSize=card.preview.bounds.size;" in method, \
    "Live scene scale must come from untransformed preview layout bounds"
assert "CGFloat scale=MIN(previewSize.width/source.width,previewSize.height/source.height);" in method, \
    "Live scene must preserve aspect ratio using stable preview bounds"
assert "placement.view.center=CGPointMake(CGRectGetMidX(frame),CGRectGetMidY(frame));" in method, \
    "Live scene center must continue tracking the card"
assert "card.transform.a" not in method, \
    "Transient card transform must not be fed back into live scene scale or corner radius"
assert "card.preview.layer.cornerRadius/MAX(.01,scale);" in method, \
    "Corner radius must use only the stable preview scale"
print("Live task preview geometry: PASS")
