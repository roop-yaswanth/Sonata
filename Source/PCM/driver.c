#define __STDC_WANT_LIB_EXT1__ 1
// Output-only 7.1.4 speaker. No microphone, network or file I/O in the driver.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <mach/mach_time.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <string.h>
#include <stdint.h>
#include <math.h>

typedef AudioServerPlugInDriverRef Ref;
typedef AudioObjectPropertyAddress Addr;
typedef AudioStreamBasicDescription Format;
typedef const AudioServerPlugInIOCycleInfo *Cycle;
typedef const AudioServerPlugInClientInfo *Client;
enum { PLUGIN=1, DEVICE=2, STREAM=3, LEVEL=4, MUTE=5, PERIOD=16384 };
#define UID CFSTR("local.sonata.714.v1")
#define BID CFSTR("local.sonata.driver")
#define PCM(rate) {rate,kAudioFormatLinearPCM,kAudioFormatFlagsNativeFloatPacked,48,1,48,12,32,0}
static const Format formats[]={PCM(48000)};
static const UInt32 labels714[12]={1,2,3,4,5,6,33,34,13,15,52,54};
enum { CHANNELS=12 };
#include "output.h"
enum { NFORMATS=sizeof(formats)/sizeof(formats[0]) };
static const AudioValueRange rates[]={{48000,48000}};
static const UInt32 controls[]={LEVEL,MUTE};
static const UInt32 classes[]={0,kAudioPlugInClassID,kAudioDeviceClassID,kAudioStreamClassID,
    kAudioVolumeControlClassID,kAudioMuteControlClassID};
// Mirror the room's hardware setting in one-percent steps. Sonata synchronizes
// these controls with the speaker. No gain is applied to the output samples.
static atomic_uint volumePercent=10, muted=0;

// The app supplies the measured time from this output to the speaker in ms.
// The HAL adds device and stream latencies, so publish it on the output device only.
enum { LATENCY_MS='snlt', DEFAULT_MS=1150, MAX_MS=3000, FRAMES_PER_MS=48 };
static const AudioServerPlugInCustomPropertyInfo customInfo[]={{
    LATENCY_MS, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
    kAudioServerPlugInCustomPropertyDataTypeNone
},{
    outputProperty, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
    kAudioServerPlugInCustomPropertyDataTypeCFPropertyList
}};
static atomic_uint latencyMS=DEFAULT_MS;
static pthread_mutex_t configLock=PTHREAD_MUTEX_INITIALIZER;
static UInt32 requestedMS=DEFAULT_MS, configSequence=0;
static UInt64 pendingAction;
static AudioServerPlugInDriverInterface table;
static AudioServerPlugInDriverInterface *interface=&table;
static AudioServerPlugInHostRef host;
static atomic_uint refCount=1, running=0, active=1;
static atomic_uint_fast64_t origin=0, generation=1;
static pthread_mutex_t lifecycle=PTHREAD_MUTEX_INITIALIZER;
static double ticksPerSecond;
_Static_assert(ATOMIC_LLONG_LOCK_FREE==2 && ATOMIC_INT_LOCK_FREE==2,"Need lock-free counters");
#define BAD kAudioHardwareBadObjectError
#define SIZE_ERR kAudioHardwareBadPropertySizeError
#define UNKNOWN kAudioHardwareUnknownPropertyError
#define INVALID kAudioHardwareIllegalOperationError
#define CHECK_DEVICE if(r!=&interface || obj!=DEVICE)return BAD

#include "transport.h"

__attribute__((visibility("default")))
void *SonataFactory(CFAllocatorRef allocator, CFUUIDRef kind) {
    return (kind && CFEqual(kind,kAudioServerPlugInTypeUUID)) ? &interface : NULL;
}
static ULONG retainDriver(void *r) {
    if(r!=&interface)return 0;
    return atomic_fetch_add(&refCount,1)+1;
}
static ULONG releaseDriver(void *r) {
    if(r!=&interface)return 0;
    unsigned n=refCount;
    while(n && !atomic_compare_exchange_weak(&refCount,&n,n-1)){}
    return n ? n-1 : 0;
}
static HRESULT query(void *r,REFIID uuid,LPVOID *out){
    if(!out)return E_POINTER;
    *out=NULL;
    if(r!=&interface)return E_NOINTERFACE;
    CFUUIDRef u=CFUUIDCreateFromUUIDBytes(NULL,uuid);
    if(!u)return E_NOINTERFACE;
    Boolean match=CFEqual(u,IUnknownUUID) || CFEqual(u,kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(u);
    if(!match)return E_NOINTERFACE;
    retainDriver(r); *out=r; return S_OK;
}
static OSStatus initialize(Ref r,AudioServerPlugInHostRef h) {
    if(r!=&interface || !h || !loadFingerprint())return INVALID;
    mach_timebase_info_data_t info={0};
    if(mach_timebase_info(&info)!=KERN_SUCCESS || !info.numer)return INVALID;
    ticksPerSecond=1e9*(double)info.denom/info.numer;
    host=h;
    origin=mach_absolute_time();
    return 0;
}
static OSStatus create(Ref r, CFDictionaryRef d, Client c, AudioObjectID *out) {
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus destroy(Ref r,AudioObjectID obj){return kAudioHardwareUnsupportedOperationError;}
static OSStatus client(Ref r,AudioObjectID obj,Client c){CHECK_DEVICE;return 0;}
// The host owns the I/O stop/restart boundary for presentation latency. Keep
// one request outstanding and coalesce further edits until the host replies.
static OSStatus finishLatency(UInt64 action, Boolean commit) {
    pthread_mutex_lock(&configLock);
    if(!action || action!=pendingAction){
        pthread_mutex_unlock(&configLock);
        return INVALID;
    }
    if(commit)atomic_store(&latencyMS,requestedMS);
    pendingAction=0;
    pthread_mutex_unlock(&configLock);
    return 0;
}
static OSStatus perform(Ref r,AudioObjectID obj,UInt64 action,void *data) {
    CHECK_DEVICE;
    return finishLatency(action,true);
}
static OSStatus abortChange(Ref r,AudioObjectID obj,UInt64 action,void *data) {
    CHECK_DEVICE;
    return finishLatency(action,false);
}

static OSStatus requestLatency(UInt32 n,const void *data) {
    if(n!=sizeof(CFNumberRef))return SIZE_ERR;
    CFNumberRef value;
    memcpy(&value,data,sizeof(value));
    SInt64 ms;
    if(!value || CFGetTypeID(value)!=CFNumberGetTypeID() || CFNumberIsFloatType(value) ||
       !CFNumberGetValue(value,kCFNumberSInt64Type,&ms) || ms<0 || ms>MAX_MS ||
       !host->RequestDeviceConfigurationChange)return INVALID;
    pthread_mutex_lock(&configLock);
    requestedMS=(UInt32)ms;
    if(!pendingAction && requestedMS!=atomic_load(&latencyMS)){
        const UInt64 action=((UInt64)LATENCY_MS<<32) | ++configSequence;
        const AudioServerPlugInHostRef h=host;
        pendingAction=action;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
            if(h->RequestDeviceConfigurationChange(h,DEVICE,action,NULL))
                finishLatency(action,false);
        });
    }
    pthread_mutex_unlock(&configLock);
    return 0;
}

static OSStatus copyValue(UInt32 cap,UInt32 *written,void *out,const void *src,UInt32 bytes,UInt32 unit,Boolean sizing){
    if(!written)return INVALID;
    *written=0;
    if(sizing){*written=bytes;return 0;}
    if(bytes>cap) {
        if(!unit)return SIZE_ERR;
        bytes=(cap/unit)*unit;
    }
    if(bytes && (!out || !src))return INVALID;
    if(bytes)memcpy(out,src,bytes);
    *written=bytes;
    return 0;
}
#define VALUE(ptr,bytes,unit) return copyValue(cap,written,out,ptr,bytes,unit,sizing)
#define NUMBER(n) do{UInt32 v=(n); VALUE(&v,sizeof(v),0);}while(0)
#define STRING(x) do{CFStringRef s=(x); if(!sizing && cap>=sizeof(s) && out)CFRetain(s); VALUE(&s,sizeof(s),0);}while(0)
#define EMPTY VALUE(NULL,0,0)
#define SINGLE(n) do{UInt32 v=(n); VALUE(&v,sizeof(v),sizeof(v));}while(0)

static AudioClassID baseClass(AudioObjectID obj) {
    if(obj==LEVEL)return kAudioLevelControlClassID;
    if(obj==MUTE)return kAudioBooleanControlClassID;
    return kAudioObjectClassID;
}

// A qualifier on OwnedObjects selects an array of acceptable classes, including bases.
static Boolean matchesClass(AudioObjectID obj,UInt32 n,const void *q){
    if(!n)return true;
    for(UInt32 i=0;i<n;i+=sizeof(AudioClassID)){
        AudioClassID c;
        memcpy(&c,(const char*)q+i,sizeof(c));
        if(c==kAudioObjectClassID || c==classes[obj] || c==baseClass(obj) ||
           (c==kAudioControlClassID && obj>=LEVEL))return true;
    }
    return false;
}

// A nominal decibel scale is required by HAL level controls. This is a
// presentation conversion only, not an acoustic calibration of a Sonos room.
static const AudioValueRange decibels={-60,0};
static Float32 clampScalar(Float32 v) { return fmaxf(0,fminf(v,1)); }
static Float32 asDecibels(Float32 v) {
    return decibels.mMinimum + clampScalar(v)*(decibels.mMaximum-decibels.mMinimum);
}
static Float32 asScalar(Float32 db) {
    return clampScalar((db-decibels.mMinimum)/(decibels.mMaximum-decibels.mMinimum));
}

static OSStatus property(Ref r,AudioObjectID obj,const Addr *a,UInt32 qSize,const void *q,
                         UInt32 cap,UInt32 *written,void *out,Boolean sizing) {
    if(r!=&interface || obj<PLUGIN || obj>MUTE)return BAD;
    if(!a || !written)return INVALID;
    *written=0;
    if(a->mElement!=kAudioObjectPropertyElementMain)return UNKNOWN;
    Boolean input=a->mScope==kAudioObjectPropertyScopeInput;
    if(input && obj!=DEVICE)return UNKNOWN;
    if(a->mScope==kAudioObjectPropertyScopePlayThrough)return UNKNOWN;
    const Format *f=&formats[0];
    switch(a->mSelector){
        case kAudioObjectPropertyBaseClass: NUMBER(baseClass(obj));
        case kAudioObjectPropertyClass: NUMBER(classes[obj]);
        case kAudioObjectPropertyOwner: NUMBER(obj>=STREAM ? DEVICE : obj-1);
        case kAudioObjectPropertyManufacturer: STRING(CFSTR("Sonata"));
        case kAudioObjectPropertyName:
            if(obj==PLUGIN)STRING(CFSTR("Sonata"));
            if(obj==DEVICE)STRING(CFSTR("Sonos · 7.1.4"));
            if(obj==LEVEL)STRING(CFSTR("Sonos speaker volume"));
            if(obj==MUTE)STRING(CFSTR("Sonos speaker mute"));
            STRING(CFSTR("Sonata output"));
        case kAudioObjectPropertyOwnedObjects:{
            if(obj>=STREAM)EMPTY;
            if(qSize && (!q || qSize%sizeof(AudioClassID)))return SIZE_ERR;
            if(obj==PLUGIN) {
                if(matchesClass(DEVICE,qSize,q))SINGLE(DEVICE);
                EMPTY;
            }
            if(input)EMPTY;
            UInt32 ids[3],count=0;
            for(AudioObjectID i=STREAM;i<=MUTE;i++){
                if(matchesClass(i,qSize,q))ids[count++]=i;
            }
            VALUE(ids,sizeof(*ids)*count,sizeof(*ids));
        }
        case kAudioObjectPropertyCustomPropertyInfoList:
            if(obj==DEVICE && a->mScope==kAudioObjectPropertyScopeGlobal)
                VALUE(customInfo,sizeof(customInfo),sizeof(customInfo[0]));
            EMPTY;
    }
    if(obj==PLUGIN) switch(a->mSelector){
        case kAudioPlugInPropertyBundleID: STRING(BID);
        case kAudioPlugInPropertyDeviceList: SINGLE(DEVICE);
        case kAudioPlugInPropertyResourceBundle: STRING(CFSTR(""));
        case kAudioPlugInPropertyBoxList: case kAudioPlugInPropertyClockDeviceList: EMPTY;
        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyTranslateUIDToClockDevice: NUMBER(kAudioObjectUnknown);
        case kAudioPlugInPropertyTranslateUIDToDevice:{
            if(sizing)NUMBER(0);
            if(!q || qSize!=sizeof(CFStringRef))return SIZE_ERR;
            CFStringRef uid=NULL;
            memcpy(&uid,q,sizeof(uid));
            NUMBER(uid && CFEqual(uid,UID) ? DEVICE : kAudioObjectUnknown);
        }
    }
    if(obj==DEVICE) switch(a->mSelector){
        case outputProperty:
            if(a->mScope!=kAudioObjectPropertyScopeGlobal)return UNKNOWN;
            if(sizing){*written=sizeof(CFDataRef);return noErr;}
            return outputData(qSize,q,cap,written,out);
        case LATENCY_MS:{
            if(a->mScope!=kAudioObjectPropertyScopeGlobal)return UNKNOWN;
            if(qSize)return SIZE_ERR;
            CFNumberRef number=NULL;
            if(!sizing){
                if(cap<sizeof(number) || !out)return SIZE_ERR;
                SInt32 ms=(SInt32)atomic_load(&latencyMS);
                number=CFNumberCreate(NULL,kCFNumberSInt32Type,&ms);
                if(!number)return INVALID;
            }
            VALUE(&number,sizeof(number),0);
        }
        case kAudioDevicePropertyLatency:
            NUMBER(a->mScope==kAudioObjectPropertyScopeOutput ? atomic_load(&latencyMS)*FRAMES_PER_MS : 0);
        case kAudioDevicePropertyDeviceUID: STRING(UID);
        case kAudioDevicePropertyModelUID: STRING(CFSTR("local.sonata.model.v1"));
        case kAudioDevicePropertyTransportType: NUMBER(kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: SINGLE(DEVICE);
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyWantsControlsRestored:
        case kAudioDevicePropertyWantsStreamFormatsRestored:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: NUMBER(0);
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyClockIsStable: NUMBER(1);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: NUMBER(!input);
        case kAudioDevicePropertyDeviceIsRunning: NUMBER(running!=0);
        case kAudioDevicePropertyStreams:
            if(input)EMPTY;
            SINGLE(STREAM);
        case kAudioObjectPropertyControlList:
            if(input)EMPTY;
            VALUE(controls,sizeof(controls),sizeof(*controls));
        case kAudioDevicePropertyNominalSampleRate: VALUE(&f->mSampleRate,sizeof(Float64),0);
        case kAudioDevicePropertyAvailableNominalSampleRates: VALUE(rates,sizeof(rates),sizeof(*rates));
        case kAudioDevicePropertyClockAlgorithm: NUMBER(kAudioDeviceClockAlgorithmRaw);
        case kAudioDevicePropertyZeroTimeStampPeriod: NUMBER(PERIOD);
        case kAudioDevicePropertyPreferredChannelsForStereo:{
            if(input)return UNKNOWN;
            UInt32 channels[]={1,2}; VALUE(channels,sizeof(channels),0);
        }
        case kAudioDevicePropertyPreferredChannelLayout:{
            if(input)return UNKNOWN;
            // Use explicit channel assignments matching Apple's native 7.1.4 layout.
            struct {
                AudioChannelLayoutTag tag;
                AudioChannelBitmap bitmap;
                UInt32 count;
                AudioChannelDescription channels[12];
            } layout={.tag=kAudioChannelLayoutTag_UseChannelDescriptions,.count=12};
            _Static_assert(offsetof(AudioChannelLayout,mChannelDescriptions)==12,"layout header");
            for(unsigned i=0;i<12;i++)layout.channels[i].mChannelLabel=labels714[i];
            VALUE(&layout,sizeof(layout),0);
        }
    }
    if(obj==LEVEL || obj==MUTE) {
        if(a->mSelector==kAudioControlPropertyScope)NUMBER(kAudioObjectPropertyScopeOutput);
        if(a->mSelector==kAudioControlPropertyElement)NUMBER(kAudioObjectPropertyElementMain);
        if(obj==MUTE) {
            if(a->mSelector==kAudioBooleanControlPropertyValue)NUMBER(atomic_load(&muted));
            return UNKNOWN;
        }
        Float32 value=atomic_load(&volumePercent)/100.0f;
        switch(a->mSelector) {
            case kAudioLevelControlPropertyScalarValue: break;
            case kAudioLevelControlPropertyDecibelValue: value=asDecibels(value);break;
            case kAudioLevelControlPropertyDecibelRange: VALUE(&decibels,sizeof(decibels),0);
            case kAudioLevelControlPropertyConvertScalarToDecibels:
            case kAudioLevelControlPropertyConvertDecibelsToScalar:
                if(!sizing){
                    if(!out || cap<sizeof(value))return SIZE_ERR;
                    memcpy(&value,out,sizeof(value));
                    if(!isfinite(value))return INVALID;
                    value=(a->mSelector==kAudioLevelControlPropertyConvertScalarToDecibels)
                        ? asDecibels(value) : asScalar(value);
                }
                break;
            default: return UNKNOWN;
        }
        VALUE(&value,sizeof(value),0);
    }
    if(obj==STREAM) switch(a->mSelector){
        case kAudioStreamPropertyIsActive: NUMBER(active);
        case kAudioStreamPropertyDirection: NUMBER(0);
        case kAudioStreamPropertyLatency: NUMBER(0);
        case kAudioStreamPropertyTerminalType: NUMBER(kAudioStreamTerminalTypeSpeaker);
        case kAudioStreamPropertyStartingChannel: NUMBER(1);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: VALUE(f,sizeof(*f),0);
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:{
            AudioStreamRangedDescription list[NFORMATS]={0};
            for(unsigned i=0;i<NFORMATS;i++){
                list[i].mFormat=formats[i];
                list[i].mSampleRateRange=(AudioValueRange){formats[i].mSampleRate,formats[i].mSampleRate};
            }
            VALUE(list,sizeof(list),sizeof(*list));
        }
    }
    return UNKNOWN;
}
static Boolean has(Ref r,AudioObjectID obj,pid_t pid,const Addr *a){
    UInt32 size;
    return property(r,obj,a,0,NULL,0,&size,NULL,true)==0;
}
static OSStatus sizeOf(Ref r,AudioObjectID obj,pid_t pid,const Addr *a,UInt32 qSize,const void *q,UInt32 *n){
    return property(r,obj,a,qSize,q,0,n,NULL,true);
}
static OSStatus get(Ref r,AudioObjectID obj,pid_t pid,const Addr *a,UInt32 qSize,const void *q,UInt32 cap,UInt32 *n,void *out){
    return property(r,obj,a,qSize,q,cap,n,out,false);
}
static OSStatus settable(Ref r,AudioObjectID obj,pid_t pid,const Addr *a,Boolean *answer) {
    if(!a || !answer)return INVALID;
    if(!has(r,obj,pid,a))return UNKNOWN;
    *answer=(obj==DEVICE && (a->mSelector==kAudioDevicePropertyNominalSampleRate ||
                             a->mSelector==LATENCY_MS)) ||
            (obj==LEVEL && (a->mSelector==kAudioLevelControlPropertyScalarValue ||
                             a->mSelector==kAudioLevelControlPropertyDecibelValue)) ||
            (obj==MUTE && a->mSelector==kAudioBooleanControlPropertyValue) ||
            (obj==STREAM && (a->mSelector==kAudioStreamPropertyVirtualFormat ||
                  a->mSelector==kAudioStreamPropertyPhysicalFormat || a->mSelector==kAudioStreamPropertyIsActive));
    return 0;
}
static OSStatus set(Ref r,AudioObjectID obj,pid_t pid,const Addr *a,UInt32 qSize,const void *q,UInt32 n,const void *data){
    Boolean allow=false;
    OSStatus err=settable(r,obj,pid,a,&allow);
    if(err)return err;
    if(!allow || !host || !data)return INVALID;
    if(obj==DEVICE && a->mSelector==LATENCY_MS)
        return qSize ? SIZE_ERR : requestLatency(n,data);
    if(obj==LEVEL) {
        Float32 v;
        if(n!=sizeof(v))return SIZE_ERR;
        memcpy(&v,data,sizeof(v));
        if(!isfinite(v))return INVALID;
        if(a->mSelector==kAudioLevelControlPropertyDecibelValue)v=asScalar(v);
        UInt32 level=(UInt32)lroundf(clampScalar(v)*100.0f);
        if(atomic_exchange(&volumePercent,level)!=level) {
            const Addr notify[]={
               {kAudioLevelControlPropertyScalarValue,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain},
               {kAudioLevelControlPropertyDecibelValue,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain}
            };
            host->PropertiesChanged(host,obj,2,notify);
        }
    } else if(obj==MUTE) {
        UInt32 v;
        if(n!=sizeof(v))return SIZE_ERR;
        memcpy(&v,data,sizeof(v));
        if(atomic_exchange(&muted,!!v)!=!!v){
            const Addr notify={kAudioBooleanControlPropertyValue,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
            host->PropertiesChanged(host,obj,1,&notify);
        }
    } else if(obj==DEVICE) {
        if(n!=sizeof(Float64))return SIZE_ERR;
        Float64 rate;
        memcpy(&rate,data,n);
        if(rate!=formats[0].mSampleRate)return kAudioDeviceUnsupportedFormatError;
    } else if(a->mSelector==kAudioStreamPropertyIsActive) {
        if(n!=sizeof(UInt32))return SIZE_ERR;
        UInt32 v;
        memcpy(&v,data,n);
        if(atomic_exchange(&active,!!v)!=!!v)host->PropertiesChanged(host,obj,1,a);
    } else {
        if(n!=sizeof(Format))return SIZE_ERR;
        Format f;
        memcpy(&f,data,n);
        f.mReserved=0;
        if(memcmp(&f,&formats[0],sizeof(f)))return kAudioDeviceUnsupportedFormatError;
    }
    return 0;
}

static OSStatus start(Ref r,AudioObjectID obj,UInt32 clientID) {
    CHECK_DEVICE;
    pthread_mutex_lock(&lifecycle);
    if(!running){
        origin=mach_absolute_time();
        generation++;
    }
    running++;
    pthread_mutex_unlock(&lifecycle);
    return 0;
}
static OSStatus stop(Ref r,AudioObjectID obj,UInt32 clientID) {
    CHECK_DEVICE;
    pthread_mutex_lock(&lifecycle);
    if(!running){pthread_mutex_unlock(&lifecycle);return INVALID;}
    if(--running==0)resetOutput();
    pthread_mutex_unlock(&lifecycle);
    return 0;
}
static OSStatus stamp(Ref r,AudioObjectID obj,UInt32 clientID,Float64 *sample,UInt64 *time,UInt64 *seed) CA_REALTIME_API {
    CHECK_DEVICE;
    if(!time || !sample || !seed || !ticksPerSecond)return INVALID;
    const UInt64 base=origin,now=mach_absolute_time();
    const double periodTicks=ticksPerSecond*PERIOD/formats[0].mSampleRate;
    const UInt64 periods=(UInt64)((now-base)/periodTicks);
    *sample=(double)periods*PERIOD;
    *time=base+(UInt64)(periods*periodTicks);
    *seed=generation;
    return 0;
}
static OSStatus will(Ref r,AudioObjectID obj,UInt32 clientID,UInt32 op,Boolean *yes,Boolean *inPlace){
    CHECK_DEVICE;
    if(!yes || !inPlace)return INVALID;
    *yes=op==kAudioServerPlugInIOOperationWriteMix;
    *inPlace=true;
    return 0;
}
static OSStatus bracket(Ref r,AudioObjectID obj,UInt32 clientID,UInt32 op,UInt32 frames,Cycle cycle) CA_REALTIME_API {
    CHECK_DEVICE;
    return 0;
}
static OSStatus writeMix(Ref r,AudioObjectID obj,AudioObjectID stream,UInt32 clientID,UInt32 op,UInt32 frames,Cycle cycle,void *mainBuffer,void *secondBuffer) CA_REALTIME_API {
    CHECK_DEVICE;
    if(op!=kAudioServerPlugInIOOperationWriteMix)return kAudioHardwareUnsupportedOperationError;
    if(stream!=STREAM)return BAD;
    if(!mainBuffer || frames>PERIOD)return INVALID;
    if(frames && active)deliver(mainBuffer,frames,cycle ? &cycle->mOutputTime : NULL);
    return 0;
}
static AudioServerPlugInDriverInterface table={
    NULL, query, retainDriver, releaseDriver, initialize, create,destroy,client,client,
    perform,abortChange,has,settable,sizeOf,get,set,start,stop,stamp,will,bracket,writeMix,bracket
};
