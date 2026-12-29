#import <Foundation/Foundation.h>

/// Runs `block`. An Objective-C exception in it, which Swift can't catch and which would end the app, is returned instead. nil: none.
NSException *_Nullable CatchException(void (NS_NOESCAPE ^_Nonnull block)(void));
