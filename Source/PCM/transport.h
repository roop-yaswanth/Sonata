// Single producer in WriteMix, one serialized consumer on a non-I/O thread.
// Blocks carry the session that owned them at delivery time. A new selection
// can never receive queued samples from an earlier session.
#include "output.h"
#include <CommonCrypto/CommonDigest.h>
enum { blockFrames=256, slots=256 };
typedef struct {
    UInt32 session, frames;
    float pcm[blockFrames][CHANNELS];
} OutputBlock;
static struct {
    OutputBlock queue[slots];
    atomic_uint head, tail, owner;
    atomic_ullong until, lost;
    atomic_uint late, longestMS;
    // These fields are private to the single output callback.
    UInt32 session, lastFrames;
    uint64_t lastTick;
    double expected;
    Boolean timed;
} sink;
static pthread_mutex_t consumer=PTHREAD_MUTEX_INITIALIZER;
// The installer personalizes the signed copy with a public digest.
// The original app carries no user-specific credentials.
static uint8_t fingerprint[CC_SHA256_DIGEST_LENGTH];
static Boolean loadFingerprint(void) {
    CFURLRef url=CFURLCreateWithFileSystemPath(NULL,
        CFSTR("/Library/Audio/Plug-Ins/HAL/Sonata.driver"),kCFURLPOSIXPathStyle,true);
    if(!url)return false;
    CFDictionaryRef info=CFBundleCopyInfoDictionaryForURL(url);
    CFRelease(url);
    if(!info)return false;
    CFDataRef data=CFDictionaryGetValue(info,CFSTR("SonataOutputFingerprint"));
    Boolean ok=data && CFGetTypeID(data)==CFDataGetTypeID() && CFDataGetLength(data)==sizeof(fingerprint);
    if(ok)memcpy(fingerprint,CFDataGetBytePtr(data),sizeof(fingerprint));
    CFRelease(info);
    return ok;
}

static void discardOutput(void){
    // Hold consumer. The producer publishes only fully written blocks.
    unsigned head=atomic_load_explicit(&sink.head,memory_order_acquire);
    unsigned tail=atomic_load_explicit(&sink.tail,memory_order_relaxed);
    while(tail!=head){
        OutputBlock *b=&sink.queue[tail++%slots];
        memset(b->pcm,0,b->frames*sizeof(b->pcm[0]));
    }
    atomic_store_explicit(&sink.tail,tail,memory_order_release);
}
static void resetOutput(void){
    pthread_mutex_lock(&consumer);
    // A Video Sync change can temporarily stop and restart device I/O.
    // Preserve the authenticated lease, but never reuse its buffered audio.
    discardOutput();
    sink.timed=false;
    sink.lastTick=0;
    pthread_mutex_unlock(&consumer);
}
static void deliver(const void *src,UInt32 frames,const AudioTimeStamp *time) CA_REALTIME_API {
    const unsigned session=atomic_load_explicit(&sink.owner,memory_order_acquire);
    if(!session)return;
    const uint64_t now=mach_absolute_time();
    if(now>atomic_load_explicit(&sink.until,memory_order_acquire))return;
    if(sink.session!=session){
        sink.session=session;
        sink.lastTick=0;
        sink.timed=false;
    }
    if(sink.lastTick && now>sink.lastTick){
        double ms=(now-sink.lastTick)*1000.0/ticksPerSecond;
        if(ms>1.5*sink.lastFrames/48.0+2.0)sink.late++;
        unsigned rounded=ms>=UINT32_MAX ? UINT32_MAX : (unsigned)(ms+0.5);
        if(rounded>sink.longestMS)sink.longestMS=rounded;
    }
    sink.lastTick=now;
    sink.lastFrames=frames;
    if(time && (time->mFlags&kAudioTimeStampSampleTimeValid) && isfinite(time->mSampleTime)){
        double delta=time->mSampleTime-sink.expected;
        if(sink.timed && delta>=0.5 && delta<UINT32_MAX)sink.lost+=(unsigned)(delta+0.5);
        sink.expected=time->mSampleTime+frames;
        sink.timed=true;
    }else sink.timed=false;
    unsigned head=atomic_load_explicit(&sink.head,memory_order_relaxed);
    unsigned tail=atomic_load_explicit(&sink.tail,memory_order_acquire);
    if((frames+blockFrames-1)/blockFrames > slots-(head-tail)){
        sink.lost+=frames;
        return;
    }
    const float *p=src;
    while(frames){
        OutputBlock *b=&sink.queue[head++%slots];
        b->session=session;
        b->frames=frames>blockFrames ? blockFrames : frames;
        memcpy(b->pcm,p,b->frames*sizeof(b->pcm[0]));
        p+=b->frames*CHANNELS;
        frames-=b->frames;
    }
    atomic_store_explicit(&sink.head,head,memory_order_release);
}

// The HAL marshals CFData qualifiers. Verify the companion on every request.
// This path runs on the property service thread, never the real-time thread.
static OSStatus outputData(UInt32 qSize,const void *q,UInt32 cap,UInt32 *written,void *out){
    if(!out || !written || cap<sizeof(CFDataRef))return SIZE_ERR;
    *written=0;
    if(!q || qSize!=sizeof(CFDataRef))return INVALID;
    CFDataRef qualifier;
    memcpy(&qualifier,q,sizeof(qualifier));
    if(!qualifier || CFGetTypeID(qualifier)!=CFDataGetTypeID() ||
       CFDataGetLength(qualifier)!=sizeof(OutputRequest))return INVALID;
    OutputRequest req;
    memcpy(&req,CFDataGetBytePtr(qualifier),sizeof(req));
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(req.key,sizeof(req.key),digest);
    memset_s(req.key,sizeof(req.key),0,sizeof(req.key));
    if(memcmp(digest,fingerprint,sizeof(digest)) || !req.session ||
       req.operation<beginOutput || req.operation>endOutput)return INVALID;
    pthread_mutex_lock(&consumer);
    const uint64_t now=mach_absolute_time();
    if(req.operation==beginOutput) {
        sink.owner=0;
        discardOutput();
        sink.lost=0; sink.late=0; sink.longestMS=0;
        sink.until=now+(uint64_t)ticksPerSecond;
        sink.owner=req.session;
    }else if(sink.owner!=req.session || now>sink.until) {
        pthread_mutex_unlock(&consumer);
        return INVALID;
    }else if(req.operation==endOutput) {
        sink.owner=0;
        sink.until=0;
        discardOutput();
    }else sink.until=now+(uint64_t)ticksPerSecond;
    const OutputStatus status={sink.lost,sink.late,sink.longestMS};
    CFMutableDataRef packet=CFDataCreateMutable(NULL,sizeof(status)+batchFrames*CHANNELS*sizeof(float));
    if(!packet){pthread_mutex_unlock(&consumer);return INVALID;}
    CFDataAppendBytes(packet,(const UInt8*)&status,sizeof(status));
    if(req.operation==nextOutput){
        unsigned head=atomic_load_explicit(&sink.head,memory_order_acquire);
        unsigned tail=atomic_load_explicit(&sink.tail,memory_order_relaxed);
        unsigned space=batchFrames;
        while(tail!=head){
            OutputBlock *b=&sink.queue[tail%slots];
            if(b->session==req.session){
                if(b->frames>space)break;
                CFDataAppendBytes(packet,(const UInt8*)b->pcm,b->frames*sizeof(b->pcm[0]));
                space-=b->frames;
            }
            memset(b->pcm,0,b->frames*sizeof(b->pcm[0]));
            tail++;
        }
        atomic_store_explicit(&sink.tail,tail,memory_order_release);
    }
    pthread_mutex_unlock(&consumer);
    memcpy(out,&packet,sizeof(packet));
    *written=sizeof(packet);
    return noErr;
}
