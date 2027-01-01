#pragma once
#include "inspect.h"
#include "output.h"
static NSString *const bridgeUID=@"local.sonata.714.v1";
typedef float Frame[12];
enum { channels=12, rate=48000 };

static inline BOOL validBridge(UInt32 target) {
    if(!target || ![label(target,kAudioDevicePropertyDeviceUID) isEqual:bridgeUID] ||
       ![label(target,kAudioDevicePropertyModelUID) isEqual:@"local.sonata.model.v1"] ||
       num(target,kAudioDevicePropertyTransportType)!=kAudioDeviceTransportTypeVirtual ||
       !num(target,kAudioDevicePropertyDeviceIsAlive)) return NO;
    AudioObjectPropertyAddress input={kAudioDevicePropertyStreams,kAudioObjectPropertyScopeInput,0};
    AudioObjectPropertyAddress transport={outputProperty,ANY,0};
    UInt32 bytes=0;
    if(AudioObjectGetPropertyDataSize(target,&input,0,NULL,&bytes) || bytes!=0 ||
       !AudioObjectHasProperty(target,&transport))return NO;
    NSArray<NSNumber *> *ss=streams(target);
    if(ss.count!=1)return NO;
    UInt32 stream=ss.firstObject.unsignedIntValue;
    NSData *direction=readProp(stream,kAudioStreamPropertyDirection,ANY);
    if(direction.length!=sizeof(UInt32) || *(const UInt32*)direction.bytes!=0)return NO;
    for(NSNumber *fmt in @[@(kAudioStreamPropertyVirtualFormat),@(kAudioStreamPropertyPhysicalFormat)]) {
        NSData *raw=readProp(ss.firstObject.unsignedIntValue,fmt.unsignedIntValue,ANY);
        AudioStreamBasicDescription f;
        if(raw.length!=sizeof(f))return NO;
        [raw getBytes:&f length:sizeof(f)];
        if(f.mFormatID!=kAudioFormatLinearPCM || f.mFormatFlags!=kAudioFormatFlagsNativeFloatPacked ||
           f.mChannelsPerFrame!=channels || f.mBitsPerChannel!=32 || f.mBytesPerFrame!=sizeof(Frame) ||
           f.mSampleRate!=rate || f.mFramesPerPacket!=1 || f.mBytesPerPacket!=sizeof(Frame))return NO;
    }
    return YES;
}
