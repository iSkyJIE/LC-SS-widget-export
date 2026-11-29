#import <Foundation/Foundation.h>
#import <objc/message.h>
#import "LCOrbitHost.h"

static NSUserDefaults *Defaults;
static BOOL LiveProcess, SwitcherHost;
static NSUInteger Dispatches, Instances, Registrations, Starts, ModeSyncs;
@implementation LCOrbitHost
+ (NSUserDefaults *)hostDefaults { return Defaults; }
+ (NSString *)appGroupPath { return nil; }
+ (NSDictionary *)guestInfo { return nil; }
+ (NSString *)guestIdentifier { return @"fixture"; }
+ (UIWindowScene *)activeScene { return nil; }
+ (BOOL)isHostUI { return !LiveProcess || SwitcherHost; }
+ (BOOL)isLCSwitcherHostProcess { return SwitcherHost; }
+ (BOOL)isSupportedGuest { return NO; }
@end
@interface LCOrbitGuestUIKitDiagnostics : NSObject
+ (void)synchronizeUIKitModesToGuests;
@end
@implementation LCOrbitGuestUIKitDiagnostics
+ (void)synchronizeUIKitModesToGuests { ModeSyncs++; }
@end
@implementation NSUserDefaults (OrbitProcessFixture)
+ (BOOL)isLiveProcess { return LiveProcess; }
@end
@interface LCOrbitCore : NSObject
+ (instancetype)sharedCore;
- (void)start;
@end
@implementation LCOrbitCore
+ (instancetype)sharedCore { Instances++;return [self new]; }
- (void)start { Starts++; }
@end
void LCFloatingMenuRegisterWithOrbit(LCOrbitCore *core) { Registrations++; }
static void OrbitDispatch(void (^block)(void)) { Dispatches++;block(); }
#define dispatch_async(queue,block) OrbitDispatch(block)
#include "entry.inc"
#undef dispatch_async

int main(void) {
    @autoreleasepool {
        NSString *suite=[@"orbit.bootstrap.tests." stringByAppendingString:NSUUID.UUID.UUIDString];
        Defaults=[[NSUserDefaults alloc] initWithSuiteName:suite];
        unsigned failures=0, assertions=0;
#define EXPECT(value,message) do {assertions++;if(!(value)){failures++;fprintf(stderr,"FAIL: %s\n",message);}}while(0)
        LiveProcess=YES;
        SwitcherHost=NO;
        [Defaults setBool:YES forKey:@"LCFloatingMenu.fullscreenMultitask"];
        LCOrbitEntry();
        EXPECT(Dispatches==0,"host-managed child does not schedule bootstrap work");
        EXPECT(Instances==0 && Registrations==0 && Starts==0,"host-managed child does not create core, modules or lifecycle observers");
        LiveProcess=YES;
        SwitcherHost=YES;
        LCOrbitEntry();
        EXPECT(Starts==1 && Registrations==1,"verified LCSwitcher host bootstraps even inside LiveProcess.appex");
        SwitcherHost=NO;
        LiveProcess=NO;
        LCOrbitEntry();
        EXPECT(Starts==2 && Registrations==2,"LC host still starts its own menu runtime");
        LiveProcess=YES;
        [Defaults setBool:NO forKey:@"LCFloatingMenu.fullscreenMultitask"];
        LCOrbitEntry();
        EXPECT(Starts==2 && Registrations==2,"unverified LiveProcess guest skips bootstrap even when host preference is absent from child defaults");
        LiveProcess=NO;
        LCOrbitEntry();
        EXPECT(Starts==3 && Registrations==3,"classic single-task plugin behavior remains available without host takeover");
        EXPECT(ModeSyncs==3,"only verified host startups mirror UIKit modes; guest LiveProcess does not");
        [Defaults removePersistentDomainForName:suite];
        fprintf(stdout,"Bootstrap behavior tests: %u assertions, %u failures\n",assertions,failures);
        return failures?1:0;
    }
}
