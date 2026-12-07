//
//  Use this file to import your target's public headers that you would like to
//  expose to Swift.
//

#import <Foundation/Foundation.h>
#import <InputMethodKit/InputMethodKit.h>
#import <rime_api_stdbool.h>
#import <rime/key_table.h>
#import "../nova-ui/include/nova_ui.h"
#import "../nova-ui/include/nova_ui_rime.h"

// Safely queries selectedRange() on an IMKTextInput proxy without letting third-party
// client NSExceptions (NSDistantObjectInvalidException / NSRangeException) crash Squirrel.
static inline NSRange NovaSafeSelectedRange(id<IMKTextInput> _Nullable client) {
  if (!client) return NSMakeRange(NSNotFound, 0);
  @try {
    return [client selectedRange];
  } @catch (NSException *exception) {
    return NSMakeRange(NSNotFound, 0);
  }
}

// Safely reads [start, start + len) as plain NSString from an IMKTextInput proxy,
// trimming any orphaned UTF-16 surrogates if the window boundary split a surrogate pair.
static inline NSString * _Nullable NovaSafeStringInRange(id<IMKTextInput> _Nullable client,
                                                         NSUInteger start,
                                                         NSUInteger len) {
  if (!client) return nil;
  if (len == 0) return @"";
  @try {
    NSRange actual = NSMakeRange(NSNotFound, 0);
    NSString *str = [client stringFromRange:NSMakeRange(start, len) actualRange:&actual];
    if (!str) {
      NSAttributedString *attr = [client attributedSubstringFromRange:NSMakeRange(start, len)];
      str = attr ? [attr string] : nil;
    }
    if (!str) return nil;
    if (start > 0 && [str length] > 0) {
      unichar c0 = [str characterAtIndex:0];
      if (c0 >= 0xDC00 && c0 <= 0xDFFF) {
        str = [str substringFromIndex:1];
      }
    }
    if ([str length] > 0) {
      unichar cLast = [str characterAtIndex:[str length] - 1];
      if (cLast >= 0xD800 && cLast <= 0xDBFF) {
        str = [str substringToIndex:[str length] - 1];
      }
    }
    return str;
  } @catch (NSException *exception) {
    return nil;
  }
}

// Distinguishes a real non-empty document where the user placed the cursor at index 0
// from a PTY/terminal client that stubs selectedRange() as {0, 0} with no backing text.
static inline BOOL NovaClientHasTextAtStart(id<IMKTextInput> _Nullable client) {
  if (!client) return NO;
  @try {
    NSRange actual = NSMakeRange(NSNotFound, 0);
    NSString *str = [client stringFromRange:NSMakeRange(0, 1) actualRange:&actual];
    if (str && [str length] > 0) return YES;
    NSAttributedString *attr = [client attributedSubstringFromRange:NSMakeRange(0, 1)];
    return attr != nil && [[attr string] length] > 0;
  } @catch (NSException *exception) {
    return NO;
  }
}
