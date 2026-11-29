#!/usr/bin/env python3
"""Guard live Gnoix preview geometry against card-gesture zoom regressions."""
from pathlib import Path

root = Path(__file__).resolve().parents[2]
source = (root / "LCOrbit/Core/LCOrbitTaskSwitcher.m").read_text()
start = source.index("- (void)updateLiveGeometry {")
end = source.index("\n- (void)updateDeck", start)
method = source[start:end]
placement_start = method.index("LCOrbitTaskPlacement *placement=card.placement;")
placement_end = method.index("CGRect shadowBounds=", placement_start)
live_placement = method[placement_start:placement_end]

assert "CGRect frame=TaskConvertRectBetweenViews(card.preview,card.preview.bounds,placement.parent);" in live_placement, \
    "Live scene must continue following the card's translated position"
assert "CGSize previewSize=card.preview.bounds.size;" in live_placement, \
    "Live scene scale must come from untransformed preview layout bounds"
assert "CGFloat fitScale=MIN(previewSize.width/source.width,previewSize.height/source.height);" in live_placement, \
    "Base live-scene fit must preserve aspect ratio using untransformed preview bounds"
assert "CGAffineTransform cardTransform=card.transform;" in live_placement, \
    "Separate-window live scene must mirror the card's current linear transform"
assert "cardTransform.tx=0;" in live_placement and "cardTransform.ty=0;" in live_placement, \
    "Card translation must not be applied twice after converting the preview center"
assert "CGAffineTransformConcat(" in live_placement and "placement.view.transform=liveTransform;" in live_placement, \
    "Live scene must apply the base fit and card scale/rotation together"
assert "placement.view.center=CGPointMake(CGRectGetMidX(frame),CGRectGetMidY(frame));" in live_placement, \
    "Live scene center must continue tracking the transformed card"
assert "card.preview.layer.cornerRadius/MAX(.01,scale);" in live_placement, \
    "Corner radius must use the effective live-scene scale"
print("Live task preview geometry: PASS")
