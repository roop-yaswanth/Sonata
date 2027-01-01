// Keep the selected 7.1.4 output clock running, even when music is paused.
// The worker sends only this device's authenticated output to the encoder.
#define __STDC_WANT_LIB_EXT1__ 1
#include "device.h"
#include <sys/stat.h>
#include <fcntl.h>
#include <signal.h>
#include <math.h>
#include <poll.h>
#include <errno.h>
#include <pthread.h>
#include <pthread/qos.h>

static UInt32 target;
static unsigned failure;
static OutputRequest request;
static OutputStatus status;
static volatile sig_atomic_t interrupted;
static void interrupt(int s){ interrupted=s; }

// A silent playback client supplies a continuous device clock. The paired
// driver has no input stream. Nothing is read in this real-time callback.
static OSStatus playSilence(AudioDeviceID dev,const AudioTimeStamp *now,const AudioBufferList *input,
                        const AudioTimeStamp *inputTime,AudioBufferList *output,
                        const AudioTimeStamp *outputTime,void *ctx) CA_REALTIME_API {
    if(output)for(UInt32 i=0;i<output->mNumberBuffers;i++){
        AudioBuffer *b=&output->mBuffers[i];
        if(b->mData)memset(b->mData,0,b->mDataByteSize);
    }
    return noErr;
}
static int transfer(unsigned op,Frame *dest){
    request.operation=op;
    CFDataRef qualifier=CFDataCreateWithBytesNoCopy(NULL,(const UInt8*)&request,sizeof(request),kCFAllocatorNull);
    if(!qualifier)return -1;
    CFDataRef result=NULL;
    AudioObjectPropertyAddress address={outputProperty,ANY,kAudioObjectPropertyElementMain};
    UInt32 n=sizeof(result);
    OSStatus err=AudioObjectGetPropertyData(target,&address,sizeof(qualifier),&qualifier,&n,&result);
    CFRelease(qualifier);
    if(err || n!=sizeof(result) || !result){
        fprintf(stderr,"Sonata output connection failed (%d).\n",err);
        return -1;
    }
    int count=-1;
    if(CFGetTypeID(result)==CFDataGetTypeID() && CFDataGetLength(result)>=sizeof(status)){
        size_t length=CFDataGetLength(result)-sizeof(status);
        if(length<=batchFrames*sizeof(Frame) && length%sizeof(Frame)==0 && (dest || !length)){
            const UInt8 *data=CFDataGetBytePtr(result);
            memcpy(&status,data,sizeof(status));
            if(length)memcpy(dest,data+sizeof(status),length);
            count=(int)(length/sizeof(Frame));
        }
    }
    CFRelease(result);
    return count;
}
static double seconds(void){return NSProcessInfo.processInfo.systemUptime;}
static bool selected(void){
    return target && num(SYS,kAudioHardwarePropertyDefaultOutputDevice)==target;
}
struct Health {
    uint64_t zeros,consecutive,longest;
};
static void reportHealth(uint64_t sent,const struct Health *health) {
    fprintf(stderr,"health frames=%llu zero_frames=%llu longest_zero=%llu callback_gaps=%u max_callback_gap_ms=%u lost_frames=%llu\n",
            (unsigned long long)sent,(unsigned long long)health->zeros,(unsigned long long)health->longest,
            status.late,status.longestMS,(unsigned long long)status.lost);
}
static void report(uint64_t sent, const float *peaks) {
    unsigned count=0,heights=0;
    float maxPeak=0;
    char line[1024];
    int delta=snprintf(line,sizeof(line),"levels");
    for(unsigned i=0;i<channels;i++){
        float v=peaks[i];
        if(v>.00001f){count++;if(i>=8)heights++;}
        if(v>maxPeak)maxPeak=v;
        delta+=snprintf(line+delta,sizeof(line)-delta," %.6f",v);
    }
    // The largest possible Float32 rendered with six decimal places is 46 bytes.
    fprintf(stderr,"%s\nPCM levels frames=%llu channels=%u heights=%u peak=%.6f\n",
            line,(unsigned long long)sent,count,heights,maxPeak);
}
static int streamFrames(void){
    struct Health health={0};
    double nextOutputCheck=0;
    double deadline=seconds()+5;
    bool closed=false;
    double check=0;
    uint64_t sent=0,nextReport=2*rate;
    float peaks[channels]={0};
    Frame block[batchFrames];
    fprintf(stderr,"PCM source ready at 48 kHz, 12 channels.\n");
    fprintf(stderr,"PCM gate open\n");
    while(!failure && !interrupted && seconds()<deadline) @autoreleasepool {
        if(seconds()>=nextOutputCheck){
            // Only forward the system mix during an explicit selection of this output.
            if(!selected()){fprintf(stderr,"PCM gate idle\n");return 0;}
            nextOutputCheck=seconds()+0.1;
        }
        if(seconds()>=check){
            if(!validBridge(target)){failure=3;break;}
            check=seconds()+0.5;
        }
        int received=transfer(nextOutput,block);
        if(received<0){failure=1;break;}
        if(!received){usleep(5000);continue;}
        unsigned n=(unsigned)received;
        for(unsigned i=0;i<n;i++){
            bool silent=true;
            for(unsigned c=0;c<channels;c++){
                float v=fabsf(block[i][c]);
                if(!isfinite(v)){failure=4;break;}
                if(v>peaks[c])peaks[c]=v;
                if(v!=0.0f)silent=false;
            }
            if(silent) {
                health.zeros++;
                if(++health.consecutive>health.longest)health.longest=health.consecutive;
            } else health.consecutive=0;
        }
        size_t pos=0,len=n*sizeof(Frame);
        while(!interrupted && !failure && pos<len && seconds()<deadline) {
            ssize_t k=write(STDOUT_FILENO,(char *)block+pos,len-pos);
            if(k>0){pos+=k;continue;}
            if(k<0 && errno==EINTR)continue;
            if(k<0 && errno==EAGAIN) {
                struct pollfd p={STDOUT_FILENO,POLLOUT,0};
                poll(&p,1,20);
                continue;
            }
            closed=(k<0 && errno==EPIPE);
            failure=5;
        }
        if(pos!=len)break;
        sent+=n;
        deadline=seconds()+5;
        if(sent>=nextReport){
            report(sent,peaks);
            reportHealth(sent,&health);
            memset(peaks,0,sizeof(peaks));
            nextReport+=2*rate;
        }
    }
    if(interrupted || closed)return 0;
    fprintf(stderr,"PCM stream ended unexpectedly, error %u.\n",(unsigned)failure);
    return 6;
}

int main(int argc,char **argv){ @autoreleasepool{
    if(argc!=2 || strcmp(argv[1],"--system")){
        fputs("Usage: pcm-source --system | <encoder>\n",stderr);return 1;
    }
    struct stat st;
    int flags=fcntl(STDOUT_FILENO,F_GETFL);
    if(flags<0 || fstat(STDOUT_FILENO,&st) || !S_ISFIFO(st.st_mode) ||
       fcntl(STDOUT_FILENO,F_SETFL,flags|O_NONBLOCK)){
        fputs("PCM output requires a pipe. No device opened.\n",stderr);return 1;
    }
    signal(SIGPIPE,SIG_IGN);
    // Do not stall audio indefinitely if the parent stopped draining diagnostics.
    if(!fstat(STDERR_FILENO,&st) && S_ISFIFO(st.st_mode)){
        int stderrFlags=fcntl(STDERR_FILENO,F_GETFL);
        if(stderrFlags>=0)fcntl(STDERR_FILENO,F_SETFL,stderrFlags|O_NONBLOCK);
    }
    signal(SIGINT,interrupt);signal(SIGTERM,interrupt);signal(SIGHUP,interrupt);
    for(NSNumber *n in ids(SYS,kAudioHardwarePropertyDevices,ANY)) {
        if(![label(n.unsignedIntValue,kAudioDevicePropertyDeviceUID) isEqual:bridgeUID])continue;
        if(target)return 2;
        target=n.unsignedIntValue;
    }
    if(!validBridge(target)){fputs("Sonata output-only device unavailable in 48 kHz 12-channel mode.\n",stderr);return 2;}
    if(!selected()){
        fprintf(stderr,"Select Sonos · 7.1.4 as the Mac output before using --system.\n");return 2;
    }
    if(fstat(STDIN_FILENO,&st) || !S_ISFIFO(st.st_mode) ||
       fread(request.key,1,keySize,stdin)!=keySize)return 7;
    do { request.session=arc4random(); } while(!request.session);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED,0);
    AudioDeviceIOProcID proc=NULL;
    OSStatus err=AudioDeviceCreateIOProcID(target,playSilence,NULL,&proc);
    if(err || !proc){fprintf(stderr,"IOProc creation failed (%d).\n",err);return 3;}
    int result=4;
    if(validBridge(target) && !interrupted) {
        err=AudioDeviceStart(target,proc);
        if(!err){
            if(!selected() || interrupted)result=0;
            else if(transfer(beginOutput,NULL)<0)result=7;
            else {
                result=streamFrames();
                transfer(endOutput,NULL);
            }
            memset_s(&request,sizeof(request),0,sizeof(request));
            err=AudioDeviceStop(target,proc);
        }
    }
    OSStatus teardown=AudioDeviceDestroyIOProcID(target,proc);
    if(err || teardown){fprintf(stderr,"Device status %d, teardown %d.\n",err,teardown);return 5;}
    return result;
} }
