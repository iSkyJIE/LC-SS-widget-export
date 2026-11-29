#!/usr/bin/env python3
from pathlib import Path

root = Path(__file__).resolve().parents[2]
host = (root / "LCOrbit/Core/LCOrbitHost.m").read_text()
core = (root / "LCOrbit/Core/LCOrbitCore.m").read_text()

checks = {
    "resolves the upstream LCSwitcher class dynamically":
        'NSClassFromString(@"LCSwitcher")' in host,
    "uses the documented guest-state API":
        'NSSelectorFromString(@"isContainerGuestRunning")' in host,
    "uses the documented host bundle API":
        'NSSelectorFromString(@"hostBundleIdentifier")' in host,
    "rejects guest processes before host identity matching":
        host.index('if(((BOOL(*)(id,SEL))objc_msgSend)(switcher,guestSelector)) return NO;')
        < host.index('return hostID.length && processID.length && [hostID isEqualToString:processID];'),
    "rejects appex processes":
        'if([bundlePath hasSuffix:@".appex"]) return NO;' in host,
    "makes LCSwitcher host detection part of our existing host UI decision":
        'return LCOrbitIsLCSwitcherHostProcess();' in host,
    "keeps our existing constructor bootstrap":
        '__attribute__((constructor)) static void LCOrbitEntry(void)' in core,
    "does not install upstream bead/sidebar UI":
        '[LCSwitcher setupIfNeeded]' not in host and 'NSSelectorFromString(@"setupIfNeeded")' not in host,
}
failed = [name for name, ok in checks.items() if not ok]
for name, ok in checks.items():
    print(("PASS" if ok else "FAIL") + ": " + name)
print(f"LCSwitcher host bridge: {len(checks)} checks, {len(failed)} failures")
raise SystemExit(bool(failed))
