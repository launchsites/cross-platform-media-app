#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>

// The Dart worker calls this synchronously. Export is cancellable and publishes
// a completed local movie with a same-directory rename only after reinspection.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static AVAssetTrack *verifiedTrack(AVAsset *asset, AVMediaType type, FourCharCode codec) {
    NSArray *tracks=[asset tracksWithMediaType:type];
    if (tracks.count!=1) return nil;
    AVAssetTrack *track=tracks.firstObject;
    if (track.formatDescriptions.count!=1) return nil;
    CMFormatDescriptionRef fmt=(__bridge CMFormatDescriptionRef)track.formatDescriptions.firstObject;
    if (CMFormatDescriptionGetMediaSubType(fmt)!=codec ||
        !CMTIME_IS_NUMERIC(track.timeRange.duration) || CMTimeGetSeconds(track.timeRange.duration)<=0) return nil;
    return track;
}

static bool combine(NSString *videoPath, NSString *audioPath, NSString *destination) {
    NSFileManager *fs=NSFileManager.defaultManager;
    if (paused || [fs fileExistsAtPath:destination]) return false;
    NSURL *video=[NSURL fileURLWithPath:videoPath], *audio=[NSURL fileURLWithPath:audioPath];
    AVURLAsset *movie=[AVURLAsset URLAssetWithURL:video options:nil];
    AVURLAsset *sound=[AVURLAsset URLAssetWithURL:audio options:nil];
    AVAssetTrack *v=verifiedTrack(movie, AVMediaTypeVideo,kCMVideoCodecType_H264);
    AVAssetTrack *a=verifiedTrack(sound, AVMediaTypeAudio,kAudioFormatMPEG4AAC);
    if (!v || !a || movie.tracks.count!=1 || sound.tracks.count!=1) return false;
    Float64 seconds=CMTimeGetSeconds(v.timeRange.duration);
    if (fabs(seconds-CMTimeGetSeconds(a.timeRange.duration))>0.5) return false;
    AVMutableComposition *timeline=[AVMutableComposition composition];
    for (AVAssetTrack *source in @[v,a]) {
        AVMutableCompositionTrack *target=[timeline addMutableTrackWithMediaType:source.mediaType
                                                     preferredTrackID:kCMPersistentTrackID_Invalid];
        if (![target insertTimeRange:source.timeRange ofTrack:source atTime:kCMTimeZero error:NULL]) return false;
        if (source==v) target.preferredTransform=source.preferredTransform;
    }
    AVAssetExportSession *job=[[AVAssetExportSession alloc] initWithAsset:timeline presetName:AVAssetExportPresetPassthrough];
    if (!job || ![job.supportedFileTypes containsObject:AVFileTypeMPEG4] || paused) return false;
    NSURL *temporary=[NSURL fileURLWithPath:[destination stringByAppendingString:@".joining.mp4"]];
    if ([fs fileExistsAtPath:temporary.path] && ![fs removeItemAtURL:temporary error:NULL]) return false;
    job.outputURL=temporary;
    job.outputFileType=AVFileTypeMPEG4;
    job.shouldOptimizeForNetworkUse=YES;
    dispatch_semaphore_t completed=dispatch_semaphore_create(0);
    total=-2;
    count=0;
    [job exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(completed); }];
    while(dispatch_semaphore_wait(completed,dispatch_time(DISPATCH_TIME_NOW,100*NSEC_PER_MSEC))!=0){
        if(paused) [job cancelExport];
        count=(int64_t)(job.progress*1000);
    }
    if (!paused && job.status==AVAssetExportSessionStatusCompleted) {
        AVURLAsset *final=[AVURLAsset URLAssetWithURL:temporary options:nil];
        AVAssetTrack *picture=verifiedTrack(final,AVMediaTypeVideo,kCMVideoCodecType_H264);
        AVAssetTrack *voice=verifiedTrack(final,AVMediaTypeAudio,kAudioFormatMPEG4AAC);
        if (picture && voice && fabs(seconds-CMTimeGetSeconds(picture.timeRange.duration))<0.1 &&
            fabs(CMTimeGetSeconds(a.timeRange.duration)-CMTimeGetSeconds(voice.timeRange.duration))<0.1 &&
            !paused && [fs moveItemAtPath:temporary.path toPath:destination error:NULL]) {
            // Private generated downloads. The original remote replay is untouched.
            [fs removeItemAtURL:video error:NULL];
            [fs removeItemAtURL:audio error:NULL];
            return true;
        }
    }
    [fs removeItemAtURL:temporary error:NULL];
    return false;
}
#pragma clang diagnostic pop
