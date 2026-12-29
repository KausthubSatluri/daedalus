#import "CCatch.h"

NSException *_Nullable CatchException(void (NS_NOESCAPE ^_Nonnull block)(void)) {
    @try { block(); return nil; } @catch (NSException *e) { return e; }
}
