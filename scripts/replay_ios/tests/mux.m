#import <Foundation/Foundation.h>
#include <stdatomic.h>
#include <unistd.h>
static _Atomic int64_t count,total;
static atomic_bool paused;
#include "StudioReplayMux.h"
int main(int argc,char**argv) {
 @autoreleasepool {
    NSString *video=[NSString stringWithUTF8String:argv[1]];
    NSString *audio=[NSString stringWithUTF8String:argv[2]];
    NSString *path=[NSString stringWithUTF8String:argv[3]];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH,0),^{
      while(total!=-2)usleep(100);
      paused=true;
    });
    BOOL result=combine(video,audio,path);
    printf("cancelled=%d\n",!result);
    NSFileManager *fs=NSFileManager.defaultManager;
    if(result || [fs fileExistsAtPath:path] || [fs fileExistsAtPath:[path stringByAppendingString:@".joining.mp4"]] ||
       ![fs fileExistsAtPath:video] ||
       ![fs fileExistsAtPath:audio]) return 3;
    printf("partial removed, synthetic source pair retained\n");
    paused=false;
    result=combine(video,audio,path);
    printf("retry=%d\n",result);
    if(!result||![fs fileExistsAtPath:path])return 5;
 }
}
