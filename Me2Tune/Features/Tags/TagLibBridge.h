#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
// TagLib objects stay local to each synchronous call.
@interface MTTagLibBridge : NSObject
+ (nullable NSDictionary *)readURL:(NSURL *)url error:(NSError **)error;
+ (nullable NSDictionary<NSString *, NSString *> *)mp3FallbackFields:(NSURL *)url error:(NSError **)error;
+ (BOOL)writeURL:(NSURL *)url fields:(NSDictionary<NSString *, NSString *> *)fields
    artworkChanged:(BOOL)artworkChanged artwork:(nullable NSData *)artwork error:(NSError **)error;
@end
NS_ASSUME_NONNULL_END
