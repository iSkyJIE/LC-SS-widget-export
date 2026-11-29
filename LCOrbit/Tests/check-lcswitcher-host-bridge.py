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
    "rejects guest processes before resolving host identity":
        host.index('if(((BOOL(*)(id,SEL))objc_msgSend)(switcher,guestSelector)) return NO;')
        < host.index('NSString *hostID=LCOrbitSwitcherHostBundleIdentifier();'),
    "uses lcMainBundle to identify the real host behind LiveProcess.appex":
        'SEL mainBundleSelector=NSSelectorFromString(@"lcMainBundle")' in host
        and 'if(lcMainID.length && [hostID isEqualToString:lcMainID]) return YES;' in host,
    "does not treat the upstream guest-state false result as sufficient host proof":
        'if(((BOOL(*)(id,SEL))objc_msgSend)(switcher,guestSelector)) return NO;' in host
        and 'if(lcMainID.length && [hostID isEqualToString:lcMainID]) return YES;' in host,
    "limits bundle-path fallback to a non-appex classic host":
        'return ![bundlePath hasSuffix:@".appex"] &&' in host
        and '[hostID isEqualToString:processID]' in host,
    "makes verified LCSwitcher host detection part of the existing host UI decision":
        'if(LCOrbitIsLCSwitcherHostProcess()) return YES;' in host,
    "allows verified LCSwitcher host to pass the LiveProcess constructor gate":
        'if(liveProcess && ![LCOrbitHost isLCSwitcherHostProcess]) return;' in core,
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
