//
//  FFmpegController.h
//  iina
//
//  Created by lhc on 9/6/2017.
//  Copyright © 2017 lhc. All rights reserved.
//

#import <Foundation/Foundation.h>


@interface FFThumbnail: NSObject

@property(nonatomic) NSImage * _Nullable image;
@property(nonatomic) double realTime;

@end


@protocol FFmpegControllerDelegate <NSObject>

/**
 A notification being sent
 */
- (void)didUpdateThumbnails:(nullable NSArray<FFThumbnail *> *)thumbnails forFile:(nonnull NSString *)filename withProgress:(NSInteger)progress;

/**
 Did generated thumbnails for the video.
 */
- (void)didGenerateThumbnails:(nonnull NSArray<FFThumbnail *> *)thumbnails forFile:(nonnull NSString *)filename succeeded:(BOOL)succeeded;

@end


@interface FFmpegController: NSObject

@property(nonatomic, weak) id<FFmpegControllerDelegate> _Nullable delegate;

@property(nonatomic) NSInteger thumbnailCount;

/// Initializes and returns an image object with the contents of the specified URL
///
/// At this time, the normal [NSImage](https://developer.apple.com/documentation/appkit/nsimage/1519907-init)
/// initializer will fail to create an image object if the image file was encoded in [JPEG XL](https://jpeg.org/jpegxl/) format.
/// In older versions of macOS this will also occur if the image file was encoded in [WebP](https://en.wikipedia.org/wiki/WebP/)
/// format. As these are supported formats for screenshots it is desirable to have an alternative method for creating image objects that
/// supports these formats so that a screenshot preview can be displayed as is done for other screenshot formats. This method is
/// intended to be used when the normal AppKit supplied initializer is unable to create an image.
/// - Attention: This method only supports decoding JPEG XL and WebP encoded images. It is not intended to replace the normal
///       AppKit supplied initializer.
/// - Parameter url: The URL identifying the image.
/// - Returns: An initialized NSImage object or null if the method cannot create an image representation from the contents of the
///       specified URL.
+ (nullable NSImage *)createNSImageWithContentsOfURL:(nonnull NSURL *)url;

- (void)generateThumbnailForFile:(nonnull NSString *)file
                      thumbWidth:(int)thumbWidth;

/// Cancel queued and in-progress timeline preview decoding.
- (void)cancelThumbnailGeneration;

/// Read artwork from the file with the given URL.
///
/// This method will open the file and search the streams for one that contains front cover artwork. If found the image data will be read
/// from the stream and an `NSImage` will be constructed and returned.
/// - Parameter url: URL of the file to read artwork from.
/// - Returns: An initialized NSImage object containing the artwork or null if no artwork was found.
+ (nullable NSImage *)readArtworkFromURL:(nonnull NSURL *)url;

+ (nullable NSDictionary *)probeVideoInfoForFile:(nonnull NSString *)file;

/// Decode an excerpt of at most 12 seconds as 16 kHz mono float PCM for on-device matching.
/// `file` is a local path or an http(s) URL string. Excerpt reads require a seekable source.
+ (nullable NSData *)readMonoAudioFromFile:(nonnull NSString *)file
                                 startTime:(double)startTime
                                  duration:(double)duration
                        cancellationCheck:(nullable BOOL (^)(void))cancellationCheck;

@end

/// Decodes 16 kHz mono float PCM excerpts from one media source, keeping it open between reads.
/// Reusing a reader avoids reconnecting and re-reading the container header for every excerpt,
/// which matters for network streams. Not thread-safe: use one reader from one queue at a time.
@interface FFmpegAudioChunkReader: NSObject

/// `source` is a local path or an http(s) URL string. Uses FFmpeg's preferred audio stream.
- (nullable instancetype)initWithSource:(nonnull NSString *)source
                      cancellationCheck:(nullable BOOL (^)(void))cancellationCheck;

/// `audioStreamIndex` must identify the selected audio stream in `source`. Returns nil if that
/// stream is absent or not decodable.
- (nullable instancetype)initWithSource:(nonnull NSString *)source
                       audioStreamIndex:(NSInteger)audioStreamIndex
                      cancellationCheck:(nullable BOOL (^)(void))cancellationCheck;

/// Returns nil for invalid windows, durations over 12 seconds, or fewer than one second of audio.
- (nullable NSData *)readMonoAudioFrom:(double)startTime
                              duration:(double)duration
                     cancellationCheck:(nullable BOOL (^)(void))cancellationCheck;

/// Set after a seek or read error; the reader should be replaced.
@property (nonatomic, readonly) BOOL failed;

/// Set when a read's seek fails and the source does not support seeking to excerpts.
@property (nonatomic, readonly) BOOL seekUnsupported;

@end

/// Decodes one audio stream as interleaved signed 16-bit stereo PCM at 48 kHz, addressed by output
/// frame from the start of the media (the container start time, as mpv's `time-pos` uses).
/// Consecutive reads continue decoding; a read elsewhere seeks. Gaps in the stream's timestamps
/// are filled with silence and overlaps dropped, so frame N always plays at N / 48000 seconds.
/// Reads past the end of the audio return silence. Not thread-safe: use one reader from one queue.
@interface FFmpegPCMStreamReader: NSObject

@property (class, nonatomic, readonly) NSInteger sampleRate;
@property (class, nonatomic, readonly) NSInteger channelCount;

/// `source` is a local path or an http(s) URL string. `audioStreamIndex` is the FFmpeg stream
/// index of the audio track (mpv's `ff-index`). Frame 0 is the container time `mediaOrigin`, in
/// seconds; nil uses the start time the container reports, or 0. Returns nil if that stream
/// cannot be decoded.
- (nullable instancetype)initWithSource:(nonnull NSString *)source
                       audioStreamIndex:(NSInteger)audioStreamIndex
                            mediaOrigin:(nullable NSNumber *)mediaOrigin
                      cancellationCheck:(nullable BOOL (^)(void))cancellationCheck;

/// Returns exactly `frameCount` frames (4 bytes each) starting at `frame`, or nil after a seek or
/// I/O failure, a cancelled read, or a long run of undecodable audio. Isolated corrupt frames are
/// skipped and play as silence, as in mpv. `frameCount` is limited to ten seconds of audio.
- (nullable NSData *)readFramesAt:(int64_t)frame
                            count:(NSInteger)frameCount
                cancellationCheck:(nullable BOOL (^)(void))cancellationCheck;

/// Container duration in seconds, or 0 when the source does not report one.
@property (nonatomic, readonly) double duration;

/// Set after a failed or interrupted read; the reader should be replaced.
@property (nonatomic, readonly) BOOL failed;

@end
