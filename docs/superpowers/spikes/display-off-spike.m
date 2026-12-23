
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>
#import <spawn.h>
#import <mach-o/dyld.h>
extern char **environ;
@interface CGVirtualDisplayDescriptor : NSObject
@property(retain) dispatch_queue_t queue; @property(retain) NSString *name;
@property unsigned int maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property CGSize sizeInMillimeters; @property(copy) void (^terminationHandler)(id, id);
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned)w height:(unsigned)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property unsigned int hiDPI; @property(retain) NSArray *modes;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor*)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings*)s;
@property(readonly) unsigned int displayID;
@end
typedef CGError (*EnableFn)(CGDisplayConfigRef, CGDirectDisplayID, bool);
static CGError setEnabled(CGDirectDisplayID d, bool on, CGConfigureOption scope){
  EnableFn f=(EnableFn)dlsym(RTLD_DEFAULT,"CGSConfigureDisplayEnabled"); if(!f) return -1;
  CGDisplayConfigRef c; CGError e=CGBeginDisplayConfiguration(&c); if(e) return e;
  e=f(c,d,on); if(e){CGCancelDisplayConfiguration(c);return e;} return CGCompleteDisplayConfiguration(c,scope);
}
static void state(const char*t){ CGDirectDisplayID a[16]; uint32_t n=0; CGGetOnlineDisplayList(16,a,&n);
  printf("[%s] online=%u main=%u\n",t,n,CGMainDisplayID());
  for(uint32_t i=0;i<n;i++){ CGDisplayModeRef m=CGDisplayCopyDisplayMode(a[i]);
    printf("   id=%u vendor=%x active=%d asleep=%d mirror=%d %zux%zu px=%zux%zu @%.0f\n",a[i],CGDisplayVendorNumber(a[i]),CGDisplayIsActive(a[i]),CGDisplayIsAsleep(a[i]),CGDisplayIsInMirrorSet(a[i]),m?CGDisplayModeGetWidth(m):0,m?CGDisplayModeGetHeight(m):0,m?CGDisplayModeGetPixelWidth(m):0,m?CGDisplayModeGetPixelHeight(m):0,m?CGDisplayModeGetRefreshRate(m):0); if(m)CGDisplayModeRelease(m);} fflush(stdout);}
static void spin(double s){ CFAbsoluteTime end=CFAbsoluteTimeGetCurrent()+s; while(CFAbsoluteTimeGetCurrent()<end) CFRunLoopRunInMode(kCFRunLoopDefaultMode,0.05,false);}
int main(int c,char**v){ @autoreleasepool{
  if(c==3){ CGDirectDisplayID d=atoi(v[2]); sleep(28); if(!CGDisplayIsActive(d)) for(int i=0;i<10&&!CGDisplayIsActive(d);i++){setEnabled(d,true,kCGConfigureForSession);spin(1);} return 0; }
  state("before"); CGDirectDisplayID phys=CGMainDisplayID();
  printf("symbol=%p screenCapture=%d\n",dlsym(RTLD_DEFAULT,"CGSConfigureDisplayEnabled"),CGPreflightScreenCaptureAccess());
  char path[1024]; uint32_t sz=1024; _NSGetExecutablePath(path,&sz); char ids[16]; snprintf(ids,16,"%u",phys);
  char*ga[]={path,"guard",ids,NULL}; pid_t p; if(posix_spawn(&p,path,NULL,NULL,ga,environ)){puts("guard failed");return 1;}
  CGVirtualDisplayDescriptor*d=[NSClassFromString(@"CGVirtualDisplayDescriptor") new];
  d.queue=dispatch_get_main_queue(); d.name=@"Nox Test"; d.maxPixelsWide=5120; d.maxPixelsHigh=2880; d.sizeInMillimeters=CGSizeMake(597,336); d.vendorID=0x4E58; d.productID=1; d.serialNum=1;
  CGVirtualDisplay*vd=[[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
  CGVirtualDisplaySettings*s=[NSClassFromString(@"CGVirtualDisplaySettings") new]; s.hiDPI=1;
  Class M=NSClassFromString(@"CGVirtualDisplayMode"); s.modes=@[[[M alloc] initWithWidth:2560 height:1440 refreshRate:60],[[M alloc] initWithWidth:1920 height:1080 refreshRate:60]];
  if(!vd||![vd applySettings:s]){puts("virtual failed");return 1;}
  for(int i=0;i<100&&!CGDisplayIsActive(vd.displayID);i++) spin(0.05);
  if(!CGDisplayIsActive(vd.displayID)){puts("virtual not active");return 1;}
  spin(1); state("virtual up");
  printf("disable err=%d\n",setEnabled(phys,false,kCGConfigureForAppOnly)); spin(2); state("off +2s");
  if(CGPreflightScreenCaptureAccess()){ int r=system("/usr/sbin/screencapture -x -m /tmp/nox-spike-20261223/off.png; stat -f 'shot %z' /tmp/nox-spike-20261223/off.png; sips -g pixelWidth -g pixelHeight /tmp/nox-spike-20261223/off.png"); (void)r; }
  system("system_profiler SPDisplaysDataType | sed -n '/Displays:/,$p' | grep -viE 'serial'"); spin(10); state("off end");
  printf("enable err=%d\n",setEnabled(phys,true,kCGConfigureForSession));
  int i=0; for(;i<100&&!CGDisplayIsActive(phys);i++) spin(0.1); printf("restore took %.1fs\n",i*.1); state("on");
  vd=nil; } spin(3); state("virtual released"); return 0; }
