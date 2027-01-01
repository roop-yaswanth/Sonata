// Configure only the Sonata device and default output. Never change input or alert selectors.
#include "device.h"
#include <AudioToolbox/AudioToolbox.h>

static const UInt32 selector=kAudioHardwarePropertyDefaultOutputDevice;
static NSString *uid(UInt32 d) { return d ? (label(d,kAudioDevicePropertyDeviceUID)?:@"") : @""; }
static NSString *current(void) { return uid(num(SYS,selector)); }
static UInt32 resolve(NSString *key) {
    if(!key.length)return 0;
    UInt32 match=0;
    for(NSNumber *n in ids(SYS,kAudioHardwarePropertyDevices,ANY)){
        if(![uid(n.unsignedIntValue) isEqual:key]) continue;
        if(match)return 0;
        match=n.unsignedIntValue;
    }
    return match;
}
static BOOL output(UInt32 d) {
    return d && num(d,kAudioDevicePropertyDeviceIsAlive) && streams(d).count>0;
}
static UInt32 builtIn(void) {
    for(NSNumber *n in ids(SYS,kAudioHardwarePropertyDevices,ANY)){
        UInt32 d=n.unsignedIntValue;
        if(num(d,kAudioDevicePropertyTransportType)==kAudioDeviceTransportTypeBuiltIn && output(d))return d;
    }
    return 0;
}
static NSData *nativeLayout(void) {
    AudioChannelLayoutTag tag=kAudioChannelLayoutTag_Atmos_7_1_4;
    UInt32 n=0;
    if(AudioFormatGetPropertyInfo(kAudioFormatProperty_ChannelLayoutForTag,sizeof(tag),&tag,&n) || !n || n>4096)return nil;
    NSMutableData *v=[NSMutableData dataWithLength:n];
    if(AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutForTag,sizeof(tag),&tag,&n,v.mutableBytes))return nil;
    return v;
}
static BOOL layoutMatches(NSData *layout){
    const UInt32 required[]={1,2,3,4,5,6,33,34,13,15,52,54};
    size_t header=offsetof(AudioChannelLayout,mChannelDescriptions);
    if(layout.length<header)return NO;
    const AudioChannelLayout *p=layout.bytes;
    if(p->mChannelLayoutTag==kAudioChannelLayoutTag_Atmos_7_1_4)return YES;
    if(p->mChannelLayoutTag!=kAudioChannelLayoutTag_UseChannelDescriptions ||
       p->mNumberChannelDescriptions!=12 || layout.length<header+12*sizeof(AudioChannelDescription))return NO;
    for(unsigned i=0;i<12;i++)
        if(p->mChannelDescriptions[i].mChannelLabel!=required[i])return NO;
    return YES;
}
static BOOL ready(UInt32 d) {
    return validBridge(d) && layoutMatches(readProp(d,kAudioDevicePropertyPreferredChannelLayout,OUT));
}
static BOOL prepare(UInt32 d) {
    if(!validBridge(d))return NO;
    AudioObjectPropertyAddress a={kAudioDevicePropertyPreferredChannelLayout,OUT,0};
    NSData *native=nativeLayout();
    if(!layoutMatches(native))return NO;
    NSData *old=readProp(d,a.mSelector,OUT);
    const AudioChannelLayout *layout=old.bytes;
    if(layoutMatches(old) && layout->mChannelLayoutTag==kAudioChannelLayoutTag_Atmos_7_1_4)return YES;
    Boolean writable=NO;
    if(!AudioObjectIsPropertySettable(d,&a,&writable) && writable) {
        if(!validBridge(d) || AudioObjectSetPropertyData(d,&a,0,NULL,(UInt32)native.length,native.bytes))return NO;
        usleep(300000);
    }
    return ready(d);
}
static BOOL change(NSString *from,UInt32 dest) {
    NSString *to=uid(dest);
    if(!from.length || !to.length || !output(dest) || ![current() isEqual:from])return NO;
    if([from isEqual:to])return YES;
    AudioObjectPropertyAddress a={selector,ANY,0};
    if(AudioObjectSetPropertyData(SYS,&a,0,NULL,sizeof(dest),&dest))return NO;
    for(int i=0;i<40;i++){
        usleep(40000);
        NSString *now=current();
        if([now isEqual:to])return YES;
        if(now.length && ![now isEqual:from])return NO;
    }
    return NO;
}
static BOOL shouldRestore(NSString *key){return [key isEqual:bridgeUID];}
static BOOL restore(NSString *key,BOOL *fallback) {
    if(!shouldRestore(current()))return YES;
    UInt32 dest=resolve(key);
    if(!output(dest) || [key isEqual:bridgeUID]){
        *fallback=YES;
        dest=builtIn();
    }
    return change(bridgeUID,dest);
}
static AudioObjectPropertyAddress syncAddress={'snlt',ANY,kAudioObjectPropertyElementMain};
static int syncDelay(UInt32 device) {
    NSData *data=readProp(device,kAudioDevicePropertyLatency,OUT);
    if(data.length!=sizeof(UInt32))return -1;
    UInt32 frames=0;
    [data getBytes:&frames length:sizeof(frames)];
    return (int)(frames/(rate/1000));
}
static BOOL adjustable(UInt32 device) {
    Boolean writable=false;
    return device && AudioObjectHasProperty(device,&syncAddress) &&
        !AudioObjectIsPropertySettable(device,&syncAddress,&writable) && writable;
}
static BOOL setDelay(UInt32 d,NSString *ms) {
    if(!validBridge(d) || !adjustable(d) || !ms.length || ms.length>4 ||
       [ms rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location!=NSNotFound)
        return NO;
    int value=ms.intValue;
    if(value<0 || value>3000)return NO;
    if(syncDelay(d)==value)return YES;
    CFNumberRef setting=CFNumberCreate(NULL,kCFNumberIntType,&value);
    if(!setting)return NO;
    OSStatus result=AudioObjectSetPropertyData(d,&syncAddress,0,NULL,sizeof(setting),&setting);
    CFRelease(setting);
    if(result)return NO;
    for(int k=0;k<80;k++){
        usleep(40000);
        if(syncDelay(d)==value)return YES;
    }
    return NO;
}
int main(int argc,char **argv) { @autoreleasepool {
    NSString *action=argc>1?@(argv[1]):@"inspect";
    NSString *key=argc>2?@(argv[2]):nil;
    UInt32 d=resolve(bridgeUID);
    NSString *old=current();
    NSString *error=@"";
    BOOL fallback=NO;
    if([action isEqual:@"inspect"] && argc<=2){}
    else if([action isEqual:@"sync"] && argc==3) {
        if(!setDelay(d,key))error=@"The driver could not apply the video sync setting.";
    } else if([action isEqual:@"prepare"] && argc==2){
        if(!prepare(d))error=@"Cannot verify the 7.1.4 device at 48 kHz.";
    } else if([action isEqual:@"select"] && argc<=3){
        if(!old.length || (key && ![old isEqual:key]))error=@"The default output changed.";
        else if(!prepare(d))error=@"Cannot prepare the 7.1.4 device at 48 kHz.";
        else if(!change(old,d) || !ready(d)){
            if(![old isEqual:bridgeUID] && shouldRestore(current()))restore(old,&fallback);
            error=@"The default output could not be verified.";
        }
    } else if([action isEqual:@"restore"] && argc==3){
        if(!restore(key,&fallback))error=@"Cannot restore the previous output.";
    } else error=@"Expected inspect, prepare, sync MS, select [UID], or restore UID.";
    NSString *now=current();
    NSDictionary *report=@{@"ok":@(!error.length),@"error":error,@"present":@(d!=0),@"ready":@(ready(d)),
        @"selected":@([now isEqual:bridgeUID]),@"output":now,@"previous":old,
        @"delayMs":@(d?syncDelay(d):-1),@"adjustable":@(adjustable(d)),@"fallback":@(fallback)};
    NSData *json=[NSJSONSerialization dataWithJSONObject:report options:0 error:nil];
    if(!json)return 3;
    fwrite(json.bytes,1,json.length,stdout);
    putchar('\n');
    return error.length?1:0;
} }
