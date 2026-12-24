// SMTPClient.h - minimal SMTP client (implicit TLS on 465, STARTTLS otherwise).
#import "Common.h"

@interface SMTPClient : NSObject <NSStreamDelegate>
@property (nonatomic, strong) NSInputStream *input;
@property (nonatomic, strong) NSOutputStream *output;
@property (nonatomic, strong) NSMutableData *readBuf;
@property (nonatomic, copy) NSString *host;

- (BOOL)openHost:(NSString *)host port:(NSInteger)port implicitTLS:(BOOL)tls error:(NSString **)errOut;
- (void)disconnect;
- (NSString *)readResponseWithTimeout:(NSTimeInterval)timeout error:(NSString **)errOut;
- (BOOL)sendCommand:(NSString *)cmd expect:(NSString *)expect response:(NSString **)respOut error:(NSString **)errOut;
- (BOOL)sendRawData:(NSData *)data expect:(NSString *)expect response:(NSString **)respOut error:(NSString **)errOut;
- (BOOL)upgradeToTLS;
@end
