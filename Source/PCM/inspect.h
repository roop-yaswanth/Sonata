// Minimal Core Audio property readers for the local bridge helpers.
#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#include <unistd.h>

#define SYS kAudioObjectSystemObject
#define OUT kAudioObjectPropertyScopeOutput
#define ANY kAudioObjectPropertyScopeGlobal

static inline NSData *readProp(UInt32 d, UInt32 selector, UInt32 scope) {
    AudioObjectPropertyAddress p = {selector, scope, kAudioObjectPropertyElementMain};
    UInt32 n = 0;
    if (!d || AudioObjectGetPropertyDataSize(d,&p,0,NULL,&n) || !n || n > (1U<<20)) return nil;
    NSMutableData *v = [NSMutableData dataWithLength:n];
    if (AudioObjectGetPropertyData(d,&p,0,NULL,&n,v.mutableBytes) || n>v.length) return nil;
    v.length = n;
    return v;
}

static inline UInt32 num(UInt32 d, UInt32 selector) {
    UInt32 result = 0;
    NSData *v = readProp(d,selector,ANY);
    if (v.length==sizeof(result)) [v getBytes:&result length:sizeof(result)];
    return result;
}

static inline NSString *label(UInt32 d, UInt32 selector) {
    AudioObjectPropertyAddress p = {selector,ANY,kAudioObjectPropertyElementMain};
    CFStringRef value = NULL;
    UInt32 n = sizeof(value);
    if (!d || AudioObjectGetPropertyData(d,&p,0,NULL,&n,&value) || !value || n!=sizeof(value)) return nil;
    return CFBridgingRelease(value);
}

static inline NSArray<NSNumber *> *ids(UInt32 d, UInt32 selector, UInt32 scope) {
    NSData *v=readProp(d,selector,scope);
    if (!v || v.length%sizeof(UInt32)) return @[];
    NSMutableArray *result=[NSMutableArray array];
    const UInt32 *values=v.bytes;
    for (NSUInteger i=0;i<v.length/sizeof(UInt32);i++) [result addObject:@(values[i])];
    return result;
}

static inline NSArray<NSNumber *> *streams(UInt32 d) { return ids(d,kAudioDevicePropertyStreams,OUT); }

static inline NSString *desc(AudioStreamBasicDescription f) {
    return [NSString stringWithFormat:@"%s %.0f Hz %u channels %u bits",
            f.mFormatID==kAudioFormatLinearPCM?"PCM":"unknown",f.mSampleRate,
            f.mChannelsPerFrame,f.mBitsPerChannel];
}
