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
assert "CGFloat scale=MIN(previewSize.width/source.width,previewSize.height/source.height);" in live_placement, \
    "Live scene must preserve aspect ratio using stable preview bounds"
assert "placement.view.transform=CGAffineTransformMakeScale(scale,scale);" in live_placement, \
    "Live scene scale must remain independent from the overview card transform"
assert 'entry[@"presentationTransform"]' in source and 'entry[@"transform"]' in source, \
    "Remote CALayerHost geometry must expose model and presentation transforms"
assert '@"relation":@"ancestor"' in source and '@"pinchEnabled"' in source, \
    "Live preview diagnostics must include ancestor scroll and pinch state"
assert '@"touchShieldInteractionEnabled"' in source, \
    "Live preview diagnostics must confirm the overview touch shield is active"
assert "card.transform" not in live_placement, \
    "Overview card transforms must not be applied to the live guest content"
assert "placement.view.center=CGPointMake(CGRectGetMidX(frame),CGRectGetMidY(frame));" in live_placement, \
    "Live scene center must continue tracking the card"
assert "card.preview.layer.cornerRadius/MAX(.01,scale);" in live_placement, \
    "Corner radius must use the stable live-scene scale"
print("Live task preview geometry: PASS")
